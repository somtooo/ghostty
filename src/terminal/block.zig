//! Block mode: a presentation of the primary screen that groups each
//! command and its output into a block, separates blocks with a rule, and
//! shows the newest block at the top of the window.
//!
//! Nothing here changes terminal contents. Programs see the same grid
//! whether block mode is on or off. This file only decides which rows of
//! the screen appear on which display rows, and how scrolling moves
//! through them.
//!
//! ## Blocks
//!
//! A block starts at a row whose `semantic_prompt` is `.prompt` (shell
//! integration marks these with OSC 133). Rows before the first prompt
//! form a leading block with no prompt. The newest block is the current
//! block. It ends at its content end: the lower of the cursor row and the
//! last non-empty row of the active area. Empty rows below that are free
//! rows, which block mode never shows.
//!
//! ## The display document
//!
//! The window shows the screen as a document of rows and rules, blocks
//! newest first:
//!
//!     [current] rule [Bk-1] rule ... [B1] rule [B0]
//!
//! The rows inside each block stay in printed order.
//!
//! ## Following and scrolling
//!
//! While following, the window shows the current block from the top, or
//! its newest rows if it is taller than the window. While the current block
//! is a prompt, with no command running in it, it stays at the top of the
//! window when scrolled and only history moves under it, if it leaves room
//! for its rule and a row of history. While a command runs, nothing stays:
//! the running block scrolls like any other, so its output never squeezes
//! the history being read.
//!
//! The scroll position is a tracked pin (`View.anchor`): the first row of
//! the scrolling part of the window. Tracked pins move with their row when
//! the page list reflows or trims history, so the position survives output,
//! resizes and scrollback limits.
//!
//! ## Cost
//!
//! A layout is computed on demand and is never stored, so the renderer,
//! mouse handling and search always agree. It walks only the rows on
//! screen, plus the extent of displayed blocks. Comparing two rows uses
//! the page list's row index, regardless of the distance between them.
//! Finding where an
//! older block starts can mean reading a long block whose history pages
//! are compressed, so `View` remembers a few block extents in history
//! (rows known to be one block) in tracked pins. Walks stop at a known
//! extent instead of reading it again.
const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const PageList = @import("PageList.zig");
const Pin = PageList.Pin;
const Screen = @import("Screen.zig");
const Selection = @import("Selection.zig");
const pagepkg = @import("page.zig");
const point = @import("point.zig");
const size = @import("size.zig");

/// Display rows returned together by `Layout.nextRun`: `len` rows that
/// are consecutive rows of one page, or a single rule or blank row.
pub const Run = union(enum) {
    content: struct { pin: Pin, len: usize },
    rule,
    blank,
};

/// One display row of a layout.
pub const Row = union(enum) {
    /// A row of the screen. The pin's x is always zero.
    content: Pin,

    /// The separator between two blocks. It is not content: it has no
    /// text, can't be selected or copied, and no program can address it.
    rule,

    /// Nothing. Used below the last row of history.
    blank,
};

/// The block-mode state of one screen. Only the primary screen ever turns
/// block mode on.
pub const View = struct {
    enabled: bool = false,

    /// True while the window shows the current block in its normal place
    /// and follows new output. When false, `tracked.anchor` is the first
    /// row of the scrolling part of the window.
    following: bool = true,

    /// Tracked pins, allocated by `setEnabled` while block mode is on, so
    /// it adds nothing to page list operations while it is off.
    tracked: ?Tracked = null,

    /// The columns before the resize in progress (see `beginResize`).
    resize_cols: size.CellCountInt = 0,

    /// True while the left button holds a drag from one block to another
    /// (see `dragSelection`): its ends are `tracked.drag`.
    dragging: bool = false,

    /// The persistent selection was last set by the held mouse gesture,
    /// rather than Select All, keyboard selection or an API caller.
    selecting: bool = false,

    /// True if that drag selects a rectangle.
    drag_rectangle: bool = false,

    const extents_len = 8;

    const Tracked = struct {
        anchor: *Pin,
        prepend_serial: u64,

        /// The ends of a drag from one block to another, while `dragging`.
        drag: [2]*Pin,

        /// Block extents found by earlier scans. See `Extent`.
        extents: [extents_len]Extent,

        /// Incremented on every use of a known extent, to find the least
        /// recently used one.
        clock: u32 = 0,
    };

    /// History rows known to be in one block: `start` is the block's first
    /// row, and no row after it up to `end` is a prompt. Only history rows
    /// are recorded. Programs can't write to history, so this stays true
    /// while the rows exist (see `validExtents` for trimmed history).
    /// The pins are tracked only while the extent is valid: every page list
    /// change updates every tracked pin.
    ///
    /// This is what keeps long blocks cheap: finding where a block starts
    /// or ends otherwise means reading every row of it, and history pages
    /// may be compressed. Only extents of at least a window of rows are
    /// recorded, so blocks shown whole never evict them. A layout needs at
    /// most four long extents: the blocks at both edges of the scrolling
    /// region, the newest history block and the current block. The
    /// scrollbar adds the blocks at the end of the document; eight leave
    /// room for both without evicting each other.
    const Extent = struct {
        valid: bool,
        used: u32,
        start: ?*Pin,
        end: ?*Pin,

        /// True if the block ends at `end`: the row after it is a prompt,
        /// in history. History rows don't change, so this holds until a
        /// resize: a width change rewraps rows, and a taller window moves
        /// history rows into the active area, where the program can change
        /// them (`endResizeOn` clears it). With it, the block's end is known
        /// without reading the page after `end`, which may be compressed.
        final: bool = false,
    };

    /// Turn block mode on or off. Returns to following. Allocates the
    /// tracked pins when turning it on and frees them when turning it off.
    pub fn setEnabled(self: *View, pages: *PageList, on: bool) Allocator.Error!void {
        if (!on) if (self.tracked) |*t| {
            pages.untrackPin(t.anchor);
            for (t.drag) |p| pages.untrackPin(p);
            for (&t.extents) |*k| dropExtent(pages, k);
            self.tracked = null;
        };

        if (on and self.tracked == null) {
            const top = pages.getTopLeft(.screen);
            const anchor_pin = try pages.trackPin(top);
            errdefer pages.untrackPin(anchor_pin);
            const drag_start = try pages.trackPin(top);
            errdefer pages.untrackPin(drag_start);
            var tracked: Tracked = .{
                .anchor = anchor_pin,
                .prepend_serial = pages.prepend_serial,
                .drag = .{ drag_start, try pages.trackPin(top) },
                .extents = undefined,
            };
            for (&tracked.extents) |*k| k.* = .{
                .valid = false,
                .used = 0,
                .start = null,
                .end = null,
            };
            self.tracked = tracked;
        }

        self.enabled = on;
        pages.setRowIndex(on);
        self.reset();
    }

    /// Remember the old column count so `endResize` can repair extents
    /// when a prompt wraps onto the row before it.
    pub inline fn beginResize(self: *View) void {
        if (self.enabled) self.resize_cols = self.pageListMut().cols;
    }

    /// Call after resizing the page list, even if it failed. Extents
    /// keep their rows: their tracked pins move with them. A taller window
    /// pulls history rows back into the active area, where programs can
    /// write, so extents are cut back to history.
    ///
    /// Narrower columns split rows, and the new rows continue a row, so no
    /// prompt appears. Wider columns join rows: a prompt that started
    /// partway through a row (`133;P`) joins the row before it, which then
    /// starts the prompt's block. Inside an extent that can only be its
    /// last row, which then leaves the extent, or its first row joining the
    /// row before the extent, which is then still a prompt.
    pub inline fn endResize(self: *View) void {
        if (self.enabled) self.endResizeOn();
    }

    fn endResizeOn(self: *View) void {
        const pl = self.pageListMut();
        const t = &(self.tracked orelse return);
        const widened = pl.cols > self.resize_cols;
        const rewrapped = pl.cols != self.resize_cols;
        for (&t.extents) |*k| {
            if (!k.valid) continue;
            if (rewrapped or inActive(pl, k.end.?.down(1) orelse k.end.?.*)) k.final = false;
            const start = k.start.?.*;
            if (k.start.?.garbage or k.end.?.garbage or inActive(pl, start) or
                (widened and !isPrompt(start) and start.up(1) != null))
            {
                dropExtent(pl, k);
                continue;
            }
            var end = k.end.?.*;
            if (inActive(pl, end)) end = rowPin(pl.getTopLeft(.active).up(1).?);
            if (widened and !rowEql(start, end) and isPrompt(end)) end = rowPin(end.up(1).?);
            moveEnd(k, end);
        }
    }

    /// Stop tracking a known extent's pins and mark it invalid.
    fn dropExtent(pages: *PageList, k: *Extent) void {
        if (k.start) |p| pages.untrackPin(p);
        if (k.end) |p| pages.untrackPin(p);
        k.start = null;
        k.end = null;
        k.valid = false;
    }

    fn setAnchor(self: *View, p: Pin) void {
        const t = &(self.tracked orelse return);
        t.anchor.* = rowPin(p);
        self.following = false;
    }

    /// The anchor if we're scrolled. Trimming history moves an anchor in
    /// the trimmed rows to the oldest row left, so the window stays at the
    /// oldest history, as the classic viewport does. Resetting or erasing
    /// all history returns to following (`reset`).
    fn anchor(self: *const View) ?Pin {
        if (self.following) return null;
        const t = self.tracked orelse return null;
        return rowPin(t.anchor.*);
    }

    /// Forget the scroll position, a drag in progress and known extents,
    /// for when the page list is reset or history rows are erased.
    pub fn reset(self: *View) void {
        self.following = true;
        _ = self.endDrag();
        const t = &(self.tracked orelse return);
        for (&t.extents) |*k| dropExtent(self.pageListMut(), k);
    }

    /// True if `a` is before `b` in printed order, without a page walk.
    fn printedBefore(self: *View, a: Pin, b: Pin) bool {
        if (a.node == b.node) return a.before(b);
        return rowNumber(self, a) < rowNumber(self, b);
    }

    /// Show the highlight of drag across blocks `a` (see `dragSelection`)
    /// until `endDrag`. Call it with no selection: one replaces it.
    pub fn holdDrag(self: *View, a: Drag.Across) void {
        const t = &(self.tracked orelse return);
        t.drag[0].* = a.ends[0];
        t.drag[1].* = a.ends[1];
        self.drag_rectangle = a.rectangle;
        self.dragging = true;
        self.selecting = false;
        self.screen().dirty.selection = true;
    }

    /// Mark this selection as belonging to the held mouse gesture.
    /// Any ordinary replacement ends that ownership through `endDrag`.
    pub fn holdSelection(self: *View) void {
        if (self.tracked == null) return;
        _ = self.endDrag();
        self.selecting = true;
    }

    /// End a drag from one block to another, if any: its highlight goes
    /// away on the next frame. Returns true if there was one, so a caller
    /// that isn't drawing anyway can ask for that frame. Setting or clearing
    /// the selection ends it (`Screen.select`, `Screen.clearSelection`).
    pub fn endDrag(self: *View) bool {
        self.selecting = false;
        if (!self.dragging) return false;
        self.dragging = false;
        self.screen().dirty.selection = true;
        return true;
    }

    /// The screen this view belongs to.
    fn screen(self: *View) *Screen {
        return @alignCast(@fieldParentPtr("block", self));
    }

    fn pageList(self: *View) *const PageList {
        return self.pageListMut();
    }

    fn pageListMut(self: *View) *PageList {
        return &self.screen().pages;
    }

    /// The known extents, with stale ones marked invalid. Trimming history
    /// moves a start in the trimmed rows to the first row left (and marks
    /// it garbage): the rows from there to the end are still one block, the
    /// screen's leading block now. An end in the trimmed rows leaves nothing.
    fn validExtents(self: *View) []Extent {
        const t = &(self.tracked orelse return &.{});
        const pages = self.pageListMut();
        // A block that started at the first row might now continue into
        // newly prepended history.
        if (t.prepend_serial != pages.prepend_serial) {
            for (&t.extents) |*k| dropExtent(pages, k);
            t.prepend_serial = pages.prepend_serial;
        }
        for (&t.extents) |*k| {
            if (!k.valid) continue;
            if (k.end.?.garbage) {
                dropExtent(pages, k);
            } else k.start.?.garbage = false;
        }
        return &t.extents;
    }

    /// The known extent containing row `p`.
    fn extentContaining(self: *View, p: Pin) ?*Extent {
        if (comptime builtin.is_test) if (test_no_extents) return null;
        for (self.validExtents()) |*k| {
            if (!k.valid) continue;
            if (inRows(self, .{ k.start.?.*, k.end.?.* }, p)) {
                self.touch(k);
                return k;
            }
        }
        return null;
    }

    /// Moving an extent's end invalidates its previous end marker.
    fn moveEnd(k: *Extent, end: Pin) void {
        if (rowEql(k.end.?.*, end)) return;
        k.end.?.* = rowPin(end);
        k.final = false;
    }

    /// Mark a known extent as just used.
    fn touch(self: *View, k: *Extent) void {
        const t = &(self.tracked orelse return);
        t.clock +%= 1;
        k.used = t.clock;
    }

    /// Record that rows `start` to `last` are in one block and `start` is
    /// its first row, extending `extent` if given. `final` says the row
    /// after `last` is a prompt: the block ends at `last`. Rows in the
    /// active area can still change, so only the part in history is
    /// recorded, and an end is final only with that prompt in history.
    /// Returns the extent recorded, if any.
    fn recordExtent(self: *View, start: Pin, last: Pin, extent: ?*Extent, final: bool) ?*Extent {
        if (comptime builtin.is_test) if (test_no_extents) return null;
        const t = &(self.tracked orelse return null);
        const pl = self.pageList();

        // Short extents are cheap to scan again. This is checked first: it
        // only gets shorter in the active area.
        if (extent == null and rowsBetweenMax(start, last, pl.rows) < pl.rows) return null;
        if (inActive(pl, start)) return null;
        const end = if (inActive(pl, last))
            pl.getTopLeft(.active).up(1).?
        else
            last;

        const k = if (extent) |e| k: {
            moveEnd(e, end);
            break :k e;
        } else k: {
            // Cut at the active area, it can be short too.
            if (rowsBetweenMax(start, end, pl.rows) < pl.rows) return null;

            // Replace an invalid extent, or the least recently used.
            var k = &t.extents[0];
            for (&t.extents) |*c| {
                if (!c.valid) {
                    k = c;
                    break;
                }
                if (t.clock -% c.used > t.clock -% k.used) k = c;
            }
            // Track its pins, unless replacing a valid one.
            if (k.start == null) {
                const pl_mut = self.pageListMut();
                k.start = pl_mut.trackPin(rowPin(start)) catch return null;
                k.end = pl_mut.trackPin(rowPin(end)) catch {
                    pl_mut.untrackPin(k.start.?);
                    k.start = null;
                    return null;
                };
            }
            k.start.?.* = rowPin(start);
            k.end.?.* = rowPin(end);
            k.final = false;
            break :k k;
        };
        if (final and rowEql(end, last)) {
            if (last.down(1)) |next| if (!inActive(pl, next)) {
                k.final = true;
            };
        }
        k.valid = true;
        self.touch(k);
        return k;
    }
};

/// The fewest rows the block layout needs: a pinned row, a rule and a row
/// of history. Smaller windows (a tiny split) show the classic layout.
pub const min_rows = 3;

/// Returns true if block mode is on for this screen: it is enabled and the
/// screen has seen a prompt mark, so it knows where blocks start. What block
/// mode guarantees about blocks themselves (search never matches across
/// two, clear screen erases history) holds whenever this is true, also in a
/// window too small for the block layout.
pub inline fn modeOn(s: *const Screen) bool {
    return s.block.enabled and s.semantic_prompt.seen;
}

/// Returns true if the block layout applies to this screen right now: block
/// mode is on and the window has at least `min_rows` rows. Drawing,
/// positions and scrolling follow the layout only then.
pub inline fn active(s: *const Screen) bool {
    return modeOn(s) and s.pages.rows >= min_rows;
}

/// The point of the program's screen (the active area) shown at viewport
/// point `vp`, or null if the program can't address it: rules, empty rows
/// and history. The rows of older blocks can still be in the active area,
/// but they are history to the user: shown below the current block, not
/// where the program put them. For mouse reports and clicks.
pub fn programPoint(s: *Screen, vp: point.Coordinate) ?point.Coordinate {
    if (vp.x >= s.pages.cols) return null;
    const p = pinAt(s, vp.y) orelse return null;
    const current: CurrentBlock = .init(s);
    if (s.block.printedBefore(p, current.firstRow(&s.block))) return null;
    const pt = s.pages.pointFromPin(.active, p) orelse return null;
    return .{ .x = vp.x, .y = pt.active.y };
}

//---------------------------------------------------------------------
// Row helpers

inline fn rowPin(p: Pin) Pin {
    return .{ .node = p.node, .y = p.y, .x = 0 };
}

inline fn rowEql(a: Pin, b: Pin) bool {
    return a.node == b.node and a.y == b.y;
}

inline fn isPrompt(p: Pin) bool {
    return p.node.promptRow(.right_down, p.y, @as(usize, p.y) + 1) != null;
}

inline fn rowEmpty(p: Pin) bool {
    // Rows known to be blank aren't read (see `Row.blank`).
    if (p.rowAndCell().row.blank) return true;
    return pagepkg.Cell.isEmptyAll(p.cells(.all));
}

/// Tests set this to check layouts against ones made without known extents.
var test_no_extents = false;

/// Rows read by scans for block bounds, counted in tests.
var test_scan_rows: usize = 0;

/// Layouts made, counted in tests.
pub var test_layouts: usize = 0;

/// Page links followed by walks over the page list, counted in tests.
var test_page_links: usize = 0;

inline fn countLink() void {
    if (comptime builtin.is_test) test_page_links += 1;
}

/// Items a walker stepped over one at a time (`Walker.fwd`, `Walker.back`),
/// counted in tests.
var test_walker_steps: usize = 0;

/// True if row `p` is in the active area. This follows page links but
/// reads no page memory, and the active area spans few pages.
fn inActive(pages: *const PageList, p: Pin) bool {
    return inActiveFrom(pages.getTopLeft(.active), p);
}

/// True if row `p` is in the active area that starts at `top`.
pub fn inActiveFrom(top: Pin, p: Pin) bool {
    if (p.node == top.node) return p.y >= top.y;
    var node = top.node;
    while (node.next) |next| : (node = next) {
        countLink();
        if (next == p.node) return true;
    }
    return false;
}

/// `p.up(n)`, counting the page links it follows (see `countLink`).
fn pinUp(p: Pin, n: usize) ?Pin {
    var node = p.node;
    var y: usize = p.y;
    var left = n;
    while (left > y) {
        left -= y + 1;
        countLink();
        node = node.prev orelse return null;
        y = node.rows() - 1;
    }
    return .{ .node = node, .y = @intCast(y - left) };
}

/// `p.down(n)`, counting the page links it follows (see `countLink`).
fn pinDown(p: Pin, n: usize) ?Pin {
    var node = p.node;
    var y: usize = p.y;
    var left = n;
    while (y + left >= node.rows()) {
        left -= node.rows() - y;
        countLink();
        node = node.next orelse return null;
        y = 0;
    }
    return .{ .node = node, .y = @intCast(y + left) };
}

/// True if row `p` is one of rows `rows[0]` to `rows[1]`, inclusive, such
/// as the rows of a block. Rows are compared with `View.printedBefore`.
fn inRows(v: *View, rows: [2]Pin, p: Pin) bool {
    const row = rowPin(p);
    return !v.printedBefore(row, rows[0]) and !v.printedBefore(rows[1], row);
}

/// Scan downward from the row after `from` for the first prompt row,
/// stopping after `limit` (inclusive). Returns null if there is none.
fn scanPromptDown(from: Pin, limit: Pin) ?Pin {
    if (rowEql(from, limit)) return null;
    var node = from.node;
    var y: usize = @as(usize, from.y) + 1;
    while (true) {
        // Rows to read in this page: to its end, or to `limit`.
        const end: usize = if (node == limit.node) @as(usize, limit.y) + 1 else node.rows();
        const found = node.promptRow(.right_down, y, end);
        if (comptime builtin.is_test) if (node.data == .resident) {
            test_scan_rows += (found orelse end - 1) + 1 - y;
        };
        if (found) |i| return .{ .node = node, .y = @intCast(i) };
        if (node == limit.node) return null;
        node = node.next orelse return null;
        y = 0;
    }
}

/// See `bounds`.
const quick_scan_rows = 64;

/// The row array of a page.
inline fn pageRows(node: *PageList.List.Node) [*]pagepkg.Row {
    const pg = node.page();
    return pg.rows.ptr(pg.memory);
}

/// The rows of page `node` for a quick scan (see `bounds`), if reading them
/// is cheap: a compressed page would be restored, so the known extents are
/// looked at first.
inline fn quickRows(node: *PageList.List.Node) ?[*]pagepkg.Row {
    return if (node.data == .resident) pageRows(node) else null;
}

/// The oldest row block mode shows: the first row of the screen. Without
/// scrollback (`scrollback-limit = 0`) the page list keeps the rows above
/// the active area that its first page has room for, and hides them (see
/// `PageList.scrollbar`), so block mode starts at the active area.
fn oldestRow(pl: *const PageList) Pin {
    // Also in `layoutKey`.
    if (pl.limits.bytes.explicit == 0) return rowPin(pl.getTopLeft(.active));
    return rowPin(pl.getTopLeft(.screen));
}

const Bounds = struct {
    start: Pin,

    /// The known extent of the block, if any.
    extent: ?*View.Extent,
};

/// Find the first row of the block containing `p`, using and updating the
/// known extents. Rows above the oldest row shown (see `oldestRow`) are
/// taken to be in the block that starts there.
fn bounds(v: *View, p: Pin) Bounds {
    const q = rowPin(p);
    const oldest = oldestRow(v.pageList());
    if (oldest.y > 0 or oldest.node.prev != null) {
        if (v.printedBefore(q, oldest)) return .{ .start = oldest, .extent = null };
    }

    // Most blocks start a few rows up, in the same page. Reading those
    // rows is cheaper than looking for a known extent, and as right: the
    // extents only save reading many rows.
    const floor: usize = if (q.node == oldest.node) oldest.y else 0;
    if (quickRows(q.node)) |rows| {
        const lo = @max(floor, q.y -| quick_scan_rows);
        if (pagepkg.Row.lastPrompt(rows[lo .. q.y + 1])) |i| {
            return .{ .start = .{ .node = q.node, .y = @intCast(lo + i) }, .extent = null };
        }
    }

    if (v.extentContaining(q)) |k| return .{ .start = rowPin(k.start.?.*), .extent = k };
    const found = scanStart(v, q, oldest);
    return .{ .start = found.start, .extent = v.recordExtent(found.start, q, found.extent, false) };
}

/// Scan upward from `from` (inclusive) for the first row of its block: a
/// prompt row, the oldest row shown (`oldest`), or the start of a known
/// extent whose end the scan reaches (returned in `extent`).
fn scanStart(v: *View, from: Pin, oldest: Pin) Bounds {
    const extents = v.validExtents();
    var node = from.node;
    var y: usize = from.y;
    while (true) {
        // The lowest known end in this page at or above `y`. The scan
        // stops there.
        var stop: ?*View.Extent = null;
        for (extents) |*k| {
            if (!k.valid or k.end.?.node != node or k.end.?.y > y) continue;
            if (stop == null or k.end.?.y > stop.?.end.?.y) stop = k;
        }

        // Rows `y` up to the stop row, or to the first row of the page.
        const at_oldest = node == oldest.node;
        var low: usize = if (stop) |k| k.end.?.y else 0;
        if (at_oldest) low = @max(low, oldest.y);
        const found = node.promptRow(.left_up, low, y + 1);
        if (comptime builtin.is_test) if (node.data == .resident) {
            test_scan_rows += y + 1 - (found orelse low);
        };
        if (found) |i| {
            return .{ .start = .{ .node = node, .y = @intCast(i) }, .extent = null };
        }
        if (stop) |k| {
            v.touch(k);
            return .{ .start = rowPin(k.start.?.*), .extent = k };
        }
        if (at_oldest) return .{ .start = oldest, .extent = null };
        node = node.prev.?;
        y = node.rows() - 1;
    }
}

/// The first row of the block containing `p`.
fn blockStart(v: *View, p: Pin) Pin {
    return bounds(v, p).start;
}

/// The last row of the block containing `p`, never past `limit`.
fn blockEnd(v: *View, p: Pin, limit: Pin) Pin {
    if (rowEql(p, limit)) return rowPin(p);
    if (quickEnd(p, limit)) |end| return end;

    const b = bounds(v, p);

    // Rows up to the known end are in the block already. (A block found
    // by the quick scan in `bounds` can still have a known extent.)
    var from = rowPin(p);
    const extent = b.extent orelse v.extentContaining(from);
    if (extent) |k| {
        if (!v.printedBefore(k.end.?.*, from) and !v.printedBefore(limit, k.end.?.*)) {
            // A final end is the block's end: the page after it isn't read.
            if (k.final) return rowPin(k.end.?.*);
            from = rowPin(k.end.?.*);
        }
    }
    const prompt = scanPromptDown(from, limit);
    const end = if (prompt) |q| q.up(1).? else rowPin(limit);
    _ = v.recordExtent(b.start, end, extent, prompt != null);
    return end;
}

/// The end of `p`'s block if it is within `quick_scan_rows` rows below it
/// in its page, as in `bounds`: the row before the next prompt, or `limit`.
/// Reading those rows is cheaper than looking for a known extent. Null if
/// the end is further, or the page is compressed (its rows aren't read
/// here; `blockEnd` then looks at the known extents first).
fn quickEnd(p: Pin, limit: Pin) ?Pin {
    const q = rowPin(p);
    const rows = quickRows(q.node) orelse return null;
    const page_end = @min(q.y + 1 + quick_scan_rows, q.node.rows());
    const limit_here = limit.node == q.node and limit.y < page_end;
    const end = if (limit_here) limit.y + 1 else page_end;
    if (pagepkg.Row.firstPrompt(rows[q.y + 1 .. end])) |i| return .{ .node = q.node, .y = @intCast(q.y + i) };
    return if (limit_here) rowPin(limit) else null;
}

//---------------------------------------------------------------------
// Documents and walkers

/// An item of a display document: a content row, or the rule that comes
/// right before `pin` in document order.
const Item = struct {
    pin: Pin,
    rule: bool = false,

    fn row(p: Pin) Item {
        return .{ .pin = rowPin(p) };
    }
};

/// The display document (see the file docs), or the part of it that
/// scrolls, and a position in it.
///
/// The document starts with the block `[first, first_end]`, then continues
/// with each older block, newest first, down to the block that starts at
/// the oldest row shown, `oldest` (see `oldestRow`). A rule comes before
/// every block but the first.
const Walker = struct {
    first: Pin,
    first_end: Pin,
    oldest: Pin,

    // The current item, and the first and last rows of its block.
    cur: Item = undefined,
    blk_start: Pin = undefined,
    blk_end: Pin = undefined,

    fn init(first: Pin, first_end: Pin, oldest: Pin) Walker {
        return .{
            .first = rowPin(first),
            .first_end = rowPin(first_end),
            .oldest = rowPin(oldest),
        };
    }

    /// Position the walker at row `p`, which must be in the document.
    fn seek(self: *Walker, v: *View, p: Pin) void {
        self.cur = .row(p);
        self.enterBlock(v, blockStart(v, p), p);
    }

    /// Position the walker at the last item of the document.
    fn seekLast(self: *Walker, v: *View) void {
        self.enterBlock(v, self.oldest, self.oldest);
        self.cur = .row(self.blk_end);
    }

    /// Make the block whose first row is `start` the walker's block,
    /// finding its last row from `p`, one of its rows. The first block's
    /// last row is known; an older block ends before the first block.
    fn enterBlock(self: *Walker, v: *View, start: Pin, p: Pin) void {
        self.blk_start = start;
        self.blk_end = if (rowEql(start, self.first))
            self.first_end
        else
            blockEnd(v, p, self.first.up(1).?);
    }

    fn fwd(self: *Walker, v: *View) bool {
        if (comptime builtin.is_test) test_walker_steps += 1;
        if (self.cur.rule) {
            self.cur.rule = false;
            return true;
        }
        if (!rowEql(self.cur.pin, self.blk_end)) {
            self.cur = .row(self.cur.pin.down(1).?);
            return true;
        }

        // End of this block: go to the next older block.
        if (rowEql(self.blk_start, self.oldest)) return false;
        const prev_end = self.blk_start.up(1).?;
        const start = blockStart(v, prev_end);
        self.blk_start = start;
        self.blk_end = prev_end;
        self.cur = .{ .pin = start, .rule = true };
        return true;
    }

    fn back(self: *Walker, v: *View) bool {
        if (comptime builtin.is_test) test_walker_steps += 1;
        if (!self.cur.rule) {
            if (!rowEql(self.cur.pin, self.blk_start)) {
                self.cur = .row(self.cur.pin.up(1).?);
                return true;
            }
            if (rowEql(self.blk_start, self.first)) return false;
            self.cur.rule = true;
            return true;
        }

        // Before the rule is the end of the next newer block.
        const start = self.blk_end.down(1).?;
        self.enterBlock(v, start, start);
        self.cur = .row(self.blk_end);
        return true;
    }

    /// Count the items from the current position to the end of the
    /// document, inclusive, stopping at `max`.
    fn countToEnd(self: Walker, v: *View, max: usize) usize {
        var w = self;
        return 1 + w.fwdItems(v, max -| 1);
    }

    /// The number of rows (at most `max`) the walker can move down or up
    /// from the current row without leaving its block or page: moves that
    /// only change the row's `y`.
    fn pageSteps(self: *const Walker, down: bool, max: usize) usize {
        if (self.cur.rule) return 0;
        const p = self.cur.pin;
        if (down) {
            const end = self.blk_end;
            const high: usize = if (end.node == p.node) end.y else p.node.rows() - 1;
            return @min(max, high -| p.y);
        }
        const start = self.blk_start;
        const low: usize = if (start.node == p.node) start.y else 0;
        return @min(max, @as(usize, p.y) -| low);
    }

    /// Move forward up to `n` items, like calling `fwd` `n` times. Returns
    /// the number of items moved. Rows that are consecutive in a page are
    /// stepped through the page's row array.
    fn fwdItems(self: *Walker, v: *View, n: usize) usize {
        var moved: usize = 0;
        while (moved < n) {
            const k = self.pageSteps(true, n - moved);
            self.cur.pin.y += @intCast(k);
            moved += k;
            if (moved == n or !self.fwd(v)) break;
            moved += 1;
        }
        return moved;
    }

    /// Move back up to `n` items, like calling `back` `n` times. Returns
    /// the number of items moved. See `fwdItems`.
    fn backItems(self: *Walker, v: *View, n: usize) usize {
        var moved: usize = 0;
        while (moved < n) {
            const k = self.pageSteps(false, n - moved);
            self.cur.pin.y -= @intCast(k);
            moved += k;
            if (moved == n or !self.back(v)) break;
            moved += 1;
        }
        return moved;
    }
};

//---------------------------------------------------------------------
// Layout

/// The current block (see the file docs), and what decides how the window
/// shows it: the window's height and the oldest row shown. Every layout and
/// scroll reads these once, so all its parts agree.
const CurrentBlock = struct {
    window_rows: usize,

    /// The oldest row shown (see `oldestRow`): the current block starts
    /// there at the latest.
    oldest: Pin,

    /// The last row of the current block (see the file docs).
    end: Pin,

    /// The first row of the current block if it has at most `window_rows`
    /// rows, and its length. If null, the current block is taller than the
    /// window and `len` is meaningless.
    start: ?Pin,
    len: usize,

    /// True if a command is running in the current block: the cursor is in
    /// its output, not at a prompt.
    running: bool,

    fn init(s: *const Screen) CurrentBlock {
        const pages = &s.pages;
        const rows: usize = pages.rows;
        const end = contentEnd(s);

        // Find the start of the current block, looking at most `rows` rows
        // up. That's enough to tell whether it fits in the window. `hi` is
        // one past the last row of `node` still to read.
        const oldest = oldestRow(pages);
        var len: usize = 0;
        var node = end.node;
        var hi: usize = end.y + 1;
        const start: ?Pin = start: while (true) {
            const floor: usize = if (node == oldest.node) oldest.y else 0;
            const lo = @max(floor, hi -| (rows - len));
            if (node.promptRow(.left_up, lo, hi)) |y| {
                len += hi - y;
                break :start .{ .node = node, .y = @intCast(y) };
            }
            len += hi - lo;
            if (len >= rows) break :start null;
            if (node == oldest.node) break :start .{ .node = node, .y = @intCast(floor) };
            node = node.prev.?;
            hi = node.rows();
        };
        return .{
            .window_rows = rows,
            .oldest = oldest,
            .end = end,
            .start = start,
            .len = len,
            .running = !s.cursorIsAtPrompt(),
        };
    }

    /// True if the current block stays whole at the top of the window
    /// while history scrolls under it: no command is running in it (a
    /// running command's output would squeeze the history being read), it
    /// leaves room for its rule and a row of history, and there is history.
    fn pinned(self: CurrentBlock) bool {
        const start = self.start orelse return false;
        return !self.running and self.len + 2 <= self.window_rows and !rowEql(start, self.oldest);
    }

    /// The first row of the current block, scanning as far as needed.
    fn firstRow(self: CurrentBlock, v: *View) Pin {
        return self.start orelse blockStart(v, self.end);
    }
};

/// The last row of the current block (see the file docs): the lowest
/// non-empty row, but never above the cursor. The cursor is always in the
/// active area, so this reads at most the rows below it.
pub fn contentEnd(s: *const Screen) Pin {
    const cursor = rowPin(s.cursor.page_pin.*);
    var p = rowPin(s.pages.getBottomRight(.active).?);
    while (!rowEql(p, cursor)) {
        if (!rowEmpty(p)) return p;
        p = p.up(1) orelse return p;
    }
    return p;
}

/// What scrolls, given the current block. `layout` and `scroll` both use
/// this so they always agree on where the scroll position can be.
const ScrollDoc = struct {
    /// The first row of the current block if it is pinned whole at the top
    /// of the window with a rule under it (see `CurrentBlock.pinned`): the
    /// document is history only. If null, nothing is pinned, and the
    /// document is the whole display document, from the current block.
    pinned: ?Pin,

    /// The document the anchor moves through. Not positioned.
    walker: Walker,

    /// The rows of the scrolling region: the last rows of the window,
    /// under the pinned block and its rule.
    len: usize,

    /// The position that shows the following view: the first one, or the
    /// one that shows the newest rows of a current block taller than the
    /// window.
    follow: Pin,

    fn init(s: *Screen, current: CurrentBlock) ScrollDoc {
        const rows = current.window_rows;
        assert(rows >= min_rows);
        const v = &s.block;
        if (current.pinned()) {
            const hist_end = current.start.?.up(1).?;
            const hist_start = blockStart(v, hist_end);
            return .{
                .pinned = current.start.?,
                .walker = .init(hist_start, hist_end, current.oldest),
                .len = rows - current.len - 1,
                .follow = hist_start,
            };
        }

        const c = current.firstRow(v);
        return .{
            .pinned = null,
            .walker = .init(c, current.end, current.oldest),
            .len = rows,
            .follow = if (current.start != null) c else current.end.up(rows - 1).?,
        };
    }

    /// A walker at the current scroll position: the anchor, if the region
    /// from it is full, else the last position. An anchor outside the
    /// document is in the pinned current block or in rows a program erased
    /// below its end: the window shows the current block again, so this
    /// returns to following. Normalize this once when resolving a query,
    /// so a later prompt change cannot revive an obsolete anchor.
    fn normalizedPosition(self: ScrollDoc, v: *View) Walker {
        var w = self.walker;
        if (v.anchor()) |a| {
            if (docContains(w, v, a)) {
                w.seek(v, a);
                return self.clampPosition(v, w);
            }
            v.following = true;
        }
        w.seek(v, self.follow);
        return w;
    }

    /// Position `w`, or the last position (see `endAnchored`) if `w` is
    /// past it: if the region from `w` isn't full.
    fn clampPosition(self: ScrollDoc, v: *View, w: Walker) Walker {
        return if (hasItems(w, v, self.len)) w else self.endAnchored(v);
    }

    /// The last scroll position: the one whose region ends at the end of
    /// the document, or the next row if that is a rule, so the region never
    /// starts on one. If the document is shorter than a region, its first
    /// position.
    fn endAnchored(self: ScrollDoc, v: *View) Walker {
        var w = self.walker;
        w.seekLast(v);
        _ = w.backItems(v, self.len -| 1);
        if (w.cur.rule) _ = w.fwd(v);
        return w;
    }
};

/// The display rows of a screen in block mode. Get one with `layout`.
///
/// From the top: the pinned current block and the rule under it, if the
/// block is pinned (see `ScrollDoc.pinned`), then the scrolling region:
/// the items of the document from the scroll position, and blank rows past
/// the document's end.
///
/// Iterate with `next`, which returns exactly `rows` rows, top to bottom.
/// A layout reads the screen, so it must be used before the terminal
/// changes (hold the terminal lock).
pub const Layout = struct {
    view: *View,
    rows: usize,

    /// What scrolls. The scrollbar is read from it (see `scrollbar`).
    doc: ScrollDoc,

    /// The last row of the current block (see `contentEnd`).
    end: Pin,

    /// The scroll position: the region's first item.
    position: Walker,

    /// The display row `next` returns next.
    y: usize = 0,

    /// The region's item last returned: `position` on the region's first
    /// row, then moved along.
    walker: Walker = undefined,

    /// The first display row of the scrolling region. The rows above it
    /// are pinned: the current block, then a rule.
    pub fn regionStart(self: Layout) usize {
        return self.rows - self.doc.len;
    }

    pub fn next(self: *Layout) ?Row {
        const y = self.y;
        if (y >= self.rows) return null;
        self.y += 1;

        const start = self.regionStart();
        if (y + 1 < start) return .{ .content = self.doc.pinned.?.down(y).? };
        if (y + 1 == start) return .rule;
        if (y == start) {
            self.walker = self.position;
        } else if (!self.walker.fwd(self.view)) return .blank;
        const item = self.walker.cur;
        return if (item.rule) .rule else .{ .content = item.pin };
    }

    /// Like `next`, but returns content rows that are consecutive in one
    /// page together. This is how to read a layout quickly: within a page,
    /// the next row is the next element of the page's row array.
    pub fn nextRun(self: *Layout) ?Run {
        const p = switch (self.next() orelse return null) {
            .content => |p| p,
            .rule => return .rule,
            .blank => return .blank,
        };

        // The rows after `p` in its page that are shown right under it: up
        // to the rule under the pinned block, or in the region up to the
        // end of the window and of `p`'s block. Rows in a block are all
        // after its prompt, so they are shown in printed order.
        const start = self.regionStart();
        var max: usize = p.node.rows() - p.y - 1;
        if (self.y < start) {
            max = @min(max, start - 1 - self.y);
        } else {
            const w = &self.walker;
            max = @min(max, self.rows - self.y);
            if (w.blk_end.node == p.node) max = @min(max, w.blk_end.y - p.y);
            w.cur.pin.y += @intCast(max);
        }
        self.y += max;
        return .{ .content = .{ .pin = p, .len = 1 + max } };
    }

    /// The printed rows spanned by the content run just returned, and
    /// the block it belongs to. A run never crosses a rule.
    pub fn imageRows(self: *const Layout, pin: Pin, len: usize) ImageRows {
        const pages = self.view.pageList();
        const pinned = self.y < self.regionStart();
        return .{
            .first = pages.rowNumber(pin),
            .len = len,
            .block_first = pages.rowNumber(if (pinned) self.doc.pinned.? else self.walker.blk_start),
            .block_last = pages.rowNumber(if (pinned) self.end else self.walker.blk_end),
        };
    }

    /// The scrollbar (see the section docs).
    pub fn scrollbar(self: *const Layout) PageList.Scrollbar {
        const v = self.view;
        const doc = self.doc;
        const max = docIndex(v, doc, doc.endAnchored(v));
        const offset = docIndex(v, doc, self.position);
        return .{
            .total = max + self.rows,
            .offset = @min(offset, max),
            .len = self.rows,
        };
    }
};

/// Geometry shared by the renderer and the Kitty viewport-position API.
/// Rows are printed coordinates; callers map the result into their display
/// coordinates. Only an image anchored in this run's block can cover it.
pub const ImageRows = struct {
    first: usize,
    len: usize,
    block_first: usize,
    block_last: usize,

    pub const Clip = struct { top: i64, first: i64, last: i64 };

    pub fn clip(self: ImageRows, anchor: usize, offset: i32, height: u32) ?Clip {
        if (height == 0 or anchor < self.block_first or anchor > self.block_last) return null;

        // Check overlap before narrowing. The image can extend by a u32
        // height plus a signed offset, independent of the machine word size.
        const top = @as(i128, anchor) - @as(i128, self.first) + offset;
        const first = @max(0, top);
        const last = @min(@as(i128, self.len) - 1, top + height - 1);
        if (first > last) return null;
        return .{ .top = @intCast(top), .first = @intCast(first), .last = @intCast(last) };
    }
};

/// The actual edges of the two blocks that can be cut short by the
/// visible document: hidden rows with scrollback disabled, and unused
/// active rows below the current block. These rows aren't drawn, but an
/// image anchored there can project back into its own block.
pub const ImageLimits = struct {
    oldest: usize,
    start: usize,
    newest: usize,
    end: usize,

    pub fn init(s: *Screen, visible_end: Pin) ImageLimits {
        const pages = &s.pages;
        const oldest = oldestRow(pages);
        const first = pages.getTopLeft(.screen);
        const last = pages.getBottomRight(.screen).?;
        const end = if (scanPromptDown(visible_end, last)) |next| next.up(1).? else last;
        return .{
            .oldest = pages.rowNumber(oldest),
            .start = if (rowEql(oldest, first)) 0 else pages.rowNumber(scanStart(&s.block, oldest, first).start),
            .newest = pages.rowNumber(visible_end),
            .end = pages.rowNumber(end),
        };
    }

    pub fn expand(self: ImageLimits, rows: ImageRows) ImageRows {
        var result = rows;
        if (rows.block_first == self.oldest) result.block_first = self.start;
        if (rows.block_last == self.newest) result.block_last = self.end;
        return result;
    }
};

/// Display row of the image's original top, from the first visible slice.
pub fn imageTopRow(s: *Screen, anchor: Pin, offset: i32, height: u32) ?i64 {
    var l = layout(s) orelse return null;
    const limits = ImageLimits.init(s, l.end);
    const anchor_row = s.pages.rowNumber(anchor);
    while (true) {
        const y = l.y;
        const run = switch (l.nextRun() orelse return null) {
            .content => |r| r,
            .rule, .blank => continue,
        };
        const rows = limits.expand(l.imageRows(run.pin, run.len));
        const clip = rows.clip(anchor_row, offset, height) orelse continue;
        return @as(i64, @intCast(y)) + clip.top;
    }
}

/// Everything a layout depends on besides the contents of the active area.
/// If the key of a screen is unchanged and no row of its active area was
/// written (no row is dirty), the screen's layout is unchanged:
///
///   - History rows only change through page list operations (growing,
///     pruning, erasing, resizing), and those all change `activity`.
///   - Whether a command runs (`CurrentBlock.running`) is whether the
///     cursor is at a prompt, kept here as the layout reads it
///     (`Screen.cursorIsAtPrompt`): its marks can change without a write.
///   - The scroll position is the rest.
pub const LayoutKey = struct {
    activity: u48,
    /// Reset can reuse page addresses and row counts without advancing
    /// compression activity. This epoch identifies the replacement list.
    page_epoch: u64,
    total_rows: usize,
    cursor_node: *const PageList.List.Node,
    cursor_y: usize,
    at_prompt: bool,

    /// The scroll position (`View.anchor`): its row, or a null node when
    /// following. Plain fields rather than a `?Pin`, so the key is quick
    /// to build and compare.
    anchor_node: ?*const PageList.List.Node,
    anchor_y: usize,

    /// The scrollback limit is zero: the document starts at the active
    /// area (see `oldestRow`). Changing the limit may prune nothing.
    no_history: bool,

    pub fn eql(a: LayoutKey, b: LayoutKey) bool {
        return a.no_history == b.no_history and
            a.page_epoch == b.page_epoch and
            a.activity == b.activity and
            a.total_rows == b.total_rows and
            a.cursor_node == b.cursor_node and
            a.cursor_y == b.cursor_y and
            a.at_prompt == b.at_prompt and
            a.anchor_node == b.anchor_node and
            a.anchor_y == b.anchor_y;
    }
};

/// The layout key of a screen. See `LayoutKey`.
pub fn layoutKey(s: *const Screen) LayoutKey {
    const anchor = s.block.anchor();
    return .{
        .activity = s.pages.page_compression.activity_serial,
        .page_epoch = s.pages.page_serial_epoch,
        .total_rows = s.pages.total_rows,
        .cursor_node = s.cursor.page_pin.node,
        .cursor_y = s.cursor.page_pin.y,
        .at_prompt = s.cursorIsAtPrompt(),
        .anchor_node = if (anchor) |p| p.node else null,
        .anchor_y = if (anchor) |p| p.y else 0,
        .no_history = s.pages.limits.bytes.explicit == 0,
    };
}

/// The layout of a screen, or null if block layout doesn't apply right now
/// (see `active`).
pub fn layout(s: *Screen) ?Layout {
    if (!active(s)) return null;
    if (comptime builtin.is_test) test_layouts += 1;
    const current: CurrentBlock = .init(s);
    return layoutOf(s, current, .init(s, current));
}

/// Whether the view follows the live terminal after normalizing an
/// anchor that no longer belongs to the document.
pub fn isFollowing(s: *Screen) bool {
    const v = &s.block;
    if (v.following) return true;
    const current: CurrentBlock = .init(s);
    const doc: ScrollDoc = .init(s, current);
    _ = doc.normalizedPosition(v);
    return v.following;
}

/// The layout for the current block `current` and the document `doc` made
/// from it.
fn layoutOf(s: *Screen, current: CurrentBlock, doc: ScrollDoc) Layout {
    const v = &s.block;
    return .{
        .view = v,
        .rows = current.window_rows,
        .doc = doc,
        .end = current.end,
        .position = doc.normalizedPosition(v),
    };
}

/// True if there are at least `n` items from the walker's position to the
/// end of its document.
fn hasItems(w: Walker, v: *View, n: usize) bool {
    // Every row is an item, so enough rows to the end is enough. Counting
    // rows follows page links only. The rows to the end are the rest of
    // this block, then every row above it.
    const a = w.cur.pin;
    const rows_to_end = rowsBetweenMax(a, w.blk_end, n) + 1 + rowsAbove(w.oldest, w.blk_start, n);
    return rows_to_end >= n or w.countToEnd(v, n) >= n;
}

/// True if row `p` is part of the walker's document: from the oldest row
/// shown to the end of the first block.
fn docContains(w: Walker, v: *View, p: Pin) bool {
    return !v.printedBefore(w.first_end, p) and !v.printedBefore(p, w.oldest);
}

//---------------------------------------------------------------------
// Scrolling

const Unit = enum { rows, prompts };

/// The rows a page scroll `down` (or up) moves by in block mode, or null if
/// the block layout isn't shown (a page is then the window's height, as
/// always). A scroll moves by content rows, passing over rules, and the
/// scrolling part of the window (under the pinned current block and its
/// rule) shows some of each. Down, a page is the content rows shown, so the
/// next page starts right after them; up, those of the region ending right
/// before the first row shown. Pages hold different numbers of rules, so
/// the two differ. Paging skips no rows and repeats none; scrolling by
/// lines moves exactly the lines asked.
pub fn pageScrollRows(s: *Screen, down: bool) ?usize {
    if (!active(s)) return null;
    const v = &s.block;
    const doc: ScrollDoc = .init(s, .init(s));
    var w = doc.normalizedPosition(v);
    var shown: usize = 0;
    for (0..doc.len) |i| {
        const moved = if (down) i == 0 or w.fwd(v) else w.back(v);
        if (!moved) break;
        if (!w.cur.rule) shown += 1;
    }
    // Up, if the region ending right before the first row shown would start
    // on a rule, the page starts on the row after it (a region never starts
    // on a rule), so it shows that first row again rather than skip one.
    return @max(shown, 1);
}

/// Scroll the block view. This implements every `Screen.Scroll` variant
/// with the meaning documented on `Terminal.ScrollViewport`:
///
///   - `active`: return to following.
///   - `top`: the oldest history.
///   - `delta_row`, `delta_prompt`: move in screen direction (negative is
///     up the screen, toward the current prompt).
///   - `row`: a position in the space of `scrollbar`.
///   - `pin`: show this row first in the scrolling part of the window.
pub fn scroll(s: *Screen, behavior: Screen.Scroll) void {
    const v = &s.block;

    // As for the classic viewport: pages that leave the window are
    // reconsidered for compression after the renderer's idle delay.
    defer s.pages.noteViewportChanged();

    // The page list viewport isn't used while the block layout is active.
    // It may still be scrolled from before the first prompt mark.
    if (s.pages.viewport != .active) s.pages.scroll(.{ .active = {} });

    if (behavior == .active) {
        v.following = true;
        return;
    }

    const current: CurrentBlock = .init(s);
    const doc: ScrollDoc = .init(s, current);
    switch (behavior) {
        .active => unreachable,
        .top => setPosition(v, doc, doc.endAnchored(v)),
        .pin => |p| scrollPin(v, doc, p),
        .row => |n| scrollRow(s, doc, n),
        .delta_row => |n| scrollDelta(v, doc, n, .rows),
        .delta_prompt => |n| scrollDelta(v, doc, n, .prompts),
    }
}

/// Scroll so that row `p` is shown, if it isn't: it becomes the first row
/// of the scrolling part of the window (`Screen.Scroll.pin`). For bringing
/// a row into view while block layout applies, such as a search match or
/// the end of a keyboard selection.
pub fn scrollIntoView(s: *Screen, p: Pin) void {
    if (displayY(s, p) == null) s.scroll(.{ .pin = p });
}

fn scrollPin(v: *View, doc: ScrollDoc, p: Pin) void {
    // A row outside the document is in the pinned current block, or is a
    // free row below it: following shows the current block.
    if (!docContains(doc.walker, v, p)) {
        v.following = true;
        return;
    }
    var w = doc.walker;
    w.seek(v, p);
    setPosition(v, doc, w);
}

/// Store a walker position as the scroll position. A position past the
/// last one is the last one (see `ScrollDoc.clampPosition`), and the one
/// that shows the following view means following.
fn setPosition(v: *View, doc: ScrollDoc, w: Walker) void {
    const p = doc.clampPosition(v, w).cur.pin;
    if (rowEql(p, doc.follow)) {
        v.following = true;
    } else v.setAnchor(p);
}

fn scrollDelta(v: *View, doc: ScrollDoc, n: isize, unit: Unit) void {
    if (n == 0) return;
    var w = doc.normalizedPosition(v);

    // Following can be a position inside the document (the newest rows of
    // a tall current block): moving there from elsewhere stops on it.
    const stop: ?Pin = if (v.following) null else doc.follow;
    const down = n > 0;
    switch (unit) {
        .rows => moveRows(&w, v, down, @abs(n), stop),
        .prompts => for (0..@abs(n)) |_| {
            if (!movePrompt(&w, v, down, stop)) break;
        },
    }
    setPosition(v, doc, w);
}

/// True if the walker is on row `stop`.
fn isAt(w: Walker, stop: ?Pin) bool {
    const p = stop orelse return false;
    return rowEql(w.cur.pin, p);
}

/// Move to the first row of the next block (`down`), or back to the first
/// row of this block or the one before. Returns false if it stopped short:
/// at the edge of the document, or on the `stop` row. The walker holds its
/// block's first and last rows, so this moves straight to them, without
/// reading the rows between.
fn movePrompt(w: *Walker, v: *View, down: bool, stop: ?Pin) bool {
    if (down) {
        // The rows after this one in its block, then the next block's.
        if (stop) |p| if (!rowEql(p, w.cur.pin) and inRows(v, .{ w.cur.pin, w.blk_end }, p)) {
            w.cur = .row(p);
            return false;
        };
        w.cur = .row(w.blk_end);
        return stepRow(w, v, true) and !isAt(w.*, stop);
    }

    // A row up, into the block before if this is its first row, then up
    // to that block's first row.
    if (!stepRow(w, v, false)) return false;
    if (stop) |p| if (inRows(v, .{ w.blk_start, w.cur.pin }, p)) {
        w.cur = .row(p);
        return false;
    };
    w.cur = .row(w.blk_start);
    return true;
}

/// Move `count` content rows down the document (`down`) or up, like
/// `stepRow` `count` times, stopping at its edge or on the `stop` row.
/// Rows in a page with no rule between them are stepped in one go.
fn moveRows(w: *Walker, v: *View, down: bool, count: usize, stop: ?Pin) void {
    var i: usize = 0;
    while (i < count) {
        const k = w.pageSteps(down, count - i);
        if (k == 0) {
            if (!stepRow(w, v, down)) return;
            i += 1;
            if (isAt(w.*, stop)) return;
            continue;
        }

        // Rows `y` to `to` are one page's: stop on `stop` if it is one.
        const y: usize = w.cur.pin.y;
        const to: usize = if (down) y + k else y - k;
        if (stop) |p| if (p.node == w.cur.pin.node and p.y != y and
            p.y >= @min(y, to) and p.y <= @max(y, to))
        {
            w.cur.pin.y = p.y;
            return;
        };
        w.cur.pin.y = @intCast(to);
        i += k;
    }
}

/// Move one content row down the document (`down`) or up, passing over a
/// rule. Returns false at the edge of the document. A document starts and
/// ends with a row, so there is a row past every rule.
fn stepRow(w: *Walker, v: *View, down: bool) bool {
    if (down) {
        if (!w.fwd(v)) return false;
        if (w.cur.rule) _ = w.fwd(v);
    } else {
        if (!w.back(v)) return false;
        if (w.cur.rule) _ = w.back(v);
    }
    return true;
}

//---------------------------------------------------------------------
// Scrollbar
//
// The scrollbar measures scroll positions, like the classic one: `len` is
// the window height, `offset` the position shown, from 0 to `total - len`.
// A position is the number of content rows of the scroll document before
// the first row of the scrolling region (rules don't count: counting them
// would read every block). The last position is the one that ends the
// document, so the thumb reaches both ends exactly when scrolling does.
// Following is the first position (or, for a current block taller than the
// window, the position of its newest rows).
//
// Positions come from the page list's printed row numbers: the
// renderer asks for the scrollbar whenever the layout changes, and while
// output streams the scroll position and its block don't move.

/// The number of rows from `top` down to `p` (exclusive), which must not
/// be above `top`, counting at most about `max`. This follows page links up
/// from `p`.
fn rowsAbove(top: Pin, p: Pin, max: usize) usize {
    if (p.node == top.node) return p.y - top.y;
    var n: usize = p.y;
    var node = p.node.prev.?;
    while (n < max) : (node = node.prev.?) {
        countLink();
        if (node == top.node) return n + node.rows() - top.y;
        n += node.rows();
    }
    return n;
}

/// `rowsBetween`, but it stops counting at about `max`. This follows page
/// links from `a` until there are `max` rows.
fn rowsBetweenMax(a: Pin, b: Pin, max: usize) usize {
    var n: usize = 0;
    var node = a.node;
    var y: usize = a.y;
    while (node != b.node) : (node = node.next.?) {
        countLink();
        n += node.rows() - y;
        y = 0;
        if (n >= max) return n;
    }
    return n + b.y - y;
}

/// The number of rows from `a` down to `b`, which must not be above `a`.
/// This follows page links from `a`, so it costs the distance between the
/// rows, not the size of the screen.
fn rowsBetween(a: Pin, b: Pin) usize {
    return rowsBetweenMax(a, b, std.math.maxInt(usize));
}

fn rowNumber(v: *View, p: Pin) usize {
    return v.pageList().rowNumber(p);
}

/// The scrollbar for the block view (see `Layout.scrollbar`). The
/// renderer keeps the one of each layout it computes (see render_block.zig).
pub fn scrollbar(s: *Screen) PageList.Scrollbar {
    const current: CurrentBlock = .init(s);
    return layoutOf(s, current, .init(s, current)).scrollbar();
}

/// The position of walker `w` (see the section docs): the number of
/// content rows of the document before its row, which are the rows of the
/// newer blocks plus the rows above it in its own.
fn docIndex(v: *View, doc: ScrollDoc, w: Walker) usize {
    const newer = rowNumber(v, doc.walker.first_end) - rowNumber(v, w.blk_end);
    return newer + (rowNumber(v, w.cur.pin) - rowNumber(v, w.blk_start));
}

/// Scroll to position `n` (see `scrollbar`). A position near the current
/// one, such as a step of a thumb drag, is reached by moving there: that
/// costs the rows moved. A far one is found by its row id, which costs
/// about the distance from the nearest row whose id is known.
fn scrollRow(s: *Screen, doc: ScrollDoc, n: usize) void {
    const v = &s.block;
    const end = doc.endAnchored(v);
    if (n >= docIndex(v, doc, end)) return setPosition(v, doc, end);

    var w = doc.normalizedPosition(v);
    // A position on a rule is that of the row after it.
    w.cur.rule = false;
    const from = docIndex(v, doc, w);
    const dist = @max(n, from) - @min(n, from);
    if (dist <= scroll_row_near_windows * s.pages.rows) {
        // Positions count content rows, and so does moving.
        _ = moveRows(&w, v, n > from, dist, null);
    } else {
        const target = rowAtPosition(s, doc, w, n);
        w = doc.walker;
        w.seek(v, target);
    }
    setPosition(v, doc, w);
}

/// See `scrollRow`.
const scroll_row_near_windows = 4;

/// The row at position `n` (see `scrollbar`). A jump starts from a nearby
/// pin so it costs about the rows it moves.
fn rowAtPosition(s: *Screen, doc: ScrollDoc, pos: Walker, n: usize) Pin {
    const v = &s.block;
    const d = doc.walker;

    // Within a block, positions are its rows in printed order.
    const n0 = docIndex(v, doc, pos);
    const above = rowNumber(v, pos.cur.pin) - rowNumber(v, pos.blk_start);
    const below = rowNumber(v, pos.blk_end) - rowNumber(v, pos.cur.pin);
    if (n >= n0 - above and n <= n0 + below) {
        const row = rowNumber(v, pos.blk_start) + (n - (n0 - above));
        return pinAtPrintedRow(v, row, &.{pos.cur.pin});
    }

    // The first block's rows start at `first`.
    const first_len = rowNumber(v, d.first_end) - rowNumber(v, d.first) + 1;
    if (n < first_len) return pinAtPrintedRow(v, rowNumber(v, d.first) + n, &.{ d.first, d.first_end });

    // Row `q`, as many rows above the end of the first block as position
    // `n` counts, is in a block [start, block_end] whose rows have
    // positions from (rows below block_end) up. The row at position `n` is
    // as far below the block's start as `q` is above its end.
    // `q` is in a block near the position's, so it is counted from there
    // unless an end of the document is nearer.
    const q_row = rowNumber(v, d.first_end) - n;
    const q = pinAtPrintedRow(v, q_row, &.{ d.oldest, d.first_end, pos.cur.pin });
    const start = blockStart(v, q);
    const block_end = blockEnd(v, q, d.first.up(1).?);
    return pinAtPrintedRow(v, rowNumber(v, start) + (rowNumber(v, block_end) - q_row), &.{ start, q, block_end });
}

/// The pin at printed row `n`, counted from the nearest of the
/// rows `from`.
fn pinAtPrintedRow(v: *View, n: usize, from: []const Pin) Pin {
    var best = from[0];
    var best_n = rowNumber(v, best);
    for (from[1..]) |p| {
        const p_n = rowNumber(v, p);
        if (@max(p_n, n) - @min(p_n, n) < @max(best_n, n) - @min(best_n, n)) {
            best = p;
            best_n = p_n;
        }
    }
    return if (n < best_n) pinUp(best, best_n - n).? else pinDown(best, n - best_n).?;
}

//---------------------------------------------------------------------
// Queries

/// The pin shown at display row `y`, or null for rules, blanks and rows
/// outside the window.
pub fn pinAt(s: *Screen, y: usize) ?Pin {
    var l = layout(s) orelse return null;
    var i: usize = 0;
    while (l.next()) |r| : (i += 1) {
        if (i == y) return switch (r) {
            .content => |p| p,
            .rule, .blank => null,
        };
    }
    return null;
}

/// The cell nearest a viewport point (see `nearest`).
pub const Nearest = struct {
    pin: Pin,

    /// True if the point is past the cell, on a rule or blank row beyond
    /// the edge of its row. A drag there reaches over the whole cell.
    past_edge: bool,
};

/// The cell nearest viewport point `pt`, to extend a selection to: its cell
/// if its row is a content row. On a rule or blank row, the nearest content
/// row on the side of row `toward` (a drag's press; above if there is none,
/// or no row below): the end of the row above or the start of the row
/// below, so a drag that overshoots its block's edge by a rule stays in the
/// block. A `rectangle` keeps `pt`'s column. Null for a point right of the
/// columns.
pub fn nearest(s: *Screen, pt: point.Coordinate, toward: ?Pin, rectangle: bool) ?Nearest {
    if (pt.x >= s.pages.cols) return null;
    var l = layout(s) orelse return null;
    var above: ?Pin = null;
    var below: ?Pin = null;
    var i: usize = 0;
    while (l.next()) |r| : (i += 1) switch (r) {
        .content => |p| {
            if (i == pt.y) {
                var cell = p;
                cell.x = pt.x;
                return .{ .pin = cell, .past_edge = false };
            }
            if (i < pt.y) above = p else {
                below = p;
                break;
            }
        },
        .rule, .blank => {},
    };

    // A drag pressed at or below the row below the gap comes from there.
    const from_below = if (below) |b|
        above == null or (if (toward) |t| !displayBefore(s, t, b) else false)
    else
        false;
    var p = (if (from_below) below else above) orelse return null;
    p.x = if (rectangle) pt.x else if (from_below) 0 else p.node.cols() - 1;
    return .{ .pin = p, .past_edge = true };
}

/// The display row showing the row of `p`, or null if it isn't shown.
pub fn displayY(s: *Screen, p: Pin) ?usize {
    var l = layout(s) orelse return null;
    var i: usize = 0;
    while (l.next()) |r| : (i += 1) switch (r) {
        .content => |c| if (rowEql(c, p)) return i,
        .rule, .blank => {},
    };
    return null;
}

/// The first and last cells of selection `sel` on screen, in display order
/// (top to bottom, then left to right), or null if none of it is shown or
/// block layout doesn't apply. A selection's rows can be shown in any
/// order (Select All), and its ends needn't be shown at all.
/// This reads the rows on screen, so it is meant for single user actions.
pub fn shownSelection(s: *Screen, sel: Selection) ?[2]point.Coordinate {
    var l = layout(s) orelse return null;
    const v = &s.block;
    const tl = sel.topLeft(s);
    const br = sel.bottomRight(s);
    const tl_n = rowNumber(v, tl);
    const br_n = rowNumber(v, br);
    const max_x: size.CellCountInt = s.pages.cols - 1;

    var first: ?point.Coordinate = null;
    var last: point.Coordinate = .{};
    var y: u32 = 0;
    while (l.next()) |r| : (y += 1) switch (r) {
        .content => |p| {
            const n = rowNumber(v, p);
            if (n < tl_n or n > br_n) continue;
            const x0 = if (sel.rectangle or n == tl_n) tl.x else 0;
            const x1 = if (sel.rectangle or n == br_n) br.x else max_x;
            if (first == null) first = .{ .x = x0, .y = y };
            last = .{ .x = x1, .y = y };
        },
        .rule, .blank => {},
    };
    return .{ first orelse return null, last };
}

/// Text read from the window (see `shownText`), and where on the window it
/// was read: its first and last cells, in reading order (a rectangle's
/// top-left and bottom-right corners).
pub const ShownText = struct {
    text: [:0]const u8,
    first: point.Coordinate,
    last: point.Coordinate,
};

/// The text shown from viewport cell `from` to viewport cell `to`, in the
/// order it was printed (rules aren't text), for readers of "what is
/// visible" such as the macOS visible text. The cells between them on
/// screen are runs of rows from anywhere in the screen: runs that follow
/// each other on the screen are read together (a wrapped line can cross
/// from one to the next), others are joined by newlines. A `rectangle` is
/// the same columns of every row. Null if block layout doesn't apply. The
/// caller owns the text.
pub fn shownText(
    s: *Screen,
    alloc: Allocator,
    from: point.Coordinate,
    to: point.Coordinate,
    rectangle: bool,
) Allocator.Error!?ShownText {
    var l = layout(s) orelse return null;
    const tl, const br = if (to.y < from.y or (to.y == from.y and to.x < from.x))
        .{ to, from }
    else
        .{ from, to };
    const last_x: size.CellCountInt = s.pages.cols - 1;
    const x0: size.CellCountInt = @intCast(if (rectangle) @min(tl.x, br.x) else tl.x);
    const x1: size.CellCountInt = @intCast(if (rectangle) @max(tl.x, br.x) else br.x);

    // The shown cells, run by run, as ranges of the screen.
    const Range = struct { first: Pin, last: Pin };
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(alloc);
    var y: usize = 0;
    while (l.nextRun()) |r| switch (r) {
        .content => |run| {
            defer y += run.len;
            const lo = @max(y, tl.y);
            const hi = @min(y + run.len, @as(usize, br.y) + 1);
            if (lo >= hi) continue;
            var first = run.pin.down(lo - y).?;
            var last = run.pin.down(hi - 1 - y).?;
            first.x = if (rectangle or lo == tl.y) x0 else 0;
            last.x = if (rectangle or hi - 1 == br.y) x1 else last_x;
            try ranges.append(alloc, .{ .first = first, .last = last });
        },
        .rule, .blank => y += 1,
    };

    const v = &s.block;
    std.mem.sort(Range, ranges.items, v, struct {
        fn lessThan(view: *View, a: Range, b: Range) bool {
            return view.printedBefore(a.first, b.first);
        }
    }.lessThan);

    // Join whole rows that follow each other on the screen.
    var merged: usize = 0;
    for (ranges.items) |r| {
        if (merged > 0 and !rectangle) {
            const prev = &ranges.items[merged - 1];
            if (prev.last.x == last_x and r.first.x == 0) {
                if (prev.last.down(1)) |next| if (rowEql(next, r.first) and s.wrapJoins(prev.last)) {
                    prev.last = r.last;
                    continue;
                };
            }
        }
        ranges.items[merged] = r;
        merged += 1;
    }
    ranges.shrinkRetainingCapacity(merged);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (ranges.items, 0..) |r, i| {
        if (i > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
        const text = try s.selectionString(alloc, .{
            .sel = .init(r.first, r.last, rectangle),
            .trim = false,
        });
        defer alloc.free(text);
        out.writer.writeAll(text) catch return error.OutOfMemory;
    }
    return .{
        .text = try out.toOwnedSliceSentinel(0),
        .first = .{ .x = x0, .y = tl.y },
        .last = .{ .x = x1, .y = br.y },
    };
}

/// Add every page a frame in block mode reads to `pages`, each once, for
/// compression to skip: a page compressed there would be restored by the
/// next frame. Adds nothing when block layout doesn't apply: the viewport
/// is then what's on screen.
///
/// A frame reads more than the rows on screen:
/// - the start and end of each block shown, and the row after its end
///   (the next prompt), to lay the window out;
/// - the first block of the document, which can be above the window (the
///   newest history block, under a pinned current block);
/// - the far end of the document, for the scrollbar's last position;
/// - while a drag across blocks is held, each end's row and block start,
///   to place the highlight of an end that isn't shown.
pub fn framePages(
    s: *Screen,
    alloc: Allocator,
    pages: *std.ArrayList(*PageList.List.Node),
) Allocator.Error!void {
    const v = &s.block;
    var l = layout(s) orelse return;
    if (l.doc.pinned) |p| try addPage(alloc, pages, p.node);
    while (l.next()) |r| switch (r) {
        .content => |p| {
            try addPage(alloc, pages, p.node);
            // Rows of the scrolling region (the pinned block's are above
            // it): `walker` is the row's item, with its block's ends.
            if (l.y > l.regionStart()) try addBlockPages(v, alloc, pages, l.walker);
        },
        .rule, .blank => {},
    };

    try addPage(alloc, pages, l.doc.walker.first.node);
    try addPage(alloc, pages, l.doc.walker.first_end.node);
    var w = l.doc.endAnchored(v);
    for (0..l.rows) |_| {
        if (!w.cur.rule) {
            try addPage(alloc, pages, w.cur.pin.node);
            try addBlockPages(v, alloc, pages, w);
        }
        if (!w.fwd(v)) break;
    }

    if (dragHighlight(s)) |d| for ([_]Pin{ d.start(), d.end() }) |e| {
        try addPage(alloc, pages, e.node);
        try addPage(alloc, pages, blockStart(v, e).node);
    };
}

/// Add the pages that laying out the block of walker `w`'s item reads, as
/// `bounds` and `blockEnd` find its ends. A block shorter than a window has
/// no known extent: its rows are read up to its first row, and down past
/// its last to the next prompt. A long block's extent gives its start
/// without reading, and its end too once the row after it is known to be a
/// prompt (`Extent.final`); until then that row is read.
fn addBlockPages(
    v: *View,
    alloc: Allocator,
    pages: *std.ArrayList(*PageList.List.Node),
    w: Walker,
) Allocator.Error!void {
    const k = v.extentContaining(w.cur.pin);
    if (k == null) try addPage(alloc, pages, w.blk_start.node);
    if (k != null and k.?.final) return;
    try addPage(alloc, pages, w.blk_end.node);
    if (w.blk_end.down(1)) |n| try addPage(alloc, pages, n.node);
}

/// Add page `node` to `pages` unless it is there already.
fn addPage(
    alloc: Allocator,
    pages: *std.ArrayList(*PageList.List.Node),
    node: *PageList.List.Node,
) Allocator.Error!void {
    if (std.mem.indexOfScalar(*PageList.List.Node, pages.items, node) != null) return;
    try pages.append(alloc, node);
}

//---------------------------------------------------------------------
// Selections
//
// A selection stays within one block. While the left button is held, a drag
// may reach other blocks. Then it makes no selection, so nothing can copy
// it, and its highlight follows the pointer: the rows shown between its
// ends (see `dragSelection`). Releasing the button ends it (`View.endDrag`).
// Shift-click extending a selection into another block is such a drag too.
// Every selection is an ordinary printed range, shown and copied as one, so
// copying and writing to a file need nothing from block mode.

/// True if page `a` is before page `b` on the screen (printed order).
pub fn pageBefore(s: *Screen, a: *PageList.List.Node, b: *PageList.List.Node) bool {
    return s.block.printedBefore(.{ .node = a }, .{ .node = b });
}

/// True if row `a` comes before row `b` in display order (top to bottom in
/// the display document, whether shown or scrolled away): newer blocks
/// first, and the rows of a block in printed order. This finds both rows'
/// blocks, so it is meant for single user actions.
pub fn displayBefore(s: *Screen, a: Pin, b: Pin) bool {
    const v = &s.block;
    const a_start = blockStart(v, a);
    const b_start = blockStart(v, b);
    if (rowEql(a_start, b_start)) return v.printedBefore(a, b);
    return v.printedBefore(b_start, a_start);
}

/// The rows of the block containing `p` that can be shown: from its first
/// row to its last, except that free rows below the current block are
/// never shown. This reads the rows of the block, so it is meant for single
/// user actions.
fn shownBlock(s: *Screen, p: Pin) [2]Pin {
    const v = &s.block;
    const content_end = contentEnd(s);
    const limit = if (v.printedBefore(content_end, p)) rowPin(p) else content_end;
    return .{ blockStart(v, p), blockEnd(v, p, limit) };
}

/// Bound a word scan to the part of `from`'s block between the two
/// cells in display order. A rule is a hard boundary for this scan.
pub const WordScan = struct { dir: PageList.Direction, limit: Pin };

pub fn wordScan(s: *Screen, from: Pin, toward: Pin) WordScan {
    const rows = shownBlock(s, from);
    const v = &s.block;
    if (inRows(v, rows, toward)) return .{
        .dir = if (v.printedBefore(from, toward)) .right_down else .left_up,
        .limit = toward,
    };
    const down = v.printedBefore(toward, from);
    return .{
        .dir = if (down) .right_down else .left_up,
        .limit = if (down) lineEnd(rows[1], false) else rows[0],
    };
}

/// Whether two content cells belong to one block.
pub fn sameBlock(s: *Screen, a: Pin, b: Pin) bool {
    return inRows(&s.block, shownBlock(s, a), b);
}

/// `target`, moved into rows `rows` (see `shownBlock`) if it is outside
/// them: to the first row if it was printed before them, to the last if
/// after. On that row it is the first or last cell, or for a rectangle
/// `target`'s column.
fn clampToRows(v: *View, rows: [2]Pin, target: Pin, rectangle: bool) Pin {
    if (inRows(v, rows, target)) return target;
    const before = v.printedBefore(rowPin(target), rows[0]);
    var edge = if (before) rows[0] else rows[1];
    const last_x = edge.node.cols() - 1;
    edge.x = if (rectangle) @min(target.x, last_x) else if (before) 0 else last_x;
    return edge;
}

/// Keyboard selection (`adjust_selection`): `Selection.adjust`, and in
/// block mode, within the block. The end moves as
/// `Selection.adjust` moves it on the screen, with the block it is in as
/// the screen: the rows of the block are all that is read, and where
/// `Selection.adjust` would stop at the screen's first or last row, or find
/// no more text, the move stops at the block's. A rectangle keeps its
/// column on moves up and down (Home and End move it as on the screen), and
/// doesn't move left or right out of its block. A selection that is
/// already across blocks, such as Select All, moves as on the screen.
pub fn adjustSelection(s: *Screen, sel: *Selection, adjustment: Selection.Adjustment) void {
    if (!active(s)) return sel.adjust(s, adjustment);
    const v = &s.block;
    const rows = shownBlock(s, sel.start());
    const end = sel.endPtr();
    if (!inRows(v, rows, end.*)) return sel.adjust(s, adjustment);
    const old = end.*;
    const last_x = old.node.cols() - 1;
    const first_cell: Pin = .{ .node = rows[0].node, .y = rows[0].y, .x = 0 };
    const last_cell: Pin = .{ .node = rows[1].node, .y = rows[1].y, .x = last_x };
    end.* = switch (adjustment) {
        .up => rowsAway(v, rows, old, .up, 1) orelse lineStart(old, sel.rectangle),
        .down => down: {
            var it = rowPin(old).rowIterator(.right_down, rows[1]);
            _ = it.next();
            while (it.next()) |row| {
                if (pagepkg.Cell.hasTextAny(row.cells(.all))) break :down .{ .node = row.node, .y = row.y, .x = old.x };
            }
            break :down lineEnd(old, sel.rectangle);
        },
        .left => textCell(old, .left_up, first_cell) orelse old,
        .right => textCell(old, .right_down, last_cell) orelse old,
        .page_up => rowsAway(v, rows, old, .up, s.pages.rows) orelse
            if (sel.rectangle) column(first_cell, old.x) else first_cell,
        .page_down => rowsAway(v, rows, old, .down, s.pages.rows) orelse
            lastText(rows, old, sel.rectangle),
        .home => first_cell,
        .end => lastText(rows, old, false),
        .beginning_of_line => lineStart(old, false),
        .end_of_line => lineEnd(old, false),
    };
}

/// `p` moved `n` rows in `dir`, if that is still in rows `rows`.
fn rowsAway(v: *View, rows: [2]Pin, p: Pin, dir: enum { up, down }, n: usize) ?Pin {
    const q = (if (dir == .up) p.up(n) else p.down(n)) orelse return null;
    return if (inRows(v, rows, q)) q else null;
}

/// The first cell with text from `p` in direction `dir`, not counting `p`,
/// up to `limit`.
fn textCell(p: Pin, dir: PageList.Direction, limit: Pin) ?Pin {
    var it = p.cellIterator(dir, limit);
    _ = it.next();
    while (it.next()) |q| {
        if (q.rowAndCell().cell.hasText()) return q;
    }
    return null;
}

/// The start of `p`'s row, or for a rectangle `p` itself (keeping its
/// column).
fn lineStart(p: Pin, rectangle: bool) Pin {
    return if (rectangle) p else column(p, 0);
}

/// The end of `p`'s row, or for a rectangle `p` itself.
fn lineEnd(p: Pin, rectangle: bool) Pin {
    return if (rectangle) p else column(p, p.node.cols() - 1);
}

/// `p` at column `x`.
fn column(p: Pin, x: usize) Pin {
    var q = p;
    q.x = @intCast(x);
    return q;
}

/// The end of the last row with text in rows `rows`, as `.end` moves on
/// the screen; for a rectangle at the column of `old`. If no row has text,
/// `old`.
fn lastText(rows: [2]Pin, old: Pin, rectangle: bool) Pin {
    var it = rows[1].rowIterator(.left_up, rows[0]);
    while (it.next()) |row| {
        if (pagepkg.Cell.hasTextAny(row.cells(.all))) {
            return column(row, if (rectangle) old.x else row.node.cols() - 1);
        }
    }
    return old;
}

/// The selection a drag makes, from selection `sel` that the gesture
/// computed for a drag pressed at `press`. The gesture supplies the press
/// end first and the pointer end second, regardless of drag direction.
///
/// A drag within one block selects within it. The gesture's cell threshold
/// can move an end to the cell after or before it, out of the block, so
/// both ends are kept in it. Past the edge of a row (on a rule or blank
/// row), a drag reaches over the whole edge cell: the threshold goes by
/// where the pointer is in its own cell, so it could leave that cell out.
///
/// A drag from one block to another makes no selection: `.across` gives
/// the ends of its highlight, which `View.holdDrag` shows (see
/// `dragHighlight`) until the button is released or the selection is set
/// or cleared. Each endpoint is bounded by its own block.
pub fn dragSelection(s: *Screen, press: Pin, pointer: Nearest, sel_: ?Selection) Drag {
    const v = &s.block;
    if (!active(s)) return .{ .selection = sel_ };
    const sel = sel_ orelse return .{ .within = null };
    const rows = shownBlock(s, press);
    if (inRows(v, rows, pointer.pin)) {
        var d = sel;
        d.startPtr().* = clampToRows(v, rows, sel.start(), sel.rectangle);
        d.endPtr().* = clampToRows(v, rows, sel.end(), sel.rectangle);
        if (pointer.past_edge and !d.rectangle) {
            const forward = !v.printedBefore(d.end(), d.start());
            const first = if (forward) d.startPtr() else d.endPtr();
            const last = if (forward) d.endPtr() else d.startPtr();
            if (v.printedBefore(pointer.pin, first.*)) first.* = pointer.pin;
            if (v.printedBefore(last.*, pointer.pin)) last.* = pointer.pin;
        }
        return .{ .within = d };
    }

    return .{ .across = .{
        .ends = .{
            clampToRows(v, rows, sel.start(), sel.rectangle),
            clampToRows(v, shownBlock(s, pointer.pin), sel.end(), sel.rectangle),
        },
        .rectangle = sel.rectangle,
    } };
}

/// What a drag makes in block mode (see `dragSelection`).
pub const Drag = union(enum) {
    /// The selection, or none.
    selection: ?Selection,

    /// A selection owned by this held mouse gesture.
    within: ?Selection,

    /// A drag across blocks: no selection, and a highlight between `ends`.
    across: Across,

    pub const Across = struct {
        ends: [2]Pin,
        rectangle: bool,
    };

    pub fn persistentSelection(self: Drag) ?Selection {
        return switch (self) {
            .selection => |sel| sel,
            .within => |sel| sel,
            .across => null,
        };
    }
};

/// The highlight of a drag from one block to another while it is held, as
/// a selection to show in display order (see render_block.markDragHighlight).
/// A selection made meanwhile (Select All) replaces it.
pub fn dragHighlight(s: *const Screen) ?Selection {
    const v = &s.block;
    if (!v.dragging or s.selection != null) return null;
    const t = v.tracked.?;
    return .init(t.drag[0].*, t.drag[1].*, v.drag_rectangle);
}

//---------------------------------------------------------------------
// Tests

const Terminal = @import("Terminal.zig");

/// Apply drag `dragSelection(s, press, pt, sel)` as Surface does: set the
/// selection, or clear it and hold the drag across blocks. Returns the
/// selection.
pub fn testDrag(s: *Screen, press: Pin, pt: point.Coordinate, sel: ?Selection) !?Selection {
    const pointer = nearest(s, pt, press, if (sel) |d| d.rectangle else false) orelse return null;
    const result = dragSelection(s, press, pointer, sel);
    try s.selectDrag(result);
    return result.persistentSelection();
}

/// Independent walked coordinate for tests of the optional PageList index.
pub fn testScreenPoint(s: *Screen, p: Pin) point.Coordinate {
    var y: usize = p.y;
    var node = s.pages.pages.first.?;
    while (node != p.node) : (node = node.next.?) y += node.rows();
    return .{ .x = p.x, .y = @intCast(y) };
}

/// Write a block: a prompt marked with OSC 133, a command and its output.
pub fn testBlock(t: *Terminal, cmd: []const u8, out_lines: usize) !void {
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07");
    stream.nextSlice(cmd);
    stream.nextSlice("\r\n\x1b]133;C\x07");
    for (0..out_lines) |i| {
        var buf: [32]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&buf, "{s}{d}\r\n", .{ cmd, i }));
    }
}

/// True if rows `a` and `b` are in the same block.
fn testSameBlock(s: *Screen, a: Pin, b: Pin) bool {
    const v = &s.block;
    return rowEql(blockStart(v, a), blockStart(v, b));
}

/// Write a prompt the user is typing at.
pub fn testPrompt(t: *Terminal, typed: []const u8) !void {
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07");
    stream.nextSlice(typed);
}

/// Render a layout as text: one line per display row. Rules are "---",
/// blanks are "~".
fn testRender(alloc: Allocator, s: *Screen) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var l = layout(s) orelse return error.NoLayout;

    // Reading the layout in runs gives the same rows.
    var runs = l;
    var rows = l;
    while (runs.nextRun()) |run| switch (run) {
        .content => |c| for (0..c.len) |k| {
            const r = rows.next().?;
            try testing.expect(r == .content);
            try testing.expect(r.content.eql(c.pin.down(k).?));
            try testing.expect(c.pin.down(k).?.node == c.pin.node);
        },
        .rule => try testing.expect(rows.next().? == .rule),
        .blank => try testing.expect(rows.next().? == .blank),
    };
    try testing.expect(rows.next() == null);

    while (l.next()) |r| {
        switch (r) {
            .rule => try out.writer.writeAll("---"),
            .blank => try out.writer.writeAll("~"),
            .content => |p| {
                var line: [256]u8 = undefined;
                var len: usize = 0;
                for (p.cells(.all)) |cell| {
                    const cp: u21 = if (cell.hasText()) cell.codepoint() else ' ';
                    len += try std.unicode.utf8Encode(cp, line[len..]);
                }
                try out.writer.writeAll(std.mem.trimEnd(u8, line[0..len], " "));
            },
        }
        try out.writer.writeByte('\n');
    }
    return out.toOwnedSlice();
}

fn testExpect(s: *Screen, expected: []const u8) !void {
    const alloc = testing.allocator;
    const actual = try testRender(alloc, s);
    defer alloc.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "block: moving many items is moving one item many times" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = 10_000_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    // Blocks of many sizes over several pages.
    var prng: std.Random.DefaultPrng = .init(3);
    const rand = prng.random();
    for (0..400) |_| try testBlock(&t, "c", rand.uintLessThan(usize, 40));
    try testPrompt(&t, "");
    const v = &s.block;
    const top = s.pages.getTopLeft(.screen);
    const bottom = s.pages.getBottomRight(.screen).?;
    try testing.expect(top.node != bottom.node);

    const cur_start = blockStart(v, bottom);
    const doc: Walker = .init(cur_start, bottom, top);
    for (0..600) |_| {
        // A random position: some items from either end.
        var w = doc;
        if (rand.boolean()) w.seek(v, doc.first) else w.seekLast(v);
        const skip = rand.uintLessThan(usize, 3000);
        if (rand.boolean()) _ = w.fwdItems(v, skip) else _ = w.backItems(v, skip);

        const n = rand.uintLessThan(usize, 200);
        const fwd = rand.boolean();
        var many = w;
        var one = w;
        const moved = if (fwd) many.fwdItems(v, n) else many.backItems(v, n);
        var moved_one: usize = 0;
        while (moved_one < n and (if (fwd) one.fwd(v) else one.back(v))) moved_one += 1;
        try testing.expectEqual(moved_one, moved);
        try testing.expect(rowEql(one.cur.pin, many.cur.pin));
        try testing.expectEqual(one.cur.rule, many.cur.rule);
        try testing.expect(rowEql(one.blk_start, many.blk_start));
        try testing.expect(rowEql(one.blk_end, many.blk_end));

        // Moving by rows, sometimes with a row to stop at near the start.
        if (w.cur.rule) continue;
        var stop: ?Pin = null;
        if (rand.boolean()) {
            var probe = w;
            const d = rand.uintLessThan(usize, 2 * n + 2);
            _ = if (fwd) probe.fwdItems(v, d) else probe.backItems(v, d);
            if (!probe.cur.rule) stop = probe.cur.pin;
        }
        var fast = w;
        var slow = w;
        moveRows(&fast, v, fwd, n, stop);
        for (0..n) |_| {
            if (!stepRow(&slow, v, fwd) or isAt(slow, stop)) break;
        }
        try testing.expect(rowEql(slow.cur.pin, fast.cur.pin));
        try testing.expectEqual(slow.cur.rule, fast.cur.rule);
        try testing.expect(rowEql(slow.blk_start, fast.blk_start));
        try testing.expect(rowEql(slow.blk_end, fast.blk_end));
    }
}

test "block: indexed page order survives pages being reused" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = 200_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    const v = &s.block;
    try t.setBlockMode(true);
    var stream = t.vtStream();
    defer stream.deinit();

    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    for (0..20) |_| {
        // Output prunes the oldest pages and reuses them at the end.
        for (0..rand.uintLessThan(usize, 3000)) |_| stream.nextSlice("x\r\n");

        var pins: [16]Pin = undefined;
        const total = s.pages.total_rows;
        for (&pins) |*slot| {
            slot.* = s.pages.pin(.{ .screen = .{ .y = @intCast(rand.uintLessThan(usize, total)) } }).?;
        }
        for (0..3) |_| for (pins) |a| for (pins) |b| {
            try testing.expectEqual(a.before(b), v.printedBefore(a, b));
        };
    }
}

test "block: block starts match walking up row by row" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = 10_000_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    // Blocks of many sizes, some longer than the quick scan in `bounds`.
    var prng: std.Random.DefaultPrng = .init(5);
    const rand = prng.random();
    for (0..600) |_| {
        const len = if (rand.uintLessThan(u8, 10) == 0)
            rand.uintLessThan(usize, 300)
        else
            rand.uintLessThan(usize, 12);
        try testBlock(&t, "c", len);
    }
    try testPrompt(&t, "");

    const total = s.pages.total_rows;
    for (0..3000) |_| {
        const p = s.pages.pin(.{ .screen = .{ .y = @intCast(rand.uintLessThan(usize, total)) } }).?;
        var q = p;
        const expected = while (true) {
            if (isPrompt(q)) break q;
            q = q.up(1) orelse break q;
        };
        try testing.expect(rowEql(expected, bounds(&s.block, p).start));
    }
}

test "block: indexed range checks agree with walking the pages" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = 10_000_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    {
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..40_000) |_| stream.nextSlice("x\r\n");
    }

    // A sample of rows over several pages.
    var pins: [40]Pin = undefined;
    var p = s.pages.getTopLeft(.screen);
    for (&pins) |*slot| {
        slot.* = p;
        p = p.down(997) orelse p;
    }
    try testing.expect(pins[0].node != pins[pins.len - 1].node);
    try t.setBlockMode(true);

    for (pins) |a| for (pins) |b| {
        for (pins) |c| {
            const walked = !c.before(a) and !b.before(c);
            if (!a.before(b) and !rowEql(a, b)) continue;
            try testing.expectEqual(walked, inRows(&s.block, .{ a, b }, c));
        }
    };
}

test "block: without block mode a page is the window's height" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    for (0..20) |_| try testBlock(&t, "a", 3);
    const s = t.screens.active;
    t.scrollPage(.{ .fraction = -1, .rows = 6 });
    try testing.expectEqual(s.pages.scrollbar().total - 12, s.pages.scrollbar().offset);
    t.scrollPage(.{ .fraction = -0.5, .rows = 6 });
    try testing.expectEqual(s.pages.scrollbar().total - 15, s.pages.scrollbar().offset);
    t.scrollPage(.{ .fraction = 1, .rows = 6 });
    try testing.expectEqual(s.pages.scrollbar().total - 9, s.pages.scrollbar().offset);
}

test "block: paging under a tall pinned prompt shows every row once, and lines move exactly" {
    const alloc = testing.allocator;
    // Prompts of several heights pinned over blocks of several sizes: each
    // page starts with the row right after the last one shown (down), or
    // ends with the row right before the first (up).
    for ([_]usize{ 1, 4, 7, 9 }) |prompt_rows| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 12, .max_scrollback_bytes = null });
        defer t.deinit(alloc);
        const s = t.screens.active;
        const sizes = [_]usize{ 1, 4, 1, 1, 6, 2, 1, 3, 1, 1, 5, 1, 2, 1, 1, 4, 1, 3, 1, 1, 30 };
        var names: [sizes.len][2]u8 = undefined;
        for (sizes, 0..) |n, i| {
            names[i] = .{ 'a' + @as(u8, @intCast(i)), 'r' };
            try testBlock(&t, &names[i], n);
        }
        var st = t.vtStream();
        defer st.deinit();
        st.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07p");
        for (1..prompt_rows) |_| st.nextSlice("\r\n\x1b]133;A;k=s\x07> \x1b]133;B\x07p");
        try t.setBlockMode(true);

        for ([_]bool{ true, false }) |down| {
            s.scroll(.{ .active = {} });
            if (!down) s.scroll(.{ .delta_row = 100_000 });
            var prev: ?[2]usize = null;
            var pages: usize = 0;
            while (pages < 200) : (pages += 1) {
                const ends = testShownEnds(s) orelse break;
                if (prev) |p| {
                    // Content rows are numbered in display order. Down, the
                    // next page starts right after the last row shown. Up,
                    // it ends right before the first, or on it when a page
                    // ending there would start on a rule.
                    if (down) try testing.expectEqual(p[1] + 1, ends[0]) else {
                        try testing.expect(ends[1] + 1 == p[0] or ends[1] == p[0]);
                    }
                }
                prev = ends;
                // As the page bindings do (sized from the layout it scrolls).
                t.scrollPage(.{ .fraction = if (down) 1 else -1, .rows = 12 });
                // At the end of the document the page stops short.
                const now = testShownEnds(s).?;
                if (down and now[1] + 1 >= testContentRows(s)) break;
                if (!down and now[0] == 0) break;
            }
            try testing.expect(pages > 3 and pages < 200);
        }

        // A scroll by lines moves that many content rows, whatever it is.
        for ([_]usize{ 1, 2, 5, 6, 11, 12, 15, 30 }) |lines| {
            s.scroll(.{ .active = {} });
            s.scroll(.{ .delta_row = 3 });
            const a = testShownEnds(s).?;
            s.scroll(.{ .delta_row = @intCast(lines) });
            const b = testShownEnds(s).?;
            try testing.expectEqual(a[0] + lines, b[0]);
            s.scroll(.{ .delta_row = -@as(isize, @intCast(lines)) });
            try testing.expectEqual(a[0], testShownEnds(s).?[0]);
        }
    }
}

/// The numbers of the first and last content rows shown in the scrolling
/// part of the window, counting history's content rows in display order
/// (0 is the first row under the pinned block's rule when following).
fn testShownEnds(s: *Screen) ?[2]usize {
    var l = layout(s) orelse return null;
    const start = l.regionStart();
    var y: usize = 0;
    var first: ?usize = null;
    var last: usize = 0;
    while (l.next()) |r| : (y += 1) {
        if (y < start) continue;
        switch (r) {
            .content => |p| {
                const n = testContentIndex(s, p);
                if (first == null) first = n;
                last = n;
            },
            .rule, .blank => {},
        }
    }
    return .{ first orelse return null, last };
}

/// The number of history content rows in display order: newest block
/// first, each block's rows in printed order.
fn testContentIndex(s: *Screen, p: Pin) usize {
    // Blocks newest first; rows printed order within a block. Count the
    // rows of newer blocks, then the rows above p in its block.
    const v = &s.block;
    const pinned_start = blockStart(v, contentEnd(s));
    var n: usize = 0;
    var blk_end = pinned_start.up(1).?;
    for (0..10_000) |_| {
        const blk_start = blockStart(v, blk_end);
        if (!v.printedBefore(p, blk_start)) {
            return n + rowsBetweenMax(blk_start, p, 100_000);
        }
        n += rowsBetweenMax(blk_start, blk_end, 100_000) + 1;
        blk_end = blk_start.up(1) orelse break;
    }
    unreachable;
}

fn testContentRows(s: *Screen) usize {
    const first = s.pages.pin(.{ .screen = .{ .y = 0 } }).?;
    return testContentIndex(s, first) + 1;
}

test "block: paging never skips rows" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    try testBlock(&t, "a", 3);
    try testBlock(&t, "s", 100);
    try testBlock(&t, "b", 2);
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    s.scroll(.active);

    // Page through everything, both ways, noting which output rows of
    // block "s" were shown.
    for ([_]isize{ 1, -1 }) |dir| {
        // Start at the far end.
        s.scroll(.{ .delta_row = dir * -100_000 });
        var seen: [100]bool = @splat(false);
        for (0..60) |_| {
            const text = try testRender(alloc, s);
            defer alloc.free(text);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len < 2 or line[0] != 's') continue;
                const i = std.fmt.parseInt(usize, line[1..], 10) catch continue;
                seen[i] = true;
            }
            s.scroll(.{ .delta_row = dir * @as(isize, @intCast(pageScrollRows(s, dir > 0).?)) });
        }
        for (seen, 0..) |shown, i| {
            if (!shown) {
                std.debug.print("dir {} row s{} never shown\n", .{ dir, i });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "block: content rows next to each other on the window are next to each other on the screen" {
    // The renderer relies on this: a wrapped row continues onto the row
    // shown under it, and images are cut only at rules (render_block.zig).
    const alloc = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    for (0..40) |_| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 8,
            .rows = rand.intRangeAtMost(u16, min_rows, 9),
            .max_scrollback_bytes = null,
        });
        defer t.deinit(alloc);
        const s = t.screens.active;
        try t.setBlockMode(true);
        for (0..rand.uintLessThan(usize, 12)) |_| {
            try testBlock(&t, "c", rand.uintLessThan(usize, 14));
        }
        // The current block: a running command, or a prompt, possibly typed
        // onto several rows.
        if (rand.boolean()) {
            try testBlock(&t, "r", rand.uintLessThan(usize, 14));
        } else try testPrompt(&t, "0123456789abcdefghij"[0..rand.uintLessThan(usize, 21)]);

        s.scroll(.active);
        for (0..30) |_| {
            var l = layout(s).?;
            var prev: ?Pin = null;
            while (l.next()) |r| switch (r) {
                .content => |p| {
                    if (prev) |q| try testing.expect(rowEql(q.down(1).?, p));
                    prev = p;
                },
                .rule, .blank => prev = null,
            };
            s.scroll(.{ .delta_row = rand.intRangeAtMost(isize, -3, 5) });
        }
    }
}

test "block: clicks on older blocks aren't the program's" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "sealed", 1);
    try testPrompt(&t, "current");

    try t.setBlockMode(true);
    try testExpect(s, "$ current\n---\n$ sealed\nsealed0\n~\n~\n~\n~\n");
    // The older block is still in the active area.
    try testing.expect(s.pages.pointFromPin(.active, pinAt(s, 3).?) != null);
    // The current prompt is the program's row 2, shown at the top.
    try testing.expectEqual(point.Coordinate{ .x = 3, .y = 2 }, programPoint(s, .{ .x = 3, .y = 0 }).?);
    try testing.expect(programPoint(s, .{ .x = 3, .y = 1 }) == null);
    try testing.expect(programPoint(s, .{ .x = 0, .y = 2 }) == null);
    try testing.expect(programPoint(s, .{ .x = 0, .y = 3 }) == null);
    try testing.expect(programPoint(s, .{ .x = 0, .y = 5 }) == null);
    try testing.expect(programPoint(s, .{ .x = 20, .y = 0 }) == null);
}

/// Tests with big histories take a while, so they run only when asked,
/// before a review or a release rather than on every change:
///
///     GHOSTTY_BIG_TESTS=1 zig build test -Dtest-filter=block
pub fn skipUnlessBigTests() !void {
    const on = testing.environ.containsUnempty(testing.allocator, "GHOSTTY_BIG_TESTS") catch false;
    if (!on) return error.SkipZigTest;
}

/// The work of one frame, as the renderer does it: the layout, every row
/// of it, and the scrollbar. `rows` read by block scans, page `links`
/// followed.
const TestCost = struct {
    rows: usize,
    links: usize,

    fn reset() void {
        test_scan_rows = 0;
        test_page_links = 0;
    }

    fn now() TestCost {
        return .{ .rows = test_scan_rows, .links = test_page_links };
    }

    fn frame(s: *Screen) TestCost {
        reset();
        var l = layout(s).?;
        while (l.nextRun()) |_| {}
        _ = scrollbar(s);
        return now();
    }

    /// The bound for work that depends only on the window: a few quick
    /// scans of `quick_scan_rows` per block shown, and a few page links.
    fn expectWindow(self: TestCost, s: *const Screen, what: []const u8) !void {
        const rows: usize = s.pages.rows;
        const max_rows = (quick_scan_rows + 8) * rows;
        const max_links = 24;
        if (self.rows > max_rows or self.links > max_links) {
            std.debug.print("{s}: read {d} rows (max {d}), followed {d} links (max {d})\n", .{
                what, self.rows, max_rows, self.links, max_links,
            });
            return error.TestUnexpectedResult;
        }
    }
};

test "block: big histories cost a frame what the window shows" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    const Shape = enum { many_blocks, long_block, long_current, long_both };
    for ([_]Shape{ .many_blocks, .long_block, .long_current, .long_both }) |shape| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 80,
            .rows = 10,
            .max_scrollback_bytes = null,
        });
        defer t.deinit(alloc);
        const s = t.screens.active;
        switch (shape) {
            .many_blocks => for (0..6000) |_| try testBlock(&t, "b", 14),
            .long_block => {
                try testBlock(&t, "a", 3);
                try testBlock(&t, "long", 100_000);
                try testBlock(&t, "c", 3);
            },
            .long_current => {
                try testBlock(&t, "a", 3);
                try testBlock(&t, "long", 100_000);
            },
            .long_both => {
                try testBlock(&t, "a", 3);
                try testBlock(&t, "long", 100_000);
                try testBlock(&t, "c", 3);
                try testBlock(&t, "run", 30_000);
            },
        }
        if (shape == .many_blocks or shape == .long_block) try testPrompt(&t, "x");

        try t.setBlockMode(true);
        const Where = enum { following, newest, middle, oldest };
        for ([_]Where{ .following, .newest, .middle, .oldest }) |where| {
            s.scroll(.active);
            switch (where) {
                .following => {},
                .newest => s.scroll(.{ .delta_row = 3 }),
                .middle => s.scroll(.{ .row = scrollbar(s).total / 2 }),
                .oldest => s.scroll(.top),
            }
            // The first frame at a new place may read the blocks it
            // shows; after that, only the window.
            _ = TestCost.frame(s);
            try TestCost.frame(s).expectWindow(s, "frame");

            // Output arriving, frame after frame.
            for (0..3) |_| {
                {
                    var stream = t.vtStream();
                    defer stream.deinit();
                    stream.nextSlice("\r\nmore");
                }
                try TestCost.frame(s).expectWindow(s, "frame after output");
            }

            // Scrolling a row each way, and its frame.
            for ([_]isize{ 1, -1 }) |d| {
                TestCost.reset();
                s.scroll(.{ .delta_row = d });
                try TestCost.now().expectWindow(s, "scroll a row");
                try TestCost.frame(s).expectWindow(s, "frame after scroll");
            }
        }
        s.scroll(.active);
    }
}

test "block: pruning history at the limit keeps frames to what they show" {
    const alloc = testing.allocator;
    const Limit = enum { lines, bytes };
    for ([_]Limit{ .lines, .bytes }) |limit| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 80,
            .rows = 10,
            .max_scrollback_bytes = null,
            .max_scrollback_lines = if (limit == .lines) 20_000 else null,
        });
        defer t.deinit(alloc);
        const s = t.screens.active;
        try testBlock(&t, "a", 3);
        try testBlock(&t, "long", 30_000);
        try testBlock(&t, "run", 10);
        // About as much history as the line limit keeps.
        if (limit == .bytes) t.setScrollbackMaxBytes(s.pages.page_size * 2 / 3);
        try t.setBlockMode(true);

        // Reading the middle of history while the command streams output:
        // every page of output prunes a page of history.
        s.scroll(.{ .row = scrollbar(s).total / 2 });
        _ = TestCost.frame(s);
        const pruned = s.pages.pruned_rows;
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..1000) |_| {
            stream.nextSlice("run\r\n");
            try TestCost.frame(s).expectWindow(s, "frame after output");
        }
        try testing.expect(s.pages.pruned_rows > pruned);
    }
}

test "block: the row index survives a taller window and mode changes" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 8);
    try testPrompt(&t, "b");
    try t.setBlockMode(true);

    // Pull a history row into the active area while block mode is off.
    const pin = try s.pages.trackPin(s.pages.getTopLeft(.active).up(1).?);
    defer s.pages.untrackPin(pin);
    try t.setBlockMode(false);
    try t.resize(alloc, .{ .cols = 10, .rows = 20 });
    try t.setBlockMode(true);
    try testing.expect(inActive(&s.pages, pin.*));
    try testing.expectEqual(s.pages.pointFromPin(.screen, pin.*).?.screen.y, testScreenPoint(s, pin.*).y);
    try s.pages.split(pin.down(1).?);
    try testing.expectEqual(s.pages.pointFromPin(.screen, pin.*).?.screen.y, testScreenPoint(s, pin.*).y);
}

test "block: one-off actions cost what they cover, not the history" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 80,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A long finished block, many short ones, then a long running command.
    const long_rows = 60_000;
    const run_rows = 20_000;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "long", long_rows);
    for (0..3000) |_| try testBlock(&t, "b", 14);
    try testBlock(&t, "run", run_rows);

    var pages: usize = 0;
    var node = s.pages.pages.first;
    while (node) |n| : (node = n.next) pages += 1;

    // Switching on: a cold scan of the block shown (the running one)
    // and, for the scrollbar's range, of the block at the far end of
    // the document (the long one). Numbering rows may walk
    // the page links once from each end. Never other blocks.
    try t.setBlockMode(true);
    const first = TestCost.frame(s);
    try testing.expect(first.rows <= run_rows + long_rows + 1000);
    try testing.expect(first.links <= 2 * pages);
    try TestCost.frame(s).expectWindow(s, "frame after switching on");

    // Dragging the thumb: numbering the row from the nearer end, and
    // the bounds of the block there (once, for a long block).
    var prng: std.Random.DefaultPrng = .init(0x7b);
    const rand = prng.random();
    for (0..30) |_| {
        const total = scrollbar(s).total;
        TestCost.reset();
        s.scroll(.{ .row = rand.uintLessThan(usize, total) });
        const drag = TestCost.now();
        const frame = TestCost.frame(s);
        try testing.expect(drag.rows + frame.rows <= long_rows + 1000);
        try testing.expect(drag.links + frame.links <= 3 * pages);
        try TestCost.frame(s).expectWindow(s, "frame after a thumb drag");

        // Dragging on from there, a few rows at a time: each step costs
        // what it moves, and lands where numbering the row would.
        for (0..12) |_| {
            const bar = scrollbar(s);
            const max = bar.total - bar.len;
            const step = rand.intRangeAtMost(isize, -12, 12);
            const target: usize = @intCast(std.math.clamp(@as(isize, @intCast(bar.offset)) + step, 0, @as(isize, @intCast(max))));
            TestCost.reset();
            s.scroll(.{ .row = target });
            try TestCost.now().expectWindow(s, "a step of a thumb drag");
            try TestCost.frame(s).expectWindow(s, "frame after a step of a thumb drag");
            try testing.expectEqual(target, scrollbar(s).offset);
        }

        // Jumping between prompts from there.
        for ([_]isize{ 1, -1, 1 }) |d| {
            TestCost.reset();
            s.scroll(.{ .delta_prompt = d });
            const jump = TestCost.now();
            try testing.expect(jump.rows <= long_rows + 1000);
            try TestCost.frame(s).expectWindow(s, "frame after a prompt jump");
        }
    }
    s.scroll(.active);
    _ = TestCost.frame(s);

    // The command finishing: its extent was recorded while it ran.
    try testPrompt(&t, "x");
    try TestCost.frame(s).expectWindow(s, "frame after the command finished");

    // Compressed history: frames restore no pages they don't show.
    if (t.compress(.full) == .unsupported) return;
    for (0..3) |_| {
        {
            var stream = t.vtStream();
            defer stream.deinit();
            stream.nextSlice("y");
        }
        var before: usize = 0;
        node = s.pages.pages.first;
        while (node) |n| : (node = n.next) before += @intFromBool(n.data == .compressed);
        _ = TestCost.frame(s);
        var after: usize = 0;
        node = s.pages.pages.first;
        while (node) |n| : (node = n.next) after += @intFromBool(n.data == .compressed);
        try testing.expectEqual(before, after);
    }
}

test "block: resizing doesn't read long blocks again" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 20,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "long", 50_000);
    try testBlock(&t, "c", 3);
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    s.scroll(.{ .row = scrollbar(s).total / 2 });
    _ = TestCost.frame(s);
    // A drag-resize: the window changes width, then height.
    for ([_][2]u16{ .{ 24, 10 }, .{ 20, 10 }, .{ 20, 14 }, .{ 20, 10 } }) |size_| {
        try t.resize(alloc, .{ .cols = size_[0], .rows = size_[1] });

        // Reflowing makes new pages, so the first frame numbers the
        // few rows it compares again, each from the nearer end of the
        // screen (at most half the pages). It reads no long block
        // again.
        var pages: usize = 0;
        var node = s.pages.pages.first;
        while (node) |n| : (node = n.next) pages += 1;
        const first = TestCost.frame(s);
        try testing.expect(first.links <= 2 * pages);
        try (TestCost{ .rows = first.rows, .links = 0 }).expectWindow(s, "frame after resize");
        try TestCost.frame(s).expectWindow(s, "next frame after resize");
    }
}

test "block: prompt scans find what reading row by row finds" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 300,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    var prng: std.Random.DefaultPrng = .init(5);
    const rand = prng.random();
    // Blocks of 0 to 40 rows, over several pages.
    for (0..300) |_| try testBlock(&t, "b", rand.uintLessThan(usize, 40));
    try testPrompt(&t, "");
    const v = &s.block;
    try t.setBlockMode(true);
    test_no_extents = true;
    defer test_no_extents = false;
    const total = s.pages.total_rows;
    const pin = struct {
        fn at(pl: *const PageList, y: usize) Pin {
            return pl.pin(.{ .screen = .{ .y = @intCast(y) } }).?;
        }
    };
    for (0..3000) |_| {
        const a = rand.uintLessThan(usize, total);
        const b = a + rand.uintLessThan(usize, total - a);
        const pa = pin.at(&s.pages, a);
        const pb = pin.at(&s.pages, b);

        // Down from a (exclusive) to b (inclusive).
        var want_down: ?usize = null;
        for (a + 1..b + 1) |y| if (isPrompt(pin.at(&s.pages, y))) {
            want_down = y;
            break;
        };
        const got_down = scanPromptDown(pa, pb);
        try testing.expectEqual(want_down, if (got_down) |p| @as(usize, s.pages.pointFromPin(.screen, p).?.screen.y) else null);

        // Up from b (inclusive) to the block start.
        var want_up: usize = 0;
        var y = b;
        while (true) : (y -= 1) {
            if (isPrompt(pin.at(&s.pages, y))) {
                want_up = y;
                break;
            }
            if (y == 0) break;
        }
        const got_up = scanStart(v, pb, oldestRow(&s.pages));
        try testing.expectEqual(want_up, @as(usize, s.pages.pointFromPin(.screen, got_up.start).?.screen.y));
    }
}

test "block: windows too small to pin are classic" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 2 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 8);
    try testPrompt(&t, "c");

    try t.setBlockMode(true);
    try t.resize(alloc, .{ .cols = 20, .rows = 2 });
    try testing.expect(!active(s));
    try testing.expect(layout(s) == null);

    // History still scrolls, the classic way.
    s.scroll(.top);
    try testing.expect(s.pages.viewport == .top);
    s.scroll(.active);

    // Back to a usable size: the block layout, following. (The resize
    // clears the prompt line for the shell to redraw.)
    try t.resize(alloc, .{ .cols = 20, .rows = 5 });
    try testing.expect(active(s));
    try testExpect(s, "\n---\n$ a\na0\na1\n");
}

test "block: off and no prompt marks are classic" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);

    const s = t.screens.active;
    try testing.expect(layout(s) == null);
    try s.block.setEnabled(&s.pages, true);
    try testing.expect(layout(s) == null);
    try testPrompt(&t, "");
    try testing.expect(layout(s) != null);
}

test "block: following shows newest first" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 2);
    try testPrompt(&t, "c");

    try testExpect(s,
        \\$ c
        \\---
        \\$ b
        \\b0
        \\b1
        \\---
        \\$ a
        \\a0
        \\
    );
}

test "block: following pads with blanks" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 1);
    try testPrompt(&t, "");

    try testExpect(s,
        \\$
        \\---
        \\$ a
        \\a0
        \\~
        \\~
        \\
    );
}

test "block: scrolling goes down into older history" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 2);
    try testBlock(&t, "b", 2);
    try testPrompt(&t, "c");

    try testExpect(s,
        \\$ c
        \\---
        \\$ b
        \\b0
        \\b1
        \\---
        \\
    );

    // Up from following does nothing: following is the top.
    s.scroll(.{ .delta_row = -1 });
    try testing.expect(s.block.following);

    s.scroll(.{ .delta_row = 1 });
    try testing.expect(!s.block.following);
    try testExpect(s,
        \\$ c
        \\---
        \\b0
        \\b1
        \\---
        \\$ a
        \\
    );

    // Down past the end stays at the end, oldest at the bottom.
    s.scroll(.{ .delta_row = 100 });
    try testExpect(s,
        \\$ c
        \\---
        \\$ a
        \\a0
        \\a1
        \\~
        \\
    );

    // Back up to the newest history resumes following.
    s.scroll(.{ .delta_row = -100 });
    try testing.expect(s.block.following);
}

test "block: a jump to a prompt goes down to older blocks" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 1);
    try testBlock(&t, "c", 1);
    try testPrompt(&t, "d");

    s.scroll(.{ .delta_prompt = 1 });
    try testExpect(s,
        \\$ d
        \\---
        \\$ b
        \\b0
        \\---
        \\$ a
        \\
    );
    s.scroll(.{ .delta_prompt = -1 });
    try testing.expect(s.block.following);
}

test "block: a jump up from history stops on the newest rows of a tall current block" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "run", 20);
    try t.setBlockMode(true);

    // Following shows the running block's newest rows, down to the cursor.
    const newest = "run15\nrun16\nrun17\nrun18\nrun19\n\n";
    try testExpect(s, newest);

    // Down a prompt into history, then up one: the jump stops on the newest
    // rows, which is following, before it reaches the block's prompt.
    s.scroll(.{ .delta_prompt = 1 });
    try testing.expect(!s.block.following);
    s.scroll(.{ .delta_prompt = -1 });
    try testing.expect(s.block.following);
    try testExpect(s, newest);

    // From following, up a prompt is the block's prompt.
    s.scroll(.{ .delta_prompt = -1 });
    try testing.expect(!s.block.following);
    try testExpect(s, "$ run\nrun0\nrun1\nrun2\nrun3\nrun4\n");

    // Down a prompt from there stops on the newest rows again, before the
    // older block.
    s.scroll(.{ .delta_prompt = 1 });
    try testing.expect(s.block.following);
    try testExpect(s, newest);
}

test "block: a jump to a prompt doesn't step through a long block's rows" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    try testBlock(&t, "long", 3000);
    try testBlock(&t, "b", 1);
    try testPrompt(&t, "c");
    try t.setBlockMode(true);

    // Down to the long block's prompt, past its rows to the oldest block
    // (which shows the last window), and back up to the long block's
    // prompt: each jump steps over a few items, not its rows.
    const max_steps = 100;
    for ([_]struct { d: isize, shown: []const u8 }{
        .{ .d = 1, .shown = "$ c\n---\n$ long\nlong0\nlong1\nlong2\n" },
        .{ .d = 1, .shown = "$ c\n---\nlong2999\n---\n$ a\na0\n" },
        .{ .d = -1, .shown = "$ c\n---\n$ long\nlong0\nlong1\nlong2\n" },
    }) |jump| {
        test_walker_steps = 0;
        s.scroll(.{ .delta_prompt = jump.d });
        try testing.expect(test_walker_steps < max_steps);
        try testExpect(s, jump.shown);
    }
}

test "block: tall current block" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 8);

    // Following shows the newest output, like a normal terminal.
    try s.block.setEnabled(&s.pages, true);
    try testExpect(s,
        \\b4
        \\b5
        \\b6
        \\b7
        \\
        \\
    );

    // Up reads the block's earlier output, without pinning.
    s.scroll(.{ .delta_row = -2 });
    try testExpect(s,
        \\b2
        \\b3
        \\b4
        \\b5
        \\b6
        \\
    );
    s.scroll(.{ .delta_row = -100 });
    try testExpect(s,
        \\$ b
        \\b0
        \\b1
        \\b2
        \\b3
        \\
    );

    // Back down stops at following.
    s.scroll(.{ .delta_row = 100 });
    try testing.expect(s.block.following);

    // Down goes into history. A command is running, so nothing is pinned:
    // the block scrolls away like any other, and at the end of the
    // document its last rows (the empty cursor row last) are above history.
    s.scroll(.{ .delta_row = 100 });
    try testExpect(s,
        \\b7
        \\
        \\---
        \\$ a
        \\a0
        \\
    );
    s.scroll(.{ .delta_row = -1 });
    try testExpect(s,
        \\b6
        \\b7
        \\
        \\---
        \\$ a
        \\
    );
}

test "block: anchor stays on the row being read when a block finishes" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 4);
    try testBlock(&t, "b", 2);
    try testBlock(&t, "c", 0);

    // `c` is running, so nothing is pinned. Read from `b0`.
    s.scroll(.{ .delta_row = 3 });
    try testExpect(s, "b0\nb1\n---\n$ a\na0\na1\n");

    // `c` finishes: its empty cursor row becomes the next prompt, which is
    // pinned at the top. The row being read is still the first under it.
    try testPrompt(&t, "d");
    try testExpect(s, "$ d\n---\nb0\nb1\n---\n$ a\n");
}

test "block: pinAt and displayY" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 1);
    try testPrompt(&t, "b");

    // "$ b" / rule / "$ a" / "a0"
    try testing.expect(pinAt(s, 1) == null);
    const p = pinAt(s, 2).?;
    try testing.expectEqual(@as(?usize, 2), displayY(s, p));
    const screen_pt = s.pages.pointFromPin(.screen, p).?.screen;
    try testing.expectEqual(@as(u32, 0), screen_pt.y);
}

test "block: the scrollbar measures scroll positions" {
    const alloc = testing.allocator;
    const Shape = enum { mixed, rules_only, tall_current, fitting_current, fresh };
    for ([_]Shape{ .mixed, .rules_only, .tall_current, .fitting_current, .fresh }) |shape| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 20,
            .rows = 6,
            .max_scrollback_bytes = null,
        });
        defer t.deinit(alloc);
        const s = t.screens.active;
        var prng: std.Random.DefaultPrng = .init(@as(u64, @backingInt(shape)) + 11);
        const rand = prng.random();
        switch (shape) {
            .mixed => {
                for (0..30) |_| try testBlock(&t, "b", rand.uintLessThan(usize, 12));
                try testPrompt(&t, "x");
            },
            // Rules alone make the document longer than the window.
            .rules_only => {
                for (0..5) |_| try testBlock(&t, "a", 0);
                try testPrompt(&t, "b");
            },
            .tall_current => {
                try testBlock(&t, "a", 3);
                try testBlock(&t, "b", 20);
            },
            // A running current block that fits the window: following
            // shows it from its prompt.
            .fitting_current => {
                try testBlock(&t, "a", 3);
                try testBlock(&t, "b", 3);
            },
            .fresh => try testPrompt(&t, "c"),
        }

        try t.setBlockMode(true);
        const bar = scrollbar(s);
        try testing.expect(bar.len == 6);
        try testing.expect(bar.offset + bar.len <= bar.total);
        const max = bar.total - bar.len;
        if (shape == .fresh) try testing.expectEqual(@as(usize, 0), max);
        if (shape == .rules_only) try testing.expect(max > 0);

        // Following is at the newest end, except for the newest rows of
        // a current block taller than the window.
        if (shape != .tall_current) try testing.expectEqual(@as(usize, 0), bar.offset);

        // The oldest history is the other end.
        s.scroll(.top);
        try testing.expectEqual(max, scrollbar(s).offset);

        // Every position can be scrolled to, and reads back the same,
        // and shows what scrolling there by rows shows.
        for (0..max + 1) |n| {
            s.scroll(.{ .row = n });
            try testing.expectEqual(n, scrollbar(s).offset);
        }
        s.scroll(.top);
        const oldest = try testRender(alloc, s);
        defer alloc.free(oldest);
        s.scroll(.{ .row = max });
        const dragged = try testRender(alloc, s);
        defer alloc.free(dragged);
        try testing.expectEqualStrings(oldest, dragged);

        // A row down the screen is a position later, until the end.
        s.scroll(.{ .row = 0 });
        var last = scrollbar(s).offset;
        for (0..max + 3) |_| {
            s.scroll(.{ .delta_row = 1 });
            const now = scrollbar(s).offset;
            try testing.expect(now == @min(max, last + 1));
            last = now;
        }
        s.scroll(.active);
    }
}

test "block: a scroll position in rows a program erased returns to following" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "b", 4);
    try t.setBlockMode(true);

    // `b` is running and fills the window: its prompt, four rows of
    // output and the cursor row. Scroll down into it, to row `b1`.
    s.scroll(.{ .delta_row = 2 });
    try testing.expect(!s.block.following);
    try testExpect(s, "b1\nb2\nb3\n\n---\n$ a\n");

    // The program erases everything below its first output row and writes
    // there again. The row being read is now an empty row below the
    // block's end: the window shows the block from its prompt again.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[2;1H\x1b[Jnew");
    }
    try testExpect(s, "$ b\nnew\n---\n$ a\na0\na1\n");
    try testing.expect(s.block.following);

    // It follows, so output that fills that row again doesn't move the
    // window back to it.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\r\nn1\r\nn2\r\nn3");
    }
    try testExpect(s, "$ b\nnew\nn1\nn2\nn3\n---\n");
}

test "block: an invalidated current-block anchor cannot return on a later prompt change" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "old", 10);
    try testBlock(&t, "run", 2);
    try t.setBlockMode(true);
    s.scroll(.{ .delta_row = 1 });
    try testing.expect(!s.viewportIsFollowing());
    const anchor = s.block.anchor().?;
    try testing.expect(sameBlock(s, anchor, s.cursor.page_pin.*));

    // The current block becomes an idle prompt and is pinned whole. Its
    // old scroll anchor isn't in the scrolling document any more.
    s.cursor.semantic_content = .input;
    _ = s.scrollbar();
    try testing.expect(s.viewportIsFollowing());

    // Starting output unpins it. Do not revive the previous interior
    // scroll position: the view already returned to following.
    s.cursor.semantic_content = .output;
    try testing.expect(s.viewportIsFollowing());
    const l = layout(s).?;
    try testing.expectEqual(@as(usize, 0), l.scrollbar().offset);
}

test "block: a prompt stays pinned, a running command doesn't" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "c", 6);

    // `b` is still running. It would fit pinned above a rule and a row of
    // history, but its output would squeeze that history, so it scrolls
    // away like any other block.
    try testBlock(&t, "b", 1);
    try t.setBlockMode(true);
    s.scroll(.top);
    try testExpect(s, "c5\n---\n$ a\na0\na1\na2\n");

    // At a prompt, the prompt stays at the top with a rule under it.
    try testPrompt(&t, "d");
    s.scroll(.top);
    try testExpect(s, "$ d\n---\n$ a\na0\na1\na2\n");
}

test "block: a jump into short history shows the same window as the oldest end" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Two one-row blocks of history under a current block taller than the
    // window: the oldest end shows the current block's last row too.
    try testBlock(&t, "a", 0);
    try testBlock(&t, "x", 0);
    try testBlock(&t, "b", 9);
    try t.setBlockMode(true);

    s.scroll(.top);
    const oldest = try testRender(alloc, s);
    defer alloc.free(oldest);

    // `$ x` is within that window: jumping to it shows the same rows.
    s.scroll(.{ .pin = s.pages.pin(.{ .screen = .{ .y = 1 } }).? });
    const jumped = try testRender(alloc, s);
    defer alloc.free(jumped);
    try testing.expectEqualStrings(oldest, jumped);
}

test "block: the scrollbar far from the current block costs no more as output arrives" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 20,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "old", 8);
    try testBlock(&t, "middle", 100_000);
    try testPrompt(&t, "now");

    try t.setBlockMode(true);
    // At the oldest end, and in the middle of the long block.
    for (0..2) |where| {
        s.scroll(.top);
        if (where == 1) s.scroll(.{ .row = scrollbar(s).total / 2 });
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..5) |_| {
            stream.nextSlice("\r\nx");
            test_page_links = 0;
            const bar = scrollbar(s);
            try testing.expect(test_page_links <= 8);
            // (The pinned block grows, so the region shows fewer rows and
            // the end moves on.)
            try testing.expect(bar.offset + bar.len <= bar.total);
        }
    }
}

test "block: indexed row numbers match walked coordinates after mutations" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 40,
        .rows = 6,
        .max_scrollback_bytes = 60_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try t.setBlockMode(true);
    var prng: std.Random.DefaultPrng = .init(77);
    const rand = prng.random();
    for (0..400) |i| {
        switch (rand.uintLessThan(u8, 10)) {
            0...5 => try testBlock(&t, "o", rand.uintLessThan(usize, 60)),
            6 => try t.resize(alloc, .{ .cols = 30 + rand.uintLessThan(u16, 20), .rows = 6 }),
            7 => {
                var stream = t.vtStream();
                defer stream.deinit();
                stream.nextSlice("\x1b[2J\x1b[3;1H");
            },
            else => {},
        }
        for (0..4) |k| {
            const y = if (k < 2)
                (i * 7 + k) % s.pages.total_rows
            else
                rand.uintLessThan(usize, s.pages.total_rows);
            const p = s.pages.pin(.{ .screen = .{ .y = @intCast(y) } }).?;
            try testing.expectEqual(y, s.pages.rowNumber(p));
        }
    }
}

test "block: the scrollbar starts at the current prompt" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    for (0..6) |_| try testBlock(&t, "x", 2);
    try testPrompt(&t, "");

    try s.block.setEnabled(&s.pages, true);
    const following = scrollbar(s);
    try testing.expectEqual(@as(usize, 0), following.offset);

    s.scroll(.{ .delta_row = 3 });
    const scrolled = scrollbar(s);
    try testing.expectEqual(@as(usize, 3), scrolled.offset);

    // Dragging the thumb back to the top resumes following.
    s.scroll(.{ .row = 0 });
    try testing.expect(s.block.following);
    s.scroll(.{ .row = 4 });
    try testing.expectEqual(@as(usize, 4), scrollbar(s).offset);
}

test "block: nearest resolves rules toward the press" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try s.block.setEnabled(&s.pages, true);

    try testBlock(&t, "a", 1);
    try testPrompt(&t, "b");

    // "$ b" / rule / "$ a" / "a0" / blank / blank
    const Want = struct { y: usize, x: u16, past_edge: bool = true };
    const expectAt = struct {
        fn f(sc: *Screen, got: ?Nearest, want: Want) !void {
            try testing.expectEqual(@as(?usize, want.y), displayY(sc, got.?.pin));
            try testing.expectEqual(want.x, got.?.pin.x);
            try testing.expectEqual(want.past_edge, got.?.past_edge);
        }
    }.f;
    const at = struct {
        fn f(sc: *Screen, y: usize, x: u16) Pin {
            var p = pinAt(sc, y).?;
            p.x = x;
            return p;
        }
    }.f;
    const b = at(s, 0, 1);
    const a0 = at(s, 3, 1);

    // A content row is its cell.
    try expectAt(s, nearest(s, .{ .x = 4, .y = 2 }, a0, false), .{ .y = 2, .x = 4, .past_edge = false });

    // A rule: the end of the row above, or the start of the row below for
    // a drag pressed below it.
    try expectAt(s, nearest(s, .{ .x = 4, .y = 1 }, null, false), .{ .y = 0, .x = 19 });
    try expectAt(s, nearest(s, .{ .x = 4, .y = 1 }, b, false), .{ .y = 0, .x = 19 });
    try expectAt(s, nearest(s, .{ .x = 4, .y = 1 }, a0, false), .{ .y = 2, .x = 0 });

    // Blank rows past the end: the end of the last row.
    try expectAt(s, nearest(s, .{ .x = 4, .y = 5 }, a0, false), .{ .y = 3, .x = 19 });

    // A rectangle keeps the pointer's column.
    try expectAt(s, nearest(s, .{ .x = 4, .y = 1 }, a0, true), .{ .y = 2, .x = 4 });
    try expectAt(s, nearest(s, .{ .x = 4, .y = 1 }, b, true), .{ .y = 0, .x = 4 });
    try expectAt(s, nearest(s, .{ .x = 4, .y = 5 }, a0, true), .{ .y = 3, .x = 4 });

    // A drag up from "a0" that overshoots its block's first row onto the
    // rule still selects in the block, over its first cell, also when the
    // gesture's cell threshold stopped a cell short (by where the pointer
    // is in its own cell).
    const first = at(s, 2, 0);
    for ([_]Pin{ first, at(s, 2, 1) }) |gesture_end| {
        const sel = (try testDrag(s, a0, .{ .x = 4, .y = 1 }, .init(a0, gesture_end, false))).?;
        try testing.expect(sel.start().eql(a0));
        try testing.expect(sel.end().eql(first));
    }

    // Down from "$ b" onto the rule below it: over its last cell.
    const last = at(s, 0, 19);
    for ([_]Pin{ last, at(s, 0, 18) }) |gesture_end| {
        const sel = (try testDrag(s, b, .{ .x = 4, .y = 1 }, .init(b, gesture_end, false))).?;
        try testing.expect(sel.start().eql(b));
        try testing.expect(sel.end().eql(last));
    }
}

test "block: compression keeps pages on screen resident" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A long block followed by a short one, so following shows the start
    // of the long block, far from the active area.
    try testBlock(&t, "a", 5000);
    try testBlock(&t, "b", 5000);
    try testPrompt(&t, "");
    try t.setBlockMode(true);

    var shown_pages: std.ArrayList(*PageList.List.Node) = .empty;
    defer shown_pages.deinit(alloc);
    try framePages(s, alloc, &shown_pages);
    const shown = shown_pages.items;
    try testing.expect(shown.len >= 2);

    if (t.compress(.full) == .unsupported) return;
    for (shown) |node| try testing.expect(node.data == .resident);

    // The rest is compressed, except the oldest history, where the
    // scrollbar's range ends (see `framePages`).
    var node = s.pages.pages.first;
    while (node) |n| : (node = n.next) {
        const kept = for (shown) |k| {
            if (k == n) break true;
        } else false;
        if (!kept and n.next != null) try testing.expect(n.data == .compressed);
    }
}

test "block: compression keeps the pages shown however many there are" {
    const alloc = testing.allocator;
    // A very wide window: a page holds about 15 rows, so the window and
    // the oldest window the scrollbar reads show well over 32 pages.
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 3000,
        .rows = 260,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..40) |_| try testBlock(&t, "b", 20);
    try testPrompt(&t, "x");
    try t.setBlockMode(true);

    var shown_pages: std.ArrayList(*PageList.List.Node) = .empty;
    defer shown_pages.deinit(alloc);
    try framePages(s, alloc, &shown_pages);
    const shown = shown_pages.items;
    try testing.expect(shown.len > 32);

    // The pages shown stay resident, and the others are compressed.
    if (t.compress(.full) == .unsupported) return;
    for (shown) |node| try testing.expect(node.data == .resident);
    var compressed: usize = 0;
    var node = s.pages.pages.first;
    while (node) |n| : (node = n.next) compressed += @intFromBool(n.data == .compressed);
    try testing.expect(compressed > 0);
}

test "block: incremental compression goes on past a page that became shown" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 215,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const pl = &t.screens.active.pages;
    for (0..280) |_| try testBlock(&t, "b", 10);

    // Each step compresses the next page after the one before. Nine steps
    // compress the first nine pages.
    var nodes: [10]*PageList.List.Node = undefined;
    var node = pl.pages.first;
    for (&nodes) |*n| {
        n.* = node.?;
        node = node.?.next;
    }
    for (0..9) |_| if (pl.compressKeeping(.incremental, &.{}) == .unsupported) return;
    for (nodes[0..9]) |n| try testing.expect(n.data == .compressed);
    try testing.expect(nodes[9].data == .resident);

    // The ninth page is now one to keep, as a page block mode shows: the
    // next step still goes on after it, instead of starting over at the
    // first page and finding eight pages already compressed.
    _ = pl.compressKeeping(.incremental, &.{nodes[8]});
    try testing.expect(nodes[9].data == .compressed);
}

test "block: screenPoint numbers rows as the page list does" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 215,
        .rows = 6,
        .max_scrollback_lines = 600,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..200) |_| try testBlock(&t, "b", 10);
    try testPrompt(&t, "x");
    try t.setBlockMode(true);
    try testing.expect(s.pages.pruned_rows > 0);

    // Every row, from history to the active area, and again with the row
    // ids remembered.
    for (0..2) |_| {
        var row: ?Pin = s.pages.getTopLeft(.screen);
        while (row) |p| : (row = p.down(1)) {
            var cell = p;
            cell.x = 3;
            try testing.expectEqual(s.pages.pointFromPin(.screen, cell).?.screen, testScreenPoint(s, cell));
        }
    }
}

test "block: known block extents never change the layout" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Long blocks span several pages, so walks stop at known extents.
    try testBlock(&t, "a", 3);
    try testBlock(&t, "b", 2000);
    try testBlock(&t, "c", 4);
    try testBlock(&t, "d", 1500);
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    for (0..400) |step| {
        const delta: isize = if (step % 50 < 40) 37 else -11;
        s.scroll(.{ .delta_row = delta });
        if (step % 97 == 0) s.scroll(.{ .delta_prompt = 1 });

        try testExpectUncached(s);

        // A column change reflows rows under the known extents.
        if (step == 200) {
            try t.resize(alloc, .{ .cols = 9, .rows = 6 });
            try testExpectUncached(s);
            try t.resize(alloc, .{ .cols = 12, .rows = 6 });
        }
    }
}

/// Expect the layout to match one made without known block extents.
fn testExpectUncached(s: *Screen) !void {
    const alloc = testing.allocator;
    const cached = try testRender(alloc, s);
    defer alloc.free(cached);
    test_no_extents = true;
    defer test_no_extents = false;
    const plain = try testRender(alloc, s);
    defer alloc.free(plain);
    try testing.expectEqualStrings(plain, cached);
}

test "block: a running command's extent grows with its output" {
    try skipUnlessBigTests();
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "b", 1200);
    try testBlock(&t, "c", 2);

    var prng: std.Random.DefaultPrng = .init(0x9e0);
    const rand = prng.random();
    try testBlock(&t, "run", 0);
    try t.setBlockMode(true);
    for (0..1500) |i| {
        {
            var stream = t.vtStream();
            defer stream.deinit();
            var buf: [32]u8 = undefined;
            stream.nextSlice(try std.fmt.bufPrint(&buf, "r{d}\r\n", .{i}));
        }
        // Look at the pages next to the growing end, and far from it,
        // so that page memos say what is outside it.
        switch (rand.uintLessThan(u8, 6)) {
            0 => s.scroll(.{ .delta_row = @as(isize, rand.intRangeAtMost(i8, -40, 40)) }),
            1 => s.scroll(.{ .row = rand.uintLessThan(usize, scrollbar(s).total) }),
            2 => s.scroll(.active),
            else => {},
        }
        try testExpectUncached(s);

        const cached = scrollbar(s);
        test_no_extents = true;
        defer test_no_extents = false;
        try testing.expectEqual(scrollbar(s), cached);
    }
    s.scroll(.active);
}

test "block: remembered block extents survive output and resizes" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 8,
        .max_scrollback_bytes = 100_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    var prng: std.Random.DefaultPrng = .init(0x5407);
    const rand = prng.random();
    for (0..300) |_| try testBlock(&t, "b", rand.uintLessThan(usize, 12));
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    for (0..600) |_| {
        var stream = t.vtStream();
        defer stream.deinit();
        switch (rand.uintLessThan(u8, 12)) {
            0...4 => s.scroll(.{ .delta_row = @as(isize, rand.intRangeAtMost(i8, -20, 20)) }),
            // A prompt mark or an erase on a row of the active area,
            // with no change to the page list.
            10 => stream.nextSlice("\x1b7\x1b[3;1H\x1b]133;A\x07$ \x1b8"),
            11 => stream.nextSlice("\x1b7\x1b[3;1H\x1b[2K\x1b8"),
            5 => s.scroll(.{ .delta_prompt = if (rand.boolean()) 1 else -1 }),
            // New blocks: the page list changes, and old pages are
            // pruned and reused.
            6 => try testBlock(&t, "n", rand.uintLessThan(usize, 12)),
            7 => stream.nextSlice("y"),
            8 => try testPrompt(&t, "p"),
            else => try t.resize(alloc, .{
                .cols = if (rand.boolean()) 12 else 9,
                .rows = 8,
            }),
        }
        try testExpectUncached(s);
    }
}

test "block: a prompt mark in the active area splits a remembered block" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 20,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Every block fits in the active area.
    try testBlock(&t, "a", 4);
    try testBlock(&t, "b", 4);
    try testBlock(&t, "c", 4);
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    try testExpectUncached(s);

    // Mark a prompt in the middle of block "b" (screen row 9), then
    // remove it again.
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b7\x1b[9;1H\x1b]133;A\x07$ \x1b8");
    try testExpectUncached(s);
    stream.nextSlice("\x1b7\x1b[9;1H\x1b[2K\x1b8");
    try testExpectUncached(s);
}

test "block: known block extents and a growing window" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    try testBlock(&t, "a", 3);
    try testBlock(&t, "b", 40);
    try testPrompt(&t, "");
    try t.setBlockMode(true);

    // Read into "b" so its extent in history is known.
    s.scroll(.{ .delta_row = 20 });
    try testExpectUncached(s);

    // Growing the window pulls the end of "b" back into the active area,
    // where a program can write a prompt over it.
    try t.resize(alloc, .{ .cols = 12, .rows = 16 });
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[3;1H\x1b]133;A\x07$ \x1b]133;B\x07new\x1b[16;1H");
    }
    s.scroll(.{ .delta_row = 3 });
    try testExpectUncached(s);
}

test "block: rows a taller window takes from a known extent leave it" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    const v = &s.block;
    const cap = s.pages.pages.first.?.page().capacity.rows;

    // One block of nine pages, then the current prompt.
    try testBlock(&t, "long", 9 * cap);
    try testPrompt(&t, "");
    try t.setBlockMode(true);
    const start = rowPin(s.pages.getTopLeft(.screen));
    _ = v.recordExtent(start, s.pages.getTopLeft(.active).up(1).?, null, false);
    const k = v.extentContaining(start).?;

    // A row a page into what the taller window below takes back.
    const rows: usize = 5 + 3 * cap;
    const q = rowPin(s.pages.pin(.{ .screen = .{ .y = @intCast(s.pages.total_rows - rows + cap) } }).?);
    try testing.expect(v.extentContaining(q) == k);

    // Three pages of the block go back into the active area. The known
    // extent must stop before them even though they are in the same block.
    try t.resize(alloc, .{ .cols = 10, .rows = @intCast(rows) });
    try testing.expect(rowEql(q, s.pages.getTopLeft(.active).down(cap).?));
    try testing.expect(inActive(&s.pages, q));
    try testing.expect(v.extentContaining(q) == null);
    try testing.expect(rowEql(blockStart(v, q), start));
}

test "block: a page outside a known extent is inside it once it grows" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    const v = &s.block;
    const cap = s.pages.pages.first.?.page().capacity.rows;
    try testBlock(&t, "long", 9 * cap);
    try testPrompt(&t, "");
    try t.setBlockMode(true);

    // The extent covers the block's first page and a row of the second.
    const start = rowPin(s.pages.getTopLeft(.screen));
    _ = v.recordExtent(start, start.down(cap + 1).?, null, false);
    const k = v.extentContaining(start).?;

    // A row four pages in: its page is remembered as outside.
    const q = start.down(4 * cap).?;
    try testing.expect(v.extentContaining(q) == null);

    // Reading on to the sixth page grows the extent over it.
    _ = v.recordExtent(start, start.down(6 * cap).?, k, false);
    try testing.expect(v.extentContaining(q) == k);
}

test "block: erasing some history rows forgets known extents" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 100);
    try testPrompt(&t, "");
    try t.setBlockMode(true);
    s.scroll(.{ .delta_row = 50 });
    try testing.expect(s.block.extentContaining(pinAt(s, 5).?) != null);

    // Rows after the erased ones move up, so what is remembered about
    // which pages are inside an extent no longer holds.
    s.eraseHistory(.{ .history = .{ .y = 1 } });
    try testing.expect(s.block.following);
    for (s.block.tracked.?.extents) |k| try testing.expect(!k.valid);
    try testExpectUncached(s);
}

test "block: full reset while scrolled returns to following" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try t.setBlockMode(true);

    for (0..6) |_| try testBlock(&t, "x", 3);
    try testPrompt(&t, "");
    s.scroll(.{ .delta_row = 5 });
    try testing.expect(!s.block.following);

    // A reset forgets the prompt marks, so the screen is classic until the
    // shell prints its next prompt.
    t.fullReset();
    try testing.expect(layout(s) == null);

    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 2);
    try testPrompt(&t, "c");
    try testExpect(s,
        \\$ c
        \\---
        \\$ b
        \\b0
        \\b1
        \\---
        \\$ a
        \\a0
        \\
    );
}

test "block: layouts don't rescan a long block next to short ones" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 20,
        .rows = 20,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try t.setBlockMode(true);

    // Short blocks above and below a long one, scrolled so the long block
    // and several short ones are on screen.
    for (0..8) |_| try testBlock(&t, "o", 1);
    try testBlock(&t, "L", 5000);
    for (0..6) |_| try testBlock(&t, "n", 1);
    try testPrompt(&t, "");

    for ([_]isize{ 5, 5003, -5 }) |delta| {
        s.scroll(.{ .delta_row = delta });
        try testExpectUncached(s);

        // After one layout finds the long block again (the check above
        // cleared the known extents), unchanged layouts read about a
        // window of rows each.
        {
            var l = layout(s).?;
            while (l.next()) |_| {}
        }
        test_scan_rows = 0;
        for (0..10) |_| {
            var l = layout(s).?;
            while (l.next()) |_| {}
        }
        try testing.expect(test_scan_rows < 10 * 4 * 20);
    }
}

test "block: turning block mode off frees its tracked pins" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    const before = s.pages.tracked_pins.count();
    try t.setBlockMode(true);
    try testing.expect(s.pages.tracked_pins.count() > before);
    try t.setBlockMode(false);
    try testing.expectEqual(before, s.pages.tracked_pins.count());
}

test "block: scrolling with nothing to scroll keeps following" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    try testPrompt(&t, "b");

    try t.setBlockMode(true);
    const before = try testRender(alloc, s);
    defer alloc.free(before);
    for ([_]isize{ -1, 1, -5, 5 }) |n| {
        s.scroll(.{ .delta_row = n });
        s.scroll(.{ .delta_prompt = n });
        try testing.expect(s.viewportIsFollowing());
        const after = try testRender(alloc, s);
        defer alloc.free(after);
        try testing.expectEqualStrings(before, after);
    }
}

test "block: reset and erasing history return to following" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..6) |_| try testBlock(&t, "a", 3);
    try testPrompt(&t, "b");

    try t.setBlockMode(true);

    // Erasing history while scrolled.
    s.scroll(.{ .delta_row = 4 });
    try testing.expect(!s.viewportIsFollowing());
    t.eraseDisplay(.scrollback, false);
    try testing.expect(s.viewportIsFollowing());

    // A reset while scrolled, then new blocks.
    for (0..6) |_| try testBlock(&t, "a", 3);
    try testPrompt(&t, "b");
    s.scroll(.{ .delta_row = 4 });
    try testing.expect(!s.viewportIsFollowing());
    t.fullReset();
    try t.setBlockMode(true);
    for (0..6) |_| try testBlock(&t, "a", 3);
    try testPrompt(&t, "b");
    try testing.expect(s.viewportIsFollowing());
    s.scroll(.{ .delta_row = 1 });
    try testing.expect(!s.viewportIsFollowing());
    s.scroll(.active);
}

test "block: trimming history while scrolled keeps the oldest rows shown" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_lines = 50,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..20) |_| try testBlock(&t, "a", 3);
    try testPrompt(&t, "b");

    try t.setBlockMode(true);
    s.scroll(.top);
    try testing.expect(!s.viewportIsFollowing());

    // Enough output to trim the rows being read: pages are trimmed
    // whole, so several pages of it.
    const first = s.pages.pages.first.?;
    while (s.pages.pages.first.? == first) try testBlock(&t, "x", 500);
    try testPrompt(&t, "b");
    try testing.expect(!s.viewportIsFollowing());

    // Still at the oldest rows.
    const oldest = s.pages.getTopLeft(.screen);
    var shown = false;
    for (0..s.pages.rows) |y| {
        const p = pinAt(s, y) orelse continue;
        if (rowEql(p, oldest)) shown = true;
    }
    try testing.expect(shown);
    s.scroll(.active);
}

test "block: paging across many short blocks never skips rows" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 12,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Blocks of different sizes, so pages hold different numbers of rules.
    const sizes = [_]usize{ 1, 4, 1, 1, 6, 2, 1, 3, 1, 1, 5, 1, 2, 1, 1, 4, 1, 3, 1, 1 };
    var names: [sizes.len][2]u8 = undefined;
    for (sizes, 0..) |n, i| {
        names[i] = .{ 'a' + @as(u8, @intCast(i)), 'r' };
        try testBlock(&t, &names[i], n);
    }
    try testPrompt(&t, "x");

    try t.setBlockMode(true);
    for ([_]isize{ 1, -1 }) |dir| {
        // From the far end, a page at a time, as the page scroll binding
        // does.
        s.scroll(.{ .delta_row = dir * -100_000 });
        var seen: [sizes.len][8]bool = @splat(@splat(false));
        for (0..40) |_| {
            const text = try testRender(alloc, s);
            defer alloc.free(text);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len < 3 or line[1] != 'r') continue;
                const b = line[0] - 'a';
                const i = std.fmt.parseInt(usize, line[2..], 10) catch continue;
                seen[b][i] = true;
            }
            s.scroll(.{ .delta_row = dir * @as(isize, @intCast(pageScrollRows(s, dir > 0).?)) });
        }
        for (sizes, 0..) |n, b| for (0..n) |i| {
            if (!seen[b][i]) {
                std.debug.print("dir {} row {c}r{} never shown\n", .{ dir, 'a' + @as(u8, @intCast(b)), i });
                return error.TestUnexpectedResult;
            }
        };
        s.scroll(.active);
    }
}

test "block: a right prompt on a prompt's second line doesn't start a block" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    {
        // Two prompt lines, with a right prompt on the second.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07~/dir\r\n\x1b]133;P;k=c\x07> ");
        stream.nextSlice("\x1b[s\x1b[10G\x1b]133;P;k=r\x07RP\x1b[u\x1b]133;B\x07");
    }
    try t.setBlockMode(true);
    try testExpect(s, "~/dir\n>        RP\n---\n$ a\na0\n~\n~\n~\n");
}

test "block: block mode tracks three pins until a long block is found" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..5) |_| try testBlock(&t, "a", 2);
    try testPrompt(&t, "b");

    // The scroll anchor and the two ends of a drag.
    const before = s.pages.tracked_pins.count();
    try t.setBlockMode(true);
    try testing.expectEqual(before + 3, s.pages.tracked_pins.count());

    // Short blocks are scanned again rather than remembered.
    s.scroll(.{ .delta_row = 3 });
    {
        const text = try testRender(alloc, s);
        defer alloc.free(text);
    }
    try testing.expectEqual(before + 3, s.pages.tracked_pins.count());

    // A long block is remembered: two more pins, freed when it's dropped.
    // (Long enough that the start isn't found by the first scan of the
    // row's page, see `bounds`.)
    try testBlock(&t, "long", 300);
    try testPrompt(&t, "c");
    const in_long = s.pages.pin(.{ .screen = .{ .y = 250 } }).?;
    _ = blockStart(&s.block, in_long);
    try testing.expectEqual(before + 5, s.pages.tracked_pins.count());
    try t.setBlockMode(false);
    try testing.expectEqual(before, s.pages.tracked_pins.count());
}

test "block: compression takes a long block's far ends while its middle is shown" {
    // Inside a long block, its ends come from its known extent, so their
    // pages aren't read and compression takes them like any other page.
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    const s = t.screens.active;
    // Short blocks first: compression always keeps the first page.
    for (0..600) |_| try testBlock(&t, "s", 2);
    const first = s.cursor.page_pin.*; // the long block's prompt row
    try testBlock(&t, "a", 6000);
    // And after: every layout reads the newest history block.
    for (0..600) |_| try testBlock(&t, "s", 2);
    try testPrompt(&t, "");
    try t.setBlockMode(true);

    // The long block's prompt row, its last row and the window's top, in
    // the middle of the block, are on three different pages.
    const last = first.down(6000).?;
    const middle = first.down(3000).?;
    try testing.expect(first.node != middle.node and last.node != middle.node);
    try testing.expect(first.node.next != middle.node and middle.node.next != last.node);
    s.scroll(.{ .pin = middle });
    for (0..2) |_| _ = TestCost.frame(s);

    if (t.compress(.full) == .unsupported) return;
    try testing.expect(first.node.data == .compressed);
    try testing.expect(last.node.data == .compressed);
    const n = testCompressedPages(s);
    _ = TestCost.frame(s);
    try testing.expectEqual(n, testCompressedPages(s));
}

/// The number of compressed pages of `s`.
fn testCompressedPages(s: *Screen) usize {
    var n: usize = 0;
    var node = s.pages.pages.first;
    while (node) |nd| : (node = nd.next) n += @intFromBool(nd.data == .compressed);
    return n;
}

test "block: scrolling and the scrollbar work with compression" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..4) |_| try testBlock(&t, "a", 3000);
    try testPrompt(&t, "");

    try t.setBlockMode(true);

    // A block mode scroll is activity, so pages that left the window
    // get compressed again later, as for the classic viewport.
    const before = s.pages.page_compression.activity_serial;
    s.scroll(.{ .delta_row = 6000 });
    try testing.expect(s.pages.page_compression.activity_serial != before);

    // Reading the scrollbar after compressing restores no page.
    _ = s.scrollbar();
    if (t.compress(.full) == .unsupported) return;
    var compressed: usize = 0;
    var node = s.pages.pages.first;
    while (node) |n| : (node = n.next) compressed += @intFromBool(n.data == .compressed);
    try testing.expect(compressed > 0);
    _ = s.scrollbar();
    var after: usize = 0;
    node = s.pages.pages.first;
    while (node) |n| : (node = n.next) after += @intFromBool(n.data == .compressed);
    try testing.expectEqual(compressed, after);
    s.scroll(.active);
}

test "block: shown text is the rows on screen in printed order" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 1);
    try testPrompt(&t, "c");

    try t.setBlockMode(true);
    try testExpect(s, "$ c\n---\n$ b\nb0\n---\n$ a\n");
    const window: [2]point.Coordinate = .{ .{}, .{ .x = 9, .y = 5 } };
    const all = (try shownText(s, alloc, window[0], window[1], false)).?;
    defer alloc.free(all.text);
    try testing.expectEqualStrings("$ a\n$ b\nb0\n$ c", all.text);

    // Part of the window: from column 1 of "$ c" to column 1 of "b0". Its
    // first and last cells are where on the window the text was read.
    const part = (try shownText(s, alloc, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 3 }, false)).?;
    defer alloc.free(part.text);
    try testing.expectEqualStrings("$ b\nb0\n c", part.text);
    try testing.expectEqual(point.Coordinate{ .x = 1, .y = 0 }, part.first);
    try testing.expectEqual(point.Coordinate{ .x = 1, .y = 3 }, part.last);

    // A rectangle: columns 0 to 1 of the same rows, from its top-left
    // corner to its bottom-right one.
    const rect = (try shownText(s, alloc, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 3 }, true)).?;
    defer alloc.free(rect.text);
    try testing.expectEqualStrings("$ \nb0\n$ ", rect.text);
    try testing.expectEqual(point.Coordinate{ .x = 0, .y = 0 }, rect.first);
    try testing.expectEqual(point.Coordinate{ .x = 1, .y = 3 }, rect.last);

    try t.setBlockMode(false);
    try testing.expect(try shownText(s, alloc, window[0], window[1], false) == null);
}

test "block: every scroll step shows something new" {
    const alloc = testing.allocator;
    // Current blocks around the window's height, with and without history.
    for ([_]usize{ 0, 1 }) |history| for ([_]usize{ 3, 4, 5, 6 }) |out| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
        defer t.deinit(alloc);
        const s = t.screens.active;
        for (0..history) |_| try testBlock(&t, "h", 3);
        try testBlock(&t, "c", out);
        try t.setBlockMode(true);

        // Nothing to scroll without history when the block fits the window.
        const bar = s.scrollbar();
        if (history == 0 and out + 2 <= 5) {
            testing.expectEqual(bar.len, bar.total) catch |err| {
                const text = try testRender(alloc, s);
                defer alloc.free(text);
                std.debug.print("out {} bar {}\n{s}\n", .{ out, bar, text });
                return err;
            };
        }

        // Each step down either shows different rows or stays following.
        var prev = try testRender(alloc, s);
        defer alloc.free(prev);
        for (0..12) |_| {
            const was_following = s.viewportIsFollowing();
            s.scroll(.{ .delta_row = 1 });
            const now = try testRender(alloc, s);
            if (std.mem.eql(u8, prev, now) and was_following and !s.viewportIsFollowing()) {
                std.debug.print("history {} out {}: a step left following and showed the same rows\n{s}\n", .{ history, out, now });
                alloc.free(now);
                return error.TestUnexpectedResult;
            }
            alloc.free(prev);
            prev = now;
        }
    };
}

test "block: clamping to a block stops at its first and last cells" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 2);
    try testBlock(&t, "b", 2);
    try testBlock(&t, "c", 2);
    try testPrompt(&t, "");
    try t.setBlockMode(true);

    const pin = struct {
        fn f(sc: *Screen, y: u32, x: u16) Pin {
            return sc.pages.pin(.{ .screen = .{ .x = x, .y = y } }).?;
        }
    }.f;
    // Block b is rows 3 to 5.
    const v = &s.block;
    const b = shownBlock(s, pin(s, 4, 1));
    try testing.expect(clampToRows(v, b, pin(s, 5, 2), false).eql(pin(s, 5, 2)));
    try testing.expect(clampToRows(v, b, pin(s, 0, 3), false).eql(pin(s, 3, 0)));
    try testing.expect(clampToRows(v, b, pin(s, 8, 3), false).eql(pin(s, 5, 9)));

    // A rectangle keeps its column.
    try testing.expect(clampToRows(v, b, pin(s, 0, 3), true).eql(pin(s, 3, 3)));
    try testing.expect(clampToRows(v, b, pin(s, 8, 3), true).eql(pin(s, 5, 3)));

    // The current block's free rows aren't shown: it ends at the prompt.
    const c = shownBlock(s, pin(s, 9, 0));
    try testing.expect(clampToRows(v, c, pin(s, 9, 4), false).eql(pin(s, 9, 4)));
    try testing.expect(c[1].eql(pin(s, 9, 0)));
}

test "block: keyboard selection stops at the block's last shown row" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 2);
    try testBlock(&t, "b", 2);
    {
        // A running command taller than the window moves the cursor up and
        // erases the rows below it: they are free rows.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07c\r\n\x1b]133;C\x07");
        for (0..12) |_| stream.nextSlice("c\r\n");
        stream.nextSlice("\x1b[4A\x1b[J");
    }
    try t.setBlockMode(true);
    const end = rowPin(s.cursor.page_pin.*);

    // A page down stops in the block, not in a free row, where
    // `Selection.adjust` alone would go: at its last row with text, as a
    // page down past the screen's end does (the cursor's row is empty).
    const start = end.up(6).?;
    try s.select(.init(start, start, false));
    const sel = &s.selection.?;
    var plain: Selection = .init(sel.start(), sel.end(), sel.rectangle);
    plain.adjust(s, .page_down);
    try testing.expect(s.block.printedBefore(end, plain.end()));
    adjustSelection(s, sel, .page_down);
    try testing.expect(rowEql(sel.end(), end.up(1).?));

    // Select All is across blocks already and moves freely.
    try s.select(s.selectAll().?);
    const all = &s.selection.?;
    adjustSelection(s, all, .left);
    try testing.expect(!testSameBlock(s, all.start(), all.end()));
}

test "block: keyboard selection keeps a rectangle's column at the screen's edges" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 2);
    try testPrompt(&t, "b");
    try t.setBlockMode(true);

    // At the screen's first row (the oldest block's prompt) and its last
    // row with text (the current prompt), `Selection.adjust` moves to the
    // start or end of the row. Up and down keep a rectangle's column there
    // too, as at every block's edge. Home still goes to column 0, as it
    // does without block mode.
    const at = struct {
        fn f(p: Pin, x: u16) Pin {
            var q = p;
            q.x = x;
            return q;
        }
    }.f;
    const top = s.pages.getTopLeft(.screen);
    const a0 = top.down(1).?;
    const prompt = rowPin(s.cursor.page_pin.*);
    const Case = struct {
        from: Pin,
        to: Pin,
        adjustment: Selection.Adjustment,
        rectangle: bool = true,
        x: u16,
    };
    for ([_]Case{
        .{ .from = at(a0, 2), .to = at(top, 5), .adjustment = .up, .x = 5 },
        .{ .from = at(a0, 2), .to = at(top, 5), .adjustment = .page_up, .x = 5 },
        .{ .from = at(prompt, 0), .to = at(prompt, 1), .adjustment = .down, .x = 1 },
        .{ .from = at(prompt, 0), .to = at(prompt, 1), .adjustment = .page_down, .x = 1 },
        .{ .from = at(a0, 2), .to = at(a0, 5), .adjustment = .home, .x = 0 },
        .{ .from = at(a0, 2), .to = at(top, 5), .adjustment = .up, .rectangle = false, .x = 0 },
    }) |c| {
        try s.select(.init(c.from, c.to, c.rectangle));
        const sel = &s.selection.?;
        adjustSelection(s, sel, c.adjustment);
        try testing.expectEqual(c.x, sel.end().x);
        try testing.expect(testSameBlock(s, sel.start(), sel.end()));
    }
}

test "block: a long scroll stops at the end like single steps" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..3) |_| try testBlock(&t, "h", 2);
    try testBlock(&t, "c", 8);
    try t.setBlockMode(true);

    // Into history, then one long jump past the end. Reading the position
    // clamps it to a full window, so the screen is the same either way;
    // the stored position must be the end too.
    s.scroll(.{ .delta_row = 3 });
    try testing.expect(!s.viewportIsFollowing());
    s.scroll(.{ .delta_row = 1000 });
    const jumped = s.block.anchor().?;
    const jumped_text = try testRender(alloc, s);
    defer alloc.free(jumped_text);

    // The same with single steps from following.
    s.scroll(.active);
    for (0..200) |_| s.scroll(.{ .delta_row = 1 });
    try testing.expect(rowEql(s.block.anchor().?, jumped));
    const stepped_text = try testRender(alloc, s);
    defer alloc.free(stepped_text);
    try testing.expectEqualStrings(stepped_text, jumped_text);
}

test "block: a resize without scrollback that erases the scrolled row follows again" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // Three blocks and a prompt fill the screen. Block mode adds rules, so
    // it scrolls: down to the oldest block, at the top of the screen.
    try testBlock(&t, "a", 2);
    try testBlock(&t, "b", 2);
    try testBlock(&t, "d", 2);
    try testPrompt(&t, "c");
    try t.setBlockMode(true);
    s.scroll(.{ .delta_row = 20 });
    try testing.expect(!s.viewportIsFollowing());

    // Shrinking pushes the top rows out of the screen, and without
    // scrollback they are erased.
    try t.resize(alloc, .{ .cols = 10, .rows = 4 });
    try testing.expect(s.viewportIsFollowing());
}

test "block: widening that joins a prompt onto an older block's row keeps them apart" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A long block whose output wraps one character onto a row where the
    // next prompt starts (a prompt mark that doesn't start a new line):
    //   "0123456789"  (wrapped, the long block's last full row)
    //   "X$ c"        (the prompt starts at column 1)
    try testBlock(&t, "long", 300);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("0123456789X\x1b]133;P\x07$ \x1b]133;B\x07c\r\n\x1b]133;C\x07");
    }
    for (0..3) |_| try testBlock(&t, "h", 2);
    try testPrompt(&t, "d");
    try t.setBlockMode(true);

    // The long block is remembered.
    const last_y: u32 = 1 + 300;
    const last = s.pages.pin(.{ .screen = .{ .y = last_y } }).?;
    try testing.expectEqual(.none, last.rowAndCell().row.semantic_prompt);
    const long_start = blockStart(&s.block, last);
    try testing.expectEqual(0, s.pages.pointFromPin(.screen, long_start).?.screen.y);

    // Widening joins the two rows; the joined row starts a prompt, so it
    // starts its own block.
    try t.resize(alloc, .{ .cols = 20, .rows = 6 });
    const joined = blk: {
        var y: u32 = 0;
        while (true) : (y += 1) {
            const p = s.pages.pin(.{ .screen = .{ .y = y } }) orelse return error.TestUnexpectedResult;
            const cell = p.rowAndCell();
            if (y > 0 and cell.row.semantic_prompt == .prompt) break :blk p;
        }
    };
    try testing.expect(rowEql(blockStart(&s.block, joined), joined));

    // Far enough from the joined row that the end comes from the known
    // extent, not a quick scan.
    const inside = s.pages.pin(.{ .screen = .{ .y = 50 } }).?;
    try testing.expect(!testSameBlock(s, inside, joined));
    const end = blockEnd(&s.block, inside, s.pages.getBottomRight(.screen).?);
    try testing.expect(rowEql(end, joined.up(1).?));
}

test "block: shown text keeps a line wrapped across pages whole" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A line of 15 characters wrapped from the last row of a page onto
    // the first row of the next.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07x\r\n\x1b]133;C\x07");
        while (true) {
            const p = s.cursor.page_pin.*;
            if (p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        stream.nextSlice("0123456789abcde\r\n");
    }
    try testPrompt(&t, "c");
    try t.setBlockMode(true);

    // The line is at the end of the only block of history: the oldest end.
    s.scroll(.top);
    const shown = (try shownText(s, alloc, .{}, .{ .x = 9, .y = 5 }, false)).?;
    defer alloc.free(shown.text);
    try testing.expect(std.mem.indexOf(u8, shown.text, "0123456789abcde") != null);
}

test "block: the shown part of a selection is found in display order" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 1);
    try testPrompt(&t, "c");
    try t.setBlockMode(true);
    try testExpect(s, "$ c\n---\n$ b\nb0\n---\n$ a\n");

    // Select All: from the first shown cell to the last.
    const all: Selection = .init(
        s.pages.getTopLeft(.screen),
        s.pages.getBottomRight(.screen).?,
        false,
    );
    const ends = shownSelection(s, all).?;
    try testing.expectEqual(point.Coordinate{ .x = 0, .y = 0 }, ends[0]);
    try testing.expectEqual(point.Coordinate{ .x = 9, .y = 5 }, ends[1]);

    // b0 to "$ c" in printed order: rows 3 and 0 on screen.
    var b0 = pinAt(s, 3).?;
    b0.x = 1;
    var c = pinAt(s, 0).?;
    c.x = 2;
    const ends2 = shownSelection(s, .init(b0, c, false)).?;
    try testing.expectEqual(point.Coordinate{ .x = 0, .y = 0 }, ends2[0]);
    try testing.expectEqual(point.Coordinate{ .x = 9, .y = 3 }, ends2[1]);

    // Neither end shown: a tall block's middle rows.
    var t2: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t2.deinit(alloc);
    const s2 = t2.screens.active;
    try testBlock(&t2, "t", 10);
    try testPrompt(&t2, "p");
    try t2.setBlockMode(true);
    s2.scroll(.{ .delta_row = 3 });
    try testExpect(s2, "$ p\n---\nt2\nt3\nt4\n");
    const t_first = s2.pages.pin(.{ .screen = .{ .y = 0 } }).?;
    const t_last = s2.pages.pin(.{ .screen = .{ .x = 1, .y = 10 } }).?;
    const ends3 = shownSelection(s2, .init(t_first, t_last, false)).?;
    try testing.expectEqual(point.Coordinate{ .x = 0, .y = 2 }, ends3[0]);
    try testing.expectEqual(point.Coordinate{ .x = 9, .y = 4 }, ends3[1]);
}

test "block: a tall current block still lets scrolling reach the oldest history row" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "b", 10);
    try t.setBlockMode(true);

    s.scroll(.{ .delta_row = 100 });
    const text = try testRender(alloc, s);
    defer alloc.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "a2") != null);
}

test "block: scrolling step by step shows every history row" {
    const alloc = testing.allocator;
    for ([_]usize{ 0, 1, 2, 3, 4, 6 }) |hist| for ([_]usize{ 1, 3, 10 }) |cur| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
        defer t.deinit(alloc);
        const s = t.screens.active;
        try testBlock(&t, "a", hist);
        try testBlock(&t, "b", cur);
        try t.setBlockMode(true);

        // Every row of block a: its prompt and its output.
        var seen: [8]bool = @splat(false);
        const steps = 60;
        for (0..2 * steps) |i| {
            const down = i < steps;
            s.scroll(.{ .delta_row = if (down) 1 else -1 });
            const text = try testRender(alloc, s);
            defer alloc.free(text);
            if (std.mem.indexOf(u8, text, "$ a") != null) seen[7] = true;
            for (0..hist) |n| {
                var buf: [8]u8 = undefined;
                const row = try std.fmt.bufPrint(&buf, "a{d}\n", .{n});
                if (std.mem.indexOf(u8, text, row) != null) seen[n] = true;
            }
        }
        for (seen[0..hist], 0..) |ok, n| if (!ok) {
            std.debug.print("hist {} cur {}: a{} never shown\n", .{ hist, cur, n });
            return error.TestUnexpectedResult;
        };
        if (!seen[7]) {
            std.debug.print("hist {} cur {}: $ a never shown\n", .{ hist, cur });
            return error.TestUnexpectedResult;
        }
    };
}

test "block: without scrollback only the active area is shown" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = 0,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..2) |_| try testBlock(&t, "h", 1);
    try testPrompt(&t, "c");
    try t.setBlockMode(true);

    // Clearing at a prompt (Ctrl+L) scrolls the rows up instead of erasing
    // them. They stay in the active area's page, hidden as the classic view
    // hides them.
    try s.scrollClear();
    for (0..2) |_| try testBlock(&t, "n", 1);
    try testPrompt(&t, "d");
    const active_top = s.pages.getTopLeft(.active);
    try testing.expect(s.pages.getTopLeft(.screen).y < active_top.y);

    // No scroll position shows them, and the oldest one shows the active
    // area's first row.
    s.scroll(.top);
    var shown_top = false;
    for (0..12) |_| {
        var l = layout(s).?;
        while (l.next()) |r| switch (r) {
            .content => |p| {
                try testing.expect(inActive(&s.pages, p));
                if (rowEql(p, active_top)) shown_top = true;
            },
            .rule, .blank => {},
        };
        s.scroll(.{ .delta_row = -1 });
    }
    try testing.expect(shown_top);
}

test "block: a compressed long block's start is found without restoring it" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 80,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "long", 20_000);
    try testBlock(&t, "c", 3);
    try testPrompt(&t, "x");
    try t.setBlockMode(true);
    if (t.compress(.full) == .unsupported) return error.SkipZigTest;

    const compressed = struct {
        fn count(pl: *const PageList) usize {
            var n: usize = 0;
            var node = pl.pages.first;
            while (node) |nd| : (node = nd.next) n += @intFromBool(nd.data == .compressed);
            return n;
        }
    }.count;
    const before = compressed(&s.pages);
    try testing.expect(before > 20);

    // The oldest end shows the end of the long block: finding where it
    // starts reads back through every page of it. Only the pages shown
    // and the one with its prompt are restored.
    s.block.reset();
    s.scroll(.top);
    var l = layout(s).?;
    while (l.nextRun()) |_| {}
    _ = scrollbar(s);
    try testing.expect(before - compressed(&s.pages) <= 4);

    // Moving an image to a visible row from an anchor in compressed
    // history uses page headers only, regardless of the distance.
    const anchor = s.pages.pin(.{ .screen = .{ .y = 10_000 } }).?;
    try testing.expect(anchor.node.data == .compressed);
    const visible = s.pages.pin(.{ .screen = .{ .y = 20_004 } }).?;
    const viewport = s.viewportPoint(visible).?;
    const compressed_before_image = compressed(&s.pages);
    try testing.expectEqual(@as(?i64, viewport.y), imageTopRow(s, anchor, 10_004, 1));
    try testing.expectEqual(compressed_before_image, compressed(&s.pages));
}

test "block: image position agrees with a row-by-row oracle" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 300,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    for (0..80) |_| try testBlock(&t, "b", rand.uintLessThan(usize, 40));
    try testPrompt(&t, "");
    try testing.expect(s.pages.pages.first.?.next.?.next != null);
    try t.setBlockMode(true);

    for (0..70) |_| {
        s.scroll(.{ .row = rand.uintLessThan(usize, s.pages.total_rows) });
        var rows: [5]?Pin = undefined;
        for (&rows, 0..) |*row, y| row.* = pinAt(s, y);
        for (rows) |shown| {
            const nearby = shown orelse continue;
            for ([_]i32{ -33, -5, -1, 0, 1, 5, 33 }) |shift| {
                const anchor = (if (shift < 0) nearby.up(@abs(shift)) else nearby.down(@abs(shift))) orelse continue;
                const anchor_y = s.pages.pointFromPin(.screen, anchor).?.screen.y;
                // Find the two prompt boundaries the slow way, without
                // using the index or the layout's remembered extents.
                var first = anchor;
                for (0..anchor_y) |_| {
                    if (isPrompt(first)) break;
                    first = first.up(1).?;
                }
                var last = anchor;
                for (anchor_y + 1..s.pages.total_rows) |_| {
                    const next = last.down(1).?;
                    if (isPrompt(next)) break;
                    last = next;
                }
                for ([_]i32{ -7, 0, 3 }) |offset| for ([_]u32{ 0, 1, 8, 73 }) |height| {
                    const image_top = @as(i64, anchor_y) + offset;
                    const expected: ?i64 = for (rows, 0..) |row, y| {
                        const p = row orelse continue;
                        if (p.before(first) or last.before(p)) continue;
                        const printed = s.pages.pointFromPin(.screen, p).?.screen.y;
                        if (printed >= image_top and printed < image_top + height) {
                            break @as(i64, @intCast(y)) - (@as(i64, printed) - image_top);
                        }
                    } else null;
                    try testing.expectEqual(expected, imageTopRow(s, anchor, offset, height));
                };
            }
        }
    }
}

test "block: narrowing the window renumbers rows under known extents" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 120,
        .rows = 10,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    const s = t.screens.active;

    // Two long blocks of lines that wrap once the window is narrower.
    var stream = t.vtStream();
    defer stream.deinit();
    const line_a: [100]u8 = @splat('a');
    const line_b: [100]u8 = @splat('b');
    stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07b0\r\n\x1b]133;C\x07");
    for (0..1500) |_| {
        stream.nextSlice(&line_a);
        stream.nextSlice("\r\n");
    }
    stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07b1\r\n\x1b]133;C\x07");
    for (0..1500) |_| {
        stream.nextSlice(&line_b);
        stream.nextSlice("\r\n");
    }
    stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07b2\r\n\x1b]133;C\x07cur");

    // Remember both blocks' extents and their rows' ids.
    s.scroll(.{ .delta_row = 10 });
    _ = layout(s).?;
    s.scroll(.top);
    _ = layout(s).?;
    _ = scrollbar(s);

    // Narrower: every line wraps into four rows, so rows get new numbers.
    try t.resize(alloc, .{ .cols = 30, .rows = 10 });

    // A row of the first block is still found in the first block.
    const in_b0 = s.pages.pin(.{ .screen = .{ .y = 2200 } }).?;
    try testing.expect(testSameBlock(s, in_b0, s.pages.pin(.{ .screen = .{ .y = 1 } }).?));
    s.scroll(.{ .pin = in_b0 });
    _ = layout(s).?.scrollbar();
}

test "block: a release keeps Select All" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    try testBlock(&t, "a", 1);
    try testPrompt(&t, "b");
    const s = t.screens.active;
    try s.select(s.selectAll());
    const all = s.selection.?;
    try testing.expect(!s.block.endDrag());
    try testing.expect(s.selection.?.eql(all));
}

test "block: a page up inside a tall current block moves a window" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try testBlock(&t, "a", 3);
    try testBlock(&t, "tall", 40);
    try t.setBlockMode(true);

    // Following shows the tall block's newest rows, the whole window
    // scrolling with it. A page up shows the window of rows above.
    const top = pinAt(s, 0).?;
    s.scroll(.{ .delta_row = -10 });
    const up = pinAt(s, 0).?;
    try testing.expectEqual(@as(usize, 10), rowsBetween(up, top));
}

test "block: a longer scroll never moves less than a shorter one" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..20) |_| try testBlock(&t, "b", 3);
    // A prompt six rows tall stays at the top of the window, leaving
    // fewer content rows below it than a scroll of half the window.
    try testPrompt(&t, "1\r\n2\r\n3\r\n4\r\n5");
    try t.setBlockMode(true);

    var last: usize = 0;
    for (1..11) |n| {
        s.scroll(.{ .active = {} });
        s.scroll(.{ .delta_row = 1 });
        const from = scrollbar(s).offset;
        s.scroll(.{ .delta_row = @intCast(n) });
        const moved = scrollbar(s).offset - from;
        try testing.expect(moved >= last);
        last = moved;
    }
}

test "block: a far scrollbar jump costs the rows it moves" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..20_000) |_| try testBlock(&t, "b", 4);
    try testPrompt(&t, "p");
    try t.setBlockMode(true);

    // In the middle of the history, a jump of ten windows walks about ten
    // windows of pages, not the half of the history to either end.
    const total = scrollbar(s).total;
    s.scroll(.{ .row = total / 2 });
    _ = scrollbar(s);
    TestCost.reset();
    s.scroll(.{ .row = total / 2 + 100 });
    try testing.expect(TestCost.now().links < 10);
    try testing.expectEqual(total / 2 + 100, scrollbar(s).offset);
}

test "block: a rectangle moved left or right out of its block stays" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try testBlock(&t, "a", 1);
    try testBlock(&t, "b", 1);
    try t.setBlockMode(true);
    const s = t.screens.active;

    // Column 0 of block b's first row, then the last cell of "a0": a move
    // out of the block would take the column of a cell in the other.
    for ([_]struct { x: u16, y: u32, adj: Selection.Adjustment }{
        .{ .x = 0, .y = 2, .adj = .left },
        .{ .x = 1, .y = 1, .adj = .right },
    }) |c| {
        const p = s.pages.pin(.{ .screen = .{ .x = c.x, .y = c.y } }).?;
        var sel: Selection = .init(p, p, true);
        adjustSelection(s, &sel, c.adj);
        try testing.expect(sel.end().eql(p));
    }
}

test "block: a prompt with a command ended on its row is pinned" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    for (0..3) |_| try testBlock(&t, "a", 2);
    {
        // A shell that reports the end of the command after the prompt.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;D\x07");
    }
    try t.setBlockMode(true);
    const s = t.screens.active;
    try testing.expect(t.cursorIsAtPrompt());
    s.scroll(.{ .delta_row = 1 });
    try testing.expect(layout(s).?.regionStart() > 0);
}

test "block: the end of a block is the row before the next prompt" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    var prng: std.Random.DefaultPrng = .init(0x3d);
    const rand = prng.random();
    for (0..200) |_| try testBlock(&t, "b", rand.uintLessThan(usize, 90));
    try testPrompt(&t, "p");
    try t.setBlockMode(true);

    const bottom = rowPin(s.pages.getBottomRight(.screen).?);
    for (0..400) |_| {
        const y = rand.uintLessThan(u32, @intCast(s.pages.total_rows));
        const p = s.pages.pin(.{ .screen = .{ .y = y } }).?;
        // A limit at or below `p`: the bottom, or a few rows down.
        const limit = if (rand.boolean()) bottom else p.down(rand.uintLessThan(usize, 40)) orelse bottom;

        // Row by row.
        var want = rowPin(p);
        while (!rowEql(want, limit)) {
            const next = want.down(1).?;
            if (next.rowAndCell().row.semantic_prompt == .prompt) break;
            want = next;
        }
        try testing.expect(rowEql(blockEnd(&s.block, p, limit), want));
    }
}

test "block: compression keeps the pages the layout reads" {
    const alloc = testing.allocator;

    // Wide rows make small pages, so blocks start and end on many page
    // boundaries. At each depth: compress everything not kept, scroll one
    // row, and lay out. A page that had to be restored must be one the
    // window shows now: anything else the layout reads was kept.
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 600, .rows = 8, .max_scrollback_bytes = 50 * 1024 * 1024 });
    defer t.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..400) |i| {
            var buf: [64]u8 = undefined;
            stream.nextSlice(try std.fmt.bufPrint(&buf, "\x1b]133;A\x07$ c{d}\r\n\x1b]133;C\x07", .{i}));
            for (0..i % 5) |_| stream.nextSlice("o\r\n");
        }
        stream.nextSlice("\x1b]133;A\x07$ ");
    }
    try t.setBlockMode(true);
    const s = t.screens.active;
    try testing.expect(s.pages.pages.first != s.pages.pages.last);
    try testCompressThenScroll(alloc, &t, 37);
}

test "block: compression keeps the newest history block's first page" {
    const alloc = testing.allocator;

    // One-row blocks until the cursor is on the last row of its page, then
    // a block one row taller than the window there: it starts on that page
    // and goes on in the next, and with the prompt after it, its first row
    // is in history. The current block is pinned, and every layout reads
    // that block's first row, also when the window shows none of it.
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 600, .rows = 8, .max_scrollback_bytes = 50 * 1024 * 1024 });
    defer t.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..300) |_| stream.nextSlice("\x1b]133;A\x07$\r\n");
        const s = t.screens.active;
        for (0..100_000) |_| {
            const p = s.cursor.page_pin.*;
            if (p.y == p.node.page().capacity.rows - 1) break;
            stream.nextSlice("\x1b]133;A\x07$\r\n");
        } else return error.TestUnexpectedResult;
        stream.nextSlice("\x1b]133;A\x07$ long\r\n\x1b]133;C\x07");
        for (0..7) |_| stream.nextSlice("o\r\n");
        stream.nextSlice("\x1b]133;A\x07$ ");
    }
    try t.setBlockMode(true);
    try testCompressThenScroll(alloc, &t, 3);
}

/// At scroll depths `step` rows apart: compress everything not kept, scroll
/// one row, and lay out. A page that had to be restored must be one the
/// window shows now: anything else the layout reads was kept.
fn testCompressThenScroll(alloc: Allocator, t: *Terminal, step: usize) !void {
    const s = t.screens.active;
    var depth: usize = 0;
    while (depth < 600) : (depth += step) {
        s.scroll(.{ .active = {} });
        s.scroll(.{ .delta_row = @intCast(depth) });
        _ = layout(s);
        _ = t.compress(.full);
        var compressed: std.ArrayList(*PageList.List.Node) = .empty;
        defer compressed.deinit(alloc);
        var it = s.pages.pages.first;
        while (it) |n| : (it = n.next) if (n.data == .compressed) try compressed.append(alloc, n);

        s.scroll(.{ .delta_row = 1 });
        var l = layout(s).?;
        var shown: std.ArrayList(*PageList.List.Node) = .empty;
        defer shown.deinit(alloc);
        while (l.next()) |r| switch (r) {
            .content => |p| try shown.append(alloc, p.node),
            .rule, .blank => {},
        };
        for (compressed.items) |n| {
            if (n.data == .compressed) continue;
            try testing.expect(std.mem.indexOfScalar(*PageList.List.Node, shown.items, n) != null);
        }
    }
}

test "block: resizing with block mode off touches no block state" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try testBlock(&t, "a", 3);
    const s = t.screens.active;

    const before = s.block;
    try t.resize(alloc, .{ .cols = 10, .rows = 9 });
    try testing.expectEqualDeep(before, s.block);
    try testing.expect(!s.pages.row_indexed);
}

test "block: word and line selection stop at a block start" {
    const alloc = testing.allocator;

    // Output that ends without a newline and fills its row wraps, and the
    // next prompt overwrites the wrapped row (zsh's PROMPT_SP does this):
    // the prompt row continues the output's row.
    const text = "\x1b]133;A\x07$ old\r\n\x1b]133;C\x07AAAAAAAAAAB\r\x1b]133;A\x07BBBB";
    for ([_]bool{ true, false }) |on| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
        defer t.deinit(alloc);
        {
            var stream = t.vtStream();
            defer stream.deinit();
            stream.nextSlice(text);
        }
        try t.setBlockMode(on);
        const s = t.screens.active;
        const out_row = s.pages.pin(.{ .screen = .{ .x = 3, .y = 1 } }).?;
        const prompt_row = s.pages.pin(.{ .screen = .{ .x = 1, .y = 2 } }).?;
        try testing.expect(out_row.rowAndCell().row.wrap);

        // From either side, down and up, word and line: in block mode the
        // selection ends at the block's edge; without it, as Ghostty does.
        const sels = [_]Selection{
            s.selectWord(out_row, &.{' '}).?,
            s.selectWord(prompt_row, &.{' '}).?,
            s.selectLine(.{ .pin = out_row, .semantic_prompt_boundary = false }).?,
            s.selectLine(.{ .pin = prompt_row, .semantic_prompt_boundary = false }).?,
        };
        for (sels) |sel| {
            const one_row = sel.start().y == sel.end().y and sel.start().node == sel.end().node;
            try testing.expectEqual(on, one_row);
        }
    }
}

test "block: keyboard selection moves as Ghostty's within the block" {
    const alloc = testing.allocator;

    // Block a, with a blank row before block b. Every move from every cell
    // of block a, in block mode, ends where Ghostty's own move ends on a
    // screen holding only block a. (Page moves go by the window's height,
    // so they are left out.)
    const block_a = "\x1b]133;A\x07$ a\r\n\x1b]133;C\x07hi  x\r\n\r\n";
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    var alone: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer alone.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice(block_a ++ "\x1b]133;A\x07$ b\r\n\x1b]133;C\x07b0\r\n\x1b]133;A\x07$ ");
        var stream2 = alone.vtStream();
        defer stream2.deinit();
        stream2.nextSlice(block_a);
    }
    try t.setBlockMode(true);
    const s = t.screens.active;
    const a = alone.screens.active;
    const adjustments = [_]Selection.Adjustment{ .up, .down, .left, .right, .home, .end, .beginning_of_line, .end_of_line };
    for (0..3) |y| for (0..10) |x| for (adjustments) |adj| {
        const p = s.pages.pin(.{ .screen = .{ .x = @intCast(x), .y = @intCast(y) } }).?;
        try s.select(.init(p, p, false));
        adjustSelection(s, &s.selection.?, adj);
        const got = s.pages.pointFromPin(.screen, s.selection.?.end()).?.screen;

        const q = a.pages.pin(.{ .screen = .{ .x = @intCast(x), .y = @intCast(y) } }).?;
        var want_sel: Selection = .init(q, q, false);
        want_sel.adjust(a, adj);
        const want = a.pages.pointFromPin(.screen, want_sel.end()).?.screen;
        testing.expectEqual(want, got) catch |err| {
            std.debug.print("from ({},{}) {t}\n", .{ x, y, adj });
            return err;
        };
    };
}

test "block: compression: a known extent is used before restoring a page" {
    const alloc = testing.allocator;

    // A long block, recorded as a known extent while shown, then
    // compressed away. Asking for the order of a row on its first page
    // (which has prompt rows) uses the known extent instead of restoring
    // the page to find the prompt above that row.
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 600, .rows = 8, .max_scrollback_bytes = 50 * 1024 * 1024 });
    defer t.deinit(alloc);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        for (0..600) |_| stream.nextSlice("\x1b]133;A\x07$\r\n");
        stream.nextSlice("\x1b]133;A\x07$ long\r\n\x1b]133;C\x07");
        for (0..600) |_| stream.nextSlice("o\r\n");
        for (0..600) |_| stream.nextSlice("\x1b]133;A\x07$\r\n");
        stream.nextSlice("\x1b]133;A\x07$ ");
    }
    try t.setBlockMode(true);
    const s = t.screens.active;
    const q = s.pages.pin(.{ .screen = .{ .y = 601 } }).?;
    try testing.expect(q.node != s.pages.pages.last.? and q.node != s.pages.pages.first.?);
    try testing.expect(q.up(1).?.rowAndCell().row.semantic_prompt == .prompt);

    // Show the long block's first rows: its extent is recorded.
    var shown = false;
    for (0..2000) |_| {
        s.scroll(.{ .delta_row = 1 });
        if (s.viewportPoint(q) != null) {
            shown = true;
            break;
        }
    }
    try testing.expect(shown);
    _ = shownBlock(s, q);
    try testing.expect(s.block.extentContaining(q) != null);

    s.scroll(.{ .active = {} });
    _ = t.compress(.full);
    try testing.expect(q.node.data == .compressed);
    _ = displayBefore(s, q, s.cursor.page_pin.*);
    try testing.expect(q.node.data == .compressed);
}

test "block: a known block end is forgotten when a resize rewraps or uncovers it" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    const s = t.screens.active;

    // A long block whose last row fills the width, then more blocks.
    try testBlock(&t, "pre", 3);
    try testBlock(&t, "tall", 200);
    var st = t.vtStream();
    defer st.deinit();
    st.nextSlice("LASTROW-ABCDEFGHIJKL\r\n");
    try testBlock(&t, "after", 200);
    try testPrompt(&t, "x");

    // The tall block's end, from its first row: far enough that the known
    // extent is used (and recorded as final, followed by "after"'s prompt).
    const v = &s.block;
    const tall = try s.pages.trackPin(s.pages.pin(.{ .screen = .{ .y = 4 } }).?);
    defer s.pages.untrackPin(tall);
    try testing.expect(isPrompt(tall.*));
    const limit = s.pages.getTopLeft(.active).up(1).?;
    const end0 = blockEnd(v, tall.*, limit);
    try testing.expect(isPrompt(end0.down(1).?));
    _ = blockEnd(v, tall.*, limit);

    // Narrower: the last row wraps in two. Then taller (the active area
    // covers more rows), wider again, and narrower still.
    for ([_][2]u16{ .{ 10, 6 }, .{ 10, 40 }, .{ 20, 40 }, .{ 20, 6 }, .{ 7, 6 } }) |dims| {
        try t.resize(alloc, .{ .cols = dims[0], .rows = dims[1] });
        const lim = s.pages.getTopLeft(.active).up(1).?;
        const cached = blockEnd(v, tall.*, lim);
        test_no_extents = true;
        const plain = blockEnd(v, tall.*, lim);
        test_no_extents = false;
        try testing.expect(rowEql(plain, cached));
        try testExpectUncached(s);
    }
}

test "block: a block's end on a compressed page is found, not assumed" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    const s = t.screens.active;
    for (0..3000) |_| try testBlock(&t, "m", 1);
    try testPrompt(&t, "x");
    _ = s.pages.compress(.full);
    const node = s.pages.pages.first.?.next.?;
    try testing.expect(node.data == .compressed);

    // Each block is a prompt row and an output row: the end is the output
    // row. The limit is a few rows down, on the same page.
    test_no_extents = true;
    defer test_no_extents = false;
    var checked: usize = 0;
    for (0..40) |y| {
        const p: Pin = .{ .node = node, .y = @intCast(y) };
        const limit: Pin = .{ .node = node, .y = @intCast(y + 5) };
        const want = if (isPrompt(p)) p.down(1).? else p;
        _ = s.pages.compress(.full);
        try testing.expect(node.data == .compressed);
        try testing.expect(rowEql(want, blockEnd(&s.block, p, limit)));
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 40), checked);
}

test "block: scrolling to any row over compressed history matches the uncached layout" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    const s = t.screens.active;
    for (0..3000) |_| try testBlock(&t, "m", 1);
    try testBlock(&t, "long", 4000);
    const total = s.scrollbar().total;
    var bad: usize = 0;
    var checked: usize = 0;
    var row: usize = 0;
    while (row < total) : (row += 37) {
        s.scroll(.{ .active = {} });
        _ = layout(s);
        _ = s.pages.compress(.full);
        s.scroll(.{ .row = row });
        const got = try testRender(alloc, s);
        defer alloc.free(got);
        test_no_extents = true;
        const plain = try testRender(alloc, s);
        defer alloc.free(plain);
        test_no_extents = false;
        checked += 1;
        if (!std.mem.eql(u8, got, plain)) {
            if (bad == 0) std.debug.print("row={d}\ngot:\n{s}\nplain:\n{s}\n", .{ row, got, plain });
            bad += 1;
        }
    }
    try testing.expect(checked > 200);
    try testing.expectEqual(@as(usize, 0), bad);
}

fn testShowsPage(s: *Screen, n: *PageList.List.Node) bool {
    var l = layout(s) orelse return false;
    while (l.next()) |r| switch (r) {
        .content => |p| if (p.node == n) return true,
        .rule, .blank => {},
    };
    return false;
}

test "block: the layout never restores a compressed page it doesn't show" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    const s = t.screens.active;
    try testBlock(&t, "pre", 2000);
    try testBlock(&t, "tall", 3000);
    try testBlock(&t, "after", 2000);
    try testPrompt(&t, "cur");
    var bad: usize = 0;
    var start = s.pages.pages.first.?.next.?;
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        s.scroll(.{ .pin = .{ .node = start, .y = 0 } });
        _ = layout(s);
        _ = s.pages.compress(.full);
        var comp: std.ArrayList(*PageList.List.Node) = .empty;
        defer comp.deinit(alloc);
        var it = s.pages.pages.first;
        while (it) |x| : (it = x.next) if (x.data == .compressed) try comp.append(alloc, x);
        _ = layout(s);
        for (comp.items) |x| if (x.data != .compressed and !testShowsPage(s, x)) {
            bad += 1;
        };
        try testing.expect(comp.items.len > 2);
        start = start.next orelse break;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "block: a right prompt is part of the prompt the shell is drawing, however it moved there" {
    const alloc = testing.allocator;
    // How the shell gets to the right prompt's row, and whether the right
    // prompt is still inside the prompt (one block) or after output (its
    // own block).
    const cases = [_]struct { move: []const u8, after_input: bool }{
        .{ .move = "\r\n", .after_input = false },
        .{ .move = "\x1b[1B\r", .after_input = false },
        .{ .move = "\x1b[2;1H", .after_input = false },
        .{ .move = "\x1b[1B\r", .after_input = true },
        .{ .move = "\x1b[2;30H", .after_input = true },
    };
    for (cases) |c| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 40, .rows = 8 });
        defer t.deinit(alloc);
        try t.setBlockMode(true);
        var st = t.vtStream();
        defer st.deinit();
        st.nextSlice("\x1b]133;A\x07top");
        if (c.after_input) st.nextSlice("\x1b]133;B\x07ls");
        st.nextSlice(c.move);
        st.nextSlice("\x1b]133;P;k=r\x07RIGHT\x1b]133;B\x07");
        const r = try testRender(alloc, t.screens.active);
        defer alloc.free(r);
        try testing.expect(std.mem.indexOf(u8, r, "---") == null);
        try testing.expect(std.mem.indexOf(u8, r, "RIGHT") != null);
    }

    // After a command's output, a right prompt starts the next prompt.
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 40, .rows = 8 });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    try testBlock(&t, "a", 1);
    var st = t.vtStream();
    defer st.deinit();
    st.nextSlice("\x1b]133;D\x07\x1b[3;1H\x1b]133;P;k=r\x07RIGHT\x1b]133;B\x07");
    try testing.expectEqual(.prompt, t.screens.active.cursor.page_row.semantic_prompt);

    // Without block mode the marks are the same (the owner's choice), so
    // turning block mode on later shows these prompts whole.
    for (cases) |c| {
        var off: Terminal = try .init(testing.io, alloc, .{ .cols = 40, .rows = 8 });
        defer off.deinit(alloc);
        var os = off.vtStream();
        defer os.deinit();
        os.nextSlice("\x1b]133;A\x07top");
        if (c.after_input) os.nextSlice("\x1b]133;B\x07ls");
        os.nextSlice(c.move);
        os.nextSlice("\x1b]133;P;k=r\x07RIGHT\x1b]133;B\x07");
        try testing.expectEqual(.prompt_continuation, off.screens.active.cursor.page_row.semantic_prompt);
        try off.setBlockMode(true);
        const r = try testRender(alloc, off.screens.active);
        defer alloc.free(r);
        try testing.expect(std.mem.indexOf(u8, r, "---") == null);
    }
}

test "block: cold prompt discovery leaves unshown compressed pages cold" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 6, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for ([_][]const u8{ "before", "middle", "after" }) |name| try testBlock(&t, name, 1200);
    try testPrompt(&t, "cur");
    if (t.compress(.full) == .unsupported) return error.SkipZigTest;
    var cold: std.ArrayList(*PageList.List.Node) = .empty;
    defer cold.deinit(alloc);
    var next = s.pages.pages.first;
    while (next) |node| : (next = node.next) {
        if (node.data == .compressed) try cold.append(alloc, node);
    }
    try testing.expect(cold.items.len > 4);
    try t.setBlockMode(true);
    _ = layout(s).?.scrollbar();
    for (cold.items) |node| {
        if (!testShowsPage(s, node)) try testing.expect(node.data == .compressed);
    }
    // No extent was warmed for the block we jump into.
    s.scroll(.{ .pin = .{ .node = cold.items[cold.items.len / 2], .y = 0 } });
    _ = layout(s).?.scrollbar();
    for (cold.items) |node| {
        if (!testShowsPage(s, node)) try testing.expect(node.data == .compressed);
    }
}

test "block: viewport text separates soft-wrapped command blocks" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b]133;A\x07$ a\r\n\x1b]133;C\x070123456789x\r\x1b]133;A\x07$ b");
    try t.setBlockMode(true);
    const text = (try shownText(t.screens.active, alloc, .{}, .{ .x = 9, .y = 5 }, false)).?;
    defer alloc.free(text.text);
    try testing.expect(std.mem.indexOf(u8, text.text, "0123456789\n$ b") != null);
    try testing.expect(std.mem.indexOf(u8, text.text, "0123456789$ b") == null);
}
