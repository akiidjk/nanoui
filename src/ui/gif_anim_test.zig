//! `gif_anim.zig` by exact pixels, and against damaged and hostile files.
const std = @import("std");
const testing = std.testing;
const gif = @import("gif_decode.zig");
const anim = @import("gif_anim.zig");
const still = @import("gif_decode_test.zig");
const Player = anim.Player;

pub const Spec = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16,
    h: u16,
    /// Palette indices: 0 red, 1 green, 2 blue, 3 transparent.
    px: []const u8,
    disposal: u8 = 1,
    delay: u16 = 5,
    interlaced: bool = false,
};

fn le(v: u16) [2]u8 {
    return .{ @truncate(v), @truncate(v >> 8) };
}

/// A GIF of these frames; `loops` null writes no loop count. The caller's to free.
pub fn build(w: u16, h: u16, loops: ?u16, frames: []const Spec) ![]u8 {
    var g: still.TestGif = .{};
    errdefer g.deinit();
    try g.add("GIF89a");
    try g.add(&le(w));
    try g.add(&le(h));
    try g.add(&.{ 0x81, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9 });
    if (loops) |n| {
        try g.add("\x21\xFF\x0BNETSCAPE2.0\x03\x01");
        try g.add(&le(n));
        try g.add(&.{0});
    }
    for (frames) |f| {
        try g.add(&.{ 0x21, 0xF9, 4, f.disposal << 2 | 1 });
        try g.add(&le(f.delay));
        try g.add(&.{ 3, 0, 0x2C });
        for ([_]u16{ f.x, f.y, f.w, f.h }) |v| try g.add(&le(v));
        try g.add(&.{if (f.interlaced) 0x40 else 0});
        try g.lzw(2, f.px);
        // The trailer, which only the last one keeps.
        _ = g.list.pop();
    }
    try g.add(&.{0x3B});
    return g.list.toOwnedSlice(testing.allocator);
}

/// The canvas as letters: r, g, b, and `.` where it is clear.
fn expectCanvas(p: *const Player, want: []const u8) !void {
    try testing.expectEqual(want.len * 4, p.canvas.len);
    for (want, 0..) |ch, i| {
        const px: [4]u8 = switch (ch) {
            'r' => .{ 0, 0, 255, 255 },
            'g' => .{ 0, 255, 0, 255 },
            'b' => .{ 255, 0, 0, 255 },
            else => .{ 0, 0, 0, 0 },
        };
        try testing.expectEqualSlices(u8, &px, p.canvas[i * 4 ..][0..4]);
    }
}

fn play(bytes: []const u8, want: []const []const u8) !void {
    const gpa = testing.allocator;
    var p = try Player.init(gpa, bytes);
    defer p.deinit(gpa);
    for (want, 0..) |w, i| {
        if (i > 0) try p.advance(gpa, bytes);
        expectCanvas(&p, w) catch |e| {
            std.debug.print("frame {d}\n", .{i});
            return e;
        };
    }
}

const all_red: Spec = .{ .w = 3, .h = 2, .px = &.{ 0, 0, 0, 0, 0, 0 } };

test "each disposal: kept, cleared to nothing, put back as it was; transparency shows what is under" {
    const bytes = try build(3, 2, 0, &.{
        all_red,
        // Green and a transparent pixel, then cleared.
        .{ .x = 1, .w = 2, .h = 1, .px = &.{ 1, 3 }, .disposal = 2 },
        // Blue, then undone.
        .{ .y = 1, .w = 2, .h = 1, .px = &.{ 2, 2 }, .disposal = 3 },
        // 4 is old encoders' 3.
        .{ .w = 1, .h = 2, .px = &.{ 1, 1 }, .disposal = 4 },
        .{ .x = 2, .y = 1, .w = 1, .h = 1, .px = &.{2}, .disposal = 0 },
        .{ .w = 1, .h = 1, .px = &.{3} },
    });
    defer testing.allocator.free(bytes);
    try play(bytes, &.{ "rrrrrr", "rgrrrr", "r..bbr", "g..grr", "r..rrb", "r..rrb", "rrrrrr", "rgrrrr" });
}

test "a first frame that is undone or cleared leaves nothing" {
    for ([_]u8{ 2, 3 }) |d| {
        var first = all_red;
        first.disposal = d;
        const bytes = try build(3, 2, 0, &.{ first, .{ .w = 1, .h = 1, .px = &.{1} } });
        defer testing.allocator.free(bytes);
        try play(bytes, &.{ "rrrrrr", "g.....", "rrrrrr" });
    }
}

test "a later frame interlaced, past the edge, wholly outside, and empty" {
    const bytes = try build(2, 5, 0, &.{
        .{ .w = 2, .h = 5, .px = &@as([10]u8, @splat(0)) },
        // In the file rows come 0, 4, 2, 1, 3.
        .{ .w = 1, .h = 5, .px = &.{ 1, 2, 2, 0, 1 }, .interlaced = true },
        .{ .x = 1, .y = 4, .w = 2, .h = 2, .px = &.{ 1, 2, 2, 2 }, .disposal = 2 },
        .{ .x = 9, .y = 65535, .w = 1, .h = 1, .px = &.{2}, .disposal = 3 },
        .{ .w = 0, .h = 0, .px = &.{} },
    });
    defer testing.allocator.free(bytes);
    try play(bytes, &.{ "rrrrrrrrrr", "grrrbrgrbr", "grrrbrgrbg", "grrrbrgrb.", "grrrbrgrb.", "rrrrrrrrrr" });
}

test "delays: 0 and 10 ms are 100 ms, the rest as written" {
    const cases = [_]struct { u16, f32 }{ .{ 0, 0.1 }, .{ 1, 0.1 }, .{ 2, 0.02 }, .{ 3, 0.03 }, .{ 10, 0.1 }, .{ 65535, 655.35 } };
    for (cases) |c| {
        var f = all_red;
        f.delay = c[0];
        const bytes = try build(3, 2, 0, &.{ f, f });
        defer testing.allocator.free(bytes);
        var p = try Player.init(testing.allocator, bytes);
        defer p.deinit(testing.allocator);
        try testing.expectEqual(c[1], p.delay);
    }
}

test "loops: none written plays once, n plays n more times, 0 never ends; the last frame stays" {
    const gpa = testing.allocator;
    for ([_]struct { ?u16, ?u32 }{ .{ null, 2 }, .{ 1, 5 }, .{ 2, 8 }, .{ 0, null } }) |c| {
        const bytes = try build(3, 2, c[0], &.{ all_red, .{ .w = 1, .h = 1, .px = &.{1} }, .{ .x = 1, .w = 1, .h = 1, .px = &.{2} } });
        defer gpa.free(bytes);
        var p = try Player.init(gpa, bytes);
        defer p.deinit(gpa);
        var steps: u32 = 0;
        while (steps < 100) : (steps += 1) {
            try p.advance(gpa, bytes);
            if (p.done) break;
        }
        try testing.expectEqual(c[1] orelse 100, steps);
        if (c[1] != null) try expectCanvas(&p, "gbrrrr");
    }
}

test "a later frame cut short or corrupt keeps the frames before it, which loop" {
    const gpa = testing.allocator;
    const px = [_]u8{ 2, 1, 2, 1, 0, 2 };
    const good = [_]Spec{ all_red, .{ .w = 1, .h = 1, .px = &.{1} } };
    const whole = try build(3, 2, 0, &(good ++ [_]Spec{.{ .w = 3, .h = 2, .px = &px }}));
    defer gpa.free(whole);
    const two = try build(3, 2, 0, &good);
    defer gpa.free(two);
    // Everywhere in the third frame but its closing block and the trailer.
    for (two.len - 1..whole.len - 3) |end| try play(whole[0..end], &.{ "rrrrrr", "grrrrr", "rrrrrr", "grrrrr" });

    // Its first code after the clear is one no dictionary has.
    const bad = try gpa.dupe(u8, whole);
    defer gpa.free(bad);
    const data = two.len - 1 + 8 + 10;
    try testing.expectEqual(2, bad[data]);
    bad[data + 2] = 0xFC;
    try play(bad, &.{ "rrrrrr", "grrrrr", "rrrrrr" });

    // Playing once, the last good frame stays.
    const once = try build(3, 2, null, &(good ++ [_]Spec{.{ .w = 3, .h = 2, .px = &px }}));
    defer gpa.free(once);
    try play(once[0 .. once.len - 5], &.{ "rrrrrr", "grrrrr", "grrrrr", "grrrrr" });
}

test "a GIF of one frame, or whose second never comes, doesn't play" {
    const gpa = testing.allocator;
    const one = try build(3, 2, 0, &.{all_red});
    defer gpa.free(one);
    try testing.expectError(error.Static, Player.init(gpa, one));
    try testing.expectError(error.Static, Player.init(gpa, "GIF89a"));
    try testing.expectError(error.Static, Player.init(gpa, "no picture"));
}

test "the caps: a huge screen isn't allocated, a huge frame ends it, frames are counted" {
    const gpa = testing.allocator;
    const dot: Spec = .{ .w = 1, .h = 1, .px = &.{1} };
    const wide = try build(65535, 65535, 0, &.{ dot, dot });
    defer gpa.free(wide);
    try testing.expectError(error.TooLarge, Player.init(testing.failing_allocator, wide));
    const over = try build(anim.max_pixels / 1024, 1025, 0, &.{ dot, dot });
    defer gpa.free(over);
    try testing.expectError(error.TooLarge, Player.init(testing.failing_allocator, over));

    // Read, its pixels would take 4 GB and as many steps.
    const frame = try build(3, 2, 0, &.{ all_red, dot, .{ .w = 65535, .h = 65535, .px = &.{1} } });
    defer gpa.free(frame);
    try play(frame, &.{ "rrrrrr", "grrrrr", "rrrrrr" });

    const many = try gpa.alloc(Spec, anim.max_frames + 10);
    defer gpa.free(many);
    @memset(many, dot);
    const long = try build(1, 1, 0, many);
    defer gpa.free(long);
    var p = try Player.init(gpa, long);
    defer p.deinit(gpa);
    for (1..anim.max_frames) |_| try p.advance(gpa, long);
    try testing.expectEqual(anim.max_frames - 1, p.index);
    try p.advance(gpa, long);
    try testing.expectEqual(0, p.index);
}

test "a frame of nothing but clear codes stops long before its data does" {
    const gpa = testing.allocator;
    var g: std.ArrayList(u8) = .empty;
    defer g.deinit(gpa);
    const one = try build(1, 1, 0, &.{.{ .w = 1, .h = 1, .px = &.{1} }});
    defer gpa.free(one);
    try g.appendSlice(gpa, one[0 .. one.len - 1]);
    try g.appendSlice(gpa, &.{ 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 7 });
    const data = g.items.len;
    // 0x80 over and over, 8 bits wide: the clear code of minimum size 7.
    for (0..40) |_| {
        try g.append(gpa, 255);
        try g.appendNTimes(gpa, 0x80, 255);
    }
    try g.appendSlice(gpa, &.{ 0, 0x3B });
    const screen = gif.readScreen(g.items).?;
    const f = try gif.nextFrame(g.items, screen, one.len - 1);
    try testing.expectEqual(data - 1, f.data);
    var sink: struct {
        full: bool = false,
        pub fn put(_: *@This(), _: u8) void {}
    } = .{};
    try testing.expect(!gif.drawFrame(g.items, f, &sink));
}

fn playSome(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var p = Player.init(gpa, bytes) catch |e| return if (e == error.OutOfMemory) e else {};
    defer p.deinit(gpa);
    for (0..8) |_| try p.advance(gpa, bytes);
}

fn undoing() ![]u8 {
    return build(3, 2, 0, &.{
        all_red,
        .{ .x = 1, .w = 2, .h = 1, .px = &.{ 1, 3 }, .disposal = 2 },
        .{ .y = 1, .w = 2, .h = 1, .px = &.{ 2, 2 }, .disposal = 3 },
        .{ .w = 1, .h = 1, .px = &.{1}, .interlaced = true },
    });
}

test "every allocation may fail" {
    const bytes = try undoing();
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, playSome, .{@as([]const u8, bytes)});
}

test "out of memory, a step changes nothing and can be taken again" {
    const gpa = testing.allocator;
    const bytes = try undoing();
    defer gpa.free(bytes);
    var p = try Player.init(gpa, bytes);
    defer p.deinit(gpa);
    try p.advance(gpa, bytes);
    // The next frame is read, and then finds no room to be undone with.
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, p.advance(failing.allocator(), bytes));
    try expectCanvas(&p, "rgrrrr");
    try p.advance(gpa, bytes);
    try expectCanvas(&p, "r..bbr");
}

test "mutated files: no crash, no leak, whatever they ask for" {
    const gpa = testing.allocator;
    const seed = try undoing();
    defer gpa.free(seed);
    const copy = try gpa.dupe(u8, seed);
    defer gpa.free(copy);
    // Every byte to a few values, every length, then several bytes at random.
    for (0..copy.len) |i| {
        for ([_]u8{ 0, 1, 0x2C, 0x3B, 0x7F, 0xFF, seed[i] ^ 0x80, seed[i] +% 1 }) |v| {
            copy[i] = v;
            try playSome(gpa, copy);
        }
        copy[i] = seed[i];
        try playSome(gpa, copy[0..i]);
    }
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    for (0..2000) |_| {
        @memcpy(copy, seed);
        // Past the screen's size, so most stay small and quick.
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| copy[r.intRangeLessThan(usize, 10, copy.len)] = r.int(u8);
        try playSome(gpa, copy);
    }
    // The bytes under a key change while it plays: still no more than wrong.
    var p = try Player.init(gpa, seed);
    defer p.deinit(gpa);
    for (0..500) |_| {
        copy[r.uintLessThan(usize, copy.len)] = r.int(u8);
        try p.advance(gpa, copy[0..r.uintAtMost(usize, copy.len)]);
        p.done = false;
    }
}
