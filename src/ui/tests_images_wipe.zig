//! Pictures may be private: no memory that held one goes back unwiped, and an
//! app can have all of them wiped at once (`ui.forgetPictures`).
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const gpu = @import("gpu.zig");
const Images = @import("images.zig").Images;
const Source = @import("images.zig").Source;
const anim = @import("images_anim.zig");
const Watch = @import("wiping.zig").Watch;
const buildGif = @import("gif_anim_test.zig").build;

const side = 64;

fn picture(value: u8) [side * side * 4]u8 {
    return @splat(value);
}

fn png() ![]u8 {
    var px = picture(255);
    return ui.png.encode(testing.allocator, .{ .bytes = &px, .width = side, .height = side });
}

fn gif() ![]u8 {
    return buildGif(side, side, 0, &.{
        .{ .w = side, .h = side, .px = &@as([side * side]u8, @splat(0)), .delay = 5 },
        .{ .w = side, .h = side, .px = &@as([side * side]u8, @splat(1)), .delay = 5 },
    });
}

test "decoding a picture wipes every buffer it used, and the picture when freed" {
    const a_png = try png();
    defer testing.allocator.free(a_png);
    const a_gif = try gif();
    defer testing.allocator.free(a_gif);
    for ([_][]const u8{ a_png, a_gif, &@import("jpeg_decode_test.zig").real_sips }) |bytes| for ([_]u32{ 8, side }) |limit| {
        var watch: Watch = .{};
        const d = try ui.decodeImage(watch.allocator(), bytes, limit);
        d.deinit(watch.allocator());
        try watch.expectWiped();
    };
    // A picture cut short, given up in the middle.
    var watch: Watch = .{};
    if (ui.decodeImage(watch.allocator(), a_png[0 .. a_png.len - 20], side)) |d| d.deinit(watch.allocator()) else |_| {}
    try testing.expectEqual(0, watch.unwiped);
    // An app's own pixels, copied and scaled.
    const px = picture(200);
    const d = try @import("images_decode.zig").loadPixels(watch.allocator(), .{ .bgra = &px, .width = side, .height = side }, 8);
    d.deinit(watch.allocator());
    try watch.expectWiped();
}

/// Paints `src` as picture `k`, `target` pixels large.
fn paint(im: *Images, k: u64, src: Source, target: u32) !void {
    var out: [1]gpu.Instance = undefined;
    out[0] = .{ .rect = .{ 0, 0, 1, 1 }, .color = @splat(1), .kind = gpu.Kind.image };
    im.reset_during_frame = false;
    im.beginPaint();
    _ = im.info(k, src);
    _ = im.use(k, src, target, true, 0, .{ 0, 0, 1, 1 });
    im.endPaint(&out);
    try testing.expect(out[0].rect[2] > 0);
}

test "pictures pushed out, the atlas grown, and GIF frames are wiped" {
    const bytes = try gif();
    defer testing.allocator.free(bytes);
    var watch: Watch = .{ .at_least = 4096 };
    var im: Images = .{ .gpa = watch.allocator(), .side = 128, .device_side = 256, .limits = .{ .decoded_bytes = 1, .atlas_side = 256 }, .clock = 0 };
    const px = picture(200);
    const src: Source = .{ .pixels = .{ .bgra = &px, .width = side, .height = side } };
    // Over the budget of kept pixels, then one too large for the atlas.
    for (1..4) |k| try paint(&im, k, src, side);
    const wide: [200 * side * 4]u8 = @splat(200);
    try paint(&im, 5, .{ .pixels = .{ .bgra = &wide, .width = 200, .height = side } }, 200);
    try testing.expect(im.side == 256 and watch.freed > 0);
    try testing.expectEqual(0, watch.unwiped);
    // Scaled frame by frame, then let go for another.
    try paint(&im, 100, .{ .encoded = bytes }, 40);
    im.clock = 0.05;
    try paint(&im, 100, .{ .encoded = bytes }, 40);
    try testing.expectEqual(1, im.anims.players.count());
    im.anims.bytes = anim.max_bytes;
    im.clock = 10;
    try paint(&im, 101, .{ .encoded = bytes }, side);
    try testing.expect(im.anims.players.count() == 1 and im.anims.players.contains(101));
    try testing.expectEqual(0, watch.unwiped);
    im.deinit();
    try watch.expectWiped();
}

test "forgetting the pictures wipes them all, and those still shown come back" {
    const bytes = try gif();
    defer testing.allocator.free(bytes);
    var watch: Watch = .{ .at_least = 4096 };
    var im: Images = .{ .gpa = watch.allocator(), .side = 256, .clock = 0 };
    defer im.deinit();
    im.forget(); // Nothing yet.
    try paint(&im, 1, .{ .encoded = bytes }, side);
    try testing.expect(!std.mem.allEqual(u8, im.pixels, 0));
    const seen = im.generation;
    im.forget();
    try testing.expect(std.mem.allEqual(u8, im.pixels, 0));
    try testing.expect(im.decoded.count() == 0 and im.anims.players.count() == 0 and im.entries.count() == 0);
    try watch.expectWiped();
    // Every renderer copies the empty atlas over its own.
    try testing.expect(im.generation != seen);
    try testing.expectEqual([2]u32{ 0, im.side }, im.dirty.?);
    try paint(&im, 1, .{ .encoded = bytes }, side);
    try testing.expectEqual(255, im.pixels[3]);
}

test "forgetting the pictures clears an atlas kept only on the GPU" {
    const Gpu = struct {
        atlas: [128 * 128 * 4]u8 = @splat(0),
        waits: usize = 0,

        fn upload(ctx: *anyopaque, x: u32, y: u32, w: u32, h: u32, bgra: []const u8, atlas_side: u32) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            for (0..h) |row| @memcpy(g.atlas[((y + row) * atlas_side + x) * 4 ..][0 .. w * 4], bgra[row * w * 4 ..][0 .. w * 4]);
        }
        fn reuse(ctx: *anyopaque) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.waits += 1;
        }
    };
    var g: Gpu = .{};
    var im: Images = .{ .gpa = testing.allocator, .side = 128, .sink = .{ .ctx = &g, .upload = Gpu.upload, .reuse = Gpu.reuse } };
    defer im.deinit();
    const px = picture(200);
    for (1..4) |k| try paint(&im, k, .{ .pixels = .{ .bgra = &px, .width = side, .height = side } }, side);
    try testing.expect(!std.mem.allEqual(u8, &g.atlas, 0));
    const waits = g.waits;
    im.forget();
    try testing.expect(std.mem.allEqual(u8, &g.atlas, 0));
    try testing.expect(g.waits > waits); // Frames in flight may still draw it.
}

const Page = struct {
    bytes: []const u8,
    forget: bool = false,

    fn view(p: *Page, c: *ui.Context) void {
        ui.scroll(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        _ = ui.image(c, .{ .key = "a", .bytes = p.bytes, .box = .{ .w = side, .h = side } });
        // After the view asked for a picture, before it is painted.
        if (p.forget) ui.forgetPictures(c);
        for (0..20) |_| ui.text(c, "row", .{});
    }
};

fn shown(t: *ui.Tester) !u8 {
    const im = &t.text.images;
    for (t.instances.items) |i| if (i.kind == gpu.Kind.image) {
        if (i.rect[2] == 0) return error.Hidden;
        const x: usize = @intFromFloat((i.uv[0] + i.uv[2]) / 2 * @as(f32, @floatFromInt(im.side)));
        const y: usize = @intFromFloat((i.uv[1] + i.uv[3]) / 2 * @as(f32, @floatFromInt(im.side)));
        return im.pixels[(y * im.side + x) * 4];
    };
    return error.NoPicture;
}

test "a view that forgets the pictures it shows still shows them, also when only scrolled after" {
    const bytes = try png();
    defer testing.allocator.free(bytes);
    var p: Page = .{ .bytes = bytes };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 100, .height = 100, .scale = 1 });
    defer t.deinit();
    t.settle(1);
    p.forget = true;
    t.frame();
    try testing.expectEqual(255, try shown(&t));
    p.forget = false;
    t.settle(1);
    // Between frames, then a scroll that would only have moved the last scene.
    t.scroll(50, 50, -5);
    try testing.expect(t.ctx.stats.retained);
    ui.forgetPictures(&t.ctx);
    t.scroll(50, 50, -5);
    try testing.expectEqual(255, try shown(&t));
}
