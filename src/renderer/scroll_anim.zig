//! Smooth scrolling for custom shaders.
//!
//! The terminal records which regions of the screen scrolled (see
//! `Terminal.scroll_events`). Each frame the renderer drains those events
//! into a `ScrollAnim`, which keeps a pixel offset per region: how far the
//! region's content should be drawn from its real position. A critically
//! damped spring pulls every offset back to zero, and the offsets are
//! handed to custom shaders as uniforms so a shader can draw the frame
//! displaced by them.
//!
//! The state lives here rather than in the shader because custom shaders
//! keep nothing between frames.
const ScrollAnim = @This();

const std = @import("std");
const terminal = @import("../terminal/main.zig");

pub const ScrollEvent = terminal.Terminal.ScrollEvent;

/// The most regions that animate at once. Matches the terminal's event
/// buffer and the shader uniform arrays.
pub const max_regions = 8;

comptime {
    const Events = @FieldType(terminal.Terminal, "scroll_events");
    std.debug.assert(@typeInfo(Events).array.len == max_regions);
}

/// Longest frame time a step integrates. A stalled frame shouldn't make
/// the spring jump.
const max_dt: f32 = 1.0 / 30.0;

/// Longest substep the integrator takes. Keeps semi-implicit Euler
/// stable and close to the analytic spring at stiff settings.
const max_substep: f32 = 1.0 / 240.0;

/// A region at rest within these is dropped.
const rest_offset: f32 = 0.5; // px
const rest_velocity: f32 = 5; // px/s

pub const Region = struct {
    /// Cell bounds, for matching new events to this region. `rows` is
    /// unused.
    cells: ScrollEvent,

    /// Pixels the content is drawn away from its real position.
    /// Positive is drawn lower on screen.
    offset: f32 = 0,
    velocity: f32 = 0,

    /// Added since the last step. The first step after a region starts
    /// moving integrates nothing, so the first frame drawn shows the
    /// content where it was before the scroll.
    fresh: bool = true,
};

/// Pending scroll events copied out of the terminal.
pub const Pending = struct {
    events: [max_regions]ScrollEvent = undefined,
    len: usize = 0,

    /// Drop all running animations before applying `events`.
    reset: bool = false,

    /// Copy out and clear the terminal's scroll events. The caller must
    /// hold the terminal lock.
    pub fn drain(t: *terminal.Terminal) Pending {
        var result: Pending = .{
            .len = t.scroll_events_len,
            .reset = t.scroll_events_reset,
        };
        @memcpy(result.events[0..result.len], t.scroll_events[0..result.len]);
        t.scroll_events_len = 0;
        t.scroll_events_reset = false;
        return result;
    }

    pub fn slice(self: *const Pending) []const ScrollEvent {
        return self.events[0..self.len];
    }
};

regions: [max_regions]Region = undefined,
len: usize = 0,

/// Spring stiffness. With critical damping the offset covers ~90% of the
/// distance in 3.9 / sqrt(k) seconds.
stiffness: f32 = 400,

/// Damping ratio. 1 = critically damped, < 1 overshoots, > 1 is sluggish.
damping: f32 = 1,

pub fn active(self: *const ScrollAnim) []const Region {
    return self.regions[0..self.len];
}

pub fn isAnimating(self: *const ScrollAnim) bool {
    return self.len > 0;
}

/// Drop every running animation, snapping content to its real position.
pub fn reset(self: *ScrollAnim) void {
    self.len = 0;
}

/// Apply events drained from the terminal.
pub fn apply(self: *ScrollAnim, pending: *const Pending, cell_height: f32) void {
    if (pending.reset) self.reset();
    for (pending.slice()) |event| self.push(event, cell_height);
}

/// Add one scroll to the animation for its region.
pub fn push(self: *ScrollAnim, event: ScrollEvent, cell_height: f32) void {
    if (event.rows == 0) return;

    const existing: ?usize = for (self.active(), 0..) |r, i| {
        if (r.cells.sameRegion(event)) break i;
    } else null;

    // Snap instead of animating when more than half the region moved in
    // one frame. Fast output like `cat big.log` would otherwise hold the
    // region at a permanent offset with a blank band.
    const height = event.height();
    if (@as(u64, @abs(event.rows)) * 2 > height) {
        if (existing) |i| self.remove(i);
        return;
    }

    const r: *Region = if (existing) |i| &self.regions[i] else r: {
        if (self.len == max_regions) return;
        self.regions[self.len] = .{ .cells = event };
        self.len += 1;
        break :r &self.regions[self.len - 1];
    };

    // A new scroll adds to the offset and leaves the velocity alone, so
    // key repeat produces one continuous motion instead of restarting.
    const height_px = @as(f32, @floatFromInt(height)) * cell_height;
    const moved_px = @as(f32, @floatFromInt(event.rows)) * cell_height;
    r.offset = std.math.clamp(r.offset + moved_px, -height_px, height_px);
}

fn criticalAcceleration(k: f32) f32 {
    return 2 * @sqrt(k);
}

/// Advance every region by `dt` seconds. Returns true while any region
/// is still moving.
pub fn step(self: *ScrollAnim, dt_frame: f32) bool {
    const dt_total = std.math.clamp(dt_frame, 0, max_dt);
    const substeps = @max(1, @ceil(dt_total / max_substep));
    const dt = dt_total / substeps;

    var i: usize = 0;
    while (i < self.len) {
        const r = &self.regions[i];
        if (r.fresh) {
            r.fresh = false;
            i += 1;
            continue;
        }

        var n: f32 = 0;
        while (n < substeps) : (n += 1) {
            const spring = -self.stiffness * r.offset;
            const drag = -r.velocity * self.damping * criticalAcceleration(self.stiffness);
            r.velocity += (spring + drag) * dt;
            r.offset += r.velocity * dt;
        }

        if (@abs(r.offset) < rest_offset and @abs(r.velocity) < rest_velocity) {
            self.remove(i);
            continue;
        }
        i += 1;
    }

    return self.len > 0;
}

fn remove(self: *ScrollAnim, i: usize) void {
    self.regions[i] = self.regions[self.len - 1];
    self.len -= 1;
}

const testing = std.testing;

fn testEvent(top: u16, bottom: u16, rows: i32) ScrollEvent {
    return .{ .top = top, .bottom = bottom, .left = 0, .right = 79, .rows = rows };
}

test "push adds offset per region" {
    var anim: ScrollAnim = .{};
    anim.push(testEvent(0, 19, 1), 10);
    anim.push(testEvent(0, 19, 2), 10);
    anim.push(testEvent(5, 19, -1), 10);

    try testing.expectEqual(@as(usize, 2), anim.len);
    try testing.expectEqual(@as(f32, 30), anim.regions[0].offset);
    try testing.expectEqual(@as(f32, -10), anim.regions[1].offset);
}

test "push snaps when more than half the region moves at once" {
    var anim: ScrollAnim = .{};
    anim.push(testEvent(0, 9, 1), 10);
    try testing.expectEqual(@as(usize, 1), anim.len);

    anim.push(testEvent(0, 9, 6), 10);
    try testing.expectEqual(@as(usize, 0), anim.len);

    anim.push(testEvent(0, 9, -6), 10);
    try testing.expectEqual(@as(usize, 0), anim.len);
}

test "push clamps the offset to the region height" {
    var anim: ScrollAnim = .{};
    for (0..5) |_| anim.push(testEvent(0, 9, 5), 10);
    try testing.expectEqual(@as(f32, 100), anim.regions[0].offset);
}

test "apply resets before adding events" {
    var anim: ScrollAnim = .{};
    anim.push(testEvent(0, 9, 1), 10);

    var pending: Pending = .{ .reset = true };
    pending.events[0] = testEvent(2, 9, -1);
    pending.len = 1;
    anim.apply(&pending, 10);

    try testing.expectEqual(@as(usize, 1), anim.len);
    try testing.expectEqual(@as(f32, -10), anim.regions[0].offset);
}

test "first step after a scroll leaves the offset in place" {
    var anim: ScrollAnim = .{};
    anim.push(testEvent(0, 19, 1), 20);
    try testing.expect(anim.step(1.0 / 60.0));
    try testing.expectEqual(@as(f32, 20), anim.regions[0].offset);

    try testing.expect(anim.step(1.0 / 60.0));
    try testing.expect(anim.regions[0].offset < 20);
}

test "critically damped step settles without changing sign" {
    for ([_]f32{ 1, 5, 20, 200 }) |rows| {
        for ([_]f32{ 1.0 / 240.0, 1.0 / 60.0, 1.0 / 30.0, 0.5 }) |dt| {
            var anim: ScrollAnim = .{};
            anim.push(testEvent(0, 999, @intFromFloat(rows)), 20);
            const start = anim.regions[0].offset;

            var frames: usize = 0;
            while (anim.step(dt)) : (frames += 1) {
                try testing.expect(frames < 1000);
                const offset = anim.regions[0].offset;
                try testing.expect(offset >= 0);
                try testing.expect(offset <= start);
            }
        }
    }
}

test "settles in about the expected time" {
    var anim: ScrollAnim = .{};
    anim.push(testEvent(0, 99, 10), 20);
    _ = anim.step(0);

    // With critical damping, ~90% of the way within 3.9 / sqrt(k) seconds.
    const t90 = 3.9 / @sqrt(anim.stiffness);
    const dt = 1.0 / 120.0;
    var t: f32 = 0;
    while (t < t90) : (t += dt) _ = anim.step(dt);
    try testing.expectEqual(@as(usize, 1), anim.len);
    try testing.expect(anim.regions[0].offset < 0.15 * 200);
    try testing.expect(anim.regions[0].offset > 0.05 * 200);

    // And at rest well within twice that.
    while (t < 2 * t90) : (t += dt) _ = anim.step(dt);
    for (0..10) |_| _ = anim.step(dt);
    try testing.expect(!anim.isAnimating());
}

test "Pending.drain empties the terminal buffer" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .rows = 10, .cols = 10 });
    defer t.deinit(alloc);
    t.scroll_events_enabled = true;

    try t.scrollUp(1);
    const pending = Pending.drain(&t);
    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(i32, 1), pending.events[0].rows);
    try testing.expect(!pending.reset);
    try testing.expectEqual(@as(u8, 0), t.scroll_events_len);
}
