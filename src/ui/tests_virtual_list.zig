//! `ui.virtualList`: only a window of rows is built, and what the reader is
//! looking at stays put, in the same frame, whatever changes around it.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const start: u64 = 1_000_000;
const words = "some words that wrap differently at every width, over one line or over many, " ++
    "as the messages of a chat do when its window is made narrow or wide again, and again";

/// A chat's timeline: item `k` is `heights(k)` tall unless `special` says otherwise.
const Chat = struct {
    keys: std.ArrayList(u64) = .empty,
    list: ui.VirtualList = .{},
    follow: bool = true,
    lead: usize = 0,
    estimate: f32 = 50,
    special: u64 = 0,
    special_h: f32 = 0,
    /// Every row's height, or 0 for heights that differ.
    even: f32 = 0,
    /// A header over the body of this row, whose body is held.
    headed: u64 = 0,
    header_h: f32 = 0,
    words: bool = false,
    buttons: bool = false,
    pane_h: ?f32 = null,
    clicked: u64 = 0,
    shown: bool = true,
    id: u64 = 0,
    built: usize = 0,
    jump_bar: bool = false,

    fn init(n: usize) !Chat {
        var p: Chat = .{};
        try p.append(n);
        return p;
    }

    fn deinit(p: *Chat) void {
        p.list.reset(null);
        p.keys.deinit(testing.allocator);
    }

    fn append(p: *Chat, n: usize) !void {
        const next = if (p.keys.items.len == 0) start else p.keys.items[p.keys.items.len - 1] + 1;
        for (0..n) |i| try p.keys.append(testing.allocator, next + i);
    }

    fn prepend(p: *Chat, n: usize) !void {
        const first = p.keys.items[p.lead];
        for (0..n) |i| try p.keys.insert(testing.allocator, p.lead, first - 1 - i);
    }

    fn height(p: *const Chat, k: u64) f32 {
        if (k == p.special) return p.special_h;
        return if (p.even > 0) p.even else 20 + @as(f32, @floatFromInt(k * 7919 % 90));
    }

    fn view(p: *Chat, c: *ui.Context) void {
        if (!p.shown) return;
        ui.column(c, .{ .width = .fill, .height = if (p.pane_h) |h| .{ .px = h } else .fill });
        defer ui.end(c);
        ui.key(c, "timeline");
        var rows = ui.virtualList(c, &p.list, .{ .keys = p.keys.items, .estimate = p.estimate, .follow_end = p.follow, .lead = p.lead });
        p.id = rows.id;
        p.built = 0;
        while (rows.next()) |i| {
            p.built += 1;
            const k = p.keys.items[i];
            if (k == p.headed and p.header_h > 0) ui.div(c).wFull().h(p.header_h).end();
            if (p.words) {
                ui.text(c, c.print("row {d} {s}", .{ k, words[0 .. 40 + k % 120] }), .{ .wrap = true });
                continue;
            }
            const box = ui.div(c).column().wFull().h(p.height(k));
            if (k == p.headed) rows.hold(box.index);
            ui.access.describe(c, box.index, rows.placed(.{ .role = .row, .label = c.print("row {d}", .{k}) }));
            if (p.buttons) {
                if (ui.button(c, c.print("b{d}", .{k}), .{ .focusable = true }).clicked) p.clicked = k;
            } else ui.text(c, c.print("t{d}", .{k}), .{});
            box.end();
        }
        rows.end();
        if (p.jump_bar and !p.list.following()) {
            if (ui.button(c, "Jump", .{}).clicked) p.list.scrollToEnd(c);
        }
    }
};

const opts: ui.TesterOptions = .{ .width = 300, .height = 400, .scale = 1 };

fn open(t: *ui.Tester, p: *Chat) !void {
    try t.init(testing.allocator, .init(p, Chat.view), opts);
}

/// The window y of row `k`'s text.
fn yOf(t: *ui.Tester, k: u64) !f32 {
    var buf: [32]u8 = undefined;
    const r = t.findText(try std.fmt.bufPrint(&buf, "t{d}", .{k})) orelse return error.RowNotBuilt;
    return r.y;
}

/// The rows of the box fill its view: no gap at either edge.
fn expectCovered(t: *ui.Tester, p: *Chat) !void {
    const c = &t.ctx;
    const box = for (c.nodes.items) |n| {
        if (n.id == p.id) break n;
    } else return error.NoBox;
    var top: f32 = std.math.inf(f32);
    var bottom: f32 = -std.math.inf(f32);
    var child = box.first_child;
    while (child != std.math.maxInt(u32)) : (child = c.node(child).next) {
        const n = c.node(child);
        if (n.first_child == std.math.maxInt(u32)) continue; // a spacer
        top = @min(top, n.rect.y);
        bottom = @max(bottom, n.rect.y + n.rect.h);
    }
    try testing.expect(top <= box.rect.y + 0.5);
    try testing.expect(bottom >= box.rect.y + box.rect.h - 0.5);
}

/// A row now in the middle of the view.
fn middle(t: *ui.Tester, p: *Chat) !u64 {
    for (p.keys.items) |k| {
        const y = yOf(t, k) catch continue;
        if (y > 120 and y < 280) return k;
    }
    return error.NothingInView;
}

test "virtual list: 5,000 items build a screenful, at the end, in the first frame" {
    var p: Chat = try .init(5000);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    const last = p.keys.items[4999];
    try testing.expectApproxEqAbs(400 - p.height(last), try yOf(&t, last), 0.01);
    try expectCovered(&t, &p);
    var most: usize = t.ctx.nodes.items.len;
    for (0..200) |_| {
        t.scroll(100, 100, 170);
        try expectCovered(&t, &p);
        most = @max(most, t.ctx.nodes.items.len);
    }
    try testing.expect(most < 110);
    try testing.expect(p.built < 40);
}

test "virtual list: following keeps the end in the frame an item arrives, and stops when scrolled up" {
    var p: Chat = try .init(300);
    defer p.deinit();
    p.jump_bar = true;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    try testing.expect(p.list.following());
    try p.append(3);
    t.frame();
    var last = p.keys.items[p.keys.items.len - 1];
    try testing.expectApproxEqAbs(400 - p.height(last), try yOf(&t, last), 0.01);
    // The last row grows (a picture came): still the end.
    p.special = last;
    p.special_h = 333;
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 400 - 333), try yOf(&t, last), 0.01);
    p.special = 0;
    t.frame();

    t.scroll(100, 100, 250);
    try testing.expect(!p.list.following());
    const k = try middle(&t, &p);
    const y = try yOf(&t, k);
    try p.append(5);
    t.frame();
    try testing.expectApproxEqAbs(y, try yOf(&t, k), 0.01);
    try t.clickText("Jump");
    t.frame();
    try testing.expect(p.list.following());
    last = p.keys.items[p.keys.items.len - 1];
    try testing.expectApproxEqAbs(400 - p.height(last), try yOf(&t, last), 0.01);
    // Scrolled back down by hand, it follows again.
    t.scroll(100, 100, 100);
    try testing.expect(!p.list.following());
    t.scroll(100, 100, -200); // the Jump bar takes some of the view
    try testing.expect(p.list.following());
}

test "virtual list: older items go in above without moving a pixel" {
    var p: Chat = try .init(200);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 900);
    for (0..5) |_| {
        const k = try middle(&t, &p);
        const y = try yOf(&t, k);
        try p.prepend(100);
        t.frame();
        try testing.expectApproxEqAbs(y, try yOf(&t, k), 0.01);
        // Each step up is the wheel's, whatever the new rows measure.
        t.scroll(100, 100, 60);
        try testing.expectApproxEqAbs(y + 60, try yOf(&t, k), 0.01);
        try expectCovered(&t, &p);
    }
}

test "virtual list: at the very top, a lead row stands still and the oldest item holds" {
    var p: Chat = try .init(60);
    defer p.deinit();
    try p.keys.insert(testing.allocator, 0, 7);
    p.lead = 1;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 1e6);
    try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, 7), 0.01);
    const oldest = p.keys.items[1];
    const y = try yOf(&t, oldest);
    try p.prepend(50);
    t.frame();
    try testing.expectApproxEqAbs(y, try yOf(&t, oldest), 0.01);
}

test "virtual list: a held body stays put while its row loses the header over it" {
    var p: Chat = try .init(100);
    defer p.deinit();
    p.headed = start;
    p.header_h = 34;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 1e6);
    const y = try yOf(&t, start);
    try testing.expectApproxEqAbs(@as(f32, 34), y, 0.01);
    try p.prepend(30);
    p.header_h = 0;
    t.frame();
    try testing.expectApproxEqAbs(y, try yOf(&t, start), 0.01);
}

test "virtual list: a row above the view changes height without a jump" {
    var p: Chat = try .init(300);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 1500);
    const top = p.list.top().?;
    const k = try middle(&t, &p);
    const y = try yOf(&t, k);
    // Built in the overscan, just above the view.
    p.special = p.keys.items[top - 1];
    for ([_]f32{ 700, 3, 90 }) |h| {
        p.special_h = h;
        t.frame();
        try testing.expectApproxEqAbs(y, try yOf(&t, k), 0.01);
        try expectCovered(&t, &p);
    }
}

test "virtual list: a new width keeps the row being read, and measures again" {
    var p: Chat = try .init(2000);
    defer p.deinit();
    p.words = true;
    p.estimate = 30;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 5000);
    for ([_]f32{ 180, 700, 300 }) |w| {
        const key = p.keys.items[p.list.top().?];
        const y = rowY(&t, key).?;
        t.size.w = w;
        t.frame();
        try testing.expectApproxEqAbs(y, rowY(&t, key).?, 0.02);
        try expectCovered(&t, &p);
        try testing.expect(!p.list.following());
    }
    // At the end, a new width keeps the end.
    p.list.scrollToEnd(&t.ctx);
    t.frame();
    t.size.w = 200;
    t.frame();
    try testing.expect(p.list.following() and ui.scrollAtEnd(&t.ctx, p.id));
    try expectCovered(&t, &p);
}

test "virtual list: a wider window that brings the end into view doesn't follow it" {
    var p: Chat = try .init(300);
    defer p.deinit();
    p.words = true;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.size.w = 120;
    t.frame();
    t.scroll(100, 100, 60);
    try testing.expect(!p.list.following());
    t.size.w = 900;
    t.frame();
    try testing.expect(!p.list.following());
    try expectCovered(&t, &p);
    // Narrow again, the row that was at the top is.
    const key = p.keys.items[p.list.top().?];
    const y = rowY(&t, key).?;
    t.size.w = 120;
    t.frame();
    try testing.expectApproxEqAbs(y, rowY(&t, key).?, 0.02);
}

/// The window y of the text of row `k` in a list of `words`.
fn rowY(t: *ui.Tester, k: u64) ?f32 {
    var buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "row {d} ", .{k}) catch unreachable;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |x| if (std.mem.startsWith(u8, x.str, want)) return n.rect.y,
        else => {},
    };
    return null;
}

test "virtual list: scrolls to a row never measured, by key and by index, in one frame" {
    var p: Chat = try .init(5000);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    for ([_]f32{ 50, 5, 400 }) |estimate| {
        p.estimate = estimate;
        p.list.scrollToKey(&t.ctx, start + 1234, 60);
        t.frame();
        try testing.expectApproxEqAbs(@as(f32, 60), try yOf(&t, start + 1234), 0.01);
        try testing.expect(!p.list.following());
        try expectCovered(&t, &p);
        p.list.scrollToIndex(&t.ctx, 4000, 0);
        t.frame();
        try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, start + 4000), 0.01);
        try expectCovered(&t, &p);
        p.list.reset(&t.ctx);
    }
    // Close to an end it stops there; a key that is gone moves nothing.
    p.list.scrollToKey(&t.ctx, start, 60);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, start), 0.01);
    p.list.scrollToKey(&t.ctx, 42, 60);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, start), 0.01);
    p.list.scrollToKey(&t.ctx, start + 4999, 0);
    t.frame();
    try testing.expectApproxEqAbs(400 - p.height(start + 4999), try yOf(&t, start + 4999), 0.01);
}

test "virtual list: a room opens at a row asked for before its first frame" {
    var p: Chat = try .init(5000);
    defer p.deinit();
    p.shown = false;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    p.shown = true;
    p.list.scrollToKey(&t.ctx, start + 2500, 100);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 100), try yOf(&t, start + 2500), 0.01);
}

test "virtual list: the app's own scroll calls and the scrollbar move it" {
    var p: Chat = try .init(1000);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    ui.setScrollOffset(&t.ctx, p.id, .y, 0);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, start), 0.01);
    ui.scrollToEnd(&t.ctx, p.id);
    t.frame();
    try testing.expect(p.list.following());
    // The thumb dragged up: the bar's length refines as rows are measured.
    const before = ui.scrollMax(&t.ctx, p.id);
    const g = t.ctx.scrollbars.get(p.id).?;
    t.drag(g.track_x + 5, g.thumb_y + 5, g.track_x + 5, 200);
    t.frame();
    try testing.expect(!p.list.following());
    try expectCovered(&t, &p);
    const top = p.list.top().?;
    try testing.expect(top > 350 and top < 650);
    try testing.expect(ui.scrollMax(&t.ctx, p.id) != before);
}

test "virtual list: empty, one item, and items taller than the view" {
    var p: Chat = .{};
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), p.built);
    try testing.expect(p.list.following());
    t.scroll(100, 100, 50);
    try p.append(1);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 0), try yOf(&t, start), 0.01);
    try testing.expect(p.list.following());

    p.even = 1500;
    try p.append(9);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 400 - 1500), try yOf(&t, start + 9), 0.01);
    t.scroll(100, 100, 700);
    try testing.expectApproxEqAbs(@as(f32, 400 - 800), try yOf(&t, start + 9), 0.01);
    try p.prepend(20);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 400 - 800), try yOf(&t, start + 9), 0.01);
    try expectCovered(&t, &p);
}

test "virtual list: removing rows, the one being read too, moves nothing below" {
    var p: Chat = try .init(300);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 3000);
    const k = try middle(&t, &p);
    const y = try yOf(&t, k);
    const top = p.list.top().?;
    for (0..3) |_| _ = p.keys.orderedRemove(top - 1);
    t.frame();
    try testing.expectApproxEqAbs(y, try yOf(&t, k), 0.01);
    // Everything after what is left in view goes: the view is at the end.
    p.keys.shrinkRetainingCapacity(20);
    t.frame();
    try expectCovered(&t, &p);
    try testing.expect(p.list.following());
    p.keys.clearRetainingCapacity();
    t.frame();
    try testing.expectEqual(@as(usize, 0), p.built);
}

test "virtual list: rows with the same key stay apart" {
    var p: Chat = try .init(100);
    defer p.deinit();
    @memset(p.keys.items[40..], start + 40);
    p.even = 33;
    p.estimate = 33;
    p.buttons = true;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    try testing.expectEqual(@as(f32, 100 * 33 - 400), ui.scrollMax(&t.ctx, p.id));
    var ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer ids.deinit(testing.allocator);
    for (t.ctx.nodes.items) |n| {
        const g = try ids.getOrPut(testing.allocator, n.id);
        try testing.expect(!g.found_existing);
    }
}

test "virtual list: a focused row out of the window is kept, and nothing else is" {
    var p: Chat = try .init(1000);
    defer p.deinit();
    p.buttons = true;
    p.even = 60;
    p.estimate = 60;
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    const k = start + 997;
    try t.clickText("b1000997");
    const focus = t.ctx.focus;
    try testing.expect(focus != 0);
    const nodes = t.ctx.nodes.items.len;
    t.scroll(100, 100, 20_000);
    t.frame();
    try testing.expectEqual(focus, t.ctx.focus);
    try testing.expect(t.ctx.nodes.items.len < nodes + 30);
    // The keyboard still reaches it, and its place in the content is right.
    p.clicked = 0;
    t.key(.enter);
    try testing.expectEqual(k, p.clicked);
    try testing.expectEqual(@as(f32, 1000 * 60 - 400), ui.scrollMax(&t.ctx, p.id));
    t.scroll(100, 100, -20_000);
    try testing.expectEqual(focus, t.ctx.focus);
    // With its item gone, so is the focus.
    t.scroll(100, 100, 20_000);
    _ = p.keys.orderedRemove(997);
    t.frame();
    try testing.expectEqual(@as(u64, 0), t.ctx.focus);
}

test "virtual list: rows say their place among all, not among those built" {
    var p: Chat = try .init(5000);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    const last = els.items[els.items.len - 1];
    try testing.expectEqualStrings("row 1004999", last.label);
    try testing.expectEqual(@as(u32, 5000), last.position);
    try testing.expectEqual(@as(u32, 5000), last.set_size);
}

test "virtual list: a reset leaves nothing of the room behind" {
    var p: Chat = try .init(500);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 3000);
    p.shown = false;
    t.frame();
    // Away and back, the place is kept.
    p.shown = true;
    t.frame();
    try testing.expect(!p.list.following());
    p.shown = false;
    t.frame();
    p.list.reset(&t.ctx);
    const c = &t.ctx;
    try testing.expect(p.list.body == null and p.list.pending == null);
    try testing.expect(!c.scroll.contains(p.id) and !c.scroll_max.contains(p.id) and !c.overscroll.contains(p.id) and !c.scrollbars.contains(p.id));
    try testing.expectEqual(@as(usize, 0), c.retain.lists.items.len);
    p.shown = true;
    t.frame();
    try testing.expect(p.list.following() and ui.scrollAtEnd(c, p.id));
}

test "virtual list: out of memory skips a frame's rows and loses no place" {
    var p: Chat = try .init(400);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 2000);
    const k = try middle(&t, &p);
    const y = try yOf(&t, k);
    // Every allocation the list makes for new keys, failed in turn.
    for (0..8) |n| {
        try p.append(1);
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = n });
        p.list.body.?.gpa = failing.allocator();
        t.frame();
        p.list.body.?.gpa = testing.allocator;
        t.frame();
        try testing.expectApproxEqAbs(y, try yOf(&t, k), 0.01);
    }
}

test "virtual list: whatever changes in a frame, what is read stays and the view is full" {
    var p: Chat = try .init(400);
    defer p.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &p);
    defer t.deinit();
    t.scroll(100, 100, 6000);
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..400) |_| {
        if (p.list.following() or p.list.top().? < 20) {
            p.list.scrollToIndex(&t.ctx, p.keys.items.len / 2, 30);
            t.frame();
        }
        const top = p.list.top().?;
        const k = p.keys.items[top + 1];
        const y = try yOf(&t, k);
        var by: f32 = 0;
        switch (r.uintLessThan(u8, 6)) {
            0 => try p.prepend(r.uintLessThan(usize, 60)),
            1 => try p.append(r.uintLessThan(usize, 60)),
            2 => _ = p.keys.orderedRemove(top - 1 - r.uintLessThan(usize, 10)),
            3 => {
                p.special = p.keys.items[top - 1 - r.uintLessThan(usize, 10)];
                p.special_h = @floatFromInt(r.uintLessThan(u32, 900));
            },
            4 => p.pane_h = @floatFromInt(250 + r.uintLessThan(u32, 150)),
            else => by = @floatFromInt(r.intRangeAtMost(i32, -60, 60)),
        }
        if (by == 0) t.frame() else t.scroll(100, 100, by);
        if (p.list.following()) continue;
        try testing.expectApproxEqAbs(y + by, try yOf(&t, k), 0.05);
        try expectCovered(&t, &p);
        try testing.expect(t.ctx.nodes.items.len < 200);
    }
}
