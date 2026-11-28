//! The block mode part of `RenderState.beginUpdate`.
//!
//! In block mode the rows on screen come from a `block.Layout` instead of
//! a contiguous run of the page list (see `block.zig`). This file captures
//! those rows into the render state: content rows go through the normal
//! `RowBuilder`, and rules and blank rows are synthesized. Rules are drawn
//! as box drawing characters, so the renderer and font code need nothing
//! new to draw them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("color.zig");
const page = @import("page.zig");
const size = @import("size.zig");
const PageList = @import("PageList.zig");
const Screen = @import("Screen.zig");
const Selection = @import("Selection.zig");
const block = @import("block.zig");
const render = @import("render.zig");
const RenderState = render.RenderState;
const RowBuilder = render.RowBuilder;

/// What a captured row shows. Only `content` rows have a meaningful pin;
/// anything that maps captured rows back to the screen must skip the rest.
pub const RowKind = enum(u2) {
    content,
    rule,
    blank,
};

/// Block mode state kept by the render state between updates.
pub const State = struct {
    /// True if the last update captured a block layout.
    captured: bool = false,

    /// The rule color of the last update.
    rule_color: color.RGB = .{},

    /// The background and foreground `rule_color` was computed from.
    rule_from: [2]color.RGB = @splat(.{}),

    /// The layout key of the last capture, if it completed, and where it
    /// found the cursor. See `reusable`.
    key: ?block.LayoutKey = null,
    cursor_viewport: ?RenderState.Cursor.Viewport = null,

    /// Which rows of the active area were prompts at the last capture.
    /// See `scanActive`.
    active_prompts: u64 = 0,

    /// The last row of the current block in the last layout computed (see
    /// `block.contentEnd`). Rows below the cursor change the layout only
    /// by moving it. See `reusable`.
    content_end: ?PageList.Pin = null,

    /// The first display row of the scrolling region of the last capture
    /// (see `block.Layout.regionStart`). The region ends with the window.
    region_start: usize = 0,

    /// The row data index of the first row of the last capture: it moves
    /// with the overscan requested above the viewport, which block mode
    /// never captures (see `RenderState.viewportStart`).
    first: usize = 0,

    /// The runs of content rows of the last capture: rows that are
    /// consecutive in one page. Its capacity is kept between updates.
    runs: std.ArrayList(Run) = .empty,

    /// The scrollbar of the last layout computed. It changes only with the
    /// layout. See `RenderState.scrollbar`.
    scrollbar: PageList.Scrollbar = .zero,

    /// Scratch for `imageRuns`. Its capacity is kept between updates.
    image_runs: std.ArrayList(ImageRun) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.runs.deinit(alloc);
        self.image_runs.deinit(alloc);
    }
};

/// Captured rows `start` to `start + len` (exclusive, from the first
/// captured row) that are consecutive rows of one page.
const Run = struct {
    start: usize,
    len: usize,
    image_rows: block.ImageRows,

    /// True if all its rows are in the active area (it starts there). Its
    /// dirty rows are found by `scanActive`, so `captureRows` doesn't need
    /// to look at them again. A run that starts in history is read for
    /// dirty rows like history, also its rows in the active area.
    active: bool,
};

/// The block mode part of one `RenderState.beginUpdate`, in three steps:
/// `begin` at the start, `stage` while deciding whether to redraw, and
/// `capture` instead of the normal capture of rows. The calls are kept out
/// of line so that `beginUpdate` itself stays as it is without block mode.
pub const Update = struct {
    key: block.LayoutKey,
    reuse: Reuse,
    dirty: DirtyRows,
    restaged: Restaged,

    /// The layout, if it was computed (`laid`), and if its rows were
    /// staged.
    layout: block.Layout,
    laid: bool,
    staged: bool,

    pub noinline fn begin(self: *Update, state: *RenderState, s: *Screen) void {
        // The page list viewport isn't used: it follows the active area,
        // so it moves with output that the layout may not show. Without a
        // last viewport the update doesn't compare it.
        state.viewport_pin = null;
        self.dirty = .{};
        self.restaged = .{};
        self.key = block.layoutKey(s);
        self.reuse = reusable(state, s, self.key, &self.dirty);
        self.laid = false;
        self.staged = false;
        if (self.reuse == .none) self.computeLayout(state, s);
    }

    fn computeLayout(self: *Update, state: *RenderState, s: *Screen) void {
        // Until the new layout's rows are captured, the last update's key
        // names nothing: an update that fails on the way (out of memory)
        // leaves no stale key (see also `stageLayout`).
        state.block.key = null;
        self.layout = block.layout(s).?;
        self.laid = true;
        state.block.scrollbar = self.layout.scrollbar();
        state.block.content_end = self.layout.end;
    }

    /// Stage the rows of the layout, if there is one. Returns true if
    /// too many of them differ from the rows of the last update to
    /// rebuild only those (see `Restaged`).
    pub noinline fn stage(
        self: *Update,
        state: *RenderState,
        alloc: Allocator,
        s: *const Screen,
        first: usize,
    ) Allocator.Error!bool {
        if (!self.laid) return false;
        self.staged = true;
        try stageLayout(state, alloc, s, self.layout, first, &self.restaged);
        return self.restaged.all;
    }

    /// Capture the rows (see `captureRows`), and mark the highlight of a
    /// drag across blocks (see `markDragHighlight`). Returns true if any row
    /// changed.
    pub noinline fn capture(
        self: *Update,
        state: *RenderState,
        s: *Screen,
        builder: *const RowBuilder,
        first: usize,
        redraw: bool,
    ) Allocator.Error!bool {
        var changed = false;
        if (!self.laid and (redraw or !keepLastCapture(state, s, self.reuse))) self.computeLayout(state, s);
        if (self.laid) {
            if (!self.staged) try stageLayout(state, builder.alloc, s, self.layout, first, &self.restaged);
            changed = try captureRows(state, s, builder, first, redraw, &self.restaged, null, self.key);
        } else if (self.reuse == .rows) {
            // Same rows as the last update; rebuild the written ones.
            changed = try captureRows(state, s, builder, first, false, &.{}, &self.dirty, self.key);
        }
        if (s.selectionPreview()) |drag| {
            if (markDragHighlight(state, s, drag, first)) changed = true;
        }
        return changed;
    }
};

/// How much of the last update a new update can reuse. See `reusable`.
pub const Reuse = enum {
    /// Nothing: compute the layout.
    none,

    /// The layout: the same rows are shown, but some rows of the active
    /// area were written (see `DirtyRows`) and must be rebuilt.
    rows,

    /// Everything: nothing shown changed.
    all,
};

/// The rows that `stageLayout` found showing something else than at the
/// last update (indices from the first captured row). A new line of output
/// moves only the rows shown under the running block's end, which are few
/// while the block nearly fills the window, so only those are rebuilt
/// instead of every row. With more than fit, `all` is set: the update
/// redraws every row.
pub const Restaged = struct {
    len: usize = 0,
    all: bool = false,
    rows: [8]size.CellCountInt = undefined,

    fn add(self: *Restaged, y: usize) void {
        if (self.all) return;
        if (self.len == self.rows.len) {
            self.all = true;
            return;
        }
        self.rows[self.len] = @intCast(y);
        self.len += 1;
    }
};

/// Dirty rows of the active area, found by `scanActive`. If there are
/// too many to list, `overflow` is set instead.
pub const DirtyRows = struct {
    len: usize = 0,
    overflow: bool = false,
    rows: [8]Row = undefined,

    const Row = struct { node: *PageList.List.Node, y: size.CellCountInt };

    fn add(self: *DirtyRows, node: *PageList.List.Node, y: usize) void {
        if (self.len == self.rows.len) {
            self.overflow = true;
            return;
        }
        self.rows[self.len] = .{ .node = node, .y = @intCast(y) };
        self.len += 1;
    }
};

/// How much of the last update this update can reuse. `key` is the
/// screen's current layout key (see `block.LayoutKey`). Rows captured at
/// another row data index are reused by `stageLayout`, which compares each
/// row data entry with the row it must show.
///
/// With the same key, the layout can still change through the rows of the
/// active area: which rows are prompts (some prompt marks change without a
/// write), and where the current block ends, which writes below the cursor
/// can move. Other writes only change what their rows show.
///
/// For `.rows`, `dirty` lists the dirty rows of the active area.
pub fn reusable(
    state: *const RenderState,
    s: *Screen,
    key: block.LayoutKey,
    dirty: *DirtyRows,
) Reuse {
    const last = state.block.key orelse return .none;
    if (!last.eql(key) or state.block.first != state.viewportStart()) return .none;
    const scan = scanActive(s, dirty);
    if (scan.page_dirty or scan.prompts != state.block.active_prompts) return .none;
    if (scan.dirty_below and !block.contentEnd(s).eql(state.block.content_end.?)) return .none;
    return if (scan.dirty) .rows else .all;
}

/// The scrollbar the last update computed, if the screen's layout is still
/// that one: block mode is on and `reusable` finds nothing that changes the
/// layout. Otherwise null.
pub fn scrollbar(state: *const RenderState, s: *Screen) ?PageList.Scrollbar {
    if (!state.block.captured or !block.active(s)) return null;
    var dirty: DirtyRows = .{};
    if (reusable(state, s, block.layoutKey(s), &dirty) == .none) return null;
    return state.block.scrollbar;
}

const Scan = struct {
    /// A fingerprint of which rows are prompts.
    prompts: u64 = 0,

    /// True if a row is dirty, and if one below the cursor row is.
    dirty: bool = false,
    dirty_below: bool = false,

    /// True if a whole page is dirty. The scan stops there.
    page_dirty: bool = false,
};

/// Read the rows of the active area. With `list`, list the dirty rows
/// there (unless a page is dirty). Without it, clear their dirty flags.
///
/// This runs on every update in block mode. Like the normal capture, it
/// tests rows a group at a time and only looks at single rows in groups
/// with a dirty or prompt row, which are rare.
fn scanActive(s: *Screen, list: ?*DirtyRows) Scan {
    const consume = list == null;
    const top = s.pages.getTopLeft(.active);
    const cursor_y: usize = s.cursor.y;
    var scan: Scan = .{};
    var base: usize = 0;
    var node: ?*PageList.List.Node = top.node;
    var y: usize = top.y;
    while (node) |n| : ({
        node = n.next;
        y = 0;
    }) {
        const p: *page.Page = n.page();
        const rows = p.rows.ptr(p.memory)[y..n.rows()];
        if (p.dirty) {
            scan.dirty = true;
            scan.page_dirty = true;
            if (!consume) return scan;
            p.dirty = false;
        }

        // Whole groups of rows at once: one vector compare gives a bit
        // per row for each mark, with no branch per row.
        var i: usize = 0;
        while (rows.len - i >= RowBits.len) : (i += RowBits.len) {
            const g: RowBits = .load(rows[i..][0..RowBits.len]);
            const row0 = base + i;
            if (g.dirty != 0) {
                @branchHint(.unlikely);
                scan.dirty = true;
                if (g.dirty & RowBits.after(cursor_y, row0) != 0) scan.dirty_below = true;
                if (list) |l| {
                    var bits = g.dirty;
                    while (bits != 0) : (bits &= bits - 1) {
                        l.add(n, y + i + @ctz(bits));
                    }
                } else g.clearDirty(rows[i..][0..RowBits.len]);
            }
            var prompts = g.prompts;
            while (prompts != 0) : (prompts &= prompts - 1) {
                scan.prompts = foldPrompt(scan.prompts, row0 + @ctz(prompts));
            }
        }

        // The rest one at a time.
        for (rows[i..], base + i.., i..) |*row, j, k| {
            if (row.dirty) {
                scan.dirty = true;
                if (j > cursor_y) scan.dirty_below = true;
                if (list) |l| l.add(n, y + k) else row.dirty = false;
            }
            if (row.semantic_prompt == .prompt) scan.prompts = foldPrompt(scan.prompts, j);
        }
        base += rows.len;
    }
    return scan;
}

/// Build display row `y` from a page row and mark the page row clean.
inline fn captureRow(
    builder: *const RowBuilder,
    p: *page.Page,
    page_row: *page.Row,
    y: usize,
) Allocator.Error!void {
    builder.row(p, page_row, y) catch |err| {
        page_row.dirty = true;
        return err;
    };
    page_row.dirty = false;
}

/// Add prompt row `j` (from the top of the active area) to a fingerprint
/// of prompt rows. Rows must be added top to bottom.
inline fn foldPrompt(fingerprint: u64, j: usize) u64 {
    return (fingerprint ^ (j + 1)) *% 0x9e3779b97f4a7c15;
}

/// The marks of a group of consecutive rows, a bit per row (the first row
/// is the lowest bit).
const RowBits = struct {
    dirty: u8,
    prompts: u8,

    const len = page.Row.prompt_group;
    const Bits = @typeInfo(page.Row).@"struct".backing_integer.?;
    const Vec = @Vector(len, Bits);

    const dirty_bit: Bits = 1 << @bitOffsetOf(page.Row, "dirty");

    inline fn load(rows: *const [len]page.Row) RowBits {
        return .{ .dirty = dirtyBits(rows), .prompts = page.Row.promptBits(rows) };
    }

    /// Only the dirty bits.
    inline fn dirtyBits(rows: *const [len]page.Row) u8 {
        const v: Vec = @bitCast(rows.*);
        const dirty: @Vector(len, bool) = (v & @as(Vec, @splat(dirty_bit))) != @as(Vec, @splat(0));
        return @bitCast(dirty);
    }

    fn clearDirty(_: RowBits, rows: *[len]page.Row) void {
        const v: Vec = @bitCast(rows.*);
        rows.* = @bitCast(v & @as(Vec, @splat(~dirty_bit)));
    }

    /// The bits of the first `n` rows of a group.
    inline fn first(n: usize) u8 {
        if (n >= len) return 0xff;
        return (@as(u8, 1) << @intCast(n)) - 1;
    }

    /// The bits of the rows after row `y` in a group whose first row is
    /// row `row0`.
    inline fn after(y: usize, row0: usize) u8 {
        if (y < row0) return 0xff;
        const n = y - row0 + 1;
        if (n >= len) return 0;
        return @as(u8, 0xff) << @intCast(n);
    }
};

/// Reuse what `reusable` allowed of the last update. Returns false if
/// nothing can be reused because the rule color changed.
pub fn keepLastCapture(state: *RenderState, s: *Screen, r: Reuse) bool {
    if (r == .none) return false;
    if (!sameRuleColor(state)) return false;
    if (r == .all) {
        // The cursor's row is part of the layout key; its column isn't,
        // so moving along a row (typing at a prompt) reuses the layout.
        state.cursor.viewport = state.block.cursor_viewport;
        if (state.cursor.viewport) |*c| {
            c.x = s.cursor.x;
            c.wide_tail = s.cursor.x > 0 and s.cursorCellLeft(1).wide == .wide;
        }
    }
    return true;
}

/// The box drawing character used for rules: a thin horizontal line,
/// centred in the cell and drawn edge to edge by the sprite font.
const rule_codepoint: u21 = 0x2500;

/// The serial of a rule or blank row at display row `y` (see
/// `stageLayout`): one per kind and display row, counting down from the
/// largest serial. Page serials count up from zero and never reach these,
/// so a row's `RenderState.Row.Id` names no other row shown. A rule that
/// becomes highlighted (see `markDragHighlight`) is marked dirty.
fn syntheticSerial(kind: RowKind, y: usize) u64 {
    return std.math.maxInt(u64) - 2 * @as(u64, y) - @intFromBool(kind == .blank);
}

/// True if the rule color of the last capture is still the rule color.
/// Comparing the colors it comes from is cheaper than computing it.
fn sameRuleColor(state: *const RenderState) bool {
    return state.block.rule_from[0].eql(state.colors.background) and
        state.block.rule_from[1].eql(state.colors.foreground);
}

/// The rule color: the background mixed 10% toward the foreground. This
/// takes a pointer: the colors include the whole palette.
pub fn ruleColor(colors: *const RenderState.Colors) color.RGB {
    const bg = colors.background;
    const fg = colors.foreground;
    return .{
        .r = mix(bg.r, fg.r),
        .g = mix(bg.g, fg.g),
        .b = mix(bg.b, fg.b),
    };
}

fn mix(bg: u8, fg: u8) u8 {
    const b: i32 = bg;
    const f: i32 = fg;
    const round: i32 = if (f >= b) 50 else -50;
    return @intCast(b + @divTrunc((f - b) * 10 + round, 100));
}

/// Write the rows of `layout` into the row data, starting at index
/// `first`: each row's kind, and the pin and page serial of content rows.
/// Adds the rows that differ from the last update to `restaged`. The rest
/// of the update then reads the row data instead of walking the layout
/// again.
fn stageLayout(
    state: *RenderState,
    alloc: Allocator,
    s: *const Screen,
    layout: block.Layout,
    first: usize,
    restaged: *Restaged,
) Allocator.Error!void {
    const row_data = state.row_data.slice();
    const kinds = row_data.items(.kind)[first..];
    const pins = row_data.items(.pin)[first..];
    const serials = row_data.items(.serial)[first..];

    // Rules and blank rows still need a valid pin, for code that only
    // compares pins. They never point at anything meaningful. Their
    // serials are no page's (see `syntheticSerial`).
    const filler = s.pages.getTopLeft(.viewport);

    // The runs of content rows are kept for `captureRows`.
    const runs = &state.block.runs;
    try runs.ensureTotalCapacity(alloc, state.rows);
    runs.clearRetainingCapacity();
    const active_top = s.pages.getTopLeft(.active);

    // Rows are compared with the last capture's at the same index. With
    // none, or captured from another first index, everything is new.
    if (!state.block.captured or state.block.first != first) restaged.all = true;
    // The rows staged now aren't captured until `captureRows` ends, so an
    // update failing in between rebuilds every row next time.
    state.block.captured = false;
    state.block.region_start = layout.regionStart();
    var l = layout;
    var y: usize = 0;
    while (l.nextRun()) |r| switch (r) {
        .content => |run| {
            runs.appendAssumeCapacity(.{
                .start = y,
                .len = run.len,
                .image_rows = l.imageRows(run.pin, run.len),
                .active = block.inActiveFrom(active_top, run.pin),
            });
            const node = run.pin.node;
            const serial = node.serial;
            for (kinds[y..][0..run.len], pins[y..][0..run.len], serials[y..][0..run.len], 0..) |*kind, *pin, *row_serial, k| {
                const row_y: size.CellCountInt = @intCast(run.pin.y + k);
                if (kind.* != .content or pin.node != node or
                    pin.y != row_y or row_serial.* != serial) restaged.add(y + k);
                kind.* = .content;
                pin.* = .{ .node = node, .y = row_y };
                row_serial.* = serial;
            }
            y += run.len;
        },
        .rule, .blank => {
            const kind: RowKind = if (r == .rule) .rule else .blank;
            if (kinds[y] != kind) restaged.add(y);
            kinds[y] = kind;
            pins[y] = filler;
            serials[y] = syntheticSerial(kind, y);
            y += 1;
        },
    };
}

/// Capture the rows staged with `stageLayout` (starting at row data index
/// `first`). Returns true if any row was rebuilt. `redraw` rebuilds every
/// row, as does `restaged.all`; otherwise the rows in `restaged` are
/// rebuilt, and the others if they were written. `reused` is set when the
/// staged rows are those of the last update (see `Reuse.rows`).
fn captureRows(
    state: *RenderState,
    s: *Screen,
    builder: *const RowBuilder,
    first: usize,
    redraw_: bool,
    restaged: *const Restaged,
    reused: ?*const DirtyRows,
    key: block.LayoutKey,
) Allocator.Error!bool {
    // Until this completes, the next update rebuilds every row.
    state.block.key = null;
    state.block.captured = false;
    const redraw = redraw_ or restaged.all;

    const row_data = state.row_data.slice();
    const kinds = row_data.items(.kind)[first..][0..state.rows];
    const pins = row_data.items(.pin)[first..][0..state.rows];

    // A theme change only needs the rules rebuilt.
    const same_rule_color = sameRuleColor(state);
    const rule_color = if (same_rule_color)
        state.block.rule_color
    else
        ruleColor(&state.colors);
    const rebuild_rules = redraw or !same_rule_color;
    const cursor_pin = s.cursor.page_pin.*;

    // The runs of content rows are those found by `stageLayout`. Rules and
    // blank rows are built here.
    const runs = &state.block.runs;
    var any_dirty = false;
    if (rebuild_rules) {
        for (kinds, first..) |kind, y| switch (kind) {
            .content => {},
            .rule => {
                any_dirty = true;
                try synthesize(builder, y, kind, rule_color);
            },
            .blank => if (redraw) {
                any_dirty = true;
                try synthesize(builder, y, kind, rule_color);
            },
        };
    }

    // Rows showing something else than at the last update, unless the
    // loops around rebuild them anyway: rules with a new color, and runs
    // of dirty pages. Images anchored to rows may now be drawn elsewhere.
    if (!redraw and restaged.len > 0) {
        for (restaged.rows[0..restaged.len]) |row| {
            const y = first + row;
            switch (kinds[row]) {
                .content => {
                    const pin = pins[row];
                    const p: *page.Page = pin.node.page();
                    if (!p.dirty) try captureRow(builder, p, &p.rows.ptr(p.memory)[pin.y], y);
                },
                .rule => if (!rebuild_rules) try synthesize(builder, y, .rule, rule_color),
                .blank => try synthesize(builder, y, .blank, rule_color),
            }
        }
        any_dirty = true;
        if (state.kitty.roots.items.len > 0) builder.kitty_stale.* = true;
    }

    // With reused rows, the dirty rows of the active area are listed.
    const listed: ?*const DirtyRows = if (reused) |d|
        if (d.overflow) null else d
    else
        null;

    // Capture each run like the normal capture handles a page chunk.
    var last: ?*PageList.List.Node = null;
    for (runs.items) |run| {
        const node = pins[run.start].node;
        const start_y: usize = pins[run.start].y;
        const p: *page.Page = node.page();
        const page_rows = p.rows.ptr(p.memory)[start_y..][0..run.len];

        // The page dirty flag covers every row. It is cleared after the
        // loop: unlike the normal capture, a page can be in several runs.
        // (A page of the active area is never dirty with listed rows.)
        if (listed != null and run.active) {
            // Its dirty rows are listed: see below.
        } else if (redraw or p.dirty) {
            for (page_rows, 0..) |*page_row, k| {
                try captureRow(builder, p, page_row, first + run.start + k);
            }
            any_dirty = true;
        } else {
            // Groups of rows by their dirty bits. A group can read rows
            // of the page past the end of the run; their bits are
            // dropped. The rest, at the end of the page, one at a time.
            const all_rows = p.rows.ptr(p.memory)[0..node.rows()];
            var k: usize = 0;
            while (k < run.len and all_rows.len - (start_y + k) >= RowBits.len) : (k += RowBits.len) {
                const group = all_rows[start_y + k ..][0..RowBits.len];
                var dirty = RowBits.dirtyBits(group) & RowBits.first(run.len - k);
                if (dirty == 0) {
                    @branchHint(.likely);
                    continue;
                }
                any_dirty = true;
                while (dirty != 0) : (dirty &= dirty - 1) {
                    const j = k + @ctz(dirty);
                    try captureRow(builder, p, &page_rows[j], first + run.start + j);
                }
            }
            for (page_rows[@min(k, run.len)..], @min(k, run.len)..) |*page_row, j| {
                if (!page_row.dirty) continue;
                any_dirty = true;
                try captureRow(builder, p, page_row, first + run.start + j);
            }
        }

        if (node == cursor_pin.node and cursor_pin.y >= start_y and
            cursor_pin.y < start_y + run.len)
        {
            state.cursor.viewport = .{
                .y = @intCast(run.start + (cursor_pin.y - start_y)),
                .x = s.cursor.x,
                .wide_tail = if (s.cursor.x > 0)
                    s.cursorCellLeft(1).wide == .wide
                else
                    false,
            };
        }
    }

    // The listed rows: rebuild those shown, and mark the rest clean.
    if (listed) |d| for (d.rows[0..d.len]) |row| {
        const p: *page.Page = row.node.page();
        const page_row = &p.rows.ptr(p.memory)[row.y];
        for (runs.items) |run| {
            const start = pins[run.start];
            if (!run.active or start.node != row.node or
                row.y < start.y or row.y - start.y >= run.len) continue;
            any_dirty = true;
            try captureRow(builder, p, page_row, first + run.start + (row.y - start.y));
            break;
        } else page_row.dirty = false;
    };

    // Every displayed row of each page is now up to date.
    for (runs.items) |run| {
        const node = pins[run.start].node;
        if (node == last) continue;
        node.page().dirty = false;
        last = node;
    }

    // The layout accounts for every row of the active area, shown or not,
    // so their dirty flags are consumed too. A row that later scrolls into
    // view changes the layout, which redraws it. With reused rows the
    // prompts are unchanged, and the listed dirty rows were consumed above,
    // so this can be skipped. Not when there were too many to list: the
    // rows not shown would stay dirty, and every update would find them.
    const prompts = if (listed != null)
        state.block.active_prompts
    else
        scanActive(s, null).prompts;

    state.block.captured = true;
    state.block.rule_color = rule_color;
    state.block.rule_from = .{ state.colors.background, state.colors.foreground };
    state.block.key = key;
    state.block.first = first;
    state.block.cursor_viewport = state.cursor.viewport;
    state.block.active_prompts = prompts;
    return any_dirty;
}

/// Build a rule or blank row at row data index `vy`.
fn synthesize(
    b: *const RowBuilder,
    vy: usize,
    kind: RowKind,
    rule_color: color.RGB,
) Allocator.Error!void {
    var arena = b.arenas[vy].promote(b.alloc);
    defer b.arenas[vy] = arena.state;
    b.reset(&arena, vy);
    b.raws[vy] = .{ .cells = .{} };
    const cells = try b.sizedCells(vy);

    const raw = cells.items(.raw);
    switch (kind) {
        .content => unreachable,
        .blank => @memset(raw, .{}),
        .rule => {
            // The style id only marks the cells as styled; render state
            // consumers read the style from the cell, never the page.
            var cell: page.Cell = .init(rule_codepoint);
            cell.style_id = 1;
            @memset(raw, cell);
            b.raws[vy].styled = true;

            // Styles are applied in endUpdate, in order with other runs.
            try b.pending_styles.ensureUnusedCapacity(b.alloc, 1);
            try b.applied_styles[vy].ensureTotalCapacity(b.alloc, 1);
            b.pending_styles.appendAssumeCapacity(.{
                .y = @intCast(vy),
                .start = 0,
                .end = @intCast(b.cols),
                .style = .{ .fg_color = .rgb(rule_color) },
            });
        },
    }
}

/// Captured rows `start` to `start + len` (exclusive, from the first
/// captured row) that show consecutive rows of one block, with no rule
/// between them. Kitty images are drawn cut to these, so they never cover a
/// rule or rows of another block.
pub const ImageRun = struct {
    start: usize,
    rows: block.ImageRows,
};

/// The image runs of the last capture: its runs of page rows (see `Run`),
/// joined where one follows the other on the window. Content rows next to
/// each other on the window are next to each other on the screen, and a
/// rule separates blocks (see `block.Layout`), so joined runs are one
/// block's consecutive rows.
pub fn imageRuns(state: *RenderState, alloc: Allocator, screen: *Screen) Allocator.Error![]const ImageRun {
    const runs = state.block.runs.items;
    const out = &state.block.image_runs;
    const limits = block.ImageLimits.init(screen, state.block.content_end.?);
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(alloc, runs.len);
    for (runs) |r| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.start + last.rows.len == r.start) {
                last.rows.len += r.len;
                continue;
            }
        }
        out.appendAssumeCapacity(.{ .start = r.start, .rows = limits.expand(r.image_rows) });
    }
    return out.items;
}

/// Place a Kitty image anchored at a pin (a fixed or relative placement):
/// in each image run that shows some of its rows, cut to that run and to
/// the anchor's block. `p` is the placement at full size, `x` and `y`
/// unset; `viewport_y_base` is the viewport y of the first captured row.
pub fn placeAtPin(
    state: *const RenderState,
    alloc: Allocator,
    out: *std.ArrayList(RenderState.ImagePlacement),
    runs: []const ImageRun,
    p: RenderState.ImagePlacement,
    anchor: PageList.Pin,
    anchor_row: usize,
    horizontal_offset: i32,
    vertical_offset: i32,
    viewport_y_base: isize,
) Allocator.Error!void {
    const x: i64 = @as(i64, anchor.x) + horizontal_offset;
    for (runs) |run| {
        const clip = run.rows.clip(anchor_row, vertical_offset, p.rows) orelse continue;
        const start: i64 = @intCast(run.start);
        try placeCut(state, alloc, out, p, x, start + clip.top, .{
            start + clip.first,
            start + clip.last,
        }, viewport_y_base);
    }
}

/// Place `p` with its top-left cell at captured row `y`, column `x`, cut to
/// the image run holding captured row `at`. This is for images placed
/// relative to a virtual placement's cells, where `at` is the top row of
/// those cells.
pub fn placeInRun(
    state: *const RenderState,
    alloc: Allocator,
    out: *std.ArrayList(RenderState.ImagePlacement),
    runs: []const ImageRun,
    p: RenderState.ImagePlacement,
    x: i64,
    y: i64,
    at: usize,
    viewport_y_base: isize,
) Allocator.Error!void {
    for (runs) |run| {
        if (at < run.start or at >= run.start + run.rows.len) continue;
        const start: i64 = @intCast(run.start);
        const end: i64 = @intCast(run.start + run.rows.len);
        return placeCut(state, alloc, out, p, x, y, .{
            @max(y, start),
            @min(y + p.rows - 1, end - 1),
        }, viewport_y_base);
    }
}

/// Append `p`, with its top-left cell at captured row `top` and column `x`,
/// cut to captured rows `rows[0]` to `rows[1]` (inclusive). Nothing if that
/// leaves nothing or it is outside the columns.
fn placeCut(
    state: *const RenderState,
    alloc: Allocator,
    out: *std.ArrayList(RenderState.ImagePlacement),
    p: RenderState.ImagePlacement,
    x: i64,
    top: i64,
    rows: [2]i64,
    viewport_y_base: isize,
) Allocator.Error!void {
    if (state.rows == 0 or p.rows == 0 or rows[1] < rows[0]) return;
    if (x + p.cols - 1 < 0 or x >= state.cols) return;
    const cell_height: u32 = state.kitty.height_px / state.rows;
    if (cell_height == 0) return;
    var placed = p;
    if (!cropRows(&placed, top, rows[0], rows[1], cell_height)) return;
    placed.x = std.math.cast(i32, x) orelse return;
    placed.y = std.math.cast(i32, viewport_y_base + rows[0]) orelse return;
    try out.append(alloc, placed);
}

/// Cut a placement whose top cell is at row `top` so it only covers rows
/// `first` to `last` (all relative to the same row). Returns false if
/// nothing is left.
fn cropRows(
    p: *RenderState.ImagePlacement,
    top: i64,
    first: i64,
    last: i64,
    cell_height: u32,
) bool {
    const ch: u64 = cell_height;

    // The image and the visible window in pixels, from the top of the
    // placement's first cell.
    const img_top: u64 = p.offset_y;
    const img_bottom: u64 = img_top + p.height;
    const win_top = @as(u64, @intCast(first - top)) *| ch;
    const win_bottom = @as(u64, @intCast(last - top + 1)) *| ch;
    const new_top = @max(img_top, win_top);
    const new_bottom = @min(img_bottom, win_bottom);
    if (new_bottom <= new_top) return false;

    // Map the cut to source pixels proportionally.
    // Both the clipped difference and the source height fit in u32.
    // Positive overlap above also guarantees a nonzero image height.
    const src: u64 = p.source_height;
    const src_top = (new_top - img_top) * src / p.height;
    const src_bottom = (new_bottom - img_top) * src / p.height;

    p.source_y += @intCast(src_top);
    p.source_height = @intCast(@max(1, src_bottom - src_top));
    p.height = @intCast(new_bottom - new_top);
    p.offset_y = @intCast(new_top - win_top);
    p.rows = @intCast(last - first + 1);
    return true;
}

/// Mark the highlight of a drag across blocks (see block.zig, "Selections"):
/// the rows shown between its ends, as the pointer passed over them, rules
/// included. The rows are those captured from row data index `first`. An
/// end that isn't shown (autoscroll or the wheel moved it off screen) is
/// taken to be just outside the scrolling region, on the side it left by.
/// Returns true if any row changed.
pub fn markDragHighlight(state: *RenderState, s: *Screen, drag: Selection, first: usize) bool {
    const row_data = state.row_data.slice();
    const kinds = row_data.items(.kind)[first..][0..state.rows];
    const pins = row_data.items(.pin)[first..][0..state.rows];
    const sels = row_data.items(.selection)[first..][0..state.rows];
    const dirties = row_data.items(.dirty)[first..][0..state.rows];
    const cols: isize = state.cols;
    const region_start = state.block.region_start;

    // Positions on screen count half cells, so that an end that isn't shown
    // can sit between two cells: cell `x` of display row `y` is at
    // 2 * (y * cols + x).
    const region_first: ?PageList.Pin = for (region_start..state.rows) |y| {
        if (kinds[y] == .content) break pins[y];
    } else null;
    const ends = [2]PageList.Pin{ drag.start(), drag.end() };
    var at: [2]isize = undefined;
    var shown: [2]bool = @splat(false);
    for (ends, &at, &shown) |e, *a, *is_shown| {
        for (kinds, pins, 0..) |kind, pin, y| {
            if (kind != .content or pin.node != e.node or pin.y != e.y) continue;
            a.* = 2 * (@as(isize, @intCast(y)) * cols + e.x);
            is_shown.* = true;
            break;
        } else {
            const above = if (region_first) |f| block.displayBefore(s, e, f) else false;
            const edge: isize = @intCast(if (above) region_start else state.rows);
            a.* = 2 * edge * cols - 1;
        }
    }

    // The highlight is from the upper end to the lower. Like a selection, it
    // starts at the first half of a wide character.
    const upper: usize = if (at[0] <= at[1]) 0 else 1;
    var top = at[upper];
    const bottom = at[1 - upper];
    if (shown[upper] and ends[upper].x > 0 and
        ends[upper].rowAndCell().cell.wide == .spacer_tail) top -= 2;
    const rect_x: [2]u16 = .{ @min(ends[0].x, ends[1].x), @max(ends[0].x, ends[1].x) };

    var any_dirty = false;
    for (kinds, sels, dirties, 0..) |kind, *sel, *dirty, y| {
        const want: ?[2]u16 = want: {
            if (kind == .blank) break :want null;
            const row0 = 2 * @as(isize, @intCast(y)) * cols;
            const lo = @max(top, row0);
            const hi = @min(bottom, row0 + 2 * (cols - 1));
            if (lo > hi) break :want null;
            if (drag.rectangle) break :want rect_x;
            break :want .{ @intCast(@divFloor(lo - row0 + 1, 2)), @intCast(@divFloor(hi - row0, 2)) };
        };

        const same = if (sel.*) |o| if (want) |w| o[0] == w[0] and o[1] == w[1] else false else want == null;
        if (same) continue;
        sel.* = want;
        dirty.* = true;
        any_dirty = true;
    }
    return any_dirty;
}

//---------------------------------------------------------------------
// Tests

const testing = std.testing;
const Terminal = @import("Terminal.zig");
const SelectionGesture = @import("SelectionGesture.zig");
const point = @import("point.zig");

/// The text of captured row `y`. Rules are "---", blanks are "~".
fn testRow(state: *const RenderState, buf: []u8, y: usize) ![]const u8 {
    const row_data = state.row_data.slice();
    switch (row_data.items(.kind)[y]) {
        .rule => return "---",
        .blank => return "~",
        .content => {},
    }
    var len: usize = 0;
    for (row_data.items(.cells)[y].items(.raw)) |cell| {
        const cp: u21 = if (cell.hasText()) cell.codepoint() else ' ';
        len += try std.unicode.utf8Encode(cp, buf[len..]);
    }
    return std.mem.trimEnd(u8, buf[0..len], " ");
}

/// Drag from `press` to `pointer`, a cell on screen, as the surface does: a
/// drag across blocks makes no selection.
fn testDrag(s: *Screen, press: PageList.Pin, pointer: PageList.Pin) !void {
    const pt: point.Coordinate = .{ .x = pointer.x, .y = @intCast(block.displayY(s, pointer).?) };
    _ = try block.testDrag(s, press, pt, .init(press, pointer, false));
}

fn testExpectRows(state: *const RenderState, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (0..state.rows) |y| {
        var buf: [256]u8 = undefined;
        try out.writer.print("{s}\n", .{try testRow(state, &buf, state.viewportStart() + y)});
    }
    try testing.expectEqualStrings(expected, out.written());
}

test "render block: screen reset invalidates capture before a terminal redraw" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    // Establish the reset pool's layout before capturing. The next reset
    // reuses its first node address rather than the initial preheated slot.
    t.fullReset();
    try t.setBlockMode(true);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b]133;A\x07$ a\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\x1b[1;1H");
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    const old = state.block.key.?;
    const old_node = t.screens.active.pages.pages.first.?;
    t.screens.active.reset();
    try testing.expectEqual(old_node, t.screens.active.pages.pages.first.?);
    stream.nextSlice("\x1b]133;A\x07$ z");
    try testing.expect(!old.eql(block.layoutKey(t.screens.active)));
    // Query before update, so a later global redraw cannot conceal stale reuse.
    try testing.expectEqualDeep(t.screens.active.scrollbar(), state.scrollbar(t.screens.active));
    try state.update(alloc, &t);
    try testing.expect(state.row_data.items(.cells)[1].items(.raw)[0].codepoint() != '1');
}

test "render block: rows, rules and cursor" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");
    try t.setBlockMode(true);

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\n---\n$ a\na0\n~\n~\n");
    try testing.expectEqual(RenderState.Dirty.full, state.dirty);

    // The cursor is on the prompt, which is the first display row.
    const cursor = state.cursor.viewport.?;
    try testing.expectEqual(@as(u16, 0), cursor.y);
    try testing.expectEqual(@as(u16, 3), cursor.x);

    // Rules are box drawing lines in the rule color, full width.
    const rule = state.row_data.get(1);
    for (rule.cells.items(.raw), rule.cells.items(.style)) |cell, style| {
        try testing.expectEqual(rule_codepoint, cell.codepoint());
        try testing.expect(cell.hasStyling());
        try testing.expectEqual(
            style.fg_color.value().rgb,
            ruleColor(&state.colors),
        );
    }

    // Typing on the prompt only rebuilds its row.
    state.dirty = .false;
    for (state.row_data.items(.dirty)) |*d| d.* = false;
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("c");
    }
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ bc\n---\n$ a\na0\n~\n~\n");
    try testing.expectEqual(RenderState.Dirty.partial, state.dirty);
    const dirties = state.row_data.items(.dirty);
    try testing.expect(dirties[0]);
    for (dirties[1..]) |d| try testing.expect(!d);

    // Turning block mode off shows the classic screen again.
    try t.setBlockMode(false);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ a\na0\n$ bc\n\n\n\n");
    for (state.row_data.items(.kind)) |k| try testing.expectEqual(RowKind.content, k);
    try testing.expect(!state.block.captured);
}

test "render block: scrolling rebuilds only the rows that change" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    for (0..3) |_| try block.testBlock(&t, "x", 2);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$\n---\n$ x\nx0\nx1\n");

    // History scrolls under the pinned prompt.
    state.dirty = .false;
    for (state.row_data.items(.dirty)) |*d| d.* = false;
    t.scrollViewport(.{ .delta = 1 });
    try state.update(alloc, &t);
    // Three rows show something else; the prompt and its rule don't.
    try testing.expectEqual(RenderState.Dirty.partial, state.dirty);
    try testExpectRows(&state, "$\n---\nx0\nx1\n---\n");
    const dirties = state.row_data.items(.dirty);
    try testing.expect(!dirties[0] and !dirties[1]);
    // A page down starts after the rows shown: at the block before.
    t.scrollViewport(.{ .delta = @intCast(block.pageScrollRows(t.screens.active, true).?) });
    try state.update(alloc, &t);
    try testExpectRows(&state, "$\n---\n$ x\nx0\nx1\n");
    try testing.expect(!t.screens.active.block.following);
    try testing.expect(state.cursor.viewport != null);
}

test "render block: rule color follows the theme" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 0);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);
    t.colors.background.set(.{ .r = 0, .g = 0, .b = 0 });
    t.colors.foreground.set(.{ .r = 200, .g = 100, .b = 0 });

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testing.expectEqual(
        color.RGB{ .r = 20, .g = 10, .b = 0 },
        state.row_data.get(1).cells.items(.style)[0].fg_color.value().rgb,
    );

    // A new background only rebuilds the rule.
    state.dirty = .false;
    for (state.row_data.items(.dirty)) |*d| d.* = false;
    t.colors.background.set(.{ .r = 100, .g = 100, .b = 100 });
    try state.update(alloc, &t);
    try testing.expectEqual(
        color.RGB{ .r = 110, .g = 100, .b = 90 },
        state.row_data.get(1).cells.items(.style)[0].fg_color.value().rgb,
    );
    try testing.expect(state.row_data.items(.dirty)[1]);
    try testing.expect(!state.row_data.items(.dirty)[0]);
}

test "render block: the scrollbar of an unchanged layout is the computed one" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 8,
        .max_scrollback_bytes = 100_000,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;
    var prng: std.Random.DefaultPrng = .init(0x5c);
    const rand = prng.random();
    for (0..50) |_| try block.testBlock(&t, "b", rand.uintLessThan(usize, 12));
    try block.testPrompt(&t, "x");
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    var reused: usize = 0;

    try t.setBlockMode(true);
    for (0..1600) |_| {
        var stream = t.vtStream();
        defer stream.deinit();
        switch (rand.uintLessThan(u8, 14)) {
            0...3 => s.scroll(.{ .delta_row = @as(isize, rand.intRangeAtMost(i8, -20, 20)) }),
            // Move the cursor up, so rows below it can be written
            // without moving it.
            12 => stream.nextSlice("\x1b[3;3H"),
            13 => stream.nextSlice("\x1b7\x1b[5;1H\x1b]133;A\x07$ \x1b8"),
            4 => s.scroll(.{ .delta_prompt = if (rand.boolean()) 1 else -1 }),
            5 => try block.testBlock(&t, "n", rand.uintLessThan(usize, 12)),
            6 => stream.nextSlice("y"),
            7 => try block.testPrompt(&t, "p"),
            8 => stream.nextSlice("\x1b7\x1b[3;1H\x1b]133;A\x07$ \x1b8"),
            9 => stream.nextSlice("\x1b7\x1b[8;1Hz\x1b8"),
            10 => stream.nextSlice("\x1b[J"),
            else => s.scroll(.active),
        }
        // Like the renderer: an update, then the scrollbar. An update
        // that finds the layout unchanged lets it reuse the last one.
        const layouts = block.test_layouts;
        try state.update(alloc, &t);
        if (block.test_layouts == layouts) reused += 1;
        const got = state.scrollbar(s);
        try testing.expectEqual(s.scrollbar(), got);
    }
    try testing.expect(reused > 100);
}

test "render block: an image stays in its block" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    t.width_px = 100;
    t.height_px = 60;
    const s = t.screens.active;
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");

    // Two rows high, anchored on a's last row: its second row is b's.
    const px = try alloc.alloc(u8, 10 * 20 * 3);
    @memset(px, 0);
    try s.kitty_images.addImage(io, alloc, s, .{
        .id = 1,
        .width = 10,
        .height = 20,
        .format = .rgb,
        .data = .{ .complete = px },
    });
    const pin = try s.pages.trackPin(s.pages.pin(.{ .screen = .{ .x = 5, .y = 1 } }).?);
    try s.kitty_images.addPlacement(io, alloc, s, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 2,
    });

    try t.setBlockMode(true);
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\n---\n$ a\na0\n~\n~\n");
    var it = state.imagePlacementIterator();
    var n: usize = 0;
    while (it.next()) |placed| : (n += 1) {
        try testing.expectEqual(@as(i32, 3), placed.y);
        try testing.expectEqual(@as(u32, 1), placed.rows);
    }
    try testing.expectEqual(@as(usize, 1), n);
}

test "render block: a relative image takes any offset" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;
    const alloc = testing.allocator;

    // The offsets come from the program's output: each extreme renders
    // (nothing this far off) instead of overflowing.
    const offsets = [_]i32{ std.math.minInt(i32), std.math.minInt(i32) + 1, -1, 0, 1, std.math.maxInt(i32) };
    for (offsets) |v| for (offsets) |h| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
        defer t.deinit(alloc);
        t.width_px = 100;
        t.height_px = 60;
        var stream = t.vtStream();
        defer stream.deinit();
        var buf: [256]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&buf, "\x1b]133;A\x07$ a\r\n\x1b]133;C\x07" ++
            "\x1b_Ga=T,t=d,f=24,i=1,p=1,s=1,v=1,c=1,r=1;////\x1b\\" ++
            "\x1b_Ga=p,i=1,p=2,P=1,Q=1,V={d},H={d}\x1b\\" ++
            "\r\n\x1b]133;A\x07$ ", .{ v, h }));
        try t.setBlockMode(true);
        var state: RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &t);
        var it = state.imagePlacementIterator();
        var n: usize = 0;
        while (it.next()) |_| : (n += 1) {}
        try testing.expect(n >= 1 and n <= 2);
        try testing.expect(n == 2 or v != 0 or h != 0);
    };
}

test "render block: images are cut at the edge of their run of rows" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    t.width_px = 100;
    t.height_px = 60;
    const s = t.screens.active;

    // Screen rows: 0 "$ a" 1 "a0" 2 "a1" 3 "a2" 4 "$ b" 5 "$ c", and an
    // image 1 cell wide and 3 rows tall on "a0" to "a2".
    try block.testBlock(&t, "a", 3);
    try block.testBlock(&t, "b", 0);
    try block.testPrompt(&t, "c");
    const pixels = try alloc.alloc(u8, 10 * 30 * 3);
    @memset(pixels, 0);
    try s.kitty_images.addImage(io, alloc, s, .{
        .id = 1,
        .width = 10,
        .height = 30,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    const pin = try s.pages.trackPin(s.pages.pin(.{ .screen = .{ .x = 5, .y = 1 } }).?);
    try s.kitty_images.addPlacement(io, alloc, s, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 3,
    });
    try t.setBlockMode(true);

    // "$ c" / rule / "$ b" / rule / "$ a" / "a0": only the image's first
    // row is on screen, so only its top third is drawn there.
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ c\n---\n$ b\n---\n$ a\na0\n");
    {
        var it = state.imagePlacementIterator();
        const p = it.next().?;
        try testing.expect(it.next() == null);
        try testing.expectEqual(5, p.x);
        try testing.expectEqual(5, p.y);
        try testing.expectEqual(1, p.rows);
        try testing.expectEqual(10, p.height);
        try testing.expectEqual(0, p.source_y);
        try testing.expectEqual(10, p.source_height);
    }

    // Scrolled down into history, the whole image is on screen.
    s.scroll(.{ .delta_row = 1 });
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ c\n---\n$ a\na0\na1\na2\n");
    {
        var it = state.imagePlacementIterator();
        const p = it.next().?;
        try testing.expect(it.next() == null);
        try testing.expectEqual(3, p.y);
        try testing.expectEqual(3, p.rows);
        try testing.expectEqual(30, p.height);
        try testing.expectEqual(30, p.source_height);
    }
}

/// The captured rows and cursor row as text, for comparing render states.
fn testDump(state: *const RenderState, out: *std.Io.Writer) !void {
    for (0..state.rows) |y| {
        var buf: [256]u8 = undefined;
        try out.print("{s}\n", .{try testRow(state, &buf, y)});
    }
    if (state.cursor.viewport) |c| try out.print("cursor {} {}\n", .{ c.x, c.y });
}

test "render block: row bits match the rows" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var rows: [RowBits.len]page.Row = undefined;
    for (0..2000) |_| {
        for (&rows) |*r| {
            r.* = @bitCast(rand.int(u64));
        }
        const g: RowBits = .load(&rows);
        for (rows, 0..) |r, k| {
            const bit = @as(u8, 1) << @intCast(k);
            try testing.expectEqual(r.dirty, g.dirty & bit != 0);
            try testing.expectEqual(r.semantic_prompt == .prompt, g.prompts & bit != 0);
        }
        try testing.expectEqual(g.dirty, RowBits.dirtyBits(&rows));
        const n = rand.uintLessThan(usize, 12);
        for (0..RowBits.len) |k| {
            const bit = @as(u8, 1) << @intCast(k);
            try testing.expectEqual(k < n, RowBits.first(n) & bit != 0);
        }
        const before = rows;
        g.clearDirty(&rows);
        for (rows, before) |r, b| {
            try testing.expect(!r.dirty);
            var expected = b;
            expected.dirty = false;
            try testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(r)));
        }
        const y = rand.uintLessThan(usize, 30);
        const row0 = rand.uintLessThan(usize, 30);
        for (0..RowBits.len) |k| {
            const bit = @as(u8, 1) << @intCast(k);
            try testing.expectEqual(row0 + k > y, RowBits.after(y, row0) & bit != 0);
        }
    }
}

test "render block: updates that skip the layout match full updates" {
    // A short screen, and one with whole groups of rows (see `RowBits`).
    try testSkipLayout(6, 0xb10c);
    try testSkipLayout(19, 0xb10d);
}

fn testSkipLayout(rows: u16, seed: u64) !void {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = rows,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);

    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();

    try t.setBlockMode(true);
    for (0..1200) |step| {
        var stream = t.vtStream();
        defer stream.deinit();
        switch (rand.uintLessThan(u8, 20)) {
            0 => try block.testBlock(&t, "c", rand.uintLessThan(usize, 9)),
            1 => try block.testPrompt(&t, "p"),
            2 => stream.nextSlice("x"),
            3 => stream.nextSlice("\r\n"),
            // Write somewhere else in the active area, then come back.
            4 => stream.nextSlice("\x1b7\x1b[2;3Hzz\x1b8"),
            5 => stream.nextSlice("\x1b[1;1H"),
            6 => stream.nextSlice("\x1b[6;1H"),
            7 => s.scroll(.{ .delta_row = @as(isize, rand.intRangeAtMost(i8, -4, 4)) }),
            8 => s.scroll(.{ .delta_prompt = if (rand.boolean()) 1 else -1 }),
            9 => s.scroll(.active),
            10 => stream.nextSlice("\x1b[2K"),
            // A prompt mark with nothing printed after it.
            11 => stream.nextSlice("\x1b]133;A\x07"),
            12 => stream.nextSlice("\x1b]133;C\x07"),
            // Write below the cursor without moving it, or erase there.
            13 => stream.nextSlice("\x1b7\x1b[6;4Hq\x1b8"),
            14 => stream.nextSlice("\x1b7\x1b[6;1H\x1b[2K\x1b8"),
            15 => stream.nextSlice("\x1b7\x1b[15;4Hq\x1b8"),
            16 => stream.nextSlice("\x1b[15;1H"),
            // Erase below the cursor, so rows below it are free.
            17 => stream.nextSlice("\x1b[J"),
            18 => stream.nextSlice("\x1b7\x1b[12;2Hq\x1b8"),
            // Nothing changes: the next update must skip the layout.
            else => {},
        }

        try state.update(alloc, &t);
        var fresh: RenderState = .empty;
        defer fresh.deinit(alloc);
        try fresh.update(alloc, &t);

        var a: std.Io.Writer.Allocating = .init(alloc);
        defer a.deinit();
        var b: std.Io.Writer.Allocating = .init(alloc);
        defer b.deinit();
        try testDump(&state, &a.writer);
        try testDump(&fresh, &b.writer);
        testing.expectEqualStrings(b.written(), a.written()) catch |err| {
            std.debug.print("rows {} step {}\n", .{ rows, step });
            return err;
        };
    }
}

test "render block: output into a tall block while scrolled rebuilds only what shows it" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 8,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);

    // History, then a running command taller than the window.
    for (0..4) |_| try block.testBlock(&t, "h", 5);
    try block.testBlock(&t, "run", 30);
    try t.setBlockMode(true);

    var state: RenderState = .empty;
    defer state.deinit(alloc);

    // From following, down into the history under the block, then up into
    // the block's older output. Neither shows the newest line, where the
    // output goes, so no row changes.
    const scrolls = [_]struct { delta: isize, rows: []const u8 }{
        .{ .delta = 12, .rows = "h3\nh4\n---\n$ h\nh0\nh1\nh2\nh3\n" },
        .{ .delta = -16, .rows = "run10\nrun11\nrun12\nrun13\nrun14\nrun15\nrun16\nrun17\n" },
    };
    for (scrolls) |scroll| {
        t.scrollToActive();
        t.scrollViewport(.{ .delta = scroll.delta });
        try state.update(alloc, &t);
        try testExpectRows(&state, scroll.rows);

        for (0..3) |i| {
            state.dirty = .false;
            @memset(state.row_data.items(.dirty), false);
            {
                var stream = t.vtStream();
                defer stream.deinit();
                var buf: [32]u8 = undefined;
                stream.nextSlice(try std.fmt.bufPrint(&buf, "more{d}\r\n", .{i}));
            }
            try state.update(alloc, &t);
            for (state.row_data.items(.dirty), 0..) |d, y| testing.expect(!d) catch |err| {
                std.debug.print("output {}: row {} rebuilt\n", .{ i, y });
                return err;
            };
            try testing.expect(state.dirty != .full);
            try testExpectRows(&state, scroll.rows);

            // And they show what a full update shows.
            var fresh: RenderState = .empty;
            defer fresh.deinit(alloc);
            try fresh.update(alloc, &t);
            var a: std.Io.Writer.Allocating = .init(alloc);
            defer a.deinit();
            var b: std.Io.Writer.Allocating = .init(alloc);
            defer b.deinit();
            try testDump(&state, &a.writer);
            try testDump(&fresh, &b.writer);
            try testing.expectEqualStrings(b.written(), a.written());
        }
    }
}

test "render block: a wrapped row joins the next page's row shown below it" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // A one-line block on the last row of a page, wrapping onto the first
    // row of the next page, shown as two rows in a row.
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
    }
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try state.string(&buf.writer, null);
    try testing.expect(std.mem.indexOf(u8, buf.written(), "$      foobar") != null);
}

test "render block: many rewritten rows not shown don't stay dirty" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 12,
        .rows = 16,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    const s = t.screens.active;

    // History, then a running command taller than the window, scrolled
    // into history: none of its rows show.
    for (0..4) |_| try block.testBlock(&t, "h", 5);
    try block.testBlock(&t, "run", 30);
    try t.setBlockMode(true);
    t.scrollViewport(.{ .delta = 20 });

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Rewrite twelve rows above the cursor in place, then put it back.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b7\x1b[2;1H");
        for (0..12) |_| stream.nextSlice("again\r\n");
        stream.nextSlice("\x1b8");
    }
    try state.update(alloc, &t);

    var y: usize = 0;
    while (y < s.pages.rows) : (y += 1) {
        const p = s.pages.pin(.{ .active = .{ .y = @intCast(y) } }).?;
        testing.expect(!p.rowAndCell().row.dirty) catch |err| {
            std.debug.print("active row {} still dirty\n", .{y});
            return err;
        };
    }
}

test "render block: moving the cursor along a row reuses the layout" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 6 });
    defer t.deinit(alloc);
    for (0..3) |_| try block.testBlock(&t, "h", 2);
    try block.testPrompt(&t, "abc");

    try t.setBlockMode(true);
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    const y = state.cursor.viewport.?.y;

    // Typing and moving left: the cursor follows, the layout stays.
    for ([_][]const u8{ "d", "\x1b[D", "\x1b[D", "e" }) |input| {
        {
            var stream = t.vtStream();
            defer stream.deinit();
            stream.nextSlice(input);
        }
        const layouts = block.test_layouts;
        try state.update(alloc, &t);
        try testing.expectEqual(layouts, block.test_layouts);
        const c = state.cursor.viewport.?;
        try testing.expectEqual(y, c.y);
        try testing.expectEqual(t.screens.active.cursor.x, c.x);
    }
}

test "render block: a write below the cursor reuses the layout unless it moves the block's end" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 7 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");
    {
        // Output under the prompt, and the cursor back on the prompt.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\r\nx1\r\nx2\x1b[2A");
    }
    try t.setBlockMode(true);
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\nx1\nx2\n---\n$ a\na0\n~\n");

    // A write to a row of the block below the cursor: only that row.
    const writes = [_]struct { input: []const u8, relayout: bool, rows: []const u8 }{
        .{ .input = "\x1b7\x1b[4;1Hz\x1b8", .relayout = false, .rows = "$ b\nz1\nx2\n---\n$ a\na0\n~\n" },
        // Below the block's last row: the block now ends there.
        .{ .input = "\x1b7\x1b[7;1Hy\x1b8", .relayout = true, .rows = "$ b\nz1\nx2\n\ny\n---\n$ a\n" },
    };
    for (writes) |w| {
        {
            var stream = t.vtStream();
            defer stream.deinit();
            stream.nextSlice(w.input);
        }
        const layouts = block.test_layouts;
        try state.update(alloc, &t);
        try testing.expectEqual(w.relayout, block.test_layouts != layouts);
        try testExpectRows(&state, w.rows);
    }
}

test "render block: moving the overscan from below to above restages every row" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    try block.testBlock(&t, "a", 3);
    try block.testBlock(&t, "b", 3);
    try block.testPrompt(&t, "c");

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    state.overscan_request = .{ .above = 0, .below = 1 };
    try state.update(alloc, &t);
    @memset(state.row_data.items(.dirty), false);
    state.dirty = .false;

    // The same number of row data entries, so nothing else redraws, and a
    // scroll of a row, so the rows staged at the new indices could match
    // the old ones by chance.
    state.overscan_request = .{ .above = 1, .below = 0 };
    t.screens.active.scroll(.{ .delta_row = 1 });
    try state.update(alloc, &t);
    for (state.row_data.items(.dirty)[state.viewportStart()..][0..state.rows]) |d| {
        try testing.expect(d);
    }
}

test "render block: erasing history ends a drag's highlight" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 1);
    try block.testPrompt(&t, "c");
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testDrag(s, block.pinAt(s, 0).?, block.pinAt(s, 2).?);
    try state.update(alloc, &t);
    try testing.expect(state.row_data.items(.selection)[state.viewportStart()] != null);

    t.eraseDisplay(.scrollback, false);
    try state.update(alloc, &t);
    for (state.row_data.items(.selection)[state.viewportStart()..][0..state.rows]) |sel| {
        try testing.expect(sel == null);
    }
}

test "render block: dragging back to the pressed cell ends a drag across blocks" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    try t.setBlockMode(true);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");
    const s = t.screens.active;

    const press = block.pinAt(s, 0).?;
    try testDrag(s, press, block.pinAt(s, 2).?);
    try testing.expect(s.selectionPreview() != null);

    // Back on the pressed cell the gesture computes no selection.
    try testing.expect((try block.testDrag(s, press, .{ .x = press.x, .y = 0 }, null)) == null);
    try testing.expect(s.selectionPreview() == null);
}

test "render block: a drag across blocks shows the rows between its ends" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 2);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ c\n---\n$ b\nb0\nb1\n---\n$ a\na0\n");

    // Press on b0 at column 1, drag to a0 at column 0: in printed order
    // those are the other way around, and cover other rows.
    var start = block.pinAt(s, 3).?;
    start.x = 1;
    const end = block.pinAt(s, 7).?;
    try testDrag(s, start, end);
    try testing.expect(s.selection == null);
    try state.update(alloc, &t);

    const sels = state.row_data.items(.selection);
    const want = [_]?[2]u16{ null, null, null, .{ 1, 9 }, .{ 0, 9 }, .{ 0, 9 }, .{ 0, 9 }, .{ 0, 0 } };
    for (want, sels[0..8], 0..) |w, got, y| {
        const same = if (w) |a| if (got) |b| a[0] == b[0] and a[1] == b[1] else false else got == null;
        if (!same) {
            std.debug.print("row {}: want {any} got {any}\n", .{ y, w, got });
            return error.TestUnexpectedResult;
        }
    }

    // Releasing the button ends the drag and its highlight.
    try testing.expect(s.endSelectionDrag());
    try state.update(alloc, &t);
    for (state.row_data.items(.selection)[0..8]) |sel| try testing.expect(sel == null);
}

test "render block: drags across blocks highlight from end to end as shown" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "alpha beta", 0);
    try block.testPrompt(&t, "hello world");
    try t.setBlockMode(true);
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ hello world\n---\n$ alpha beta\n~\n~\n~\n");

    // Pressed on "hello" (display row 0) and dragged to "alpha" (row 2),
    // with one, two and three clicks. The gesture orders the ends as the
    // screen shows them: from the upper end to the lower one. Printed
    // order puts "alpha beta", the older block, first, and so would
    // highlight from the end of "hello" to the start of "alpha".
    const Case = struct {
        clicks: usize,
        press: [2]u16,
        press_frac: f64,
        to: [2]u16,
        to_frac: f64,
        want: [3][2]u16,
    };
    const time = std.Io.Timestamp.now(testing.io, .awake);
    for ([_]Case{
        // Cells: from the left part of column 3 to the right part of
        // column 5, so the cell threshold includes both.
        .{ .clicks = 1, .press = .{ 3, 0 }, .press_frac = 0.2, .to = .{ 5, 2 }, .to_frac = 0.8, .want = .{ .{ 3, 19 }, .{ 0, 19 }, .{ 0, 5 } } },
        // Words: from the start of "hello" to the end of "alpha".
        .{ .clicks = 2, .press = .{ 3, 0 }, .press_frac = 0.5, .to = .{ 3, 2 }, .to_frac = 0.5, .want = .{ .{ 2, 19 }, .{ 0, 19 }, .{ 0, 6 } } },
        // Lines: from the start of the upper line to the end of the lower.
        // On a prompt row a triple-click leaves out the prompt itself.
        .{ .clicks = 3, .press = .{ 3, 0 }, .press_frac = 0.5, .to = .{ 3, 2 }, .to_frac = 0.5, .want = .{ .{ 2, 19 }, .{ 0, 19 }, .{ 0, 11 } } },
        // Words onto an empty cell: scan toward the press, stopping at
        // the pointer block's edge. "beta" is the first word to the left.
        .{ .clicks = 2, .press = .{ 3, 0 }, .press_frac = 0.5, .to = .{ 15, 2 }, .to_frac = 0.5, .want = .{ .{ 2, 19 }, .{ 0, 19 }, .{ 0, 11 } } },
    }) |c| {
        var gesture: SelectionGesture = .init;
        defer gesture.deinit(&t);
        var press = block.pinAt(s, c.press[1]).?;
        press.x = c.press[0];
        for (0..c.clicks) |_| _ = try gesture.press(&t, .{
            .time = time,
            .pin = press,
            .xpos = (@as(f64, @floatFromInt(c.press[0])) + c.press_frac) * 10,
            .ypos = 10,
            .max_distance = 10,
            .repeat_interval = std.math.maxInt(u64),
            .word_boundary_codepoints = &.{' '},
        });
        const drag = gesture.dragAtViewport(&t, .{
            .viewport = .{ .x = c.to[0], .y = c.to[1] },
            .xpos = (@as(f64, @floatFromInt(c.to[0])) + c.to_frac) * 10,
            .ypos = 60,
            .rectangle = false,
            .word_boundary_codepoints = &.{' '},
            .geometry = .{ .columns = 20, .cell_width = 10, .padding_left = 0, .screen_height = 120 },
        });
        try testing.expect(drag == .across);
        try s.selectDrag(drag);
        try state.update(alloc, &t);
        const sels = state.row_data.items(.selection);
        for (c.want, sels[0..3]) |want, got| try testing.expectEqual(want, got.?);
        try testing.expect(s.endSelectionDrag());
    }
}

test "render block: a drag's ends are its press and its pointer" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 2);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;
    const at = struct {
        fn f(sc: *Screen, y: usize, x: u16) PageList.Pin {
            var p = block.pinAt(sc, y).?;
            p.x = x;
            return p;
        }
    }.f;

    // A word drag from b0 down into a0: the words are put in the order
    // the screen shows them, from b0's start to a0's end. Both ends stay.
    const press = at(s, 3, 1);
    const b0_start = at(s, 3, 0);
    const a0_end = at(s, 7, 1);
    try testing.expect((try block.testDrag(s, press, .{ .x = 0, .y = 7 }, .init(b0_start, a0_end, false))) == null);
    var drag = s.selectionPreview().?;
    try testing.expect(drag.start().eql(b0_start) and drag.end().eql(a0_end));

    // A plain drag's cell threshold moves an end a cell in printed order,
    // away from the other end. Down from b1's last cell, leaving it out
    // moves the start to the next printed cell, the first of block c: the
    // highlight starts at the press instead.
    const b1_last = at(s, 4, 9);
    try testing.expect((try block.testDrag(s, b1_last, .{ .x = 1, .y = 7 }, .init(at(s, 0, 0), at(s, 7, 1), false))) == null);
    drag = s.selectionPreview().?;
    try testing.expect(drag.start().eql(b1_last) and drag.end().eql(at(s, 7, 1)));

    // Down from c to b's first cell, leaving it out moves the end to the
    // cell printed before it, the last of block a: the highlight ends at
    // the edge of b, the pointer's block.
    try testing.expect((try block.testDrag(s, at(s, 0, 3), .{ .x = 0, .y = 2 }, .init(at(s, 0, 3), at(s, 7, 9), false))) == null);
    drag = s.selectionPreview().?;
    try testing.expect(drag.start().eql(at(s, 0, 3)) and drag.end().eql(at(s, 2, 0)));

    // Within one block both ends stay in it: here the threshold moved the
    // start to the cell after the press, the first of the newer block.
    const last_a = at(s, 7, 9);
    const within = (try block.testDrag(s, last_a, .{ .x = 3, .y = 7 }, .init(at(s, 2, 0), at(s, 7, 3), false))).?;
    try testing.expect(within.start().eql(last_a));
    try testing.expect(s.selectionPreview() == null);
}

test "render block: Select All shows the cells it selects" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 2);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ c\n---\n$ b\nb0\nb1\n---\n$ a\na0\n");

    // A drag across blocks first, then Select All: a printed range from
    // the first row to the prompt row's last cell. The prompt row is shown
    // first, from its start.
    try testDrag(s, block.pinAt(s, 3).?, block.pinAt(s, 7).?);
    try state.update(alloc, &t);
    const all = s.selectAll().?;
    try s.select(all);
    try state.update(alloc, &t);
    const end_x: u16 = all.end().x;
    const sels = state.row_data.items(.selection);
    const want = [_]?[2]u16{ .{ 0, end_x }, null, .{ 0, 9 }, .{ 0, 9 }, .{ 0, 9 }, null, .{ 0, 9 }, .{ 0, 9 } };
    for (want, sels[0..8], 0..) |w, got, y| {
        const same = if (w) |a| if (got) |b| a[0] == b[0] and a[1] == b[1] else false else got == null;
        if (!same) {
            std.debug.print("row {}: want {any} got {any}\n", .{ y, w, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "render block: a drag with both ends off screen highlights the rows between" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 3);
    for (0..4) |_| try block.testBlock(&t, "m", 1);
    try block.testBlock(&t, "b", 3);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;

    // From b's last row down to a's last row, then the wheel moves both
    // ends off screen: b above the region, a below it.
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    const b2 = block.pinAt(s, 5).?;
    s.scroll(.bottom);
    try state.update(alloc, &t);
    const a2 = block.pinAt(s, 5).?;
    try testDrag(s, b2, a2);
    s.scroll(.{ .delta_row = -4 });
    try state.update(alloc, &t);
    try testing.expect(s.viewportPoint(b2) == null and s.viewportPoint(a2) == null);

    // The whole region is between them; the pinned prompt and its rule
    // aren't.
    const sels = state.row_data.items(.selection);
    try testing.expect(sels[0] == null and sels[1] == null);
    for (sels[2..6], 2..) |sel, y| {
        const kind = state.row_data.items(.kind)[y];
        if (kind == .blank) continue;
        const ok = if (sel) |b| b[0] == 0 and b[1] == 9 else false;
        if (!ok) {
            std.debug.print("row {} {}: {any}\n", .{ y, kind, sel });
            return error.TestUnexpectedResult;
        }
    }
}

test "render block: a drag highlight starts at the first half of a wide character" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ \x1b]133;B\x07w\r\n\x1b]133;C\x07x\u{4e2d}y\r\n");
    }
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ c\n---\n$ w\nx\u{4e2d} y\n---\n$ a\n");

    // Pressed on the second half of the wide character, dragged down into
    // the older block.
    var press = block.pinAt(s, 3).?;
    press.x = 2;
    try testing.expectEqual(.spacer_tail, press.rowAndCell().cell.wide);
    try testDrag(s, press, block.pinAt(s, 5).?);
    try state.update(alloc, &t);
    try testing.expectEqual(@as(u16, 1), state.row_data.items(.selection)[3].?[0]);
}

test "render block: a drag highlight survives its rows' page being rebuilt" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testBlock(&t, "b", 2);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;
    var state: RenderState = .empty;
    defer state.deinit(alloc);

    try testDrag(s, block.pinAt(s, 3).?, block.pinAt(s, 7).?);
    try state.update(alloc, &t);
    const before = state.row_data.items(.selection)[5];
    try testing.expect(before != null);

    // Output that needs more room moves the page's rows to a new page.
    const node = block.pinAt(s, 3).?.node;
    const moved = try s.increaseCapacity(node, .styles);
    try testing.expect(moved != node);
    try testing.expect(s.selectionPreview().?.start().node == moved);
    try state.update(alloc, &t);
    try testing.expect(state.row_data.items(.selection)[5] != null);
}

test "render block: moving the overscan above the viewport moves the rows" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 5 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "old", 1);
    try block.testPrompt(&t, "cur");
    try t.setBlockMode(true);

    // The same number of rows requested, moved from below to above.
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    state.overscan_request = .{ .above = 0, .below = 2 };
    try state.update(alloc, &t);
    state.overscan_request = .{ .above = 2, .below = 0 };
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ cur\n---\n$ old\nold0\n~\n");
    const vp = state.viewportStart();
    for (state.row_data.items(.cells)[vp..][0..5]) |cells| try testing.expectEqual(@as(usize, 12), cells.len);
}

test "render block: a drag whose press scrolled away stops at the right edge" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    for (0..6) |_| try block.testBlock(&t, "h", 3);
    try block.testPrompt(&t, "c");
    try t.setBlockMode(true);
    const s = t.screens.active;

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Press on the newest history block's first output row, then scroll
    // down (older) until it is above the scrolling region, hidden under
    // the pinned prompt and rule; the pointer is on the prompt.
    const press = block.pinAt(s, 3).?;
    s.scroll(.{ .delta_row = 4 });
    try state.update(alloc, &t);
    try testing.expect(s.viewportPoint(press) == null);
    try testDrag(s, press, block.pinAt(s, 0).?);
    try state.update(alloc, &t);

    // Only the prompt and the rule under it, not the region.
    const sels = state.row_data.items(.selection);
    try testing.expect(sels[0] != null);
    try testing.expect(sels[1] != null);
    for (sels[2..8], 2..) |sel, y| testing.expect(sel == null) catch |err| {
        std.debug.print("row {} selected\n", .{y});
        return err;
    };

    // Across the rule on row 6 into the next block, then back within one
    // block: the rule isn't selected any more. A selection change redraws
    // every row today, which also drops the rule's highlight; clearing the
    // dirty flag checks the selection marking alone.
    s.scroll(.active);
    try state.update(alloc, &t);
    try testing.expect(block.pinAt(s, 6) == null);
    try testDrag(s, block.pinAt(s, 3).?, block.pinAt(s, 7).?);
    try state.update(alloc, &t);
    try testing.expect(state.row_data.items(.selection)[6] != null);
    try testDrag(s, block.pinAt(s, 3).?, block.pinAt(s, 4).?);
    s.dirty = .{};
    try state.update(alloc, &t);
    try testing.expect(state.row_data.items(.selection)[6] == null);
}

test "render block: cropping keeps an image's pixels where they were" {
    // Three rows of 20 pixels; the image is 10 pixels tall, 25 pixels
    // down from the top of its first row. Cutting off the first row leaves
    // it 5 pixels into the new first row, uncut.
    var p: RenderState.ImagePlacement = undefined;
    p.rows = 3;
    p.offset_y = 25;
    p.height = 10;
    p.source_y = 0;
    p.source_height = 10;
    try testing.expect(cropRows(&p, 0, 1, 2, 20));
    try testing.expectEqual(2, p.rows);
    try testing.expectEqual(5, p.offset_y);
    try testing.expectEqual(10, p.height);
    try testing.expectEqual(0, p.source_y);
    try testing.expectEqual(10, p.source_height);
}

test "render block: image clipping uses the full dimension range" {
    const rows: block.ImageRows = .{ .first = 100, .len = 10, .block_first = 10, .block_last = 200 };
    try testing.expect(rows.clip(9, 0, std.math.maxInt(u32)) == null);
    try testing.expect(rows.clip(201, -100, std.math.maxInt(u32)) == null);
    try testing.expect(rows.clip(100, 0, 0) == null);
    const tall = rows.clip(50, 2, std.math.maxInt(u32)).?;
    try testing.expectEqual(@as(i64, -48), tall.top);
    try testing.expectEqual(@as(i64, 0), tall.first);
    try testing.expectEqual(@as(i64, 9), tall.last);
    try testing.expect(rows.clip(100, std.math.maxInt(i32), 1) == null);
    try testing.expect(rows.clip(100, std.math.minInt(i32), 1) == null);
    const negative = rows.clip(100, std.math.minInt(i32), std.math.maxInt(u32)).?;
    try testing.expectEqual(@as(i64, 0), negative.first);
    try testing.expectEqual(@as(i64, 9), negative.last);
}

test "render block: image cropping has defined empty and large dimensions" {
    var p: RenderState.ImagePlacement = undefined;
    p.rows = std.math.maxInt(u32);
    p.offset_y = 0;
    p.height = std.math.maxInt(u32);
    p.source_y = 0;
    p.source_height = std.math.maxInt(u32);
    try testing.expect(cropRows(&p, 0, 2, 3, 20));
    try testing.expectEqual(@as(u32, 40), p.source_y);
    try testing.expectEqual(@as(u32, 40), p.source_height);
    try testing.expectEqual(@as(u32, 40), p.height);
    try testing.expectEqual(@as(u32, 2), p.rows);

    p.offset_y = 0;
    p.height = 0;
    try testing.expect(!cropRows(&p, 0, 0, 0, 20));
    p.height = std.math.maxInt(u32);
    try testing.expect(!cropRows(&p, std.math.minInt(i32), 0, 0, std.math.maxInt(u32)));
}

test "render block: an image placed relative to a virtual placement stays in its block" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    t.width_px = 100;
    t.height_px = 60;
    t.modes.set(.grapheme_cluster, true);
    const s = t.screens.active;

    const pixels = try alloc.alloc(u8, 3);
    @memset(pixels, 0);
    try s.kitty_images.addImage(io, alloc, s, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    try s.kitty_images.addPlacement(io, alloc, s, 1, 1, .{
        .location = .{ .virtual = {} },
        .columns = 1,
        .rows = 1,
    });
    // Two rows tall, one row below the placeholder cell.
    try s.kitty_images.addPlacement(io, alloc, s, 1, 2, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .vertical_offset = 1,
        } },
        .columns = 1,
        .rows = 2,
    });

    // Screen rows: 0 "$ a" 1 "a0" (placeholder at column 3) 2 "a1" 3 "$ b".
    try block.testBlock(&t, "a", 2);
    s.cursorAbsolute(3, 1);
    try t.setAttribute(.{ .@"256_fg" = 1 });
    try t.setAttribute(.{ .@"256_underline_color" = 1 });
    try t.printString("\u{10EEEE}\u{0305}\u{0305}");
    try t.setAttribute(.{ .unset = {} });
    s.cursorAbsolute(0, 3);
    try block.testPrompt(&t, "b");
    try t.setBlockMode(true);

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\n---\n$ a\na0 \u{10EEEE}\na1\n~\n");

    // The child covers "a1" only, not the row shown under it.
    var it = state.imagePlacementIterator();
    var children: usize = 0;
    while (it.next()) |placed| {
        if (placed.protocol.kitty.kind != .relative) continue;
        children += 1;
        try testing.expectEqual(3, placed.x);
        try testing.expectEqual(4, placed.y);
        try testing.expectEqual(1, placed.rows);
        try testing.expect(placed.offset_y + placed.height <= 10);
    }
    try testing.expectEqual(1, children);
}

test "render block: the scrollbar is current after an edit below the cursor" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 8 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..4) |_| try block.testBlock(&t, "h", 3);
    try block.testPrompt(&t, "c");
    {
        // Two empty rows below the prompt.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\r\n\r\n\x1b[2A\x1b[4G");
    }
    try t.setBlockMode(true);
    s.scroll(.{ .delta_row = 2 });

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    _ = state.scrollbar(s);

    // A program writes two rows below the cursor and comes back.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b7\x1b[2Bxx\x1b8");
    }

    // Two updates before anyone asks for the scrollbar.
    try state.update(alloc, &t);
    try state.update(alloc, &t);
    try testing.expectEqual(s.scrollbar(), state.scrollbar(s));
}

test "render block: switching off and on again shows the block layout" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try t.setBlockMode(true);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\n---\n$ a\na0\n~\n~\n");
    try t.setBlockMode(false);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ a\na0\n$ b\n\n\n\n");
    try t.setBlockMode(true);
    try state.update(alloc, &t);
    try testExpectRows(&state, "$ b\n---\n$ a\na0\n~\n~\n");
}

test "render block: rule and blank rows have ids no content row has" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");
    try t.setBlockMode(true);
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Rows: "$ b", rule, "$ a", "a0", blank, blank. The renderer's row
    // cache (see `RenderState.Row.Id`) must not take a rule for a row of
    // text, a blank row for a rule, or one rule for another (one can be
    // highlighted and not the other).
    const rows = state.row_data.slice();
    const kinds = rows.items(.kind);
    try testing.expectEqual(RowKind.rule, kinds[1]);
    try testing.expectEqual(RowKind.blank, kinds[4]);
    for (0..state.rows) |i| for (0..state.rows) |j| {
        if (i == j) continue;
        try testing.expect(!state.row_data.get(i).id().eql(state.row_data.get(j).id()));
    };
}

test "render block: a scrollback limit of zero lays out again" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    const s = t.screens.active;
    try block.testBlock(&t, "a", 6);
    try block.testPrompt(&t, "b");
    try t.setBlockMode(true);

    // The history above the active area shows or not, though changing
    // the limit prunes nothing.
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    for ([_]?usize{ 0, null, 0 }) |limit| {
        s.pages.setMaxBytes(limit);
        try state.update(alloc, &t);
        try testing.expectEqual(s.scrollbar(), state.scrollbar(s));
    }
}

test "render block: a cleared selection ends a drag across blocks" {
    const alloc = testing.allocator;

    // Escape, typing with selection-clear-on-typing, clear_screen and a
    // right-click copy all clear the selection while the drag is held.
    for ([_]bool{ false, true }) |by_select| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
        defer t.deinit(alloc);
        try block.testBlock(&t, "a", 1);
        try block.testPrompt(&t, "b");
        try t.setBlockMode(true);
        const s = t.screens.active;
        const p_b = block.pinAt(s, 0).?;
        var p_a = block.pinAt(s, 2).?;
        p_a.x = 2;
        try testing.expect((try block.testDrag(s, p_b, .{ .x = 2, .y = 2 }, .init(p_b, p_a, false))) == null);
        try testing.expect(s.selectionPreview() != null);
        if (by_select) try s.select(null) else s.clearSelection();
        try testing.expect(s.selectionPreview() == null);

        // And the highlight is gone from the rows drawn.
        var state: RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &t);
        for (state.row_data.items(.selection)) |sel| try testing.expect(sel == null);
    }
}

test "render block: a selection ends a drag across blocks" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 6 });
    defer t.deinit(alloc);
    try block.testBlock(&t, "a", 1);
    try block.testPrompt(&t, "b");
    try t.setBlockMode(true);
    const s = t.screens.active;

    // Select All while a drag across blocks is held, then clear it: the
    // drag's highlight doesn't come back.
    const p_b = block.pinAt(s, 0).?;
    var p_a = block.pinAt(s, 2).?;
    p_a.x = 2;
    try testing.expect((try block.testDrag(s, p_b, .{ .x = 2, .y = 2 }, .init(p_b, p_a, false))) == null);
    try testing.expect(s.selectionPreview() != null);
    try s.select(s.selectAll());
    s.clearSelection();
    try testing.expect(s.selectionPreview() == null);
}

test "render block: the scrollbar is the screen's after a change" {
    const alloc = testing.allocator;

    // Each case updates, changes the screen without an update, and reads
    // the scrollbar: a scroll; block mode turned off with no scrollback (the
    // page list doesn't move, so its activity stays); a write below the
    // cursor, which moves where the current block ends.
    const Case = enum { scroll, off_no_scrollback, write_below };
    for ([_]Case{ .scroll, .off_no_scrollback, .write_below }) |c| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 10,
            .rows = 6,
            .max_scrollback_bytes = if (c == .off_no_scrollback) 0 else 10_000_000,
        });
        defer t.deinit(alloc);
        // A write below the cursor needs rows below it, and must make the
        // document taller than the window: one short block.
        for (0..if (c == .write_below) 1 else 5) |_| try block.testBlock(&t, "a", if (c == .write_below) 1 else 3);
        if (c == .write_below) {
            var stream = t.vtStream();
            defer stream.deinit();
            stream.nextSlice("\x1b]133;A\x07$ b\r\n\x1b]133;C\x07b0");
        } else try block.testPrompt(&t, "b");
        try t.setBlockMode(true);
        const s = t.screens.active;
        var state: RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &t);
        switch (c) {
            .scroll => s.scroll(.{ .delta_row = 4 }),
            .off_no_scrollback => try t.setBlockMode(false),
            .write_below => {
                var stream = t.vtStream();
                defer stream.deinit();
                stream.nextSlice("\x1b7\x1b[2Bbelow\x1b8");
            },
        }
        try testing.expectEqual(s.scrollbar(), state.scrollbar(s));
    }
}

test "render block: the layout follows the cursor's prompt state" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 12, .rows = 6 });
    defer t.deinit(alloc);
    {
        // The cursor's row is a prompt continuation over output, so the
        // cursor is at a prompt and the block is pinned. Clearing that row
        // drops its mark without a write: the command runs now.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ old\r\n\x1b]133;C\x07out0\r\nout1\r\nout2\r\nout3\r\n\x1b]133;D;0\x07" ++
            "\x1b]133;A\x07$ cur\r\n\x1b[2K\r\n\x1b[2K\x1b]133;A;k=s\x07\r\n\x1b]133;C\x07\x1b[A");
    }
    try t.setBlockMode(true);
    const s = t.screens.active;
    try testing.expect(s.cursorIsAtPrompt());
    s.scroll(.{ .delta_row = 1 });
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);
    {
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b7\x1b[A\x1b[0J\x1b8");
    }
    try testing.expect(!s.cursorIsAtPrompt());
    try state.update(alloc, &t);

    // The same rows as a new render state shows.
    var fresh: RenderState = .empty;
    defer fresh.deinit(alloc);
    try fresh.update(alloc, &t);
    for (0..state.rows) |y| {
        var a: [256]u8 = undefined;
        var b: [256]u8 = undefined;
        try testing.expectEqualStrings(
            try testRow(&fresh, &b, fresh.viewportStart() + y),
            try testRow(&state, &a, state.viewportStart() + y),
        );
    }
    try testing.expectEqual(s.scrollbar(), state.scrollbar(s));
}

/// The number of compressed pages of `s`.
fn testCompressed(s: *Screen) usize {
    var n: usize = 0;
    var node = s.pages.pages.first;
    while (node) |nd| : (node = nd.next) n += @intFromBool(nd.data == .compressed);
    return n;
}

test "render block: compression keeps the page a shown block starts on" {
    // A block shown from its second page: laying it out reads its first
    // page (its start), which shows no row. Compressing that page would
    // make every frame restore it.
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 8, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    const s = t.screens.active;

    for (0..1500) |_| try block.testBlock(&t, "s", 2);
    // Fill the cursor's page up to its last row, so the next block's
    // prompt row is that page's last row and its output starts the next.
    {
        var stream = t.vtStream();
        defer stream.deinit();
        var guard: usize = 0;
        while (guard < 100_000) : (guard += 1) {
            const p = s.cursor.page_pin.*;
            if (p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
    }
    const above = s.cursor.page_pin.node;
    // Seven rows: a whole scrolling region (8 rows less the pinned prompt
    // and its rule) from the next page, and too short to be a known extent.
    try block.testBlock(&t, "L", 6);
    const top: PageList.Pin = .{ .node = above.next.?, .y = 0 };
    for (0..1500) |_| try block.testBlock(&t, "s", 2);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);

    s.scroll(.{ .pin = top });
    try testing.expectEqual(@as(?usize, 2), block.displayY(s, top));

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    if (t.compress(.full) == .unsupported) return error.SkipZigTest;
    const compressed = testCompressed(s);
    try testing.expect(compressed > 0);
    try testing.expect(above.data != .compressed);

    // A frame after a one-row scroll and back computes the layout.
    s.scroll(.{ .delta_row = 1 });
    s.scroll(.{ .delta_row = -1 });
    try state.update(alloc, &t);
    try testing.expectEqual(compressed, testCompressed(s));
}

test "render block: compression keeps the pages a held drag's ends are on" {
    // Both ends of a held drag across blocks are off screen: placing the
    // highlight reads their rows and block starts.
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 8, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    const s = t.screens.active;
    for (0..3000) |_| try block.testBlock(&t, "s", 2);
    try block.testPrompt(&t, "");
    try t.setBlockMode(true);
    try testing.expect(s.pages.totalPages() > 8);
    // A middle page whose first row isn't a prompt, so the block of a
    // drag end on it starts on the page before. Compression always keeps
    // the first page (the far end of the document, for the scrollbar).
    var mid = s.pages.pages.first.?.next.?.next.?.next.?.next.?;
    var guard: usize = 0;
    while (mid.page().getRow(0).semantic_prompt == .prompt) : (guard += 1) {
        try testing.expect(guard < 3);
        mid = mid.next.?;
    }
    const a: PageList.Pin = .{ .node = mid, .y = 0 };
    const b: PageList.Pin = .{ .node = mid, .y = 20 }; // another block (3-row blocks)
    try s.selectDrag(.{ .across = .{ .ends = .{ a, b }, .rectangle = false } });
    s.scroll(.active);
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    if (t.compress(.full) == .unsupported) return error.SkipZigTest;
    const compressed = testCompressed(s);
    try testing.expect(compressed > 0);
    try testing.expect(mid.data != .compressed);
    try testing.expect(mid.prev.?.data != .compressed);
    try state.update(alloc, &t);
    try testing.expectEqual(compressed, testCompressed(s));

    // Once the drag ends, the page can be compressed.
    _ = s.endSelectionDrag();
    try state.update(alloc, &t);
    if (t.compress(.full) == .unsupported) return error.SkipZigTest;
    try testing.expect(mid.data == .compressed);
}

test "render block: an image whose anchor isn't shown keeps its page resident" {
    // The image's lower rows are shown from the next page; placing it reads
    // its block next to its anchor, on a page that shows no row.
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;
    const alloc = testing.allocator;
    // Before the image: nothing (its prompt on the anchor's page), or a
    // block output a page long (its prompt pages above).
    for ([_]usize{ 0, 400 }) |lead| {
        var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 8, .max_scrollback_bytes = null });
        defer t.deinit(alloc);
        t.width_px = 800;
        t.height_px = 80;
        const s = t.screens.active;
        for (0..1500) |_| try block.testBlock(&t, "s", 2);
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b]133;A\x07$ a\r\n\x1b]133;C\x07");
        for (0..lead) |_| stream.nextSlice("o\r\n");
        // The image's anchor is its page's last row.
        var guard: usize = 0;
        while (guard < 100_000) : (guard += 1) {
            const p = s.cursor.page_pin.*;
            if (p.y + 1 == p.node.page().capacity.rows) break;
            stream.nextSlice("x\r\n");
        }
        const anchor_page = s.cursor.page_pin.node;
        stream.nextSlice("\x1b_Ga=T,t=d,f=24,i=1,p=1,s=1,v=1,c=1,r=30,C=1;////\x1b\\");
        for (0..40) |_| stream.nextSlice("i\r\n");
        stream.nextSlice("\x1b]133;D\x07");
        for (0..1500) |_| try block.testBlock(&t, "s", 2);
        try block.testPrompt(&t, "");
        try t.setBlockMode(true);

        // Rows 5.. of the image, on the next page, at the region's top.
        const top: PageList.Pin = .{ .node = anchor_page.next.?, .y = 4 };
        s.scroll(.{ .pin = top });
        try testing.expectEqual(@as(?usize, 2), block.displayY(s, top));
        var state: RenderState = .empty;
        defer state.deinit(alloc);
        try state.update(alloc, &t);
        var it = state.imagePlacementIterator();
        var n: usize = 0;
        while (it.next()) |_| : (n += 1) {}
        try testing.expect(n >= 1);

        if (t.compress(.full) == .unsupported) return error.SkipZigTest;
        const compressed = testCompressed(s);
        try testing.expect(compressed > 0);
        s.scroll(.{ .delta_row = 1 });
        s.scroll(.{ .delta_row = -1 });
        try state.update(alloc, &t);
        try testing.expectEqual(compressed, testCompressed(s));
    }
}
