/// SurfaceMouse represents mouse helper functionality for the core surface.
///
/// It's currently small in scope; its purpose is to isolate mouse logic that
/// has gotten a bit complex (e.g. pointer shape handling for key events), but
/// the intention is to grow it later so that we can better test said logic).
const SurfaceMouse = @This();

const std = @import("std");
const builtin = @import("builtin");
const apprt = @import("apprt.zig");
const input = @import("input.zig");
const rendererpkg = @import("renderer.zig");
const terminal = @import("terminal/main.zig");
const MouseShape = terminal.MouseShape;

/// For processing key events; the key that was physically pressed on the
/// keyboard.
physical_key: input.Key,

/// The mouse event tracking mode, if any.
mouse_event: terminal.MouseEvent,

/// The current terminal's mouse shape.
mouse_shape: MouseShape,

/// The last mods state when the last mouse button (whatever it was) was
/// pressed or release.
mods: input.Mods,

/// True if the mouse position is currently over a link.
over_link: bool,

/// True if the mouse pointer is currently hidden.
hidden: bool,

/// Translates key state to mouse shape, called during key events. This mainly
/// handles overrides on key presses depending on whether or not we are in
/// mouse tracking mode, however it is also responsible for resetting cursor
/// state on any particular key releases.
///
/// null is returned when the mouse shape does not need changing.
pub fn keyToMouseShape(self: SurfaceMouse) ?MouseShape {
    // Filter for appropriate key events
    if (!eligibleMouseShapeKeyEvent(self.physical_key)) return null;

    // Exceptions: link hover or hidden state overrides any other shape
    // processing and does not change state.
    //
    // TODO: As we unravel mouse state, we can fix this to be more explicit.
    if (self.over_link or self.hidden) {
        return null;
    }

    // Handle possible overrides depending on mouse tracking state.
    switch (self.mouse_event != .none) {
        true => {
            // In mouse tracking mode
            if (isMouseModeOverrideState(self.mods) and isRectangleSelectState(self.mods)) {
                // Crosshair (rectangle select), only set if we are also
                // overriding (e.g. shift+ctrl+alt)
                return .crosshair;
            } else if (isMouseModeOverrideState(self.mods)) {
                // Normal override state
                return .text;
            }
        },

        false => {
            // Default terminal mode
            if (isRectangleSelectState(self.mods)) {
                // Crosshair (rectangle select)
                return .crosshair;
            } else if (isMouseModeOverrideState(self.mods)) {
                // Shift shows an I-beam so selection is obvious even when
                // the application cursor is not text (OSC 22). Release
                // restores mouse_shape below.
                return .text;
            }
        },
    }

    // No overrides means we just revert back to the stored terminal mouse
    // shape. Note that this may be different than what has been currently sent
    // to the apprt, so this will force the reset.
    return self.mouse_shape;
}

fn eligibleMouseShapeKeyEvent(physical_key: input.Key) bool {
    return physical_key.ctrlOrSuper() or
        physical_key.leftOrRightShift() or
        physical_key.leftOrRightAlt();
}

fn isMouseModeOverrideState(mods: input.Mods) bool {
    return mods.shift;
}

/// Returns true if our modifiers put us in a state where dragging
/// should cause a rectangle select.
pub fn isRectangleSelectState(mods: input.Mods) bool {
    return if (comptime builtin.target.os.tag.isDarwin())
        mods.alt
    else
        mods.ctrlOrSuper() and mods.alt;
}

/// How block mode reports mouse events to a program (see
/// `Surface.mouseReport`): the rows on screen aren't the rows the program
/// sees.
pub const BlockReport = struct {
    pub const Buttons = std.EnumSet(input.MouseButton);

    /// Ownership and transmission are distinct: a program can consume a
    /// wheel event that its protocol cannot encode.
    pub const Result = enum { unowned, consumed, sent };

    /// Choose the first held button the program knows about. A button
    /// held over history doesn't take over a reported button's drag.
    pub fn motionButton(pressed: Buttons, states: []const input.MouseButtonState) ?input.MouseButton {
        var it = pressed.iterator();
        while (it.next()) |button| {
            if (states[@intCast(@backingInt(button))] == .press) return button;
        }
        return null;
    }

    /// The program's cell to report an event at, or null to report
    /// nothing. `target` is the program's cell under the pointer (null over
    /// rules, empty rows and history) and `last` the last cell reported.
    ///
    /// A press is reported only over the program's cells. A release, or a
    /// motion with `button` held, is reported only if the program was told
    /// of that button's press (`pressed`), and away from its cells at the
    /// last cell reported, so the program never sees a button stay down.
    /// A motion with no button held is reported over the program's cells.
    pub fn cell(
        pressed: Buttons,
        any_held: bool,
        button: ?input.MouseButton,
        action: input.MouseAction,
        target: ?terminal.point.Coordinate,
        last: ?terminal.point.Coordinate,
    ) ?terminal.point.Coordinate {
        switch (action) {
            .press => return target,
            .release => if (!pressed.contains(button orelse return null)) return null,
            .motion => {
                if (!any_held) return target;
                if (!pressed.contains(button orelse return null)) return null;
            },
        }
        return target orelse last;
    }

    /// Note a press or release the program was sent in `pressed`. The wheel
    /// is reported as presses of buttons 4 to 7 that are never released, so
    /// those don't count.
    pub fn track(pressed: *Buttons, button: ?input.MouseButton, action: input.MouseAction) void {
        const b = button orelse return;
        switch (b) {
            .four, .five, .six, .seven => return,
            else => {},
        }
        switch (action) {
            .press => pressed.insert(b),
            .release => pressed.remove(b),
            .motion => {},
        }
    }

    /// The pointer position to report: cell `target` instead of the
    /// viewport cell `vp` under the pointer, at the pointer's offset within
    /// its cell (for pixel reports), kept inside the cell when the pointer
    /// is outside the grid.
    pub fn position(
        size: rendererpkg.Size,
        pos: apprt.CursorPos,
        vp: terminal.point.Coordinate,
        target: terminal.point.Coordinate,
    ) apprt.CursorPos {
        const cell_width: f32 = @floatFromInt(size.cell.width);
        const cell_height: f32 = @floatFromInt(size.cell.height);
        const left: f32 = @floatFromInt(size.padding.left);
        const top: f32 = @floatFromInt(size.padding.top);
        const vp_x: f32 = @floatFromInt(vp.x);
        const vp_y: f32 = @floatFromInt(vp.y);
        const in_x = std.math.clamp(pos.x - (left + vp_x * cell_width), 0, @max(0, cell_width - 1));
        const in_y = std.math.clamp(pos.y - (top + vp_y * cell_height), 0, @max(0, cell_height - 1));
        const t_x: f32 = @floatFromInt(target.x);
        const t_y: f32 = @floatFromInt(target.y);
        return .{
            .x = left + t_x * cell_width + in_x,
            .y = top + t_y * cell_height + in_y,
        };
    }
};

test "keyToMouseShape" {
    const testing = std.testing;

    {
        // No specific key pressed
        const m: SurfaceMouse = .{
            .physical_key = .unidentified,
            .mouse_event = .none,
            .mouse_shape = .progress,
            .mods = .{},
            .over_link = false,
            .hidden = false,
        };

        const got = m.keyToMouseShape();
        try testing.expect(got == null);
    }

    {
        // Over a link. NOTE: This tests that we don't touch the inbound state,
        // not necessarily if we're over a link.
        const m: SurfaceMouse = .{
            .physical_key = .shift_left,
            .mouse_event = .none,
            .mouse_shape = .progress,
            .mods = .{},
            .over_link = true,
            .hidden = false,
        };

        const got = m.keyToMouseShape();
        try testing.expect(got == null);
    }

    {
        // Mouse is currently hidden
        const m: SurfaceMouse = .{
            .physical_key = .shift_left,
            .mouse_event = .none,
            .mouse_shape = .progress,
            .mods = .{},
            .over_link = true,
            .hidden = true,
        };

        const got = m.keyToMouseShape();
        try testing.expect(got == null);
    }

    {
        // default, no mods (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .shift_left,
            .mouse_event = .x10,
            .mouse_shape = .default,
            .mods = .{},
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .default;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // default -> crosshair (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .x10,
            .mouse_shape = .default,
            .mods = .{ .ctrl = true, .super = true, .alt = true, .shift = true },
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .crosshair;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // default -> text (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .shift_left,
            .mouse_event = .x10,
            .mouse_shape = .default,
            .mods = .{ .shift = true },
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .text;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // crosshair -> text (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .x10,
            .mouse_shape = .crosshair,
            .mods = .{ .shift = true },
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .text;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // no override restores the application shape (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .x10,
            .mouse_shape = .crosshair,
            .mods = .{},
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .crosshair;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // text -> crosshair (mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .x10,
            .mouse_shape = .text,
            .mods = .{ .ctrl = true, .super = true, .alt = true, .shift = true },
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .crosshair;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // text, no mods (no mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .shift_left,
            .mouse_event = .none,
            .mouse_shape = .text,
            .mods = .{},
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .text;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // text -> crosshair (no mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .none,
            .mouse_shape = .text,
            .mods = .{ .ctrl = true, .super = true, .alt = true },
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .crosshair;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }

    {
        // no override restores the application shape (no mouse tracking)
        const m: SurfaceMouse = .{
            .physical_key = .alt_left,
            .mouse_event = .none,
            .mouse_shape = .crosshair,
            .mods = .{},
            .over_link = false,
            .hidden = false,
        };

        const want: MouseShape = .crosshair;
        const got = m.keyToMouseShape();
        try testing.expect(want == got);
    }
}

test "BlockReport reports a release or a drag only for a reported press" {
    const testing = std.testing;
    var pressed: BlockReport.Buttons = .empty;
    const here: terminal.point.Coordinate = .{ .x = 3, .y = 1 };
    const last: terminal.point.Coordinate = .{ .x = 5, .y = 2 };

    // A press, or a motion with no button held, is reported over the
    // program's cells only.
    try testing.expectEqual(here, BlockReport.cell(pressed, false, .left, .press, here, last).?);
    try testing.expect(BlockReport.cell(pressed, false, .left, .press, null, last) == null);
    try testing.expectEqual(here, BlockReport.cell(pressed, false, null, .motion, here, last).?);
    try testing.expect(BlockReport.cell(pressed, false, null, .motion, null, last) == null);

    // Nothing reported pressed: no release, no drag.
    try testing.expect(BlockReport.cell(pressed, true, .left, .release, here, last) == null);
    try testing.expect(BlockReport.cell(pressed, true, .left, .motion, here, last) == null);

    // The wheel never counts as held.
    BlockReport.track(&pressed, .four, .press);
    try testing.expect(BlockReport.cell(pressed, true, .left, .motion, here, last) == null);

    // A drag is reported only as a button the program saw pressed: the
    // right button's press was reported here, the left button's wasn't.
    BlockReport.track(&pressed, .right, .press);
    try testing.expect(BlockReport.cell(pressed, true, .left, .motion, here, last) == null);
    try testing.expectEqual(here, BlockReport.cell(pressed, true, .right, .motion, here, last).?);
    BlockReport.track(&pressed, .right, .release);

    // Left and right overlap; right's release leaves left held. Away from
    // the program's cells, the last cell reported.
    BlockReport.track(&pressed, .left, .press);
    BlockReport.track(&pressed, .right, .press);
    try testing.expectEqual(last, BlockReport.cell(pressed, true, .right, .release, null, last).?);
    BlockReport.track(&pressed, .right, .release);
    try testing.expect(BlockReport.cell(pressed, true, .right, .release, here, last) == null);
    try testing.expectEqual(here, BlockReport.cell(pressed, true, .left, .motion, here, last).?);
    try testing.expectEqual(last, BlockReport.cell(pressed, true, .left, .motion, null, last).?);
    try testing.expectEqual(here, BlockReport.cell(pressed, true, .left, .release, here, last).?);
    BlockReport.track(&pressed, .left, .release);
    try testing.expect(BlockReport.cell(pressed, false, .left, .release, here, last) == null);
}

test "BlockReport position is in the target cell" {
    const testing = std.testing;
    const size: rendererpkg.Size = .{
        .screen = .{ .width = 120, .height = 200 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .left = 5, .top = 7 },
    };

    // 3 pixels right and 4 down into cell (2, 1), reported in cell (2, 6).
    const p = BlockReport.position(size, .{ .x = 5 + 23, .y = 7 + 24 }, .{ .x = 2, .y = 1 }, .{ .x = 2, .y = 6 });
    try testing.expectEqual(@as(f32, 5 + 23), p.x);
    try testing.expectEqual(@as(f32, 7 + 124), p.y);

    // Left of and below the grid: the target cell's nearest pixel.
    const q = BlockReport.position(size, .{ .x = -40, .y = 500 }, .{ .x = 0, .y = 9 }, .{ .x = 4, .y = 3 });
    try testing.expectEqual(@as(f32, 5 + 40), q.x);
    try testing.expectEqual(@as(f32, 7 + 60 + 19), q.y);
}

test "BlockReport motion uses a held button whose press was reported" {
    const testing = std.testing;
    var pressed: BlockReport.Buttons = .empty;
    var states: [input.MouseButton.max + 1]input.MouseButtonState = @splat(.release);
    states[@backingInt(input.MouseButton.left)] = .press;
    states[@backingInt(input.MouseButton.right)] = .press;
    try testing.expectEqual(null, BlockReport.motionButton(pressed, &states));
    BlockReport.track(&pressed, .right, .press);
    try testing.expectEqual(input.MouseButton.right, BlockReport.motionButton(pressed, &states).?);
    states[@backingInt(input.MouseButton.right)] = .release;
    try testing.expectEqual(null, BlockReport.motionButton(pressed, &states));
    BlockReport.track(&pressed, .left, .press);
    try testing.expectEqual(input.MouseButton.left, BlockReport.motionButton(pressed, &states).?);
}

test "BlockReport zero cell size has a finite fallback position" {
    const testing = std.testing;
    const size: rendererpkg.Size = .{
        .screen = .{ .width = 120, .height = 200 },
        .cell = .{ .width = 0, .height = 0 },
        .padding = .{},
    };
    const p = BlockReport.position(size, .{ .x = 20, .y = 30 }, .{ .x = 2, .y = 1 }, .{ .x = 2, .y = 6 });
    try testing.expectEqual(@as(f32, 0), p.x);
    try testing.expectEqual(@as(f32, 0), p.y);
}
