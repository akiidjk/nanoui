//! The caret as pixels: whole and wide enough at the start of a line, at
//! its end and beside the placeholder of an empty field, at each scale.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const Kind = enum { line, lines, area };

const Field = struct {
    text: ui.TextBuffer = .{},
    kind: Kind,
    bare: bool,
    color: ?ui.Color = .{ .r = 1 },

    fn view(s: *Field, c: *ui.Context) void {
        const page = ui.div(c).column().p(20.3);
        defer page.end();
        if (s.kind == .area) {
            _ = ui.textArea(c, &s.text, .{ .bare = s.bare, .width = .{ .px = 150 }, .placeholder = "Message", .caret_color = s.color });
        } else {
            _ = ui.textField(c, &s.text, .{ .bare = s.bare, .multiline = s.kind == .lines, .width = .{ .px = 150 }, .placeholder = "Message", .caret_color = s.color });
        }
    }
};

/// How many columns of the picture show the caret at its full height.
fn wholeColumns(t: *ui.Tester) !usize {
    const px = try t.render(testing.allocator);
    defer px.deinit(testing.allocator);
    const want: usize = @intFromFloat(@floor(t.ctx.focused_text.?.caret_rect.h * t.scale) - 1);
    var columns: usize = 0;
    for (0..px.width) |x| {
        var red: usize = 0;
        for (0..px.height) |y| {
            const at = px.bytes[(y * px.width + x) * 4 ..][0..4];
            if (at[2] > 230 and at[1] < 40 and at[0] < 40) red += 1;
        }
        if (red >= want) columns += 1;
    }
    return columns;
}

test "a caret is whole at the start, at the end and in an empty field, at each scale" {
    const long = "word word word word word word word word word ";
    var cut: usize = 0;
    for (std.enums.values(Kind)) |kind| for ([_]bool{ true, false }) |bare| for ([_]f32{ 1, 1.25, 1.5, 2, 3 }) |scale| {
        var s: Field = .{ .kind = kind, .bare = bare };
        defer s.text.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 200, .height = 260, .scale = scale });
        defer t.deinit();
        for ([_]struct { text: []const u8, at: usize }{
            .{ .text = "", .at = 0 },
            .{ .text = "Hello", .at = 0 },
            .{ .text = "Hello", .at = 5 },
            .{ .text = long, .at = 0 },
            .{ .text = long, .at = long.len },
            // Spaces that a line keeps past its edge.
            .{ .text = "word" ++ @as([60]u8, @splat(' ')), .at = 64 },
        }) |case| {
            s.text.set(case.text);
            s.text.want_caret = case.at;
            s.text.focus();
            // The first frames learn the width; then a fresh phase, as after a key.
            t.frame();
            t.frame();
            s.text.want_caret = case.at;
            t.frame();
            const columns = try wholeColumns(&t);
            if (columns >= @as(usize, @intFromFloat(@round(1.5 * scale)))) continue;
            cut += 1;
            std.debug.print("{t} bare={} scale={d} \"{s}\" at {d}: {d} columns\n", .{ kind, bare, scale, case.text, case.at, columns });
        }
    };
    try testing.expectEqual(@as(usize, 0), cut);
}

test "a caret takes the text's color where the accent would hardly show" {
    var s: Field = .{ .kind = .area, .bare = true, .color = null };
    defer s.text.deinit();
    var theme = ui.Theme.dark_theme;
    theme.text = .{ .r = 1 };
    theme.accent = theme.surface;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 200, .height = 80, .theme = theme });
    defer t.deinit();
    s.text.focus();
    t.settle(1);
    s.text.want_caret = 0;
    t.frame();
    try testing.expect(try wholeColumns(&t) >= 3);
}

test "a caret put elsewhere by the app starts a new visible phase" {
    var s: Field = .{ .kind = .area, .bare = true };
    defer s.text.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 200, .height = 80 });
    defer t.deinit();
    s.text.set("Hello");
    s.text.focus();
    t.frame();
    t.time += 0.7;
    s.text.clear();
    t.frame();
    try testing.expect(try wholeColumns(&t) >= 3);
}

test "a caret stands before the placeholder, not over its first letter" {
    for (std.enums.values(Kind)) |kind| for ([_]bool{ true, false }) |bare| {
        var s: Field = .{ .kind = kind, .bare = bare };
        defer s.text.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 200, .height = 80 });
        defer t.deinit();
        s.text.focus();
        t.frame();
        t.frame();
        const caret = t.ctx.focused_text.?.caret_rect;
        try testing.expect(t.findText("Message").?.x >= caret.x + caret.w + 1);
    };
}
