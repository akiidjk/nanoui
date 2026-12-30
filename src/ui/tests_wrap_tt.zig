//! Where nanoui's own text (`text_tt.zig`) breaks lines.
const std = @import("std");
const tt = @import("text_tt.zig");
const types = @import("types.zig");
const cjk_break = @import("cjk_break.zig");
const fallback = @import("glyph_fallback.zig");
const utf8 = @import("utf8.zig");

test "a closing mark takes the character before it to the next line" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "中文中文中文。";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(s, style) - ts.width("。", style) / 2);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("文。", s[lines[1].start..lines[1].end]);
}

test "ideographs after a Latin word fill the line instead of breaking at its space" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "连接 Agent 或 API，然后继续发送中文消息并等待回复完成";
    const first = "连接 Agent 或 API，然后继续";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(first, style) + 1);
    try std.testing.expect(lines.len >= 2);
    try std.testing.expectEqualStrings(first, s[lines[0].start..lines[0].end]);
}

test "Latin text still wraps only at spaces" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "alpha beta gamma";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width("alpha beta", style) + 1);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("gamma", s[lines[1].start..lines[1].end]);
}

/// Line breaking as it was before it carried its place in the glyphs along:
/// every position looked up from the paragraph's start.
const Reference = struct {
    fn xAt(lay: tt.Layout, at: usize) f32 {
        for (lay.glyphs) |g| if (g.index >= at) return g.x;
        return lay.width;
    }

    fn breakLines(gpa: std.mem.Allocator, lines: *std.ArrayList(tt.Line), s: []const u8, lay: tt.Layout, max: f32) !void {
        var start: usize = 0;
        while (start < s.len) {
            const x0 = xAt(lay, start);
            var end = start;
            var last_break: ?usize = null;
            var previous: u21 = 0;
            var i = start;
            while (i < s.len) {
                if (s[i] == '\n') {
                    end = i;
                    break;
                }
                const n = utf8.seqLen(s[i]);
                const next = @min(s.len, i + n);
                const current = cjk_break.codepoint(s[i..next]);
                if (i > start and cjk_break.between(previous, current)) last_break = i;
                previous = current;
                if (s[i] != ' ' and xAt(lay, next) - x0 > max and i > start) {
                    end = last_break orelse i;
                    break;
                }
                if (s[i] == ' ' or s[i] == '-' or s[i] == '/') last_break = next;
                i = next;
                end = i;
            }
            const trimmed = std.mem.trimEnd(u8, s[start..end], " \t\r");
            try lines.append(gpa, .{ .start = start, .end = start + trimmed.len, .width = xAt(lay, start + trimmed.len) - x0 });
            var next_start = end;
            if (next_start < s.len and s[next_start] == '\n') next_start += 1;
            while (next_start < s.len and s[next_start] == ' ') next_start += 1;
            if (next_start == start) next_start += 1;
            start = next_start;
            if (start == s.len and end < s.len and s[end] == '\n') try lines.append(gpa, .{ .start = s.len, .end = s.len, .width = 0 });
        }
        if (lines.items.len == 0) try lines.append(gpa, .{ .start = 0, .end = 0, .width = 0 });
    }
};

/// A host that draws every cluster it is asked for, 9 points wide.
const host: fallback.Hooks = .{
    .measure = struct {
        fn f(_: ?*anyopaque, _: []const u8, _: f32) f32 {
            return 9;
        }
    }.f,
    .box = struct {
        fn f(_: ?*anyopaque, _: []const u8, _: f32) ?fallback.Raster {
            return .{ .width = 6, .height = 8, .ascent = 6, .left = 2 };
        }
    }.f,
    .draw = struct {
        fn f(_: ?*anyopaque, _: []const u8, _: f32, _: fallback.Raster, _: []u8) bool {
            return false;
        }
    }.f,
};

test "random texts of many scripts break as looking every position up does" {
    const gpa = std.testing.allocator;
    const bits = [_][]const u8{
        " ",        " ",                  "  ",       "      ",   "\n",       "\n\n",                  "\r\n",                                    "\t",
        "-",        "/",                  "a",        "W",        "fi",       "ffl",                   "AVAVA",                                   "word",
        "e\u{301}", "o\u{308}\u{323}",    "\u{301}",  "\u{200b}", "\u{200d}", "\u{ad}",                "\u{a0}",                                  "\u{2060}",
        "Привет",
        "Ωμέγα",
        "שלום",
        "مرحبا",
        "\u{200f}", "\u{202b}ab\u{202c}",
        "สวัสดี",
        "नमस्ते",
        "中",
        "文字",
        "。",
        "「",
        "」",
        "カー",
        "ちゃ",
        "한국어",
        "😀",
        "👍🏽",
        "👩‍👩‍👧",
        "🇮🇹",
        "1️⃣",
        "❤\u{fe0f}",
        "→",
        "\u{1}",    "\x80",               "\xe2\x86", "\xff",     "0123",     "averyveryverylongword", "averylongwordaverylongwordaverylongword",
    };
    var rng: std.Random.DefaultPrng = .init(10);
    const r = rng.random();
    var broken: usize = 0;
    for ([_]?fallback.Hooks{ null, host }) |hooks| {
        var ts = tt.TextSystem.init(gpa);
        defer ts.deinit();
        ts.fallback_glyphs = hooks;
        for (0..400) |_| {
            var s: std.ArrayList(u8) = .empty;
            defer s.deinit(gpa);
            for (0..r.uintLessThan(usize, 80)) |_| try s.appendSlice(gpa, bits[r.uintLessThan(usize, bits.len)]);
            const style: types.TextStyle = .{ .size = 14, .tracking = if (r.boolean()) 0 else r.float(f32) * 4 - 2 };
            const at = r.uintAtMost(usize, s.items.len);
            const bold: [1]types.Span = .{.{ .start = @intCast(at), .end = @intCast(s.items.len), .weight = .bold }};
            const spans: []const types.Span = if (r.boolean()) &bold else &.{};
            const lay = if (spans.len > 0) tt.rich.layout(&ts, s.items, style, spans, 0) else ts.layout(s.items, style);
            for ([_]f32{ 0, 20 + r.float(f32) * 60, 80 + r.float(f32) * 500, 1e5 }) |w| {
                var want: std.ArrayList(tt.Line) = .empty;
                defer want.deinit(gpa);
                try Reference.breakLines(gpa, &want, s.items, lay, @max(1, w));
                const got = ts.wrapAttributed(s.items, style, spans, w);
                errdefer std.debug.print("{any} at {d}\n", .{ s.items, w });
                try std.testing.expectEqualSlices(tt.Line, want.items, got);
                broken += got.len;
            }
        }
    }
    try std.testing.expect(broken > 10_000);
}

test "the work of wrapping a paragraph grows with its length, not its square" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "the quick brown fox ", "中文字。", "unbroken", "a- " }) |piece| {
        for ([_]f32{ 1, 300, 1e6 }) |w| for ([_]usize{ 100, 1_000 }) |n| {
            var ts = tt.TextSystem.init(gpa);
            defer ts.deinit();
            const s = try gpa.alloc(u8, n * piece.len);
            defer gpa.free(s);
            for (0..n) |i| @memcpy(s[i * piece.len ..][0..piece.len], piece);
            tt.glyphs_walked = 0;
            _ = ts.wrap(s, .{ .size = 14 }, w);
            // A line is walked once to break it, again for its width and to
            // find the next, and what followed its last break by the next line.
            try std.testing.expect(tt.glyphs_walked <= 5 * s.len);
        };
    }
}
