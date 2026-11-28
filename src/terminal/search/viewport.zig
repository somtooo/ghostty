const std = @import("std");
const assert = @import("../../quirks.zig").inlineAssert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const point = @import("../point.zig");
const Screen = @import("../Screen.zig");
const block = @import("../block.zig");
const size = @import("../size.zig");
const FlattenedHighlight = @import("../highlight.zig").Flattened;
const PageList = @import("../PageList.zig");
const SlidingWindow = @import("sliding_window.zig").SlidingWindow;
const Terminal = @import("../Terminal.zig");

/// Searches for a substring within the viewport of a PageList.
///
/// This contains logic to efficiently detect when the viewport changes
/// and only re-search when necessary.
///
/// The specialization for "viewport" is because the viewport is the
/// only part of the search where the user can actively see the results,
/// usually. In that case, it is more efficient to re-search only the
/// viewport rather than store all the results for the entire screen.
///
/// Note that this searches all the pages that viewport covers, so
/// this can include extra matches outside the viewport if the data
/// lives in the same page.
pub const ViewportSearch = struct {
    window: SlidingWindow,
    fingerprint: Fingerprint = .{},

    /// If this is null, then active dirty tracking is disabled and if the
    /// viewport overlaps the active area we always re-search. If this is
    /// non-null, then we only re-search if the active area is dirty. Dirty
    /// marking is up to the caller.
    active_dirty: ?bool,

    pub fn init(
        alloc: Allocator,
        needle_unowned: []const u8,
    ) Allocator.Error!ViewportSearch {
        // We just do a forward search since the viewport is usually
        // pretty small so search results are instant anyways. This avoids
        // a small amount of work to reverse things.
        var window: SlidingWindow = try .init(alloc, .forward, needle_unowned);
        errdefer window.deinit();
        return .{
            .window = window,
            .active_dirty = null,
        };
    }

    pub fn deinit(self: *ViewportSearch) void {
        self.fingerprint.deinit(self.window.alloc);
        self.window.deinit();
    }

    /// Reset our fingerprint and results so that the next update will
    /// always re-search.
    pub fn reset(self: *ViewportSearch) void {
        self.fingerprint.clearAndRetainCapacity();
        self.window.clearAndRetainCapacity();
    }

    /// The needle that this search is using.
    pub fn needle(self: *const ViewportSearch) []const u8 {
        assert(self.window.direction == .forward);
        return self.window.needle;
    }

    /// Update the sliding window to reflect the current viewport. This
    /// will do nothing if the viewport hasn't changed since the last
    /// search.
    ///
    /// The PageList must be safe to read throughout the lifetime of this
    /// function.
    ///
    /// Returns true if the viewport changed and a re-search is needed.
    /// Returns false if the viewport is unchanged.
    pub fn update(
        self: *ViewportSearch,
        list: *PageList,
    ) Allocator.Error!bool {
        // See if our viewport changed. We retain the fingerprint buffer so
        // unchanged viewports don't allocate and changed viewports usually
        // reuse the previous capacity.
        const fingerprint = &self.fingerprint;
        if (!try fingerprint.update(self.window.alloc, list)) match: {
            // Determine if we need to check if we overlap the active area.
            // If we have dirty tracking on we also set it to false here.
            const check_active: bool = active: {
                const dirty = self.active_dirty orelse break :active true;
                if (!dirty) break :active false;
                self.active_dirty = false;
                break :active true;
            };

            if (check_active) {
                // If our fingerprint contains the active area, then we always
                // re-search since the active area is mutable.
                const active_tl = list.getTopLeft(.active);
                const active_br = list.getBottomRight(.active).?;

                // If our viewport contains the start or end of the active area,
                // we are in the active area. We purposely do this first because
                // our viewport is always larger than the active area.
                for (fingerprint.entries.items) |entry| {
                    if (entry.node == active_tl.node) break :match;
                    if (entry.node == active_br.node) break :match;
                }
            }

            // No change
            return false;
        }

        // If our active area was set as dirty, we always unset it here
        // because we're re-searching now.
        if (self.active_dirty) |*v| v.* = false;

        // Clear our previous sliding window
        self.window.clearAndRetainCapacity();

        // Add enough overlap to cover needle.len - 1 bytes (if it
        // exists) so we can cover the overlap. We only do this for the
        // soft-wrapped prior pages.
        const overlap_len = self.window.needle.len -| 1;
        const entries = fingerprint.entries.items;
        var node_ = entries[0].node.prev;
        var added: usize = 0;
        while (node_) |node| : (node_ = node.prev) {
            // We could be more accurate here and count bytes since the
            // last wrap but its complicated and unlikely multiple pages
            // wrap so this should be fine.
            const appended = try self.window.appendIfWrapped(node) orelse break;
            added += appended.content_len;
            if (added >= overlap_len) break;
        }

        // We can use our fingerprint nodes to initialize our sliding
        // window, since we already traversed the viewport once.
        var end_append: SlidingWindow.AppendResult = undefined;
        for (entries) |entry| {
            end_append = try self.window.append(entry.node);
        }

        // Add any trailing overlap as well.
        trailing: {
            const end: *PageList.List.Node = entries[entries.len - 1].node;
            if (!end_append.last_row_wrapped) break :trailing;

            node_ = end.next;
            added = 0;
            while (node_) |node| : (node_ = node.next) {
                const appended = try self.window.append(node);
                added += appended.content_len;
                if (added >= overlap_len) break;

                // If this row doesn't wrap, then we can quit
                if (!appended.last_row_wrapped) break;
            }
        }

        return true;
    }

    /// Like `update`, but for what screen `s` shows. In block mode the rows
    /// on screen can come from pages anywhere in the screen (see block.zig).
    pub fn updateScreen(
        self: *ViewportSearch,
        s: *Screen,
    ) Allocator.Error!bool {
        // Block mode splits the text at each block (see
        // `SlidingWindow.split_at_prompts`), so when it is turned on or off
        // the pages are searched again.
        if (self.window.split_at_prompts != s.blockModeOn()) {
            self.window.split_at_prompts = s.blockModeOn();
            self.reset();
        }
        const layout = block.layout(s) orelse return self.update(&s.pages);

        // Search again if the pages shown changed, or if they include the
        // active area, which programs write to (see `update`).
        const fingerprint = &self.fingerprint;
        if (!try fingerprint.updateShown(self.window.alloc, s, layout)) {
            const due = if (self.active_dirty) |*dirty| due: {
                const d = dirty.*;
                dirty.* = false;
                break :due d;
            } else true;
            if (!due) return false;
            var node_: ?*PageList.List.Node = s.pages.getTopLeft(.active).node;
            while (node_) |node| : (node_ = node.next) {
                if (fingerprint.contains(node)) break;
            } else return false;
        }
        if (self.active_dirty) |*v| v.* = false;

        // The pages shown, in printed order. Where a page doesn't follow
        // the one before it, a barrier ends the text before it, so no match
        // joins the two, and as in `update` the pages before it that wrap
        // onto it lead in. After each page, the pages that continue its
        // last line are added, up to the next page shown and enough for a
        // match across the end of the page.
        self.window.clearAndRetainCapacity();
        const overlap_len = self.window.needle.len -| 1;
        const entries = fingerprint.entries.items;
        var last: ?*PageList.List.Node = null;
        for (entries, 0..) |entry, i| {
            if (last == null or entry.node.prev != last) {
                if (last != null) try self.window.appendBarrier();
                var node_ = entry.node.prev;
                var added: usize = 0;
                // As in `update`, these are added walking back, which is
                // only in order for one page: a needle longer than a page
                // of text is unlikely.
                while (node_) |node| : (node_ = node.prev) {
                    if (node == last) break;
                    const appended = try self.window.appendIfWrapped(node) orelse break;
                    added += appended.content_len;
                    if (added >= overlap_len) break;
                }
            }

            var appended = try self.window.append(entry.node);
            last = entry.node;
            const next_shown: ?*PageList.List.Node = if (i + 1 < entries.len) entries[i + 1].node else null;
            var added: usize = 0;
            while (appended.last_row_wrapped and added < overlap_len) {
                const node = last.?.next orelse break;
                if (node == next_shown) break;
                appended = try self.window.append(node);
                last = node;
                added += appended.content_len;
            }
        }

        return true;
    }

    /// Find the next match for the needle in the active area. This returns
    /// null when there are no more matches.
    pub fn next(self: *ViewportSearch) ?FlattenedHighlight {
        return self.window.next();
    }

    /// Viewport fingerprint so we can detect when the viewport moves.
    const Fingerprint = struct {
        /// The node addresses and generations that make up the viewport. We
        /// can't safely dereference cached node pointers because the nodes may
        /// be invalid, so equality only compares these captured values.
        entries: std.ArrayList(Entry) = .empty,

        const Entry = struct {
            node: *PageList.List.Node,
            serial: u64,
        };

        /// True if page `node` is one of the entries.
        fn contains(self: *const Fingerprint, node: *const PageList.List.Node) bool {
            for (self.entries.items) |e| if (e.node == node) return true;
            return false;
        }

        pub fn deinit(self: *Fingerprint, alloc: Allocator) void {
            self.entries.deinit(alloc);
        }

        pub fn clearAndRetainCapacity(self: *Fingerprint) void {
            self.entries.clearRetainingCapacity();
        }

        /// Update this fingerprint to match the current viewport.
        ///
        /// Returns true if the viewport changed. The viewport can have at
        /// most one entry per visible row, so we reserve that upper bound
        /// before mutating the retained buffer. This lets us rebuild in one
        /// pass while still preserving the old fingerprint if allocation
        /// fails.
        pub fn update(self: *Fingerprint, alloc: Allocator, pages: *PageList) Allocator.Error!bool {
            try self.entries.ensureTotalCapacity(alloc, pages.rows);

            const old_len = self.entries.items.len;
            var changed = false;

            var i: usize = 0;
            var it = pages.pageIterator(.right_down, .{ .viewport = .{} }, null);
            while (it.next()) |chunk| : (i += 1) {
                const entry: Entry = .{
                    .node = chunk.node,
                    .serial = chunk.node.serial,
                };
                if (!changed) {
                    changed = i >= old_len or
                        self.entries.items[i].node != entry.node or
                        self.entries.items[i].serial != entry.serial;
                }

                if (i < self.entries.items.len) {
                    self.entries.items[i] = entry;
                } else {
                    self.entries.appendAssumeCapacity(entry);
                }
            }

            self.entries.shrinkRetainingCapacity(i);
            return changed or i != old_len;
        }

        /// Like `update`, for the pages with rows shown in block layout
        /// `layout` of screen `s`: each once, in printed order. The new
        /// entries are gathered after the old ones, then compared and moved
        /// down, so the old fingerprint stays if allocation fails.
        fn updateShown(
            self: *Fingerprint,
            alloc: Allocator,
            s: *Screen,
            layout: block.Layout,
        ) Allocator.Error!bool {
            const old_len = self.entries.items.len;
            try self.entries.ensureTotalCapacity(alloc, old_len + s.pages.rows);
            var l = layout;
            rows: while (l.nextRun()) |r| {
                const pin = switch (r) {
                    .content => |run| run.pin,
                    .rule, .blank => continue,
                };
                for (self.entries.items[old_len..]) |e| if (e.node == pin.node) continue :rows;
                self.entries.appendAssumeCapacity(.{ .node = pin.node, .serial = pin.node.serial });
            }

            const new = self.entries.items[old_len..];
            std.sort.insertion(Entry, new, s, struct {
                fn lessThan(screen: *Screen, a: Entry, b: Entry) bool {
                    return block.pageBefore(screen, a.node, b.node);
                }
            }.lessThan);
            const changed = new.len != old_len or for (new, self.entries.items[0..old_len]) |a, b| {
                if (a.node != b.node or a.serial != b.serial) break true;
            } else false;
            std.mem.copyForwards(Entry, self.entries.items[0..new.len], new);
            self.entries.shrinkRetainingCapacity(new.len);
            return changed;
        }
    };
};

test "simple search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ViewportSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    try testing.expect(try search.update(&t.screens.active.pages));

    // Viewport contains active so update should always re-search.
    try testing.expect(try search.update(&t.screens.active.pages));

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);
}

test "fingerprint detects node generation changes" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var search: ViewportSearch = try .init(alloc, "needle");
    defer search.deinit();
    search.active_dirty = false;

    try testing.expect(try search.update(&t.screens.active.pages));
    try testing.expect(!try search.update(&t.screens.active.pages));

    const old_entry = search.fingerprint.entries.items[0];
    const node = t.screens.active.pages.pages.first.?;
    try testing.expectEqual(node, old_entry.node);
    const original_serial = node.serial;
    defer node.serial = original_serial;
    node.serial += 1;

    // The viewport still contains the same pointer, but its generation has
    // changed, so the cached window must be rebuilt.
    try testing.expect(try search.update(&t.screens.active.pages));
    const new_entry = search.fingerprint.entries.items[0];
    try testing.expectEqual(old_entry.node, new_entry.node);
    try testing.expect(old_entry.serial != new_entry.serial);
}

test "fingerprint only allocates on changes" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var failing = testing.FailingAllocator.init(alloc, .{});
    const failing_alloc = failing.allocator();

    var search: ViewportSearch = try .init(failing_alloc, "needle");
    defer search.deinit();
    search.active_dirty = false;

    try testing.expect(try search.update(&t.screens.active.pages));

    // Fail the next allocation. An unchanged viewport with active dirty
    // tracking disabled should reuse the existing fingerprint and return
    // unchanged before rebuilding the search window, so this update should
    // succeed without reporting a viewport change.
    failing.fail_index = failing.alloc_index;
    try testing.expect(!try search.update(&t.screens.active.pages));
}

test "clear screen and search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ViewportSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    try testing.expect(try search.update(&t.screens.active.pages));

    s.nextSlice("\x1b[2J"); // Clear screen
    s.nextSlice("\x1b[H"); // Move cursor home
    s.nextSlice("Buzz\r\nFizz\r\nBuzz");
    try testing.expect(try search.update(&t.screens.active.pages));

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);
}

test "clear screen and search dirty tracking" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ViewportSearch = try .init(alloc, "Fizz");
    defer search.deinit();

    // Turn on dirty tracking
    search.active_dirty = false;

    // Should update since we've never searched before
    try testing.expect(try search.update(&t.screens.active.pages));

    // Should not update since nothing changed
    try testing.expect(!try search.update(&t.screens.active.pages));

    s.nextSlice("\x1b[2J"); // Clear screen
    s.nextSlice("\x1b[H"); // Move cursor home
    s.nextSlice("Buzz\r\nFizz\r\nBuzz");

    // Should still not update since active area isn't dirty
    try testing.expect(!try search.update(&t.screens.active.pages));

    // Mark
    search.active_dirty = true;
    try testing.expect(try search.update(&t.screens.active.pages));

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);
}

test "history search, no active area" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    // Fill up first page
    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;
    s.nextSlice("Fizz\r\n");
    for (1..first_page_rows - 1) |_| s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first == t.screens.active.pages.pages.last);

    // Create second page
    s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);
    s.nextSlice("Buzz\r\nFizz");

    t.scrollViewport(.top);

    var search: ViewportSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    try testing.expect(try search.update(&t.screens.active.pages));

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
    try testing.expect(search.next() == null);

    // Viewport doesn't contain active
    try testing.expect(!try search.update(&t.screens.active.pages));
    try testing.expect(search.next() == null);
}

test "block mode searches the rows on screen" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // An old block with a match, enough blocks to push it out of the
    // active area, then the view scrolled down to it.
    try block.testBlock(&t, "Fizz", 1);
    for (0..4) |_| try block.testBlock(&t, "x", 2);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);
    s.scroll(.bottom);

    var search: ViewportSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    try testing.expect(try search.updateScreen(s));
    const h = search.next().?;
    const sel = h.untracked();
    try testing.expectEqual(point.Point{ .screen = .{
        .x = 2,
        .y = 0,
    } }, s.pages.pointFromPin(.screen, sel.start).?);
}

test "block mode searches only a little past a page cut off a long line" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 80,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // An old block, then one line soft wrapped over thousands of rows, so
    // the pages on screen aren't next to each other and the first ends in
    // the middle of that line.
    try block.testBlock(&t, "old", 1);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07long\r\n\x1b]133;C\x07");
        const run: [80]u8 = @splat('K');
        for (0..10_000) |_| stream.nextSlice(&run);
        stream.nextSlice("\r\n");
    }
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);
    s.scroll(.bottom);

    var search: ViewportSearch = try .init(alloc, "Q");
    defer search.deinit();
    _ = try search.updateScreen(s);

    // The pages on screen, and at most one more to finish the cut-off
    // line (a one-byte needle needs no overlap), not the whole line.
    try testing.expectEqual(@as(usize, 2), search.fingerprint.entries.items.len);
    try testing.expect(search.window.meta.len() <= 3);
    try testing.expect(search.next() == null);
}

test "block mode finds a match wrapped onto a shown page from a hidden one" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    try block.testBlock(&t, "old", 1);
    var edle: PageList.Pin = undefined;
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07out\r\n\x1b]133;C\x07");

        // Fill rows up to the last row of a page, then a word that wraps
        // from it onto the next page.
        while (true) {
            const p = s.cursor.page_pin.*;
            if (p.node.prev != null and p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        stream.nextSlice("........NEEDLE");
        edle = s.cursor.page_pin.*;
        try testing.expect(edle.node.prev != null and edle.y == 0);

        // More output, so the current prompt is on a later page.
        for (0..edle.node.page().capacity.rows + 5) |_| stream.nextSlice("\r\ny");
        stream.nextSlice("\r\n");
    }
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    // Show the row with "EDLE" first in the scrolling part: the row with
    // "NE" above it is hidden.
    edle.x = 0;
    s.scroll(.{ .pin = edle });

    var search: ViewportSearch = try .init(alloc, "NEEDLE");
    defer search.deinit();
    _ = try search.updateScreen(s);
    try testing.expect(!search.fingerprint.contains(edle.node.prev.?));
    try testing.expect(search.next() != null);
}

test "block mode finds a match wrapped across two shown pages" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A one-line block on the last row of a page, wrapping onto the first
    // row of the next, where the current block starts. The current
    // block's page is shown first, then the older page.
    try block.testBlock(&t, "old", 1);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07out\r\n\x1b]133;C\x07");
        while (true) {
            const p = s.cursor.page_pin.*;
            if (p.node.prev != null and p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07     foobar\r\n\x1b]133;C\x07");
        const p = s.cursor.page_pin.*;
        try testing.expect(p.y == 1 and p.node.prev != null);
    }
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    var search: ViewportSearch = try .init(alloc, "foobar");
    defer search.deinit();
    _ = try search.updateScreen(s);
    try testing.expect(search.next() != null);
}

test "block mode searches each shown page once" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // An old block whose last row wraps onto the next page, where a newer
    // block starts: the newer page is shown first, and the
    // older one's continuation is that same page.
    try block.testBlock(&t, "old", 1);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07out\r\n\x1b]133;C\x07");
        while (true) {
            const p = s.cursor.page_pin.*;
            if (p.y + 4 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        stream.nextSlice("needle\r\nneedle\r\nneedle\r\n..........needle");
    }
    try block.testPrompt(&t, "needle");
    try t.setBlockMode(true);
    s.scroll(.{ .delta_row = 1 });

    var search: ViewportSearch = try .init(alloc, "needle");
    defer search.deinit();
    _ = try search.updateScreen(s);

    // No match is reported twice.
    var seen: std.ArrayList(PageList.Pin) = .empty;
    defer seen.deinit(alloc);
    while (search.next()) |hl| {
        const start = hl.startPin();
        for (seen.items) |p| try testing.expect(!p.eql(start));
        try seen.append(alloc, start);
    }
    try testing.expect(seen.items.len > 0);
}

test "block mode finds no match across pages shown apart" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // "TOP" ends the first page and an old block. Hidden pages of a long
    // block follow, whose last row, "BOT", starts the page of the current
    // prompt. Both pages are shown, and nothing between them.
    var top: PageList.Pin = undefined;
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07old\r\n\x1b]133;C\x07");
        while (true) {
            const p = s.cursor.page_pin.*;
            if (p.node.prev == null and p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        top = s.cursor.page_pin.*;
        stream.nextSlice("TOP\r\n");
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07fill\r\n\x1b]133;C\x07");
        while (true) {
            const p = s.cursor.page_pin.*;
            var pages: usize = 0;
            var n: ?*PageList.List.Node = p.node;
            while (n) |node| : (n = node.prev) pages += 1;
            if (pages == 4 and p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("y\r\n");
        }
        stream.nextSlice("y\r\nBOT\r\n");
    }
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);
    top.x = 0;
    s.scroll(.{ .pin = top });
    try testing.expect(s.viewportPoint(top) != null);

    // Each part is found, but no match joins the two pages.
    var part: ViewportSearch = try .init(alloc, "TOP");
    defer part.deinit();
    _ = try part.updateScreen(s);
    try testing.expect(part.next() != null);
    var across: ViewportSearch = try .init(alloc, "TOP\nBOT");
    defer across.deinit();
    _ = try across.updateScreen(s);
    try testing.expectEqual(@as(usize, 2), across.fingerprint.entries.items.len);
    try testing.expect(across.next() == null);
}

test "block mode highlights no match joining two blocks" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Block a's last line "a0" and block b's prompt: next to each other in
    // the text, apart on screen, where block b is shown above block a.
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 1);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    var search: ViewportSearch = try .init(alloc, "a0\n$ b");
    defer search.deinit();
    try testing.expect(try search.updateScreen(s));
    try testing.expect(search.next() == null);

    // Without block mode they are next to each other on screen too. A
    // switch searches again, though the page shown and the active area
    // are the same.
    search.active_dirty = false;
    try t.setBlockMode(false);
    try testing.expect(try search.updateScreen(s));
    try testing.expect(search.next() != null);
}
