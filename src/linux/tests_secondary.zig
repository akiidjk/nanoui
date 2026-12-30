//! The second mouse button as GTK 4 brings it: through a gesture of the
//! area, which takes one button only. No visible window.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const ui = @import("../ui/ui.zig");
const makeApp = @import("tests_window.zig").makeApp;

const Demo = struct {
    asked: usize = 0,
    clicked: usize = 0,
    at: ui.Point = .{},

    fn view(self: *Demo, c: *ui.Context) void {
        const box = ui.div(c).size(200, 200);
        defer box.end();
        if (box.secondaryClicked()) {
            self.asked += 1;
            self.at = c.input.mouse;
        }
        if (box.clicked()) self.clicked += 1;
    }
};

fn sym(comptime T: type, name: [*:0]const u8) T {
    return @ptrCast(@alignCast(std.c.dlsym(null, name).?));
}

test "a right-click asks a box for its menu, and is no click" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    if (!gtk.v4) return error.SkipZigTest;
    var demo: Demo = .{};
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&demo, Demo.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 300 };
    s.frame();
    const controllers = sym(*const fn (*anyopaque) callconv(.c) *anyopaque, "gtk_widget_observe_controllers")(s.area);
    defer gtk.api.g_object_unref(controllers);
    const item = sym(*const fn (*anyopaque, c_uint) callconv(.c) ?*anyopaque, "g_list_model_get_item");
    const isA = sym(*const fn (*anyopaque, usize) callconv(.c) c_int, "g_type_check_instance_is_a");
    const single = sym(*const fn () callconv(.c) usize, "gtk_gesture_single_get_type")();
    const button = sym(*const fn (*anyopaque) callconv(.c) c_uint, "gtk_gesture_single_get_button");
    const emit = sym(*const fn (*anyopaque, [*:0]const u8, ...) callconv(.c) void, "g_signal_emit_by_name");
    var sent = false;
    var i: c_uint = 0;
    while (item(controllers, i)) |controller| : (i += 1) {
        defer gtk.api.g_object_unref(controller);
        if (isA(controller, single) == 0 or button(controller) != 3) continue;
        emit(controller, "pressed", @as(c_int, 1), @as(f64, 40), @as(f64, 30));
        sent = true;
    }
    try testing.expect(sent);
    try testing.expectEqual(1, demo.asked);
    try testing.expectEqual(0, demo.clicked);
    try testing.expectEqual(ui.Point{ .x = 40, .y = 30 }, demo.at);
}
