//! `time_driven` frames on a GTK surface. Shown, a spinner keeps the tick
//! callback and a pulse asks again in 1/24 s (`next_frame.after`, tested
//! there). Hidden, as these windows are, neither builds anything: the tick
//! callback waits for the window to show, and GTK runs none till then.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const App = @import("app.zig").App;
const loop = @import("loop.zig");

fn makeApp(gpa: std.mem.Allocator) !*App {
    if (!gtk.ready()) return error.SkipZigTest;
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
        .cpu_only = true,
    };
    return app;
}

const Spinner = struct {
    builds: usize = 0,
    fn view(p: *Spinner, c: *ui.Context) void {
        p.builds += 1;
        const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
        c.node(d.index).style.spin = 8;
        d.end();
    }
};

test "a hidden spinning box builds nothing, and is owed a frame when shown" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Spinner = .{};
    const w = try app.newWindow(.{ .title = "spin", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Spinner.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.time_driven == .fast);
    try testing.expect(!s.ctx.animating);
    try testing.expect(s.tick != 0);
    try testing.expectEqual(@as(c_uint, 0), s.later);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expectEqual(before, p.builds);
    try testing.expect(s.tick != 0);
}

test "a hidden pulse sets no timer, and is owed a frame when shown" {
    const Pulse = struct {
        builds: usize = 0,
        fn view(p: *@This(), c: *ui.Context) void {
            p.builds += 1;
            const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
            c.node(d.index).style.pulse = .{ .period = 1.6, .scale_amp = 0, .alpha_low = 0.45 };
            d.end();
        }
    };
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Pulse = .{};
    const w = try app.newWindow(.{ .title = "pulse", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Pulse.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.time_driven == .slow);
    try testing.expect(s.tick != 0);
    try testing.expectEqual(@as(c_uint, 0), s.later);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expectEqual(before, p.builds);
}

test "a hidden GIF builds nothing, and what the view itself asked for still comes" {
    const Page = struct {
        gif: []const u8,
        wait: ?f32 = null,
        builds: usize = 0,
        fn view(p: *@This(), c: *ui.Context) void {
            p.builds += 1;
            if (p.wait) |s| c.frameIn(s);
            _ = ui.image(c, .{ .key = "gif", .bytes = p.gif, .box = .{ .w = 4, .h = 4 } });
        }
    };
    const dot: @import("../ui/gif_anim_test.zig").Spec = .{ .w = 1, .h = 1, .px = &.{1}, .delay = 2 };
    const gif = try @import("../ui/gif_anim_test.zig").build(1, 1, 0, &.{ dot, dot });
    defer testing.allocator.free(gif);
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{ .gif = gif };
    const w = try app.newWindow(.{ .title = "gif", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.frame_in != null);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expectEqual(before, p.builds);
    // The display's next beat, when the window shows, draws it.
    try testing.expect(s.tick != 0);
    try testing.expectEqual(@as(c_uint, 0), s.later);

    p.wait = 0.06;
    s.frame();
    const asked = p.builds;
    loop.runFor(0.3);
    const came = p.builds - asked;
    try testing.expect(came >= 1 and came <= 5);
}
