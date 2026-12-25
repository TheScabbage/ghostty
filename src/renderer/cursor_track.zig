//! Decides which cursor moves custom shaders see.
//!
//! Programs that write text elsewhere and then put the cursor back, such
//! as Zig's build progress, can be caught with the cursor away. Shaders
//! would then animate it jumping there and back.
//!
//! A cursor that's back within `window` seconds hasn't moved: its last real
//! move is restored, as if it had never left. By then the shaders may have
//! drawn it away for a few frames, so for a while after that, moves are
//! held back until the cursor has stayed away for `window`. Moves aren't
//! held otherwise, since that would delay the cursor everywhere.
const CursorTrack = @This();

const std = @import("std");

/// How soon the cursor has to be back for it not to have moved.
const window: i96 = 100 * std.time.ns_per_ms;

/// How long moves are held back for after the cursor last came back.
const armed_duration: i96 = std.time.ns_per_s;

/// Furthest, in cells, that the cursor can move along its row without the
/// move being held back, so that typing never lags.
const typing_distance = 2;

/// The cursor and the move that brought it there.
pub const State = struct {
    /// In the same form as the `iCurrentCursor` uniform.
    rect: [4]f32 = @splat(0),
    color: [4]f32 = @splat(0),
    previous_rect: [4]f32 = @splat(0),
    previous_color: [4]f32 = @splat(0),

    /// Shader time of the move.
    change_time: f32 = 0,
};

const Visit = struct {
    state: State,
    left_at: i96,
};

/// What shaders are shown.
state: State = .{},

/// Where the cursor was before, as a ring. Holds more than `window` of
/// frames at the animation frame rate.
visits: [32]?Visit = @splat(null),
next_visit: usize = 0,

/// When the cursor left `state`, if that move is being held back.
held_since: ?i96 = null,

/// When the cursor last came back from somewhere else.
returned_at: ?i96 = null,

/// Whether a move is being held back, so frames have to keep being drawn
/// for it to show up.
pub fn isHolding(self: *const CursorTrack) bool {
    return self.held_since != null;
}

/// Drop a held move, for when there's no cursor to show.
pub fn release(self: *CursorTrack) void {
    self.held_since = null;
}

/// Take in the cursor of a new frame. `now` is in nanoseconds and `time`
/// is the shader time of the frame.
pub fn update(
    self: *CursorTrack,
    rect: [4]f32,
    color: [4]f32,
    cell_width: f32,
    now: i96,
    time: f32,
) void {
    if (std.meta.eql(rect, self.state.rect) and
        std.meta.eql(color, self.state.color))
    {
        if (self.held_since != null) {
            self.held_since = null;
            self.returned_at = now;
        }
        return;
    }

    // Changes to the shape or color always show right away.
    const jumped = std.meta.eql(rect[2..4].*, self.state.rect[2..4].*) and
        std.meta.eql(color, self.state.color) and
        (rect[1] != self.state.rect[1] or
            @abs(rect[0] - self.state.rect[0]) > typing_distance * cell_width);

    if (jumped and self.isArmed(now)) {
        const since = self.held_since orelse now;
        if (now - since < window) {
            self.held_since = since;
            return;
        }

        // It stayed away, so this is a real move.
        self.returned_at = null;
    }
    self.held_since = null;

    const visited = self.findVisit(rect, color, now);

    // A copy, since the new state is written in place.
    const left = self.state;
    self.visits[self.next_visit] = .{ .state = left, .left_at = now };
    self.next_visit = (self.next_visit + 1) % self.visits.len;

    if (visited) |state| {
        self.state = state;
        if (jumped) self.returned_at = now;
        return;
    }

    self.state = .{
        .rect = rect,
        .color = color,
        .previous_rect = left.rect,
        .previous_color = left.color,
        .change_time = time,
    };
}

fn isArmed(self: *const CursorTrack, now: i96) bool {
    // A move that's already held stays held until it's settled.
    if (self.held_since != null) return true;
    const returned_at = self.returned_at orelse return false;
    return now - returned_at < armed_duration;
}

/// The latest state with this cursor that was left within `window`.
fn findVisit(
    self: *const CursorTrack,
    rect: [4]f32,
    color: [4]f32,
    now: i96,
) ?State {
    for (1..self.visits.len + 1) |back| {
        const i = (self.next_visit + self.visits.len - back) % self.visits.len;
        const visit = self.visits[i] orelse return null;
        if (now - visit.left_at >= window) return null;
        if (std.meta.eql(rect, visit.state.rect) and
            std.meta.eql(color, visit.state.color)) return visit.state;
    }
    return null;
}

const testing = std.testing;

/// Moves a one-cell cursor to a cell of a grid of 10x20 cells.
fn testMove(self: *CursorTrack, col: f32, row: f32, ms: i96) void {
    self.update(
        .{ col * 10, row * 20, 10, 20 },
        @splat(1),
        10,
        ms * std.time.ns_per_ms,
        @as(f32, @floatFromInt(ms)) / 1000,
    );
}

fn expectCell(self: *const CursorTrack, col: f32, row: f32) !void {
    try testing.expectEqual([2]f32{ col * 10, row * 20 }, self.state.rect[0..2].*);
}

test "coming back soon restores the last real move" {
    var track: CursorTrack = .{};
    track.testMove(0, 0, 0);
    track.testMove(0, 5, 1000);
    const before = track.state;

    // By way of more than one other place.
    track.testMove(0, 9, 2000);
    try track.expectCell(0, 9);
    track.testMove(30, 9, 2030);
    track.testMove(0, 5, 2060);
    try testing.expectEqual(before, track.state);
}

test "coming back late is a move" {
    var track: CursorTrack = .{};
    track.testMove(0, 5, 1000);
    track.testMove(0, 9, 2000);
    track.testMove(0, 5, 2100);
    try track.expectCell(0, 5);
    try testing.expectEqual(@as(f32, 2.1), track.state.change_time);
    try testing.expect(!track.isArmed(2100 * std.time.ns_per_ms));
}

test "repeated trips away don't show" {
    var track: CursorTrack = .{};
    track.testMove(0, 5, 1000);
    const before = track.state;
    track.testMove(0, 9, 2000);
    track.testMove(0, 5, 2010);

    var ms: i96 = 2500;
    while (ms < 10_000) : (ms += 500) {
        track.testMove(0, 9, ms);
        try testing.expect(track.isHolding());
        try testing.expectEqual(before, track.state);
        track.testMove(0, 5, ms + 90);
        try testing.expect(!track.isHolding());
        try testing.expectEqual(before, track.state);
    }
}

test "a held move shows once the cursor stays away" {
    var track: CursorTrack = .{};
    track.testMove(0, 5, 1000);
    track.testMove(0, 9, 2000);
    track.testMove(0, 5, 2010);

    track.testMove(0, 9, 2500);
    track.testMove(0, 8, 2550);
    try track.expectCell(0, 5);
    track.testMove(0, 8, 2600);
    try track.expectCell(0, 8);
    try testing.expectEqual([2]f32{ 0, 100 }, track.state.previous_rect[0..2].*);
    try testing.expect(!track.isHolding());

    // The next one isn't held.
    track.testMove(0, 2, 2700);
    try track.expectCell(0, 2);
}

test "typing is never held" {
    var track: CursorTrack = .{};
    track.testMove(4, 5, 1000);
    track.testMove(0, 9, 2000);
    track.testMove(4, 5, 2010);

    track.testMove(5, 5, 2100);
    try track.expectCell(5, 5);
}
