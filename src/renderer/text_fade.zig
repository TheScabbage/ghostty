//! Fade-in for text that pops in without scrolling.
//!
//! Each frame the renderer compares the text of every cell that didn't
//! slide with a scroll animation with the text that was there before. Text
//! that's new starts a fade, whose progress runs from 0 to 1 over
//! `duration` seconds, and text that scrolled carries its progress with
//! it. Custom shaders read each cell's progress from a
//! texture (`iChannel2`) and draw the text in over the frame's background
//! (`iChannel1`).
//!
//! A cell whose text keeps changing would never finish a fade and turn to
//! static, so each fade in a cell doubles the speed of the next one there.
//! That wears off while the cell is left alone (see `heat`).
//!
//! Like `ScrollAnim`, the state lives here because custom shaders keep
//! nothing between frames.
const TextFade = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const ScrollAnim = @import("scroll_anim.zig");
const ScrollEvent = ScrollAnim.ScrollEvent;

/// Longest frame time a step advances. A stalled frame shouldn't skip a
/// fade.
const max_dt: f32 = 1.0 / 30.0;

/// Seconds for a cell to lose one unit of heat, which halves its fade
/// speed. Cells that change less often than this always fade at the base
/// speed.
const cooldown: f32 = 0.5;

/// Most heat a cell can have. Fades are then 32 times as fast, which is
/// about a single frame at the default duration.
const max_heat: f32 = 6;

/// Furthest, in cells, that text can move sideways within a row and not
/// fade, such as the rest of a line when typing or deleting in the middle
/// of it.
const max_shift = 8;

/// Cells that must match the last frame's row shifted sideways for text
/// to count as moved, so that a single letter doesn't match by chance. At
/// least two of them must be text that changed where it is.
const shift_window = 3;

/// Key of the second cell of a wide character. Above every codepoint and
/// without the grapheme bit.
const tail_key: u32 = std.math.maxInt(u31);

/// Set in the key of a cell with more than one codepoint.
const grapheme_bit: u32 = 1 << 31;

/// Marks a cell whose text appeared, until `carry` knows how many did.
const appeared: f32 = -1;

/// Grid size that `cells`, `progress` and `texels` hold. 0 when unknown.
cols: usize = 0,
rows: usize = 0,

/// A key for the text of each cell in the last frame, row by row.
cells: std.ArrayList(u32) = .empty,

/// This frame's keys, swapped into `cells` once used.
next_cells: std.ArrayList(u32) = .empty,

/// How far each cell has faded in: 0 just appeared, 1 settled.
progress: std.ArrayList(f32) = .empty,

/// This frame's progress, swapped into `progress` once used.
next_progress: std.ArrayList(f32) = .empty,

/// How often the text of each cell has been fading in lately. Each fade
/// adds 1, and it drains to 0 over time. A fade is at the base speed up to
/// 1, and twice as fast for each unit above that. It belongs to the place
/// on screen, so it doesn't move with text that scrolls.
heat: std.ArrayList(f32) = .empty,

/// Whether any cell has heat left to drain.
warm: bool = false,

/// `progress` as RGBA bytes for the shader texture, in `r`.
texels: std.ArrayList(u8) = .empty,

/// Cells still fading in.
fading: usize = 0,

/// Bumped whenever `texels` changes, so each frame in flight knows when to
/// upload them.
generation: u64 = 0,

/// Seconds a fade takes. 0 disables fading.
duration: f32 = 0.15,

/// Shown while nothing is known: one settled cell.
const settled_texel = [4]u8{ 255, 255, 255, 255 };

pub fn deinit(self: *TextFade, alloc: Allocator) void {
    self.cells.deinit(alloc);
    self.next_cells.deinit(alloc);
    self.progress.deinit(alloc);
    self.next_progress.deinit(alloc);
    self.heat.deinit(alloc);
    self.texels.deinit(alloc);
}

pub fn isAnimating(self: *const TextFade) bool {
    return self.fading > 0;
}

/// Forget the last frame and settle every fade. Call this on frames that
/// don't call `update`, so a later `update` doesn't compare against stale
/// text.
pub fn forget(self: *TextFade) void {
    if (self.cols == 0 and self.fading == 0) return;
    self.cols = 0;
    self.rows = 0;
    self.cells.clearRetainingCapacity();
    self.progress.clearRetainingCapacity();
    self.heat.clearRetainingCapacity();
    self.texels.clearRetainingCapacity();
    self.warm = false;
    self.fading = 0;
    self.generation +%= 1;
}

/// Grid size of `texelData`.
pub fn texelSize(self: *const TextFade) [2]usize {
    if (self.texels.items.len == 0) return .{ 1, 1 };
    return .{ self.cols, self.rows };
}

/// Progress of each cell as RGBA bytes, row by row from the top left.
pub fn texelData(self: *const TextFade) []const u8 {
    if (self.texels.items.len == 0) return &settled_texel;
    return self.texels.items;
}

/// Start fades for the text that appeared in `state` since the last frame.
/// `pending` holds this frame's scrolls, after `ScrollAnim.refine`.
///
/// Call this once per frame, after the render state update.
pub fn update(
    self: *TextFade,
    alloc: Allocator,
    pending: *const ScrollAnim.Pending,
    state: *const terminal.RenderState,
) void {
    const cols: usize = state.cols;
    const rows: usize = state.rows;
    if (cols == 0 or rows == 0) return self.forget();
    const known = self.cols == cols and self.rows == rows;

    // Unchanged text has nothing new.
    if (known and
        pending.len == 0 and
        !pending.reset and
        state.dirty == .false) return;

    const len = cols * rows;
    self.next_cells.resize(alloc, len) catch return self.forget();
    readCells(state, cols, self.next_cells.items);

    self.next_progress.resize(alloc, len) catch return self.forget();
    if (known and !pending.reset and self.duration > 0) {
        self.fading = carry(
            cols,
            pending.slice(),
            self.cells.items,
            self.next_cells.items,
            self.progress.items,
            self.next_progress.items,
        );
    } else {
        // A new screen or size: everything is shown as it is.
        self.heat.resize(alloc, len) catch return self.forget();
        @memset(self.heat.items, 0);
        self.warm = false;
        @memset(self.next_progress.items, 1);
        self.fading = 0;
    }

    std.mem.swap(std.ArrayList(u32), &self.cells, &self.next_cells);
    std.mem.swap(std.ArrayList(f32), &self.progress, &self.next_progress);
    self.cols = cols;
    self.rows = rows;
    self.writeTexels(alloc);
}

/// Advance every fade by `dt_frame` seconds, the time since the last drawn
/// frame. Returns true while any cell is still fading.
pub fn step(self: *TextFade, dt_frame: f32) bool {
    if (self.fading == 0 and !self.warm) return false;

    const dt = std.math.clamp(dt_frame, 0, max_dt);
    const inc = if (self.duration > 0) dt / self.duration else 1;

    // Not limited to `max_dt`: cells cool while nothing is drawn too.
    const cooled = @max(0, dt_frame) / cooldown;

    var fading: usize = 0;
    var warm = false;
    for (
        self.progress.items,
        self.heat.items,
        self.cells.items,
        0..,
    ) |*p, *heat, key, i| {
        heat.* = @max(0, heat.* - cooled);
        if (p.* == 0) heat.* = @min(max_heat, heat.* + 1);

        // A wide character's second cell fades with its first.
        if (key == tail_key and i % self.cols > 0) heat.* = self.heat.items[i - 1];

        if (heat.* > 0) warm = true;
        if (p.* >= 1) continue;

        // The first frame after text appears draws none of it, like a
        // fresh `ScrollAnim` region. Sped up fades skip that, or text that
        // changes every frame would never show.
        const speed = @exp2(@max(0, heat.* - 1));
        const next = if (p.* == 0 and speed == 1) 0 else p.* + inc * speed;
        p.* = std.math.clamp(next, std.math.floatMin(f32), 1);
        if (p.* < 1) fading += 1;
    }
    self.warm = warm;

    // Only heat changed.
    if (self.fading == 0) return false;

    self.fading = fading;
    self.writeTexelsInPlace();
    return fading > 0;
}

fn writeTexels(self: *TextFade, alloc: Allocator) void {
    self.texels.resize(alloc, self.progress.items.len * 4) catch {
        self.forget();
        return;
    };
    self.writeTexelsInPlace();
}

fn writeTexelsInPlace(self: *TextFade) void {
    if (self.texels.items.len != self.progress.items.len * 4) return;
    for (self.progress.items, 0..) |p, i| {
        self.texels.items[i * 4] = @intFromFloat(@round(std.math.clamp(p, 0, 1) * 255));
        self.texels.items[i * 4 + 1] = 0;
        self.texels.items[i * 4 + 2] = 0;
        self.texels.items[i * 4 + 3] = 255;
    }
    self.generation +%= 1;
}

/// A key for the text of each viewport cell, ignoring styles. `out` has
/// `cols` entries per row.
fn readCells(state: *const terminal.RenderState, cols: usize, out: []u32) void {
    const rows = state.row_data.items(.cells)[state.viewportStart()..][0 .. out.len / cols];
    for (rows, 0..) |cells, y| {
        const row = out[y * cols ..][0..cols];
        @memset(row, 0);
        const raws = cells.items(.raw);
        const graphemes = cells.items(.grapheme);
        for (row[0..@min(cols, raws.len)], raws[0..@min(cols, raws.len)], 0..) |*key, cell, x| {
            key.* = cellKey(cell, graphemes[x]);
        }
    }
}

fn cellKey(cell: terminal.Cell, grapheme: []const u21) u32 {
    if (cell.wide == .spacer_tail) return tail_key;
    const cp: u32 = cell.codepoint();
    if (!cell.hasGrapheme()) return cp;

    var hasher: std.hash.Wyhash = .init(cp);
    for (grapheme) |g| {
        // Widened so no padding bits reach the hash.
        const wide: u32 = g;
        hasher.update(std.mem.asBytes(&wide));
    }
    return @as(u32, @truncate(hasher.final())) | grapheme_bit;
}

fn isBlank(key: u32) bool {
    return key == 0 or key == ' ';
}

/// Set `out` to the progress of each cell of `after`, given the text
/// (`before`) and progress of the last frame and this frame's scrolls.
/// Text that popped in starts at 0, and the rest carries the progress of
/// the cell it came from. Returns how many cells are fading.
///
/// Text in a scroll slides into place, so it never starts a
/// fade, even where it's new. Elsewhere, text counts as moved, not new, if
/// it matches the last frame's text at the cell it came from, at the same
/// cell, or a few cells to either side in the row it came from.
///
/// If more than half the screen appeared at once, nothing fades: that's a
/// full redraw, which would only flicker. The same goes for a redraw that
/// replaces more than half the text on a screen with less of it, such as an
/// app that pages by repainting.
fn carry(
    cols: usize,
    events: []const ScrollEvent,
    before: []const u32,
    after: []const u32,
    progress: []const f32,
    out: []f32,
) usize {
    const rows = after.len / cols;
    var count: usize = 0;

    // Cells with text in each frame, and how many changed what they had.
    var text_before: usize = 0;
    var text_after: usize = 0;
    var replaced: usize = 0;
    for (before, after) |b, a| {
        if (!isBlank(a)) text_after += 1;
        if (isBlank(b)) continue;
        text_before += 1;
        if (a != b) replaced += 1;
    }

    for (0..rows) |y| {
        // The runs that moved this row. Runs don't overlap, so each cell
        // has at most one.
        var row_events: [ScrollAnim.max_pending]ScrollEvent = undefined;
        var n: usize = 0;
        for (events) |e| {
            if (!e.containsRow(@intCast(y))) continue;
            row_events[n] = e;
            n += 1;
        }

        for (0..cols) |x| {
            const i = y * cols + x;
            const key = after[i];
            const from = source(row_events[0..n], rows, x, y);
            const src_row = from.row;
            const src = if (src_row) |sy| sy * cols + x else null;

            out[i] = if (src) |s| progress[s] else 1;
            if (isBlank(key)) {
                out[i] = 1;
                continue;
            }
            if (from.slid) continue;

            if (src) |s| if (before[s] == key) continue;
            if (before[i] == key) continue;
            if (src_row) |sy| if (movedSideways(
                after[y * cols ..][0..cols],
                before[sy * cols ..][0..cols],
                x,
            )) continue;

            out[i] = appeared;
            count += 1;
        }
    }

    const too_many = count * 2 > after.len or
        (count * 2 > text_after and replaced * 2 > text_before);
    var fading: usize = 0;
    for (out, after, 0..) |*p, key, i| {
        if (p.* == appeared) p.* = if (too_many) 1 else 0;

        // A wide character's second cell fades with its first.
        if (key == tail_key and i % cols > 0) p.* = out[i - 1];

        if (p.* < 1) fading += 1;
    }
    return fading;
}

/// Where the content of a cell came from.
const Source = struct {
    /// The row of the last frame, or null if the content scrolled in from
    /// outside the scroll.
    row: ?usize,

    /// The cell is in a scroll, which animates.
    slid: bool,
};

fn source(events: []const ScrollEvent, rows: usize, x: usize, y: usize) Source {
    for (events) |e| {
        if (x < e.left or x > e.right) continue;
        const sy = @as(i64, @intCast(y)) + e.rows;
        return .{
            .row = if (!e.containsRow(sy) or sy >= rows) null else @intCast(sy),
            .slid = true,
        };
    }
    return .{ .row = y, .slid = false };
}

/// Whether the text around cell `x` of row `new` is the text of row `old`
/// moved sideways by up to `max_shift` cells.
fn movedSideways(new: []const u32, old: []const u32, x: usize) bool {
    if (new.len < shift_window) return false;
    const first = x -| (shift_window - 1);
    const last = @min(x, new.len - shift_window);

    var shift: isize = -max_shift;
    while (shift <= max_shift) : (shift += 1) {
        if (shift == 0) continue;
        var start = first;
        while (start <= last) : (start += 1) {
            if (windowMatches(new, old, start, shift)) return true;
        }
    }
    return false;
}

/// Whether `new[start..][0..shift_window]` is `old` moved right by `shift`
/// cells, with enough changed text in it to tell.
///
/// Cells that didn't change don't count: a run of one letter matches
/// itself shifted, so holding a key down would otherwise make each new
/// letter look like the run moving along.
fn windowMatches(new: []const u32, old: []const u32, start: usize, shift: isize) bool {
    var changed: usize = 0;
    for (start..start + shift_window) |nx| {
        const ox = @as(isize, @intCast(nx)) - shift;
        if (ox < 0 or ox >= old.len) return false;
        if (new[nx] != old[@intCast(ox)]) return false;
        if (!isBlank(new[nx]) and new[nx] != old[nx]) changed += 1;
    }
    return changed >= 2;
}

const testing = std.testing;

/// Keys for a grid of `cols` columns from text, one byte per cell.
fn testKeys(comptime text: []const u8) [text.len]u32 {
    var keys: [text.len]u32 = undefined;
    for (text, &keys) |c, *k| k.* = c;
    return keys;
}

fn testEvent(top: u16, bottom: u16, rows: i32) ScrollEvent {
    return .{ .top = top, .bottom = bottom, .left = 0, .right = 4, .rows = rows };
}

test "carry fades text typed in place" {
    const before = testKeys("ab   " ++ "     ");
    const after = testKeys("abc  " ++ "     ");
    const progress: [10]f32 = @splat(1);
    var out: [10]f32 = undefined;

    try testing.expectEqual(@as(usize, 1), carry(5, &.{}, &before, &after, &progress, &out));
    try testing.expectEqual(@as(f32, 0), out[2]);
    try testing.expectEqual(@as(f32, 1), out[0]);
    try testing.expectEqual(@as(f32, 1), out[3]);
}

test "carry moves progress with text that scrolled" {
    const before = testKeys("aaaa " ++ "bbbb " ++ "     ");
    const after = testKeys("bbbb " ++ "     " ++ "     ");
    var progress: [15]f32 = @splat(1);
    progress[5] = 0.5;
    var out: [15]f32 = undefined;

    _ = carry(5, &.{testEvent(0, 2, 1)}, &before, &after, &progress, &out);
    try testing.expectEqual(@as(f32, 0.5), out[0]);
    try testing.expectEqual(@as(f32, 1), out[1]);
}

test "carry leaves text that slides in with a scroll" {
    const before = testKeys("aaaa " ++ "bbbb " ++ "cccc ");
    const after = testKeys("bbbb " ++ "cxcc " ++ "dd   ");
    const progress: [15]f32 = @splat(1);
    var out: [15]f32 = undefined;

    try testing.expectEqual(@as(usize, 0), carry(5, &.{testEvent(0, 2, 1)}, &before, &after, &progress, &out));
}

test "carry leaves text that slides in with a jump of many pages" {
    const before = testKeys("aaaa " ++ "bbbb " ++ "cccc ");
    const after = testKeys("xx   " ++ "yy   " ++ "zz   ");
    const progress: [15]f32 = @splat(1);
    var out: [15]f32 = undefined;

    try testing.expectEqual(@as(usize, 0), carry(5, &.{testEvent(0, 2, 500)}, &before, &after, &progress, &out));
}

test "carry fades nothing when a sparse screen is repainted" {
    const before = testKeys("abc       " ++ "de        " ++ "1         ");
    const after = testKeys("vwx       " ++ "yz        " ++ "1         ");
    const progress: [30]f32 = @splat(1);
    var out: [30]f32 = undefined;

    try testing.expectEqual(@as(usize, 0), carry(10, &.{}, &before, &after, &progress, &out));
}

test "carry fades output on a mostly empty screen" {
    const before = testKeys("$         " ++ "          " ++ "          ");
    const after = testKeys("$         " ++ "abcd      " ++ "          ");
    const progress: [30]f32 = @splat(1);
    var out: [30]f32 = undefined;

    try testing.expectEqual(@as(usize, 4), carry(10, &.{}, &before, &after, &progress, &out));
}

test "carry leaves text that matches the same cell before" {
    // A line repainted next to a line number that stays the same.
    const before = testKeys("1aaa " ++ "0bbb " ++ "1ccc " ++ "2ddd ");
    const after = testKeys("1aaa " ++ "0eee " ++ "1ccc " ++ "2ddd ");
    const progress: [20]f32 = @splat(1);
    var out: [20]f32 = undefined;

    _ = carry(5, &.{}, &before, &after, &progress, &out);
    for (out[0..5]) |p| try testing.expectEqual(@as(f32, 1), p);
    try testing.expectEqual(@as(f32, 1), out[5]);
    try testing.expectEqual(@as(f32, 0), out[6]);
}

test "carry leaves text that moved sideways" {
    // Typing "x" in the middle of a line pushes the rest along.
    const before = testKeys("abcdefg     ");
    const after = testKeys("abxcdefg    ");
    const progress: [12]f32 = @splat(1);
    var out: [12]f32 = undefined;

    try testing.expectEqual(@as(usize, 1), carry(12, &.{}, &before, &after, &progress, &out));
    try testing.expectEqual(@as(f32, 0), out[2]);
}

test "carry fades each letter of a held key" {
    const before = testKeys("aaa         ");
    const after = testKeys("aaaa        ");
    const progress: [12]f32 = @splat(1);
    var out: [12]f32 = undefined;

    try testing.expectEqual(@as(usize, 1), carry(12, &.{}, &before, &after, &progress, &out));
    try testing.expectEqual(@as(f32, 0), out[3]);
}

test "carry leaves a run of one letter that moved sideways" {
    const before = testKeys("aaaab       ");
    const after = testKeys("aaaaab      ");
    const progress: [12]f32 = @splat(1);
    var out: [12]f32 = undefined;

    try testing.expectEqual(@as(usize, 0), carry(12, &.{}, &before, &after, &progress, &out));
}

test "carry fades nothing when most of the screen appears" {
    const before = testKeys("     " ++ "     ");
    const after = testKeys("abcde" ++ "fghij");
    const progress: [10]f32 = @splat(1);
    var out: [10]f32 = undefined;

    try testing.expectEqual(@as(usize, 0), carry(5, &.{}, &before, &after, &progress, &out));
}

test "carry fades a wide character's second cell with its first" {
    var before = testKeys("          ");
    var after = testKeys("ab        ");
    after[2] = 0x4E00;
    after[3] = tail_key;
    before[3] = tail_key;
    const progress: [10]f32 = @splat(1);
    var out: [10]f32 = undefined;

    _ = carry(10, &.{}, &before, &after, &progress, &out);
    try testing.expectEqual(@as(f32, 0), out[2]);
    try testing.expectEqual(@as(f32, 0), out[3]);
}

test "step holds new text for a frame, then fades it in" {
    const alloc = testing.allocator;
    var fade: TextFade = .{ .duration = 0.125, .cols = 1, .rows = 1 };
    defer fade.deinit(alloc);
    try fade.cells.append(alloc, 'a');
    try fade.heat.append(alloc, 0);
    try fade.progress.append(alloc, 0);
    fade.fading = 1;
    fade.writeTexels(alloc);

    try testing.expect(fade.step(1.0 / 32.0));
    try testing.expectEqual(@as(u8, 0), fade.texelData()[0]);

    var frames: usize = 0;
    while (fade.step(1.0 / 32.0)) frames += 1;
    try testing.expectEqual(@as(usize, 3), frames);
    try testing.expectEqual(@as(u8, 255), fade.texelData()[0]);
}

/// Start a fade in the only cell of `fade` and count the frames that draw
/// it unfinished.
fn testFadeFrames(fade: *TextFade) usize {
    fade.progress.items[0] = 0;
    fade.fading = 1;
    var frames: usize = 0;
    while (fade.step(1.0 / 32.0)) frames += 1;
    return frames;
}

test "step speeds up fades in a cell that keeps changing" {
    const alloc = testing.allocator;
    var fade: TextFade = .{ .duration = 0.125, .cols = 1, .rows = 1 };
    defer fade.deinit(alloc);
    try fade.cells.append(alloc, 'a');
    try fade.heat.append(alloc, 0);
    try fade.progress.append(alloc, 1);

    try testing.expectEqual(@as(usize, 4), testFadeFrames(&fade));
    try testing.expectEqual(@as(usize, 2), testFadeFrames(&fade));

    // Text that changes every frame ends up showing at once.
    for (0..10) |_| {
        fade.progress.items[0] = 0;
        fade.fading = 1;
        _ = fade.step(1.0 / 32.0);
    }
    try testing.expectEqual(@as(usize, 0), testFadeFrames(&fade));

    // Left alone, the cell goes back to the base speed, even if the time
    // passes in a single frame that also starts the next fade.
    fade.progress.items[0] = 0;
    fade.fading = 1;
    try testing.expect(fade.step(10));
    try testing.expectEqual(@as(f32, 1), fade.heat.items[0]);

    while (fade.step(10)) {}
    try testing.expect(!fade.warm);
}

test "step fades both cells of a wide character at the same speed" {
    const alloc = testing.allocator;
    var fade: TextFade = .{ .cols = 2, .rows = 1, .fading = 2 };
    defer fade.deinit(alloc);
    try fade.cells.appendSlice(alloc, &.{ 0x4E00, tail_key });
    try fade.heat.appendSlice(alloc, &.{ 2, 0 });
    try fade.progress.appendSlice(alloc, &.{ 0, 0 });

    _ = fade.step(1.0 / 120.0);
    try testing.expect(fade.progress.items[0] > 0.1);
    try testing.expectEqual(fade.progress.items[0], fade.progress.items[1]);
}

test "update fades text printed in place but not a new screen" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .rows = 4, .cols = 10 });
    defer t.deinit(alloc);
    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    var fade: TextFade = .{};
    defer fade.deinit(alloc);

    try t.printString("hello");
    try state.update(alloc, &t);
    fade.update(alloc, &.{}, &state);
    try testing.expect(!fade.isAnimating());

    try t.printString("!");
    try state.update(alloc, &t);
    fade.update(alloc, &.{}, &state);
    try testing.expectEqual(@as(usize, 1), fade.fading);
    try testing.expectEqual(@as(f32, 0), fade.progress.items[5]);
    try testing.expectEqual(@as(usize, 10 * 4 * 4), fade.texelData().len);
    try testing.expectEqual(@as(u8, 0), fade.texelData()[5 * 4]);
}
