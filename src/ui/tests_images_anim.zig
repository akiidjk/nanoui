//! GIFs that play in a view (`images_anim.zig`): when frames are asked for, and
//! that a new one is painted, uploaded and paid for once.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const gpu = @import("gpu.zig");
const raster = @import("raster.zig");
const images = @import("images.zig");
const Images = images.Images;
const anim = @import("images_anim.zig");
const build = @import("gif_anim_test.zig").build;
const Canvas = @import("canvas.zig").Canvas;

const red = [4]u8{ 0, 0, 255, 255 };
const green = [4]u8{ 0, 255, 0, 255 };
const blue = [4]u8{ 255, 0, 0, 255 };

/// Red 50 ms, green 80 ms, blue 0 (100 ms).
fn traffic(loops: ?u16) ![]u8 {
    return build(4, 4, loops, &.{
        .{ .w = 4, .h = 4, .px = &@as([16]u8, @splat(0)), .delay = 5 },
        .{ .w = 4, .h = 4, .px = &@as([16]u8, @splat(1)), .delay = 8 },
        .{ .w = 4, .h = 4, .px = &@as([16]u8, @splat(2)), .delay = 0 },
    });
}

const Page = struct {
    gif: []const u8,
    /// Room above it in the scroll, in rows of 24 points; more below.
    above: usize = 0,
    side: f32 = 4,
    show: bool = true,
    reduce: bool = false,

    fn view(p: *Page, c: *ui.Context) void {
        c.reduce_motion = p.reduce;
        ui.scroll(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        for (0..60) |i| {
            ui.keyInt(c, i);
            ui.row(c, .{ .width = .fill, .height = .{ .px = 24 } });
            defer ui.end(c);
            ui.text(c, "row", .{});
            if (p.show and i == p.above) _ = ui.image(c, .{ .key = "gif", .bytes = p.gif, .radius = 0, .box = .{ .w = p.side, .h = p.side } });
        }
    }

    fn start(p: *Page, t: *ui.Tester) !void {
        try t.init(testing.allocator, .init(p, view), .{ .width = 200, .height = 100, .scale = 1 });
        // The test sets the clock.
        t.dt = 0;
        t.time = 0;
        t.frame();
    }
};

/// The picture as the frame shows it, by its middle pixel in the atlas.
fn shown(t: *ui.Tester) ![4]u8 {
    const im = &t.text.images;
    for (t.instances.items) |i| if (i.kind == gpu.Kind.image) {
        const s: f32 = @floatFromInt(im.side);
        const x: usize = @intFromFloat((i.uv[0] + i.uv[2]) / 2 * s);
        const y: usize = @intFromFloat((i.uv[1] + i.uv[3]) / 2 * s);
        return im.pixels[(y * im.side + x) * 4 ..][0..4].*;
    };
    return error.NoPicture;
}

fn at(t: *ui.Tester, time: f64) void {
    t.time = time;
    t.frame();
}

fn expectNext(t: *ui.Tester, seconds: f32) !void {
    try testing.expect(!t.ctx.animating);
    try testing.expectApproxEqAbs(seconds, t.ctx.frame_in orelse return error.NothingAsked, 1e-4);
}

test "a GIF in view shows each frame for its delay, asks for no more, and loops" {
    const bytes = try traffic(0);
    defer testing.allocator.free(bytes);
    var p: Page = .{ .gif = bytes };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    try testing.expectEqual(red, try shown(&t));
    try expectNext(&t, 0.05);
    // Something else draws a frame meanwhile: the same picture, less to wait.
    at(&t, 0.02);
    try testing.expectEqual(red, try shown(&t));
    try expectNext(&t, 0.03);
    at(&t, 0.05);
    try testing.expectEqual(green, try shown(&t));
    try expectNext(&t, 0.08);
    // Late: what is left of the next one's time.
    at(&t, 0.15);
    try testing.expectEqual(blue, try shown(&t));
    try expectNext(&t, 0.08);
    at(&t, 0.23);
    try testing.expectEqual(red, try shown(&t));
    // Very late (the window stood still): the next one, its whole time.
    at(&t, 60);
    try testing.expectEqual(green, try shown(&t));
    try expectNext(&t, 0.08);
    // What a hidden window is owed has no GIF in it.
    try testing.expectEqual(@as(?f32, null), t.ctx.frame_in_hidden);
}

test "a GIF that plays once stops at its last frame and asks for nothing" {
    const bytes = try traffic(null);
    defer testing.allocator.free(bytes);
    var p: Page = .{ .gif = bytes };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    for (1..5) |i| at(&t, @floatFromInt(i));
    try testing.expectEqual(blue, try shown(&t));
    try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
    const generation = t.text.images.generation;
    at(&t, 9);
    try testing.expectEqual(generation, t.text.images.generation);
}

test "Reduce Motion shows the first frame and asks for nothing, also in the middle of one" {
    const bytes = try traffic(0);
    defer testing.allocator.free(bytes);
    var p: Page = .{ .gif = bytes, .reduce = true };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    at(&t, 5);
    try testing.expectEqual(red, try shown(&t));
    try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
    try testing.expectEqual(0, t.text.images.anims.bytes);

    p.reduce = false;
    at(&t, 6);
    at(&t, 7);
    try testing.expectEqual(green, try shown(&t));
    p.reduce = true;
    at(&t, 8);
    try testing.expectEqual(red, try shown(&t));
    try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
    p.reduce = false;
    at(&t, 9);
    try testing.expectEqual(green, try shown(&t));
}

test "out of view a GIF stands still and asks for nothing; scrolled into view it plays" {
    const bytes = try traffic(0);
    defer testing.allocator.free(bytes);
    // Row 6 is at 144 points: below the view, in what is painted for a scroll
    // to shift in. Row 40 isn't painted at all.
    for ([_]usize{ 6, 40 }) |row| {
        var p: Page = .{ .gif = bytes, .above = row };
        var t: ui.Tester = undefined;
        try p.start(&t);
        defer t.deinit();
        for (1..4) |i| at(&t, @floatFromInt(i));
        try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
        try testing.expect(!t.ctx.animating);
        try testing.expectEqual(0, t.text.images.anims.bytes);

        t.time = 5;
        t.scroll(100, 50, -(@as(f32, @floatFromInt(row)) * 24 - 40));
        try testing.expectEqual(red, try shown(&t));
        try expectNext(&t, 0.05);
        at(&t, 5.05);
        try testing.expectEqual(green, try shown(&t));

        // And out again: it stops where it is.
        t.time = 5.06;
        t.scroll(100, 50, 2000);
        t.frame();
        try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
        const generation = t.text.images.generation;
        at(&t, 6);
        try testing.expectEqual(@as(?f32, null), t.ctx.frame_in);
        try testing.expectEqual(generation, t.text.images.generation);
    }
}

test "a frame of which only the GIF changed is drawn again, and only there" {
    // The CPU renderer's; Metal draws every frame whole.
    if (!@import("text.zig").portable) return error.SkipZigTest;
    const gpa = testing.allocator;
    const bytes = try traffic(0);
    defer gpa.free(bytes);
    var p: Page = .{ .gif = bytes };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    var cv: Canvas = .{};
    defer cv.deinit(gpa);
    const Shot = struct {
        fn of(x: *ui.Tester) @import("canvas.zig").Frame {
            return .{ .instances = x.instances.items, .text = x.text, .clear = x.theme.background, .size = x.size, .scale = x.scale, .time = x.ctx.time };
        }
    };
    cv.draw(gpa, Shot.of(&t));
    at(&t, 0.01);
    try testing.expectEqual(@as(?[4]usize, null), cv.damage(Shot.of(&t)));
    at(&t, 0.05);
    const d = cv.damage(Shot.of(&t)) orelse return error.NoDamage;
    try testing.expect(d[2] - d[0] <= 6 and d[3] - d[1] <= 6);
    cv.draw(gpa, Shot.of(&t));
    const whole = try t.render(gpa);
    defer whole.deinit(gpa);
    try testing.expectEqualSlices(u8, whole.bytes, cv.bytes);
}

test "playing takes the same place in the atlas, uploads its rows alone, and holds no more memory" {
    const bytes = try traffic(0);
    defer testing.allocator.free(bytes);
    // Drawn smaller than it is: scaled each time.
    for ([_]f32{ 4, 2 }) |side| {
        var p: Page = .{ .gif = bytes, .side = side };
        var t: ui.Tester = undefined;
        try p.start(&t);
        defer t.deinit();
        const im = &t.text.images;
        for (1..4) |i| at(&t, @floatFromInt(i));
        const entries = im.entries.count();
        const resets = im.resets;
        const kept = im.kept_bytes;
        const held = im.anims.bytes;
        for (4..200) |i| {
            const before = im.generation;
            at(&t, @floatFromInt(i));
            try testing.expectEqual(before + 1, im.generation);
            try testing.expectEqual(before, im.fresh_from);
            try testing.expectEqual(@as(u32, @intFromFloat(side)), im.fresh[1] - im.fresh[0]);
        }
        try testing.expectEqual(entries, im.entries.count());
        try testing.expectEqual(resets, im.resets);
        try testing.expectEqual(kept, im.kept_bytes);
        try testing.expectEqual(held, im.anims.bytes);
        try testing.expectEqual(1, im.anims.players.count());
    }
}

/// `n` GIFs drawn by hand, each `shown` or in the skirt.
fn paint(im: *Images, gifs: []const []const u8, now: f64) !void {
    var out: std.ArrayList(gpu.Instance) = .empty;
    defer out.deinit(testing.allocator);
    im.clock = now;
    im.reset_during_frame = false;
    im.beginPaint();
    for (gifs, 0..) |g, i| {
        if (im.info(@intFromPtr(g.ptr), .{ .encoded = g }) == null) continue;
        const e = im.use(@intFromPtr(g.ptr), .{ .encoded = g }, 8, true, i, .{ 0, 0, 1, 1 }) orelse continue;
        try out.append(testing.allocator, .{ .rect = .{ 0, 0, 8, 8 }, .color = .{ 1, 1, 1, 1 }, .uv = e.uv, .kind = gpu.Kind.image });
    }
    im.endPaint(out.items);
}

test "a large GIF shows on every platform, however small its file" {
    const gpa = testing.allocator;
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1} };
    const bytes = try build(1200, 800, 0, &.{ dot, dot });
    defer gpa.free(bytes);
    const d = try ui.decodeImage(gpa, bytes, 1200);
    defer d.deinit(gpa);
    try testing.expectEqual([4]u32{ 1200, 800, 1200, 800 }, [4]u32{ d.width, d.height, d.w, d.h });
    try testing.expectEqual(green, d.bgra[0..4].*);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, d.bgra[4..8].*);
}

test "players hold at most max_bytes: those out of view go first, and one too many shows still" {
    const gpa = testing.allocator;
    // 5 MB of player each: three fit.
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1} };
    var gifs: [5][]const u8 = undefined;
    for (&gifs) |*g| g.* = try build(800, 800, 0, &.{ dot, dot });
    defer for (gifs) |g| gpa.free(g);
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    // A paint reads two of them at most.
    for (0..2) |i| try paint(&im, gifs[0..3], @floatFromInt(i));
    try testing.expectEqual(3, im.anims.players.count());
    for (2..5) |i| try paint(&im, gifs[1..5], @floatFromInt(i));
    try testing.expectEqual(3, im.anims.players.count());
    try testing.expect(!im.anims.players.contains(@intFromPtr(gifs[0].ptr)));
    try testing.expect(im.anims.bytes <= anim.max_bytes);
    // The fourth is still, not lost, and plays once there is room.
    const last = @intFromPtr(gifs[4].ptr);
    try testing.expect(im.entries.get(.{ .key = last, .side = 8 }).?.entry != null);
    try testing.expect(!im.anims.players.contains(last));
    try paint(&im, gifs[4..5], 5);
    try testing.expect(im.anims.players.contains(last));

    // Too large by itself: still for good, and nobody leaves for it.
    const huge = try build(4000, 1100, 0, &.{ dot, dot });
    defer gpa.free(huge);
    try paint(&im, &.{huge}, 6);
    try testing.expect(im.entries.get(.{ .key = @intFromPtr(huge.ptr), .side = 8 }).?.entry != null);
    try testing.expectEqual(3, im.anims.players.count());
    try testing.expectEqual(@as(?f32, null), im.next_in);
}

test "large GIFs rest after a frame, so that they don't take the whole thread" {
    const gpa = testing.allocator;
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1}, .delay = 2 };
    const large = try build(1000, 1000, 0, &.{ dot, dot });
    defer gpa.free(large);
    const small = try build(400, 250, 0, &.{ dot, dot });
    defer gpa.free(small);
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    try paint(&im, &.{small}, 0);
    try testing.expectApproxEqAbs(0.02, im.next_in.?, 1e-4);
    // 50 ms for the large one: another paint meanwhile reads nothing of either.
    try paint(&im, &.{ small, large }, 1);
    try testing.expectApproxEqAbs(0.055, im.next_in.?, 1e-4);
    const steps = im.anims.steps;
    try paint(&im, &.{ small, large }, 1.04);
    try testing.expectEqual(steps, im.anims.steps);
    try testing.expectApproxEqAbs(0.0167, im.next_in.?, 1e-4);
    try paint(&im, &.{ small, large }, 1.0567);
    try testing.expectEqual(steps + 2, im.anims.steps);
}

/// A 1 × 1 GIF whose frames after the first are 1024 × 1024, 20 ms each.
fn iceberg() ![]u8 {
    const gpa = testing.allocator;
    const px = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(px);
    @memset(px, 1);
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{0}, .delay = 2 };
    return build(1, 1, 0, &.{ dot, .{ .w = 1024, .h = 1024, .px = px, .delay = 2 } });
}

test "a frame larger than its GIF is paid for whole" {
    const gpa = testing.allocator;
    const bytes = try iceberg();
    defer gpa.free(bytes);
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    try paint(&im, &.{bytes}, 0);
    try testing.expectApproxEqAbs(0.02, im.next_in.?, 1e-4);
    try paint(&im, &.{bytes}, 0.02);
    try testing.expect(im.next_in.? > 0.05);
}

test "a paint reads frames up to a limit, and those passed over come first in the next" {
    const gpa = testing.allocator;
    const one = try iceberg();
    defer gpa.free(one);
    var gifs: [6][]const u8 = undefined;
    for (&gifs) |*g| g.* = try gpa.dupe(u8, one);
    defer for (gifs) |g| gpa.free(g);
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    try paint(&im, &gifs, 0);
    var now: f64 = 0;
    var steps = im.anims.steps;
    try testing.expectEqual(gifs.len, steps);
    var before: [gifs.len]u64 = undefined;
    for (gifs, &before) |g, *b| b.* = im.anims.players.get(@intFromPtr(g.ptr)).?.step;
    for (0..gifs.len) |_| {
        now += im.next_in.?;
        try paint(&im, &gifs, now);
        try testing.expectEqual(steps + 1, im.anims.steps);
        steps += 1;
    }
    for (gifs, before) |g, b| try testing.expect(im.anims.players.get(@intFromPtr(g.ptr)).?.step > b);
}

test "GIFs that are yet to start wait for a paint with time left, and ask for it" {
    const gpa = testing.allocator;
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1}, .delay = 2 };
    var gifs: [4][]const u8 = undefined;
    // Two of them are over a paint's limit; the four fit in memory.
    for (&gifs) |*g| g.* = try build(700, 700, 0, &.{ dot, dot });
    defer for (gifs) |g| gpa.free(g);
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    try paint(&im, &gifs, 0);
    try testing.expectEqual(3, im.anims.players.count());
    try paint(&im, &gifs, 0.01);
    try testing.expectEqual(3, im.anims.players.count());
    // Before the others go on.
    try paint(&im, &gifs, 0.01 + im.next_in.?);
    try testing.expectEqual(4, im.anims.players.count());
}

test "bytes walked past to find a frame are paid for too" {
    const gpa = testing.allocator;
    const dot: @import("gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1}, .delay = 2 };
    const small = try build(1, 1, 0, &.{ dot, dot });
    defer gpa.free(small);
    // Comments with nothing in them, before the trailer.
    const bytes = try gpa.alloc(u8, small.len + 3 * 5_000_000);
    defer gpa.free(bytes);
    @memcpy(bytes[0 .. small.len - 1], small[0 .. small.len - 1]);
    for (0..5_000_000) |i| bytes[small.len - 1 + i * 3 ..][0..3].* = .{ 0x21, 0xFE, 0 };
    bytes[bytes.len - 1] = 0x3B;
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    try paint(&im, &.{bytes}, 0);
    try paint(&im, &.{bytes}, 1);
    try testing.expectApproxEqAbs(0.02, im.next_in.?, 1e-4);
    // Back to the first frame, over all of them.
    try paint(&im, &.{bytes}, 2);
    try testing.expect(im.next_in.? > 0.04);
}

test "a GIF goes on while the page scrolls, and between its frames the scene is shifted" {
    const gpa = testing.allocator;
    const bytes = try build(4, 4, 0, &.{
        .{ .w = 4, .h = 4, .px = &@as([16]u8, @splat(0)), .delay = 2 },
        .{ .w = 4, .h = 4, .px = &@as([16]u8, @splat(1)), .delay = 2 },
    });
    defer gpa.free(bytes);
    var p: Page = .{ .gif = bytes, .above = 2 };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    const steps = t.text.images.anims.steps;
    var shifted: usize = 0;
    for (1..241) |i| {
        t.time = @as(f64, @floatFromInt(i)) / 240;
        t.scroll(100, 50, if (i % 2 == 0) 3 else -3);
        shifted += @intFromBool(t.ctx.stats.retained);
    }
    try testing.expect(t.text.images.anims.steps - steps >= 35);
    try testing.expect(shifted >= 120);
}

test "let go from the atlas or the players, a GIF comes back whole" {
    const gpa = testing.allocator;
    const bytes = try traffic(0);
    defer gpa.free(bytes);
    var p: Page = .{ .gif = bytes };
    var t: ui.Tester = undefined;
    try p.start(&t);
    defer t.deinit();
    at(&t, 1);
    try testing.expectEqual(green, try shown(&t));
    // The atlas starts over: packed again from its first frame, but this is
    // still the second's time.
    t.text.images.empty();
    at(&t, 1.01);
    try testing.expectEqual(green, try shown(&t));
    // Moved, as when what a frame shows doesn't fit: packed again likewise.
    _ = @import("images_room.zig").allocate(&t.text.images, 2048, 2048, .visible);
    at(&t, 1.01);
    try testing.expectEqual(green, try shown(&t));
    // Two sizes of it share a player and show the same frame.
    p.side = 2;
    at(&t, 1.02);
    try testing.expectEqual(green, try shown(&t));
    try testing.expectEqual(1, t.text.images.anims.players.count());
}

fn playing(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var im: Images = .{ .gpa = gpa, .side = 16, .limits = .{ .atlas_side = 16 } };
    defer im.deinit();
    for (0..6) |i| try paint(&im, &.{bytes}, @floatFromInt(i));
}

test "allocations that fail while a GIF plays leave no leak and no crash" {
    const bytes = try traffic(0);
    defer testing.allocator.free(bytes);
    // `Images` draws on without what it couldn't get, so nothing is returned:
    // every one of them fails in turn, and what was made is freed.
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        try playing(failing.allocator(), bytes);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(i > 10);
}
