//! The color picker through the Tester: the pointer, the keyboard, typed and
//! pasted hex, swatches, what was chosen last, and what a screen reader gets.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const mod = kit.color_picker;

const App = struct {
    picker: kit.ColorPicker = .{},
    color: ui.Color = .hex(0x2f6fed),
    changes: usize = 0,

    fn view(a: *App, c: *ui.Context) void {
        const page = ui.div(c).column().p(20);
        defer page.end();
        if (a.picker.view(c, &a.color, .{ .swatches = &.{ .{ .color = 0xff0000, .label = "Red" }, .{ .color = 0x2f6fed, .label = "Blue" } } })) a.changes += 1;
    }

    fn expect(a: *const App, hex: u24) !void {
        try testing.expectEqual(hex, mod.toHex(a.color));
    }
};

fn item(t: *ui.Tester, label: []const u8) !@TypeOf(t.ctx.a11y_items.items[0]) {
    for (t.ctx.a11y_items.items) |found| if (std.mem.eql(u8, found.label, label)) return found;
    return error.MissingControl;
}

fn rect(t: *ui.Tester, label: []const u8) !ui.Rect {
    return t.ctx.rects.get((try item(t, label)).id) orelse error.NoPlace;
}

fn press(t: *ui.Tester, label: []const u8) !void {
    const r = try rect(t, label);
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

test "hex colors are read in both lengths and written back, through hue, saturation and value too" {
    try testing.expectEqual(@as(?u24, 0x22ff66), mod.parseHex("#2F6"));
    try testing.expectEqual(@as(?u24, 0x2f6fed), mod.parseHex(" 2f6FED\n"));
    for ([_][]const u8{ "", "#", "#12", "#1234", "#12345", "#1234567", "##123", "#12g", "+12345", "1_2" }) |bad| try testing.expectEqual(@as(?u24, null), mod.parseHex(bad));
    for ([_]u24{ 0, 0xffffff, 0x808080, 0xff0000, 0x00ff00, 0x0000ff, 0xff00fe, 0x2f6fed, 0x010203, 0xfefdfc }) |hex|
        try testing.expectEqual(hex, mod.toHex(mod.Hsv.of(.hex(hex)).color()));
}

test "a color picker follows the pointer, and keeps the hue where there is none" {
    var a: App = .{};
    defer a.picker.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&a, App.view), .{ .width = 300, .height = 360 });
    defer t.deinit();
    t.settle(0.2);
    try testing.expectEqualStrings("#2F6FED", a.picker.text.text());
    try testing.expectEqual(@as(usize, 0), a.changes);

    const plane = try rect(&t, "Saturation");
    const hue = a.picker.hsv.h;
    // Out of its corners too, as long as the button is down.
    t.drag(plane.x + 20, plane.y + 20, plane.x - 50, plane.y + plane.h + 50);
    try a.expect(0x000000);
    t.drag(plane.x + 20, plane.y + 20, plane.x + plane.w + 50, plane.y - 50);
    try testing.expectEqual(@as(f32, 1), a.picker.hsv.s);
    try testing.expectApproxEqAbs(hue, a.picker.hsv.h, 0.001);

    const slider = try rect(&t, "Hue");
    t.click(slider.x + slider.w / 3, slider.y + 5);
    t.frame();
    try a.expect(0x00ff00);
    try testing.expectEqualStrings("#00FF00", a.picker.text.text());
    // Three drags or clicks, so three colors to go back to.
    try testing.expectEqual(@as(usize, 3), a.picker.recent_len);
    try testing.expectEqual(@as(u24, 0x00ff00), a.picker.recent[0]);
    try press(&t, "#000000");
    try a.expect(0x000000);

    // Chosen elsewhere, it is taken over.
    a.color = .hex(0x112233);
    t.frame();
    try testing.expectEqualStrings("#112233", a.picker.text.text());
    try a.expect(0x112233);
}

test "a color picker takes hex as it is typed, and says what is wrong" {
    var a: App = .{};
    defer a.picker.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&a, App.view), .{ .width = 300, .height = 360 });
    defer t.deinit();
    t.settle(0.2);
    a.picker.text.focus();
    t.frame();
    t.textOps(&.{.{ .command = .select_all }});
    t.typeText("zz#f80");
    try a.expect(0xff8800);
    // Typing goes on in what stands there.
    try testing.expectEqualStrings("#f80", a.picker.text.text());
    t.typeText("1");
    try a.expect(0xff8800);
    t.textOps(&.{.{ .command = .insert_newline }});
    try testing.expect(t.hasText((mod.Labels{}).invalid));
    t.typeText("23");
    try testing.expect(!t.hasText((mod.Labels{}).invalid));
    try a.expect(0xf80123);
    // A color from elsewhere wins over it, also while the field has the keyboard.
    a.color = .hex(0x445566);
    t.frame();
    try testing.expectEqualStrings("#445566", a.picker.text.text());

    // What is no color gives way to the color when the field is left.
    t.typeText("4");
    try press(&t, "Red");
    t.frame();
    try a.expect(0xff0000);
    try testing.expectEqualStrings("#FF0000", a.picker.text.text());
}

test "a color picker works with the keyboard and a screen reader" {
    var a: App = .{ .color = .hex(0x804040) };
    defer a.picker.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&a, App.view), .{ .width = 300, .height = 360 });
    defer t.deinit();
    t.settle(0.2);
    try testing.expectEqualStrings("50%", (try item(&t, "Saturation")).value);
    t.ctx.focus = (try item(&t, "Saturation")).id;
    _ = t.shortcut(.{ .key = ui.Shortcut.right });
    try testing.expectApproxEqAbs(@as(f32, 0.51), a.picker.hsv.s, 0.001);
    _ = t.shortcut(.{ .key = ui.Shortcut.up, .shift = true });
    try testing.expectEqualStrings("60%", (try item(&t, "Brightness")).value);
    t.ctx.focus = (try item(&t, "Hue")).id;
    _ = t.shortcut(.{ .key = ui.Shortcut.left });
    try testing.expectEqual(@as(f32, 0), a.picker.hsv.h);

    for ([_][]const u8{ "Saturation", "Brightness", "Hue" }) |label| {
        const before = a.picker.hsv;
        const found = try item(&t, label);
        try testing.expect(found.adjustable);
        t.ctx.a11yStep(found.id, 1);
        t.frame();
        const now = a.picker.hsv;
        try testing.expectApproxEqAbs(@as(f32, 0.1), now.h + now.s + now.v - before.h - before.s - before.v, 0.001);
    }
    try testing.expect(!(try item(&t, "Red")).selected);
    t.ctx.focus = (try item(&t, "Red")).id;
    t.key(.enter);
    try a.expect(0xff0000);
    try testing.expect((try item(&t, "Red")).selected);
    // For a look at it.
    var path: [256]u8 = undefined;
    try t.screenshot(try @import("../temp_path.zig").tempPath(&path, "nanoui-color-picker.png"));
}
