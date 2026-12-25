//! Emoji through DirectWrite and Direct2D (`windows/glyphs.zig`). Its boxes
//! and pixels are worked out on any host. What draws needs Windows with
//! Segoe UI Emoji, which Wine doesn't bring: skipped without it, but on CI.
const std = @import("std");
const testing = std.testing;
const glyphs = @import("glyphs.zig");
const tt = @import("../ui/text_tt.zig");
const glyph_fallback = @import("../ui/glyph_fallback.zig");
const w = @import("win32.zig");
const enabled = @import("../ui/dwrite.zig").enabled;

const thumb = "\u{1f44d}";
const family = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}";
const keycap = "1\u{fe0f}\u{20e3}";

test "windows glyphs: a box holds the line, and the ink that leaves it" {
    // Ink within the line's box, which has no size of its own: 2 in, 5 down.
    const inside = glyphs.bounds(20.5, 26.6, 21.4, .{ .left = -2, .top = -5, .right = 18, .bottom = 24 }).?;
    try testing.expectEqual(23, inside.width); // 0 to 21, and a pixel each side
    try testing.expectEqual(30, inside.height); // -22 to 6
    try testing.expectEqual(23, inside.ascent);
    try testing.expectEqual(1, inside.left);
    // Ink 1.5 left of the pen, 3 above the line, past its end and its bottom.
    const outside = glyphs.bounds(20, 26, 21, .{ .left = 1.5, .top = 3, .right = 22.1, .bottom = 27 }).?;
    try testing.expectEqual(3, outside.left);
    try testing.expectEqual(25, outside.ascent);
    try testing.expectEqual(27, outside.width);
    try testing.expectEqual(32, outside.height);
    try testing.expectEqual(null, glyphs.bounds(0, 0, 0, .{ .left = 0, .top = 0, .right = 0, .bottom = 0 }));
}

test "windows glyphs: a DIB's pixels are reordered, not premultiplied again" {
    var rgba: [8]u8 = undefined;
    glyphs.toRgba(&.{ 10, 20, 30, 128, 0, 0, 0, 0 }, &rgba);
    try testing.expectEqualSlices(u8, &.{ 30, 20, 10, 128, 0, 0, 0, 0 }, &rgba);
}

/// A window's text with its emoji; the hooks point at `g`, so it stays put.
const Text = struct {
    g: glyphs.Glyphs = .{},
    ts: tt.TextSystem = undefined,

    fn init(self: *Text) glyph_fallback.Hooks {
        self.ts = .init(testing.allocator);
        self.g.install(&self.ts);
        return self.ts.fallback_glyphs.?;
    }
    fn deinit(self: *Text) void {
        self.ts.deinit();
        self.g.deinit();
    }
};

/// What a machine without what the test needs answers. CI's Windows has it
/// all: missing there, the test must not pass for having run.
fn lacking() error{ SkipZigTest, MissingOnCi } {
    return if (w.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("CI"), null, 0) != 0) error.MissingOnCi else error.SkipZigTest;
}

/// A cluster's pixels, summed by channel.
fn sums(h: glyph_fallback.Hooks, s: []const u8, px: f32) ![4]u64 {
    const r = h.box(h.ctx, s, px) orelse return error.NotDrawn;
    const rgba = try testing.allocator.alloc(u8, @as(usize, r.width) * r.height * 4);
    defer testing.allocator.free(rgba);
    try testing.expect(h.draw(h.ctx, s, px, r, rgba));
    // No ink reaches the edge: none is cut off.
    for (0..r.width) |x| {
        try testing.expectEqual(0, rgba[x * 4 + 3]);
        try testing.expectEqual(0, rgba[((r.height - 1) * r.width + x) * 4 + 3]);
    }
    for (0..r.height) |y| {
        try testing.expectEqual(0, rgba[y * r.width * 4 + 3]);
        try testing.expectEqual(0, rgba[(y * r.width + r.width - 1) * 4 + 3]);
    }
    var sum: [4]u64 = @splat(0);
    for (rgba, 0..) |v, i| {
        sum[i % 4] += v;
        try testing.expect(v <= rgba[i | 3]); // premultiplied
    }
    return sum;
}

test "windows glyphs: emoji are drawn in color, a text selector's in one" {
    if (!enabled) return error.SkipZigTest;
    var t: Text = .{};
    const h = t.init();
    defer t.deinit();
    if (t.ts.db.family("Segoe UI Emoji", 400, false) == null) return lacking();
    const yellow = try sums(h, thumb, 40);
    try testing.expect(yellow[3] > 0);
    try testing.expect(yellow[0] > yellow[2]); // not blue: red comes first
    for ([_][]const u8{ thumb ++ "\u{1f3fd}", "\u{2764}\u{fe0f}", family, keycap }) |s| {
        const sum = try sums(h, s, 40);
        try testing.expect(sum[0] != sum[1] or sum[1] != sum[2]);
    }
    // Told to be text; and a flag, which Segoe UI Emoji has as letters.
    for ([_][]const u8{ "\u{260e}\u{fe0e}", "\u{1f1ee}\u{1f1f9}" }) |s| {
        const sum = try sums(h, s, 40);
        try testing.expect(sum[3] > 0);
        try testing.expectEqual(sum[3], sum[0]);
        try testing.expectEqual(sum[3], sum[2]);
    }
}

test "windows glyphs: each emoji is one glyph of the system's" {
    if (!enabled) return error.SkipZigTest;
    var t: Text = .{};
    _ = t.init();
    defer t.deinit();
    if (t.ts.db.family("Segoe UI Emoji", 400, false) == null) return lacking();
    for ([_][]const u8{ "\u{1f604}", "\u{2764}\u{fe0f}", "\u{26a1}", thumb ++ "\u{1f3fd}", family, keycap, "\u{1f1ee}\u{1f1f9}" }) |s| {
        const lay = t.ts.layout(s, .{ .size = 16 });
        try testing.expectEqual(1, lay.glyphs.len);
        try testing.expectEqual(s.len, lay.glyphs[0].host);
        try testing.expect(lay.width > 8 and lay.width < 64);
    }
    for (t.ts.layout("plain", .{ .size = 16 }).glyphs) |g| try testing.expectEqual(0, g.host);
}

test "windows glyphs: what no font has is refused, not drawn as a box" {
    if (!enabled) return error.SkipZigTest;
    var t: Text = .{};
    const h = t.init();
    defer t.deinit();
    // A noncharacter, and more than one cluster can be.
    for ([_][]const u8{ "\u{10ffff}", &@as([300]u8, @splat('a')), "\xff" }) |s| {
        try testing.expectEqual(0, h.measure(h.ctx, s, 20));
        try testing.expectEqual(null, h.box(h.ctx, s, 20));
    }
    // Let go twice, and used again after: opened anew.
    t.g.deinit();
    _ = h.measure(h.ctx, "a", 20);
}

test "windows glyphs: opened partway, all is let go and every character refused" {
    if (!enabled) return error.SkipZigTest;
    var t: Text = .{};
    const h = t.init();
    defer t.deinit();
    defer glyphs.fail_in = 0;
    _ = h.measure(h.ctx, thumb, 20);
    if (t.g.brush == null) return lacking();
    // DirectWrite's factory, Direct2D's, the target, the brush.
    for (1..5) |step| {
        t.g.deinit();
        glyphs.fail_in = step;
        try testing.expectEqual(0, h.measure(h.ctx, thumb, 20));
        try testing.expectEqual(0, glyphs.fail_in);
        try testing.expectEqual(glyphs.Glyphs{ .tried = true }, t.g);
        try testing.expectEqual(null, h.box(h.ctx, thumb, 20));
        var rgba: [16]u8 = undefined;
        try testing.expect(!h.draw(h.ctx, thumb, 20, .{ .width = 2, .height = 2, .ascent = 1, .left = 1 }, &rgba));
    }
}

test "windows glyphs: a drawing that failed is tried once more" {
    if (!enabled) return error.SkipZigTest;
    var t: Text = .{};
    const h = t.init();
    defer t.deinit();
    defer glyphs.fail_in = 0;
    if (t.ts.db.family("Segoe UI Emoji", 400, false) == null) return lacking();
    const whole = try sums(h, thumb, 40);
    const r = h.box(h.ctx, thumb, 40).?;
    const rgba = try testing.allocator.alloc(u8, @as(usize, r.width) * r.height * 4);
    defer testing.allocator.free(rgba);
    // Each call `draw` makes that can fail, the last being EndDraw.
    var step: usize = 1;
    while (true) : (step += 1) {
        glyphs.fail_in = step;
        try testing.expect(h.draw(h.ctx, thumb, 40, r, rgba));
        if (glyphs.fail_in != 0) break;
        var alpha: u64 = 0;
        for (rgba, 0..) |v, i| alpha += if (i % 4 == 3) v else 0;
        try testing.expectEqual(whole[3], alpha);
    }
    try testing.expectEqual(7, step);
}
