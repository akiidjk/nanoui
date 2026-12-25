//! What Copy takes from `selectable` text: its source, not the lines it is
//! drawn on.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Page = struct {
    texts: []const []const u8,
    fn view(p: *Page, c: *ui.Context) void {
        const box = ui.div(c).column().sizeFull();
        defer box.end();
        c.node(box.index).style.selectable = true;
        c.node(box.index).style.scroll = true;
        for (p.texts) |s| ui.text(c, s, .{ .size = 14, .wrap = true });
    }
};

fn start(t: *ui.Tester, p: *Page) !void {
    try t.init(testing.allocator, .init(p, Page.view), .{ .width = 160, .height = 200 });
}

fn expectCopied(t: *ui.Tester, want: []const u8) !void {
    t.clipboard.clearRetainingCapacity();
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectEqualStrings(want, t.clipboard.items);
}

test "copied text has its own newlines, not those of its wrapping" {
    const first = "see https://example.org/a/very/long/path/that/wraps\n\nthird  line";
    var p: Page = .{ .texts = &.{ first, "next text" } };
    var t: ui.Tester = undefined;
    try start(&t, &p);
    defer t.deinit();
    const next = t.findText("next text").?;
    t.drag(0.5, 2, 155, next.y - 2);
    try expectCopied(&t, first);
    t.drag(0.5, 2, 155, next.y + 4);
    try expectCopied(&t, first ++ "\nnext text");
}

test "a text taller than the view is copied whole" {
    const rows: [80 * 7]u8 = comptime @bitCast(@as([80][7]u8, @splat("a line\n".*)));
    const long = "first\n" ++ rows ++ "last";
    var p: Page = .{ .texts = &.{long} };
    var t: ui.Tester = undefined;
    try start(&t, &p);
    defer t.deinit();
    t.down(0.5, 2);
    t.move(20, 60);
    t.scroll(20, 60, -100_000);
    t.move(155, 198);
    t.up();
    try testing.expect(t.findText(long).?.y < -384);
    try expectCopied(&t, long);
}

test "a selection keeps whole characters when its text changes" {
    var p: Page = .{ .texts = &.{"ab"} };
    var t: ui.Tester = undefined;
    try start(&t, &p);
    defer t.deinit();
    const r = t.findText("ab").?;
    t.drag(0.5, r.y + 4, t.text.caretX("ab", .{ .size = 14 }, 1), r.y + 4);
    try expectCopied(&t, "a");
    p.texts = &.{"\u{1f600}x"};
    t.frame();
    try expectCopied(&t, "");
    // An end past a shorter text is its end.
    p.texts = &.{"ab"};
    t.frame();
    t.drag(0.5, r.y + 4, 155, r.y + 4);
    try expectCopied(&t, "ab");
    p.texts = &.{"c"};
    t.frame();
    try expectCopied(&t, "c");
}

test "a password in a selectable box is never copied" {
    const Form = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const box = ui.div(c).column().sizeFull();
            defer box.end();
            c.node(box.index).style.selectable = true;
            ui.text(c, "above", .{});
            _ = ui.textField(c, &s.buf, .{ .password = true });
            ui.text(c, "below", .{});
        }
    };
    var s: Form = .{};
    defer s.buf.deinit();
    s.buf.set("hunter2");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 300, .height = 200 });
    defer t.deinit();
    const below = t.findText("below").?;
    t.drag(0.5, 2, below.x + below.w - 0.5, below.y + 4);
    t.textOps(&.{.{ .command = .copy }});
    try testing.expect(std.mem.startsWith(u8, t.clipboard.items, "above"));
    try testing.expect(std.mem.endsWith(u8, t.clipboard.items, "below"));
    try testing.expect(std.mem.indexOf(u8, t.clipboard.items, "hunter2") == null);
}
