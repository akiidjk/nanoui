//! Images and files pasted into a view (`Context.pasteImage`, `pasteFiles`),
//! on the Tester's own clipboard.
const std = @import("std");
const ui = @import("ui.zig");
const freePaths = @import("../dialog_types.zig").freePaths;
const testing = std.testing;

const Composer = struct {
    gpa: std.mem.Allocator = testing.allocator,
    buf: ui.TextBuffer = .{},
    kind: enum { none, field, area } = .field,
    /// Asks before the field is built, rather than after it.
    first: bool = false,
    claim: bool = false,
    image: ?[]u8 = null,
    files: ?[][]u8 = null,
    pastes: usize = 0,
    failed: bool = false,

    fn view(s: *Composer, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(12) });
        defer ui.end(c);
        if (s.claim) _ = c.shortcut(.{ .key = 'v', .cmd = true });
        if (s.first) s.take(c);
        switch (s.kind) {
            .none => {},
            .field => _ = ui.textField(c, &s.buf, .{ .placeholder = "Message" }),
            .area => _ = ui.textArea(c, &s.buf, .{ .placeholder = "Message" }),
        }
        if (!s.first) s.take(c);
    }

    fn take(s: *Composer, c: *ui.Context) void {
        s.tryTake(c) catch {
            s.failed = true;
        };
    }

    fn tryTake(s: *Composer, c: *ui.Context) !void {
        if (try c.pasteFiles(s.gpa)) |paths| {
            s.drop();
            s.files = paths;
            s.pastes += 1;
        }
        if (try c.pasteImage(s.gpa)) |png| {
            s.drop();
            s.image = png;
            s.pastes += 1;
        }
    }

    fn drop(s: *Composer) void {
        if (s.image) |png| s.gpa.free(png);
        if (s.files) |paths| freePaths(s.gpa, paths);
        s.image = null;
        s.files = null;
    }

    fn deinit(s: *Composer) void {
        s.drop();
        s.buf.deinit();
    }
};

fn start(t: *ui.Tester, s: *Composer) !void {
    try t.init(testing.allocator, .init(s, Composer.view), .{});
    if (s.kind != .none) try t.clickText("Message");
}

test "Ctrl+V with only an image gives it to the view once, whatever has the keyboard" {
    for ([_]Composer{
        .{ .kind = .field },
        .{ .kind = .field, .first = true },
        .{ .kind = .area },
        .{ .kind = .area, .first = true },
        .{ .kind = .none },
    }) |setup| {
        var s = setup;
        defer s.deinit();
        var t: ui.Tester = undefined;
        try start(&t, &s);
        defer t.deinit();
        t.clipboard_image = "png bytes";
        t.frame();
        try testing.expect(s.image == null); // Only a paste asks.
        t.paste();
        try testing.expectEqualStrings("png bytes", s.image.?);
        try testing.expectEqualStrings("", s.buf.text());
        t.frame();
        try testing.expectEqual(1, s.pastes);
        t.paste();
        try testing.expectEqual(2, s.pastes);
    }
}

test "Ctrl+V with files gives their paths, before an image of them" {
    var s: Composer = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.clipboard_files = &.{ "/tmp/a.png", "/tmp/日本 b" };
    t.clipboard_image = "thumbnail";
    t.paste();
    try testing.expectEqual(1, s.pastes);
    try testing.expectEqual(2, s.files.?.len);
    try testing.expectEqualStrings("/tmp/a.png", s.files.?[0]);
    try testing.expectEqualStrings("/tmp/日本 b", s.files.?[1]);
}

test "Ctrl+V with text and an image pastes the text, and the image can still be read" {
    var s: Composer = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    try t.clipboard.appendSlice(testing.allocator, "one\r\ntwo");
    t.clipboard_image = "png bytes";
    t.paste();
    try testing.expectEqualStrings("one  two", s.buf.text());
    try testing.expectEqual(0, s.pastes);
    const png = (try t.ctx.clipboard.readImage(testing.allocator)).?;
    defer testing.allocator.free(png);
    try testing.expectEqualStrings("png bytes", png);
    try testing.expect(try t.ctx.clipboard.readFiles(testing.allocator) == null);
}

test "Ctrl+V with an empty clipboard, or taken by the view, brings nothing" {
    var s: Composer = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.paste();
    try testing.expectEqual(0, s.pastes);
    // A paste of nothing doesn't wait for a later image.
    t.clipboard_image = "png bytes";
    t.frame();
    try testing.expectEqual(0, s.pastes);
    s.claim = true;
    t.paste();
    try testing.expectEqual(0, s.pastes);
    try testing.expectEqualStrings("", s.buf.text());
    try testing.expect(!s.failed);
}

test "a pasted image over the limit is no image" {
    var s: Composer = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    const big = try std.heap.page_allocator.alloc(u8, @import("clipboard.zig").max_image_bytes + 1);
    defer std.heap.page_allocator.free(big);
    t.clipboard_image = big;
    t.paste();
    try testing.expect(s.image == null and !s.failed);
}

test "running out of memory in a paste is an error, with nothing leaked" {
    for (0..3) |fail_at| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var s: Composer = .{ .gpa = failing.allocator() };
        defer s.deinit();
        var t: ui.Tester = undefined;
        try start(&t, &s);
        defer t.deinit();
        t.clipboard_files = &.{ "/a", "/b" };
        t.paste();
        try testing.expect(s.failed and s.files == null);
    }
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var s: Composer = .{ .gpa = failing.allocator() };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.clipboard_image = "png bytes";
    t.paste();
    try testing.expect(s.failed and s.image == null);
}

test "a pasted image over the app's own limit is no image, and one within it is" {
    var s: Composer = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.clipboard_image = "png bytes";
    t.ctx.clipboard.image_limit = 8;
    t.paste();
    try testing.expect(s.image == null and !s.failed);
    try testing.expect(try t.ctx.clipboard.readImage(testing.allocator) == null);
    t.ctx.clipboard.image_limit = 9;
    t.paste();
    try testing.expectEqualStrings("png bytes", s.image.?);
}
