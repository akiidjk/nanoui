//! Undo, redo, and composition when a text field is rebuilt.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const WrappedField = struct {
    buf: ui.TextBuffer = .{},
    wrapped: bool = false,
    fn view(s: *WrappedField, cx: *ui.Context) void {
        ui.column(cx, .{ .padding = .all(12) });
        defer ui.end(cx);
        if (s.wrapped) ui.row(cx, .{});
        _ = ui.textField(cx, &s.buf, .{ .placeholder = "Name" });
        if (s.wrapped) ui.end(cx);
    }
};

test "focused textField keeps focus, caret, and long-text undo when wrapped in a row" {
    var s: WrappedField = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, WrappedField.view), .{});
    defer t.deinit();
    try t.clickText("Name");
    const units: [600][2]u8 = @splat(.{ 0xc3, 0xa9 });
    const prefix = std.mem.asBytes(&units);
    t.typeText(prefix);
    t.typeText("hello");
    t.key(.left);
    t.key(.left);
    try testing.expectEqual(prefix.len + 3, t.ctx.focused_text.?.caret);

    // Wrap the field in an extra ui.row on the next frame.
    s.wrapped = true;
    t.frame();
    try testing.expect(t.ctx.focused_text != null);
    try testing.expectEqual(prefix.len + 3, t.ctx.focused_text.?.caret);

    // Typing continues at the preserved caret position, and undo still works.
    t.typeText("X");
    try testing.expectEqualStrings(&(prefix.* ++ "helXlo".*), s.buf.text());
    try testing.expectEqual(prefix.len + 4, t.ctx.focused_text.?.caret);
    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try testing.expectEqualStrings(&(prefix.* ++ "hello".*), s.buf.text());
    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true, .shift = true }));
    try testing.expectEqualStrings(&(prefix.* ++ "helXlo".*), s.buf.text());
}

test "composition survives a field rebuild and commits as one undo step" {
    var s: WrappedField = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, WrappedField.view), .{});
    defer t.deinit();
    try t.clickText("Name");

    t.textOps(&.{.{ .set_marked = .{ .text = "\xE3\x81\xAB\xE3\x81\xBB", .sel_start = 6, .sel_len = 0 } }});
    try testing.expectEqualStrings("\xE3\x81\xAB\xE3\x81\xBB", t.ctx.focused_text.?.text);
    try testing.expectEqual([2]usize{ 0, 6 }, t.ctx.focused_text.?.marked.?);

    // A structural change rebuilds the same field under a new parent.
    s.wrapped = true;
    t.frame();
    try testing.expectEqualStrings("\xE3\x81\xAB\xE3\x81\xBB", t.ctx.focused_text.?.text);
    try testing.expectEqual([2]usize{ 0, 6 }, t.ctx.focused_text.?.marked.?);

    // Updating marked text replaces the old composition; commit replaces it
    // once, and one undo restores the text from before composition began.
    t.textOps(&.{.{ .set_marked = .{ .text = "\xE6\x97\xA5\xE6\x9C\xAC", .sel_start = 6, .sel_len = 0 } }});
    t.textOps(&.{.{ .insert = "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E" }});
    try testing.expectEqualStrings("\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E", s.buf.text());
    try testing.expect(t.ctx.focused_text.?.marked == null);
    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try testing.expectEqualStrings("", s.buf.text());
}

test "IME selection replacement crosses the old undo limit" {
    const units: [510][2]u8 = @splat(.{ 0xc3, 0xa9 });
    const prefix = std.mem.asBytes(&units).*;
    const before = prefix ++ "ab";
    const marked = "にほ";
    const committed = "日本語";

    var s: WrappedField = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, WrappedField.view), .{});
    defer t.deinit();
    try t.clickText("Name");
    t.typeText(before);
    t.ctx.input.shift = true;
    t.key(.left);
    t.key(.left);
    t.ctx.input.shift = false;

    t.textOps(&.{.{ .set_marked = .{ .text = marked, .sel_start = marked.len, .sel_len = 0 } }});
    try testing.expectEqualStrings(prefix ++ marked, t.ctx.focused_text.?.text);
    try testing.expectEqual([2]usize{ prefix.len, prefix.len + marked.len }, t.ctx.focused_text.?.marked.?);
    t.textOps(&.{.{ .insert = committed }});
    try testing.expectEqualStrings(prefix ++ committed, s.buf.text());
    try testing.expect(t.ctx.focused_text.?.marked == null);

    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try testing.expectEqualStrings(before, s.buf.text());
    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true, .shift = true }));
    try testing.expectEqualStrings(prefix ++ committed, s.buf.text());
}

const Secret = struct {
    buf: ui.TextBuffer = .{},
    password: bool = true,
    keys: ui.Keymap = .system,
    fn view(s: *Secret, cx: *ui.Context) void {
        _ = ui.textField(cx, &s.buf, .{ .placeholder = "Password", .password = s.password, .keys = s.keys });
    }
};

fn expectNoHistory(t: *ui.Tester, s: *Secret) !void {
    const history = t.ctx.edits.getPtr(s.buf.last_id).?.undo;
    try testing.expectEqual(0, history.count);
    for (history.snaps) |snap| try testing.expectEqual(0, snap.bytes.len);
}

test "a password field records no undo, and stays without it while revealed" {
    var s: Secret = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Secret.view), .{});
    defer t.deinit();
    try t.clickText("Password");
    t.typeText("hunter2");
    t.key(.backspace);
    try expectNoHistory(&t, &s);
    // Ctrl+Z is still the field's, and changes nothing.
    try testing.expect(!t.chooseUndo(.undo));
    try testing.expectEqualStrings("hunter", s.buf.text());
    s.password = false;
    t.typeText("3");
    try expectNoHistory(&t, &s);
    try testing.expectEqualStrings("hunter3", s.buf.text());
}

test "a field that becomes a password field loses its undo history, focused or not" {
    for ([_]bool{ true, false }) |focused| {
        var s: Secret = .{ .password = false };
        defer s.buf.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Secret.view), .{});
        defer t.deinit();
        try t.clickText("Password");
        t.typeText("hunter2");
        try testing.expect(t.ctx.edits.getPtr(s.buf.last_id).?.undo.count > 0);
        if (!focused) t.ctx.focus = 0;
        s.password = true;
        t.frame();
        try expectNoHistory(&t, &s);
    }
}

test "another buffer's field where a password field was has its undo" {
    const Views = struct {
        password: ui.TextBuffer = .{},
        message: ui.TextBuffer = .{},
        area: bool,
        login: bool = true,
        fn view(s: *@This(), cx: *ui.Context) void {
            if (s.login) {
                _ = ui.textField(cx, &s.password, .{ .placeholder = "Password", .password = true });
            } else if (s.area) {
                _ = ui.textArea(cx, &s.message, .{ .placeholder = "Message" });
            } else _ = ui.textField(cx, &s.message, .{ .placeholder = "Message" });
        }
    };
    for ([_]bool{ false, true }) |area| {
        var s: Views = .{ .area = area };
        defer s.password.deinit();
        defer s.message.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Views.view), .{});
        defer t.deinit();
        try t.clickText("Password");
        t.typeText("hunter2");
        // The same place, so the same id and editing state.
        s.login = false;
        t.frame();
        try testing.expectEqual(s.password.last_id, s.message.last_id);
        t.typeText("hello");
        try testing.expect(t.chooseUndo(.undo));
        try testing.expectEqualStrings("", s.message.text());
        s.login = true;
        t.frame();
        try testing.expectEqual(0, t.ctx.edits.getPtr(s.password.last_id).?.undo.count);
    }
}

test "a password field's kills are not kept, nor those from before it was one" {
    for ([_]bool{ true, false }) |always| {
        var s: Secret = .{ .password = always, .keys = .emacs };
        defer s.buf.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Secret.view), .{});
        defer t.deinit();
        try t.clickText("Password");
        t.typeText("hunter2");
        try testing.expect(t.shortcut(.{ .key = 'u', .ctrl = true }));
        try testing.expectEqualStrings("", s.buf.text());
        const k = &t.ctx.edits.getPtr(s.buf.last_id).?.keys;
        if (!always) try testing.expectEqual(1, k.ring_count);
        s.password = true;
        t.frame();
        try testing.expectEqual(0, k.ring_count);
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&k.ring), "hunter2") == null);
        s.password = false;
        t.frame();
        _ = t.shortcut(.{ .key = 'y', .ctrl = true });
        try testing.expectEqualStrings("", s.buf.text());
    }
}
