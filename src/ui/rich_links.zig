//! Links within rich text. Each is a box of its own under the text's box,
//! for the focus, screen readers and its id; paint gives it its place, as
//! it draws the lines the link is on, so the pointer finds it exactly where
//! this frame shows it, on every line it wraps over.
const std = @import("std");
const types = @import("types.zig");
const gpu = @import("gpu.zig");
const text = @import("text.zig");
const access = @import("access.zig");
const tooltip = @import("tooltip.zig");
const widgets = @import("widgets.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

/// Bytes [start, end) of a text, and the index of the link's box.
pub const Link = struct { start: u32, end: u32, node: u32 };

pub const Options = struct {
    /// Shows where the link goes while the pointer rests on it.
    tooltip: ?tooltip.Options = null,
};

/// Indexes into the spans given. Spans of the same link that touch are one
/// link, named by the first.
pub const Result = struct {
    hovered: ?usize = null,
    clicked: ?usize = null,
};

/// `ui.richText` whose spans with a `link` can be clicked, reached with Tab
/// and activated with Return or Space (`Context.focus_ring` shows which has
/// the keyboard). In a `selectable` box a drag selects across them.
pub fn richTextInteractive(c: *Context, str: []const u8, spans: []const types.Span, style: types.TextStyle, opts: Options) Result {
    const index = widgets.richTextNode(c, str, spans, style);
    var result: Result = .{};
    var links: std.ArrayList(Link) = .empty;
    c.stack.append(c.gpa, index) catch @panic("OOM");
    defer c.end();
    var next: usize = 0;
    while (next < spans.len) {
        const first = next;
        next += 1;
        const target = spans[first].link orelse continue;
        while (next < spans.len and spans[next].start == spans[next - 1].end) : (next += 1) {
            if (!std.mem.eql(u8, spans[next].link orelse break, target)) break;
        }
        const from = @min(spans[first].start, str.len);
        const to = @min(spans[next - 1].end, str.len);
        if (from >= to) continue;
        const box = c.leaf(.{ .absolute = true }, .none, null);
        links.append(c.alloc(), .{ .start = @intCast(from), .end = @intCast(to), .node = box }) catch @panic("OOM");
        const it = c.interact(box, .{ .focusable = true });
        const label = str[from..to];
        access.describe(c, box, .{ .role = .link, .label = if (std.mem.eql(u8, label, target)) label else c.print("{s}, {s}", .{ label, target }) });
        if (it.hovered) {
            result.hovered = first;
            if (opts.tooltip) |o| tooltip.tooltip(c, box, target, o);
        }
        // The second click of a double click selects its word.
        if (it.clicked and !it.double_clicked) result.clicked = first;
    }
    c.node(index).content.text.links = links.items;
    return result;
}

/// The text box that link `index` is in; null if that box is not a link.
pub fn textOf(c: *Context, index: u32) ?u32 {
    if (index >= c.nodes.items.len) return null;
    const parent = c.node(index).parent;
    return if (parent != ctx_mod.none and c.node(parent).content == .text) parent else null;
}

/// Called by paint for each line `[start, end)` of a text with links, laid
/// out as `lay` in `at` (its x and y, and the line's height), and showing
/// within `clip`: gives each link its place there, and draws its focus.
pub fn line(c: *Context, out: *std.ArrayList(gpu.Instance), links: []const Link, start: usize, end: usize, lay: text.Layout, at: types.Rect, clip: [4]f32, opacity: f32) void {
    for (links) |link| {
        if (link.end <= start or link.start >= end) continue;
        // Its glyphs side by side: more than one run where the line's
        // directions mix.
        var from: ?f32 = null;
        for (lay.glyphs) |g| {
            const on = start + g.index >= link.start and start + g.index < link.end;
            if (on and from == null) from = g.x;
            if (!on) if (from) |x| {
                place(c, out, link.node, .{ .x = at.x + x, .y = at.y, .w = g.x - x, .h = at.h }, clip, opacity);
                from = null;
            };
        }
        if (from) |x| place(c, out, link.node, .{ .x = at.x + x, .y = at.y, .w = lay.width - x, .h = at.h }, clip, opacity);
    }
}

fn place(c: *Context, out: *std.ArrayList(gpu.Instance), index: u32, r: types.Rect, clip: [4]f32, opacity: f32) void {
    if (r.w <= 0) return;
    const n = c.node(index);
    const shown = r.intersect(.{ .x = clip[0], .y = clip[1], .w = clip[2] - clip[0], .h = clip[3] - clip[1] });
    c.addHit(n.id, index, shown, false);
    const had = n.rect;
    n.rect = r;
    if (had.w > 0) {
        const x = @min(had.x, r.x);
        const y = @min(had.y, r.y);
        n.rect = .{ .x = x, .y = y, .w = @max(had.x + had.w, r.x + r.w) - x, .h = @max(had.y + had.h, r.y + r.h) - y };
        // A shifted scene gives every hit its box's whole rectangle
        // (`retain.shift`), which is wrong for this one: build it again.
        c.retain.virtual_list = true;
    }
    c.rects.put(c.gpa, n.id, n.rect) catch {};
    if (n.style.border) |color| out.append(c.gpa, .{
        .rect = .{ r.x, r.y, r.w, r.h },
        .color = gpu.color4(types.Color.transparent),
        .border_color = gpu.color4(color.alpha(opacity)),
        .border_width = n.style.border_width,
        .radius = 3,
        .clip = clip,
    }) catch {};
}
