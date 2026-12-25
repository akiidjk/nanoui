//! Links within rich text (`ui.richTextInteractive`): where each is on
//! every line it wraps over, the pointer, the keyboard, screen readers and
//! selection, all through the Tester.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const text = @import("text.zig");

const Page = struct {
    str: []const u8,
    spans: []const ui.Span,
    style: ui.TextStyle = .{ .wrap = true },
    selectable: bool = false,
    scroll: bool = false,
    tooltip: ?ui.TooltipOptions = null,
    ring: bool = false,
    hovered: ?usize = null,
    clicked: ?usize = null,
    clicks: u32 = 0,

    fn view(p: *Page, c: *ui.Context) void {
        c.focus_ring = if (p.ring) .{ .color = ring_color } else null;
        const box = ui.div(c).column().sizeFull();
        defer box.end();
        c.node(box.index).style.selectable = p.selectable;
        c.node(box.index).style.scroll = p.scroll;
        const r = ui.richTextInteractive(c, p.str, p.spans, p.style, .{ .tooltip = p.tooltip });
        p.hovered = r.hovered;
        if (r.clicked) |i| {
            p.clicked = i;
            p.clicks += 1;
        }
        if (p.scroll) ui.column(c, .{ .height = .{ .px = 30 } });
        if (p.scroll) ui.end(c);
        if (p.scroll) for (0..20) |_| ui.text(c, "filler", .{});
    }
};

const ring_color: ui.Color = .{ .r = 1, .g = 0, .b = 0 };

fn start(t: *ui.Tester, p: *Page, w: f32) !void {
    try t.init(testing.allocator, .init(p, Page.view), .{ .width = w, .height = 200 });
}

fn span(str: []const u8, part: []const u8, link: ?[]const u8) ui.Span {
    const at = std.mem.indexOf(u8, str, part).?;
    return .{ .start = @intCast(at), .end = @intCast(at + part.len), .link = link };
}

/// Where the pointer finds link `n` (in the order they come), by line.
fn areas(t: *ui.Tester, n: usize, buf: []ui.Rect) []ui.Rect {
    const id = t.ctx.last_focusable_ids.items[n];
    var len: usize = 0;
    for (t.ctx.hits.items) |h| if (h.id == id) {
        buf[len] = h.rect;
        len += 1;
    };
    return buf[0..len];
}

/// The text box, and where bytes [a, b) of line `row` of it are, from the
/// layout alone.
fn expected(t: *ui.Tester, p: *const Page, row: usize, a: usize, b: usize) ui.Rect {
    const n = textNode(t);
    const line = n.content.text.lines[row];
    const lay = text.rich.layout(t.text, p.str[line.start..line.end], p.style, p.spans, line.start);
    const lh = t.text.lineHeight(p.style);
    const x0 = xAt(lay, @max(a, line.start) - line.start);
    const x1 = xAt(lay, @min(b, line.end) - line.start);
    return .{ .x = n.rect.x + x0, .y = n.rect.y + lh * @as(f32, @floatFromInt(row)), .w = x1 - x0, .h = lh };
}

fn textNode(t: *ui.Tester) *const @TypeOf(t.ctx.nodes.items[0]) {
    for (t.ctx.nodes.items) |*n| if (n.content == .text) return n;
    unreachable;
}

fn xAt(lay: text.Layout, at: usize) f32 {
    for (lay.glyphs) |g| if (g.index >= at) return g.x;
    return lay.width;
}

fn expectRect(want: ui.Rect, got: ui.Rect) !void {
    inline for (.{ "x", "y", "w", "h" }) |f| try testing.expectApproxEqAbs(@field(want, f), @field(got, f), 0.01);
}

const wrapped = "before the link that is long enough to wrap over lines and after";

test "a wrapped link has a box on each of its lines, and a click on any is its click" {
    const spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    var p: Page = .{ .str = wrapped, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 130);
    defer t.deinit();
    var buf: [16]ui.Rect = undefined;
    const got = areas(&t, 0, &buf);
    try testing.expect(got.len >= 3);
    var i: usize = 0;
    for (textNode(&t).content.text.lines, 0..) |line, row| {
        if (line.end <= spans[0].start or line.start >= spans[0].end) continue;
        try expectRect(expected(&t, &p, row, spans[0].start, spans[0].end), got[i]);
        i += 1;
    }
    try testing.expectEqual(got.len, i);
    for (got, 1..) |r, clicks| {
        t.click(r.x + r.w / 2, r.y + r.h / 2);
        try testing.expectEqual(0, p.clicked);
        try testing.expectEqual(clicks, p.clicks);
    }
}

test "bold, italic and code before a link move it as they are drawn" {
    const str = "bold slanted code then link";
    var spans = [_]ui.Span{ span(str, "bold", null), span(str, "slanted", null), span(str, "code", null), span(str, "link", "https://a.example") };
    spans[0].weight = .bold;
    spans[1].italic = true;
    spans[2].mono = true;
    var p: Page = .{ .str = str, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    var buf: [2]ui.Rect = undefined;
    const got = areas(&t, 0, &buf);
    try testing.expectEqual(1, got.len);
    try expectRect(expected(&t, &p, 0, spans[3].start, spans[3].end), got[0]);
    t.click(got[0].x + 1, got[0].y + 1);
    try testing.expectEqual(3, p.clicked);
}

test "a link is a link up to its edges, and nowhere else on its lines" {
    const spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    var p: Page = .{ .str = wrapped, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 130);
    defer t.deinit();
    var buf: [16]ui.Rect = undefined;
    const got = areas(&t, 0, &buf);
    const first = got[0];
    const last = got[got.len - 1];
    const Case = struct { x: f32, y: f32, on: bool };
    for ([_]Case{
        .{ .x = first.x + 0.5, .y = first.y + 0.5, .on = true },
        .{ .x = first.x - 0.5, .y = first.y + 0.5, .on = false },
        .{ .x = first.x + first.w - 0.5, .y = first.y + 0.5, .on = true },
        .{ .x = first.x + first.w + 0.5, .y = first.y + 0.5, .on = false },
        .{ .x = first.x + 0.5, .y = first.y - 0.5, .on = false },
        // No gap between two lines of it.
        .{ .x = got[1].x + 0.5, .y = got[1].y + got[1].h - 0.01, .on = true },
        .{ .x = got[2].x + 0.5, .y = got[2].y, .on = true },
        // Within the box around all of it, though not on it.
        .{ .x = last.x + last.w + 1, .y = last.y + 2, .on = false },
        .{ .x = last.x + 1, .y = last.y + last.h + 0.5, .on = false },
    }) |case| {
        t.moveTo(case.x, case.y);
        try testing.expectEqual(if (case.on) @as(?usize, 0) else null, p.hovered);
        try testing.expectEqual(case.on, t.ctx.cursor_hand);
    }
}

test "two links on one line, in text of several bytes a character" {
    const str = "né 中文 → über 👍🏽 straße!";
    const spans = [_]ui.Span{ span(str, "中文", "https://a.example"), span(str, "👍🏽 straße", "https://b.example") };
    var p: Page = .{ .str = str, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    for (spans, 0..) |s, i| {
        var buf: [2]ui.Rect = undefined;
        const got = areas(&t, i, &buf);
        try testing.expectEqual(1, got.len);
        try expectRect(expected(&t, &p, 0, s.start, s.end), got[0]);
        t.click(got[0].x + got[0].w - 1, got[0].y + 3);
        try testing.expectEqual(i, p.clicked);
    }
}

test "spans of one link that touch are one link, and the same link apart is two" {
    const str = "see the docs or the docs";
    var spans = [_]ui.Span{
        .{ .start = 4, .end = 8, .link = "https://a.example" },
        .{ .start = 8, .end = 12, .link = "https://a.example", .weight = .bold },
        .{ .start = 16, .end = 24, .link = "https://a.example" },
    };
    var p: Page = .{ .str = str, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    try testing.expectEqual(2, t.ctx.last_focusable_ids.items.len);
    var buf: [2]ui.Rect = undefined;
    const got = areas(&t, 0, &buf);
    try expectRect(expected(&t, &p, 0, 4, 12), got[0]);
    t.click(got[0].x + got[0].w - 1, got[0].y + 3);
    try testing.expectEqual(0, p.clicked);
    const second = areas(&t, 1, &buf)[0];
    t.click(second.x + 1, second.y + 3);
    try testing.expectEqual(2, p.clicked);
}

test "Tab reaches each link, and Return and Space activate it" {
    const str = "one two";
    const spans = [_]ui.Span{ span(str, "one", "https://a.example"), span(str, "two", "https://b.example") };
    var p: Page = .{ .str = str, .spans = &spans, .ring = true };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    t.key(.tab);
    t.key(.enter);
    try testing.expectEqual(0, p.clicked);
    t.key(.tab);
    // The focus ring is around the link that has the keyboard.
    var buf: [2]ui.Rect = undefined;
    const at = areas(&t, 1, &buf)[0];
    const ring = for (t.instances.items) |i| {
        if (i.border_width > 0 and i.border_color[0] > 0.9 and i.border_color[1] < 0.1) break i;
    } else return error.NoRing;
    try testing.expectApproxEqAbs(at.x, ring.rect[0], 0.01);
    try testing.expectApproxEqAbs(at.w, ring.rect[2], 0.01);
    t.typeText(" ");
    try testing.expectEqual(1, p.clicked);
    try testing.expectEqual(2, p.clicks);
}

test "a screen reader finds each link once, named, and can press it" {
    const url = "https://b.example";
    const str = "read the docs which are long enough or " ++ url;
    const spans = [_]ui.Span{ span(str, "the docs which are long enough", "https://a.example"), span(str, url, url) };
    var p: Page = .{ .str = str, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 150);
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    try testing.expectEqual(3, tree.items.len);
    try testing.expectEqual(.static_text, tree.items[0].role);
    try testing.expectEqualStrings(str, tree.items[0].label);
    for (tree.items[1..], [_][]const u8{ "the docs which are long enough, https://a.example", url }, 0..) |e, label, i| {
        try testing.expectEqual(.link, e.role);
        try testing.expectEqualStrings(label, e.label);
        var buf: [8]ui.Rect = undefined;
        for (areas(&t, i, &buf)) |r| try expectRect(r, r.intersect(e.rect));
        try expectRect(e.rect, t.ctx.rects.get(e.id).?);
        t.ctx.a11yPress(e.id);
        t.frame();
        try testing.expectEqual(i, p.clicked);
    }
}

test "in the frame that resizes the window, a link is already where it wraps to" {
    const spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    var p: Page = .{ .str = wrapped, .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 800);
    defer t.deinit();
    var buf: [16]ui.Rect = undefined;
    try testing.expectEqual(1, areas(&t, 0, &buf).len);
    const frame = t.ctx.frame;
    t.resize(130, 200);
    try testing.expectEqual(frame + 1, t.ctx.frame);
    const got = areas(&t, 0, &buf);
    try testing.expect(got.len >= 3);
    try expectRect(expected(&t, &p, 0, spans[0].start, spans[0].end), got[0]);
    // The very next event finds it there.
    t.ctx.input.mouse = .{ .x = got[2].x + 2, .y = got[2].y + 2 };
    t.ctx.pointerDown();
    t.frame();
    t.ctx.pointerUp();
    t.frame();
    try testing.expectEqual(0, p.clicked);
}

test "in text that selects, a click opens a link and a drag selects across it" {
    const str = "before the link after";
    const spans = [_]ui.Span{span(str, "the link", "https://a.example")};
    var p: Page = .{ .str = str, .spans = &spans, .selectable = true };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    var buf: [2]ui.Rect = undefined;
    const r = areas(&t, 0, &buf)[0];
    const y = r.y + r.h / 2;
    t.moveTo(r.x + 4, y);
    // A hand on it, between frames too; a text cursor beside it.
    try testing.expect(t.ctx.cursor_hand and !t.ctx.cursor_text and !t.ctx.pointerOverText());
    t.down(r.x + 4, y);
    try testing.expect(!t.ctx.cursor_text);
    t.up();
    try testing.expectEqual(1, p.clicks);
    t.moveTo(r.x - 6, y);
    try testing.expect(!t.ctx.cursor_hand and t.ctx.cursor_text and t.ctx.pointerOverText());

    // Across it, from the text before to the text after.
    t.drag(1, y, 390, y);
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectEqualStrings(str, t.clipboard.items);
    // From it, out of it.
    t.drag(r.x + 0.5, y, 390, y);
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectEqualStrings("the link after", t.clipboard.items);
    // From it, still on it.
    t.down(r.x + 0.5, y);
    t.move(r.x + r.w - 0.5, y);
    t.frame();
    try testing.expect(t.ctx.cursor_text);
    t.up();
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectEqualStrings("the link", t.clipboard.items);
    try testing.expectEqual(1, p.clicks);
    // And a click is a click again.
    t.click(r.x + 4, y);
    try testing.expectEqual(2, p.clicks);
}

test "a double click on a link opens it once, and selects the word" {
    const str = "before the link after";
    const spans = [_]ui.Span{span(str, "the link", "https://a.example")};
    var p: Page = .{ .str = str, .spans = &spans, .selectable = true };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    var buf: [2]ui.Rect = undefined;
    const r = areas(&t, 0, &buf)[0];
    t.doubleClick(r.x + 4, r.y + r.h / 2);
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectEqual(1, p.clicks);
    try testing.expectEqualStrings("the", t.clipboard.items);
}

test "a link's tooltip is where it goes, only while the pointer is on it" {
    const spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    var p: Page = .{ .str = wrapped, .spans = &spans, .tooltip = .{ .delay = 0.1 } };
    var t: ui.Tester = undefined;
    try start(&t, &p, 130);
    defer t.deinit();
    var buf: [16]ui.Rect = undefined;
    const got = areas(&t, 0, &buf);
    const last = got[got.len - 1];
    t.moveTo(last.x + 2, last.y + 2);
    t.advance(0.3);
    try testing.expectEqualStrings("https://a.example", t.ctx.tooltip.shown.?.text);
    // In the box around its lines, but not on it.
    t.moveTo(last.x + last.w + 3, last.y + 2);
    t.advance(0.3);
    try testing.expect(t.ctx.tooltip.shown == null);
}

test "a link scrolls with its text, on one line or several" {
    const spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    for ([_]f32{ 800, 130 }) |width| {
        var p: Page = .{ .str = wrapped, .spans = &spans, .scroll = true };
        var t: ui.Tester = undefined;
        try start(&t, &p, width);
        defer t.deinit();
        var before: [16]ui.Rect = undefined;
        var after: [16]ui.Rect = undefined;
        const a = areas(&t, 0, &before);
        t.scroll(60, 100, -10);
        // One line's scene can be shifted; several lines' is built again.
        try testing.expectEqual(width == 800, t.ctx.stats.retained);
        const b = areas(&t, 0, &after);
        try testing.expectEqual(a.len, b.len);
        for (a, b) |old, new| {
            // The box that scrolls cuts the first line.
            const moved: ui.Rect = .{ .x = old.x, .y = old.y - 10, .w = old.w, .h = old.h };
            try expectRect(moved.intersect(.{ .w = width, .h = 200 }), new);
        }
    }
}

test "a link is where its underline is drawn, aligned or cut short" {
    var spans = [_]ui.Span{span(wrapped, "link that is long enough to wrap over lines", "https://a.example")};
    spans[0].underline = true;
    for ([_]ui.TextStyle{
        .{ .wrap = true, .text_align = .center },
        .{ .wrap = true, .text_align = .end },
        .{ .wrap = true, .max_lines = 2 },
        .{ .truncate = .ellipsis },
        .{},
    }) |style| {
        var p: Page = .{ .str = wrapped, .spans = &spans, .style = style };
        var t: ui.Tester = undefined;
        try start(&t, &p, 130);
        defer t.deinit();
        var buf: [16]ui.Rect = undefined;
        var i: usize = 0;
        const got = areas(&t, 0, &buf);
        for (t.instances.items) |inst| if (inst.rect[3] == 1) {
            try expectRect(.{ .x = inst.rect[0], .y = got[i].y, .w = inst.rect[2], .h = got[i].h }, got[i]);
            try testing.expect(got[i].contains(.{ .x = got[i].x, .y = inst.rect[1] }));
            i += 1;
        };
        try testing.expect(i > 0);
        try testing.expectEqual(got.len, i);
    }
}

test "a link whose glyphs are apart on its line, as in mixed directions, has a box for each part" {
    const spans = [_]ui.Span{span("abcd", "bc", "https://a.example")};
    var p: Page = .{ .str = "abcd", .spans = &spans };
    var t: ui.Tester = undefined;
    try start(&t, &p, 400);
    defer t.deinit();
    // Drawn b d c a, ten points each.
    var glyphs: [4]text.Glyph = undefined;
    for (&glyphs, [_]u32{ 1, 3, 2, 0 }, 0..) |*g, at, i| g.* = .{ .font = 0, .glyph = 0, .x = @floatFromInt(i * 10), .y = 0, .index = at };
    t.ctx.next_hits.clearRetainingCapacity();
    const links = textNode(&t).content.text.links;
    @import("rich_links.zig").line(&t.ctx, &t.instances, links, 0, 4, .{ .width = 40, .glyphs = &glyphs }, .{ .x = 100, .y = 50, .w = 40, .h = 20 }, .{ 0, 0, 400, 200 }, 1);
    const got = t.ctx.next_hits.items;
    try testing.expectEqual(2, got.len);
    try expectRect(.{ .x = 100, .y = 50, .w = 10, .h = 20 }, got[0].rect);
    try expectRect(.{ .x = 120, .y = 50, .w = 10, .h = 20 }, got[1].rect);
}

test "a link shapes and wraps as the same text without one" {
    const plain = [_]ui.Span{.{ .start = 2, .end = 9, .weight = .bold }};
    const linked = [_]ui.Span{.{ .start = 2, .end = 9, .weight = .bold, .link = "https://a.example" }};
    var p: Page = .{ .str = wrapped, .spans = &linked };
    var t: ui.Tester = undefined;
    try start(&t, &p, 130);
    defer t.deinit();
    const ts = t.text;
    try testing.expect(!(ui.Span{ .start = 0, .end = 1, .link = "x" }).styled());
    // The same cache entry, not one that only looks alike.
    try testing.expectEqual(text.rich.layout(ts, wrapped, p.style, &plain, 0).glyphs.ptr, text.rich.layout(ts, wrapped, p.style, &linked, 0).glyphs.ptr);
    try testing.expectEqual(ts.wrapAttributed(wrapped, p.style, &plain, 130).ptr, ts.wrapAttributed(wrapped, p.style, &linked, 130).ptr);
}
