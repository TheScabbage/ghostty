//! Smooth scrolling for custom shaders.
//!
//! The terminal records how far each row of the screen scrolled, as runs
//! of rows that moved together (see `Terminal.scroll_events`). Each frame
//! the renderer drains those runs, drops the rows that an app repainted
//! where they were (`refine`), and applies the rest to a `ScrollAnim`,
//! which keeps a pixel offset per region: how far the region's content
//! should be drawn from its real position. A critically damped spring
//! pulls every offset back to zero, and the offsets are handed to custom
//! shaders as uniforms so a shader can draw the frame displaced by them.
//!
//! An offset is never more than its region's height, so a jump of any size
//! slides in as one page. The renderer keeps the page of content that
//! scrolled out of each region in a texture for the shader to fill the gap
//! with. `capture` tracks how much of that page is known.
//!
//! The state lives here rather than in the shader because custom shaders
//! keep nothing between frames.
const ScrollAnim = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");

pub const ScrollEvent = terminal.Terminal.ScrollEvent;

/// The most regions that animate at once. Matches the shader uniform
/// arrays.
pub const max_regions = 8;

/// The most runs a frame's scrolls can hold once `refine` has split
/// them. Runs past this are dropped and snap into place.
pub const max_pending = 32;

comptime {
    const Events = @FieldType(terminal.Terminal, "scroll_events");
    std.debug.assert(@typeInfo(Events).array.len <= max_pending);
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

    /// Rows the content moved since the last drawn frame.
    moved: i32 = 0,

    /// Set by `capture`: pixels the content moved in the frame being drawn,
    /// at most the region's height.
    shift: f32 = 0,

    /// Pixels of content known past the region's edge, for the shader to
    /// draw in the gap. Positive is content above the region, negative is
    /// content below it. Only holds while the region has `history_cells`.
    history: f32 = 0,
    history_cells: ?ScrollEvent = null,

    /// Pixels of the gap at the region's edge that no known content fills.
    fn unknownGap(self: *const Region) f32 {
        const known = if (self.offset > 0) self.history else -self.history;
        return @abs(self.offset) - @max(0, known);
    }
};

/// Whether two events cover the same cells.
fn sameCells(a: ScrollEvent, b: ScrollEvent) bool {
    return a.sameColumns(b) and a.top == b.top and a.bottom == b.bottom;
}

/// Pending scroll events copied out of the terminal.
pub const Pending = struct {
    events: [max_pending]ScrollEvent = undefined,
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

    /// Add a run, or drop it if there's no room.
    fn append(self: *Pending, event: ScrollEvent) void {
        if (event.top > event.bottom or self.len == self.events.len) return;
        self.events[self.len] = event;
        self.len += 1;
    }
};

regions: [max_regions]Region = undefined,
len: usize = 0,

/// The last drawn frame shows something other than what the next one
/// scrolls, such as another screen, so `capture` can't use it.
frame_stale: bool = false,

/// A hash of the text of each viewport row in the last frame, for
/// `refine`. Empty when unknown.
row_hashes: std.ArrayList(u64) = .empty,

/// This frame's row hashes, swapped into `row_hashes` once used.
next_row_hashes: std.ArrayList(u64) = .empty,

/// Spring stiffness. With critical damping the offset covers ~90% of the
/// distance in 3.9 / sqrt(k) seconds.
stiffness: f32 = 400,

/// Damping ratio. 1 = critically damped, < 1 overshoots, > 1 is sluggish.
damping: f32 = 1,

pub fn deinit(self: *ScrollAnim, alloc: Allocator) void {
    self.row_hashes.deinit(alloc);
    self.next_row_hashes.deinit(alloc);
}

pub fn active(self: *const ScrollAnim) []const Region {
    return self.regions[0..self.len];
}

pub fn isAnimating(self: *const ScrollAnim) bool {
    return self.len > 0;
}

/// Drop every running animation, snapping content to its real position.
pub fn reset(self: *ScrollAnim) void {
    self.len = 0;
    self.frame_stale = true;
}

/// Forget the last frame's rows. Call this on frames that don't call
/// `refine`, so a later `refine` doesn't compare against stale rows.
pub fn forgetRows(self: *ScrollAnim) void {
    self.row_hashes.clearRetainingCapacity();
}

/// Drop the rows of `pending` that didn't really move, using the text of
/// the rows in `state` (this frame) and in the last frame.
///
/// Apps can scroll more rows than changed and then repaint the extra
/// ones with what they showed before. Neovim does this when deleting a
/// line: it may scroll from the top of the syntax node that changed and
/// redraw the rows above the deleted line in place. The terminal sees a
/// scroll of all of those rows.
///
/// Call this once per frame, after the render state update and before
/// `apply`.
pub fn refine(
    self: *ScrollAnim,
    alloc: Allocator,
    pending: *Pending,
    state: *const terminal.RenderState,
) void {
    // Unchanged rows hash the same as last frame.
    if (pending.len == 0 and
        state.dirty == .false and
        self.row_hashes.items.len == state.rows) return;

    self.next_row_hashes.resize(alloc, state.rows) catch {
        self.forgetRows();
        return;
    };
    hashRows(state, self.next_row_hashes.items);

    if (self.row_hashes.items.len == state.rows) {
        refineEvents(pending, self.row_hashes.items, self.next_row_hashes.items);
    }

    std.mem.swap(std.ArrayList(u64), &self.row_hashes, &self.next_row_hashes);
}

/// Hash the text of each viewport row, ignoring styles. `out` has one
/// entry per row.
fn hashRows(state: *const terminal.RenderState, out: []u64) void {
    const rows = state.row_data.items(.cells)[state.viewportStart()..][0..out.len];
    for (out, rows) |*hash, cells| {
        var hasher: std.hash.Wyhash = .init(0);
        for (cells.items(.raw), cells.items(.grapheme)) |cell, grapheme| {
            hashCodepoint(&hasher, cell.codepoint());
            if (cell.hasGrapheme()) for (grapheme) |cp| hashCodepoint(&hasher, cp);
        }
        hash.* = hasher.final();
    }
}

fn hashCodepoint(hasher: *std.hash.Wyhash, cp: u21) void {
    // Widened so no padding bits reach the hash.
    const wide: u32 = cp;
    hasher.update(std.mem.asBytes(&wide));
}

/// `refine` with the row hashes of the last frame (`before`) and this
/// one (`after`).
fn refineEvents(pending: *Pending, before: []const u64, after: []const u64) void {
    const events = pending.events;
    const len = pending.len;
    pending.len = 0;
    for (events[0..len]) |event| {
        if (event.bottom >= after.len) {
            pending.append(event);
            continue;
        }
        if (trimStill(event, before, after)) |run| pending.append(run);
    }
}

const Motion = enum { moved, still, unknown };

/// Whether row `y` of `event` really moved, judging by its text.
fn rowMotion(event: ScrollEvent, y: usize, before: []const u64, after: []const u64) Motion {
    // Rows that changed moved, or are new. This includes rows that
    // moved and changed a little, such as Neovim's relative line
    // numbers.
    if (after[y] != before[y]) return .moved;

    // The row shows what it did before. It stayed put, unless it also
    // shows what was where it came from, such as a run of blank rows.
    // This can't catch every row that moved and happens to show the same
    // text as before: Neovim's relative line numbers stay with the screen
    // row, so two equal lines scrolling past still match the row's old
    // text but not its source's.
    const src = @as(i64, @intCast(y)) + event.rows;
    if (!event.containsRow(src)) return .unknown;
    if (after[y] == before[@intCast(src)]) return .unknown;
    return .still;
}

/// `event` without the rows at its top and bottom edges that stayed put.
///
/// Apps that scroll extra rows repaint a block at the edge of the scroll
/// region, from its top down to the change. Rows in the middle always
/// move with the rest even if they look like they stayed: a row that
/// moved can show the same text as before by chance, and splitting a
/// moving block there would tear it apart. Rows that can't tell go with
/// the rows inside them. Null if no row moved.
fn trimStill(event: ScrollEvent, before: []const u64, after: []const u64) ?ScrollEvent {
    var run = event;

    var y: usize = event.top;
    const first_moved: usize = while (y <= event.bottom) : (y += 1) {
        switch (rowMotion(event, y, before, after)) {
            .still => run.top = @intCast(y + 1),
            .unknown => {},
            .moved => break y,
        }
    } else {
        // If some rows stayed put the app repainted them all. If none can
        // tell, trust the terminal.
        return if (run.top == event.top) event else null;
    };

    y = event.bottom;
    while (y > first_moved) : (y -= 1) {
        switch (rowMotion(event, y, before, after)) {
            .still => run.bottom = @intCast(y - 1),
            .unknown => {},
            .moved => break,
        }
    }

    return run;
}

/// Apply this frame's scrolls. Rows that moved carry on the animation of
/// the rows they came from, plus the distance they moved this frame.
/// Running regions keep going in the rows that didn't move.
pub fn apply(self: *ScrollAnim, pending: *const Pending, cell_height: f32) void {
    if (pending.reset) self.reset();
    const events = pending.slice();
    if (events.len == 0) return;

    var next: Regions = .{};
    for (self.active()) |r| keepUnmoved(&next, r, events);
    for (events) |event| self.addMoved(&next, event, cell_height);
    next.merge();

    // Too many regions to animate: the ones nearest to rest snap.
    if (next.len > max_regions) {
        std.mem.sort(Region, next.regions[0..next.len], {}, Regions.fartherFromRest);
        next.len = max_regions;
    }

    @memcpy(self.regions[0..next.len], next.regions[0..next.len]);
    self.len = next.len;
}

/// Scratch space for building the regions in `apply`.
const Regions = struct {
    regions: [64]Region = undefined,
    len: usize = 0,

    /// Add a region, or drop it (snapping it into place) if there's no
    /// room.
    fn append(self: *Regions, region: Region) void {
        if (region.cells.top > region.cells.bottom or
            self.len == self.regions.len) return;
        self.regions[self.len] = region;
        self.len += 1;
    }

    fn lessThan(_: void, a: Region, b: Region) bool {
        if (a.cells.left != b.cells.left) return a.cells.left < b.cells.left;
        if (a.cells.right != b.cells.right) return a.cells.right < b.cells.right;
        return a.cells.top < b.cells.top;
    }

    fn fartherFromRest(_: void, a: Region, b: Region) bool {
        return @abs(a.offset) > @abs(b.offset);
    }

    /// Join neighbouring regions that are in the same state.
    fn merge(self: *Regions) void {
        const regions = self.regions[0..self.len];
        std.mem.sort(Region, regions, {}, lessThan);

        var len: usize = 0;
        for (regions) |r| {
            if (len > 0) {
                const last = &regions[len - 1];
                if (last.cells.sameColumns(r.cells) and
                    @as(u32, last.cells.bottom) + 1 == r.cells.top and
                    last.offset == r.offset and
                    last.velocity == r.velocity and
                    last.fresh == r.fresh and
                    last.moved == r.moved)
                {
                    last.cells.bottom = r.cells.bottom;
                    last.history_cells = null;
                    continue;
                }
            }
            regions[len] = r;
            len += 1;
        }
        self.len = len;
    }
};

/// Append the rows of `r` that no event moved.
fn keepUnmoved(out: *Regions, r: Region, events: []const ScrollEvent) void {
    var y: u32 = r.cells.top;
    while (y <= r.cells.bottom) {
        // Skip past an event that moved row `y`, or find the next one.
        var next_moved: u32 = @as(u32, r.cells.bottom) + 1;
        const skip_to: ?u32 = for (events) |event| {
            if (!event.overlapsColumns(r.cells)) continue;
            if (event.containsRow(y)) break @as(u32, event.bottom) + 1;
            if (event.top > y) next_moved = @min(next_moved, event.top);
        } else null;

        if (skip_to) |s| {
            y = s;
            continue;
        }

        var piece = r;
        piece.cells.top = @intCast(y);
        piece.cells.bottom = @intCast(next_moved - 1);
        out.append(piece);
        y = next_moved;
    }
}

/// Append the regions for the rows of `event`.
///
/// Offsets stop at the region's height. Fast output like `cat big.log`
/// holds the offset there, which shows each frame one frame late, and once
/// it stops the last page slides in.
fn addMoved(self: *const ScrollAnim, out: *Regions, event: ScrollEvent, cell_height: f32) void {
    const height = event.height();

    const height_px = @as(f32, @floatFromInt(height)) * cell_height;
    const moved_px = @as(f32, @floatFromInt(event.rows)) * cell_height;

    var run: Region = .{ .cells = event };
    var y: u32 = event.top;
    while (y <= event.bottom) : (y += 1) {
        // The region the row's content was in. Rows that entered take
        // the region of the row next to them.
        const src = std.math.clamp(
            @as(i64, y) + event.rows,
            event.top,
            event.bottom,
        );
        const from: Region = for (self.active()) |r| {
            if (r.cells.sameColumns(event) and r.cells.containsRow(src)) break r;
        } else .{ .cells = event };

        // A new scroll adds to the offset and leaves the velocity and
        // `fresh` alone, so key repeat produces one continuous motion
        // instead of restarting or pausing for a frame.
        const offset = std.math.clamp(from.offset + moved_px, -height_px, height_px);
        const moved = from.moved +| event.rows;
        if (y > event.top and
            (offset != run.offset or
                from.velocity != run.velocity or
                from.fresh != run.fresh or
                moved != run.moved))
        {
            run.cells.bottom = @intCast(y - 1);
            out.append(run);
            run.cells.top = @intCast(y);
        }
        run.offset = offset;
        run.velocity = from.velocity;
        run.fresh = from.fresh;
        run.moved = moved;
        run.history = from.history;
        run.history_cells = from.history_cells;
    }

    run.cells.bottom = event.bottom;
    out.append(run);
}

/// Work out what's known past each region's edge in the frame about to be
/// drawn. Call this once per drawn frame, before `step`.
///
/// `frame_known` is whether the renderer still has the last frame it drew.
/// Returns whether the content of any region moved, in which case the
/// renderer must update its page of scrolled out content (see
/// `shaders/scroll_history.glsl`).
///
/// A region that would mostly show a gap with nothing to fill it snaps
/// into place.
pub fn capture(self: *ScrollAnim, cell_height: f32, frame_known: bool) bool {
    const usable = frame_known and !self.frame_stale;
    self.frame_stale = false;

    var shifted = false;
    var i: usize = 0;
    while (i < self.len) {
        const r = &self.regions[i];
        const height = @as(f32, @floatFromInt(r.cells.height())) * cell_height;
        const moved = @as(f32, @floatFromInt(r.moved)) * cell_height;
        const known = if (r.history_cells) |cells| sameCells(cells, r.cells) else false;

        r.moved = 0;
        r.shift = if (usable) std.math.clamp(moved, -height, height) else 0;
        r.history = if (usable)
            nextHistory(if (known) r.history else 0, r.shift, r.offset, height)
        else
            0;
        r.history_cells = r.cells;

        if (r.unknownGap() * 2 > height) {
            self.remove(i);
            continue;
        }
        if (r.shift != 0) shifted = true;
        i += 1;
    }

    return shifted;
}

/// `Region.history` after the content moves by `shift` pixels. The last
/// frame and the history before the move sit next to each other, so what
/// leaves the region joins the history on that side.
fn nextHistory(history: f32, shift: f32, offset: f32, height: f32) f32 {
    if (shift == 0) return history;
    const above = if (offset != 0) offset > 0 else shift > 0;
    return if (above)
        std.math.clamp(@max(0, history) + shift, 0, height)
    else
        -std.math.clamp(@max(0, -history) - shift, 0, height);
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

/// Apply a frame with a single scroll.
fn testPush(anim: *ScrollAnim, event: ScrollEvent, cell_height: f32) void {
    var pending: Pending = .{};
    pending.append(event);
    anim.apply(&pending, cell_height);
}

test "apply adds to the offset of the rows the content came from" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 19, 1), 10);
    testPush(&anim, testEvent(0, 19, 2), 10);
    testPush(&anim, testEvent(5, 19, -1), 10);

    try testing.expectEqual(@as(usize, 2), anim.len);
    try testing.expectEqual(@as(u16, 4), anim.regions[0].cells.bottom);
    try testing.expectEqual(@as(f32, 30), anim.regions[0].offset);
    try testing.expectEqual(@as(u16, 5), anim.regions[1].cells.top);
    try testing.expectEqual(@as(f32, 20), anim.regions[1].offset);
}

test "apply keeps running rows that a later scroll didn't move" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 19, 1), 10);
    _ = anim.step(1.0 / 60.0);
    _ = anim.step(1.0 / 60.0);
    const running = anim.regions[0];
    try testing.expect(running.velocity != 0);

    testPush(&anim, testEvent(10, 19, 1), 10);
    try testing.expectEqual(@as(usize, 2), anim.len);

    const above = anim.regions[0];
    try testing.expectEqual(@as(u16, 0), above.cells.top);
    try testing.expectEqual(@as(u16, 9), above.cells.bottom);
    try testing.expectEqual(running.offset, above.offset);
    try testing.expectEqual(running.velocity, above.velocity);
    try testing.expect(!above.fresh);

    const below = anim.regions[1];
    try testing.expectEqual(@as(u16, 10), below.cells.top);
    try testing.expectEqual(@as(u16, 19), below.cells.bottom);
    try testing.expectEqual(running.offset + 10, below.offset);
    try testing.expectEqual(running.velocity, below.velocity);
    try testing.expect(!below.fresh);
}

test "apply caps a big jump at one page" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 5000), 10);
    try testing.expectEqual(@as(usize, 1), anim.len);
    try testing.expectEqual(@as(f32, 100), anim.regions[0].offset);

    anim.reset();
    testPush(&anim, testEvent(0, 9, -5000), 10);
    try testing.expectEqual(@as(usize, 1), anim.len);
    try testing.expectEqual(@as(f32, -100), anim.regions[0].offset);
}

test "capture knows the whole page after a big jump" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 5000), 10);
    try testing.expect(anim.capture(10, true));
    try testing.expectEqual(@as(f32, 100), anim.regions[0].shift);
    try testing.expectEqual(@as(f32, 100), anim.regions[0].history);

    // Nothing moved since, so the page stays as it is.
    try testing.expect(!anim.capture(10, true));
    try testing.expectEqual(@as(f32, 0), anim.regions[0].shift);
    try testing.expectEqual(@as(f32, 100), anim.regions[0].history);
}

test "capture adds up scrolls since the last drawn frame" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 2), 10);
    testPush(&anim, testEvent(0, 9, 1), 10);
    try testing.expect(anim.capture(10, true));
    try testing.expectEqual(@as(f32, 30), anim.regions[0].shift);
    try testing.expectEqual(@as(f32, 30), anim.regions[0].history);

    testPush(&anim, testEvent(0, 9, 2), 10);
    try testing.expect(anim.capture(10, true));
    try testing.expectEqual(@as(f32, 20), anim.regions[0].shift);
    try testing.expectEqual(@as(f32, 50), anim.regions[0].history);
}

test "capture always fills the gap when the direction changes" {
    var anim: ScrollAnim = .{};
    for ([_]i32{ 10, -10, 3, -1, -7, 10, 10, -4 }) |rows| {
        testPush(&anim, testEvent(0, 9, rows), 10);
        _ = anim.capture(10, true);
        try testing.expectEqual(@as(usize, 1), anim.len);
        try testing.expect(anim.regions[0].unknownGap() <= 0);
    }
}

test "capture snaps a big jump when the last frame is unusable" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 10), 10);
    try testing.expect(!anim.capture(10, false));
    try testing.expectEqual(@as(usize, 0), anim.len);

    // The last frame shows another screen.
    anim.reset();
    testPush(&anim, testEvent(0, 9, 10), 10);
    try testing.expect(!anim.capture(10, true));
    try testing.expectEqual(@as(usize, 0), anim.len);

    // Small scrolls still slide.
    testPush(&anim, testEvent(0, 9, 1), 10);
    try testing.expect(!anim.capture(10, false));
    try testing.expectEqual(@as(usize, 1), anim.len);
}

test "capture forgets history of a region whose cells changed" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 4), 10);
    _ = anim.capture(10, true);

    testPush(&anim, testEvent(0, 8, 1), 10);
    _ = anim.capture(10, true);
    try testing.expectEqual(@as(u16, 8), anim.regions[0].cells.bottom);
    try testing.expectEqual(@as(f32, 50), anim.regions[0].offset);
    try testing.expectEqual(@as(f32, 10), anim.regions[0].history);
}

test "repeated page jumps hold the offset at one page, then settle" {
    var anim: ScrollAnim = .{};
    for (0..50) |_| {
        testPush(&anim, testEvent(0, 39, 500), 20);
        _ = anim.capture(20, true);
        try testing.expectEqual(@as(usize, 1), anim.len);
        try testing.expectEqual(@as(f32, 800), anim.regions[0].offset);
        try testing.expectEqual(@as(f32, 800), anim.regions[0].history);
        _ = anim.step(1.0 / 60.0);
    }

    var frames: usize = 0;
    while (anim.step(1.0 / 60.0)) frames += 1;
    try testing.expect(frames > 5 and frames < 60);
}

test "apply clamps the offset to the region height" {
    var anim: ScrollAnim = .{};
    for (0..5) |_| testPush(&anim, testEvent(0, 9, 5), 10);
    try testing.expectEqual(@as(f32, 100), anim.regions[0].offset);
}

test "apply resets before adding events" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 9, 1), 10);

    var pending: Pending = .{ .reset = true };
    pending.events[0] = testEvent(2, 9, -1);
    pending.len = 1;
    anim.apply(&pending, 10);

    try testing.expectEqual(@as(usize, 1), anim.len);
    try testing.expectEqual(@as(f32, -10), anim.regions[0].offset);
}

test "first step after a scroll leaves the offset in place" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 19, 1), 20);
    try testing.expect(anim.step(1.0 / 60.0));
    try testing.expectEqual(@as(f32, 20), anim.regions[0].offset);

    try testing.expect(anim.step(1.0 / 60.0));
    try testing.expect(anim.regions[0].offset < 20);
}

test "a scroll onto a running region doesn't pause it" {
    var anim: ScrollAnim = .{};
    testPush(&anim, testEvent(0, 19, 1), 20);
    _ = anim.step(1.0 / 60.0);
    _ = anim.step(1.0 / 60.0);

    testPush(&anim, testEvent(0, 19, 1), 20);
    const offset = anim.regions[0].offset;
    _ = anim.step(1.0 / 60.0);
    try testing.expect(anim.regions[0].offset < offset);
}

test "critically damped step settles without changing sign" {
    for ([_]f32{ 1, 5, 20, 200 }) |rows| {
        for ([_]f32{ 1.0 / 240.0, 1.0 / 60.0, 1.0 / 30.0, 0.5 }) |dt| {
            var anim: ScrollAnim = .{};
            testPush(&anim, testEvent(0, 999, @intFromFloat(rows)), 20);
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
    testPush(&anim, testEvent(0, 99, 10), 20);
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

test "refineEvents drops rows repainted in place" {
    // Rows 2-9 scroll up one, then rows 2-4 are repainted with what they
    // showed before. Rows 5-9 show what was below them, with changed
    // line numbers.
    const before = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const after = [_]u64{ 0, 1, 2, 3, 4, 16, 17, 18, 19, 20 };

    var pending: Pending = .{};
    pending.append(testEvent(2, 9, 1));
    refineEvents(&pending, &before, &after);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 5), pending.events[0].top);
    try testing.expectEqual(@as(u16, 9), pending.events[0].bottom);
    try testing.expectEqual(@as(i32, 1), pending.events[0].rows);
}

test "refineEvents trims rows that stayed put at the bottom" {
    const before = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const after = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 8, 9 };

    var pending: Pending = .{};
    pending.append(testEvent(0, 9, 1));
    refineEvents(&pending, &before, &after);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 0), pending.events[0].top);
    try testing.expectEqual(@as(u16, 7), pending.events[0].bottom);
}

test "refineEvents keeps rows in the middle that look like they stayed" {
    // Every row moves up one. Row 4 shows the same as before by chance,
    // like a blank line scrolling onto a blank line next to Neovim's
    // relative line numbers.
    const before = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const after = [_]u64{ 10, 11, 12, 13, 4, 15, 16, 17, 18, 19 };

    var pending: Pending = .{};
    pending.append(testEvent(0, 9, 1));
    refineEvents(&pending, &before, &after);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 0), pending.events[0].top);
    try testing.expectEqual(@as(u16, 9), pending.events[0].bottom);
}

test "refineEvents drops an event where every row stayed put" {
    const before = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };

    var pending: Pending = .{};
    pending.append(testEvent(0, 9, 1));
    refineEvents(&pending, &before, &before);

    try testing.expectEqual(@as(usize, 0), pending.len);
}

test "refineEvents moves blank rows with the rows around them" {
    // Every row moves up one, through a run of blank rows (0).
    const before = [_]u64{ 1, 0, 0, 0, 5, 6, 7, 8, 9, 10 };
    const after = [_]u64{ 0, 0, 0, 5, 6, 7, 8, 9, 10, 11 };

    var pending: Pending = .{};
    pending.append(testEvent(0, 9, 1));
    refineEvents(&pending, &before, &after);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 0), pending.events[0].top);
    try testing.expectEqual(@as(u16, 9), pending.events[0].bottom);
}

test "refineEvents trusts the terminal when no row can tell" {
    const blank: [10]u64 = @splat(0);

    var pending: Pending = .{};
    pending.append(testEvent(0, 9, 1));
    refineEvents(&pending, &blank, &blank);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 0), pending.events[0].top);
    try testing.expectEqual(@as(u16, 9), pending.events[0].bottom);
}

test "refine drops rows an app repainted in place" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .rows = 6, .cols = 10 });
    defer t.deinit(alloc);
    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    var anim: ScrollAnim = .{};
    defer anim.deinit(alloc);

    for ("abcdef", 1..) |c, row| {
        t.setCursorPos(row, 1);
        try t.print(c);
    }
    try state.update(alloc, &t);
    var pending: Pending = .{};
    anim.refine(alloc, &pending, &state);

    // Delete "d" like Neovim can: scroll up from "b", then repaint "b"
    // and "c" where they were.
    t.scroll_events_enabled = true;
    t.setTopAndBottomMargin(2, 6);
    t.setCursorPos(2, 1);
    t.deleteLines(1);
    t.setTopAndBottomMargin(0, 0);
    t.setCursorPos(2, 1);
    try t.print('b');
    t.setCursorPos(3, 1);
    try t.print('c');

    try state.update(alloc, &t);
    pending = .drain(&t);
    anim.refine(alloc, &pending, &state);

    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqual(@as(u16, 3), pending.events[0].top);
    try testing.expectEqual(@as(u16, 5), pending.events[0].bottom);
    try testing.expectEqual(@as(i32, 1), pending.events[0].rows);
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
