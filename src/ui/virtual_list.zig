//! A virtualized list whose rows have any height, such as a chat's timeline.
//! Only the rows in view and a few around them are built; spacers stand for
//! the rest. (`list.zig` is simpler where every row has one height.)
//!
//!     // In the room's state, for as long as the room is kept:
//!     timeline: ui.VirtualList = .{},
//!
//!     var rows = ui.virtualList(c, &room.timeline, .{ .keys = room.keys, .estimate = 56, .follow_end = true });
//!     while (rows.next()) |i| {
//!         if (startsDay(i)) dateDivider(c, i); // a row holds any number of boxes
//!         const body = message(c, i);
//!         rows.hold(body.index); // this stays put if the header over it goes
//!     }
//!     rows.end();
//!     if (!room.timeline.following()) if (ui.button(c, "Jump to latest", .{}).clicked) room.timeline.scrollToEnd(c);
//!
//! **Heights.** A row's height is what layout gave it, kept by key. Rows
//! never built count as `estimate`. A height only ever stands in for a row
//! that is not built: those that are, are measured again every frame, so a
//! height from another width is no more than a better estimate.
//!
//! **Place.** Between frames the list remembers a row (the first in view)
//! and where it was, not an offset. Items put in, removed or resized above it
//! change the offset and move nothing on the screen. `settle` does this
//! after layout and before paint, and where the rows built turn out not to
//! fill the view it has the view built again: corrections land in the same
//! frame. `ui.scrollOffset` and `ui.scrollMax` are in estimated points.
//!
//! **Rows out of the window** are not built: hover and animations end, as for
//! any box that goes. The row with the keyboard focus is the exception. It
//! stays built, wherever it is, until the focus or its item goes. Selected
//! text (`Style.selectable`) with an end in a row that left is neither shown
//! nor copied until that row is back. `Style.settle_y` springs from a place
//! in the content, which estimates move: not for use inside the rows.
const std = @import("std");
const types = @import("types.zig");
const ctx_mod = @import("context.zig");
const none = ctx_mod.none;
const Context = ctx_mod.Context;
const Describe = @import("access.zig").Describe;

pub const Options = struct {
    /// One key per item, first to last: the same item keeps its key as others
    /// come and go. Repeated keys are told apart by their order. Compared with
    /// the last frame's, copied when they differ.
    keys: []const u64,
    /// The height of a row not yet measured.
    estimate: f32,
    width: types.Length = .fill,
    height: types.Length = .fill,
    padding: types.Edges = .{},
    /// Rows built beyond each edge of the view.
    overscan: usize = 4,
    /// Starts at the end and stays there as it grows, until the reader
    /// scrolls up; back at the end, it stays there again.
    follow_end: bool = false,
    /// This many rows at the top (a "Load older" bar) don't hold the
    /// reader's place: items put in below them go above the view.
    lead: usize = 0,
};

const Target = struct {
    row: union(enum) { key: u64, index: usize },
    top: f32,
};

/// A list's state, owned by the app and empty until the list is first built.
/// It may move, also during a frame. `reset` frees it.
pub const VirtualList = struct {
    body: ?*Body = null,
    pending: ?Target = null,

    /// Whether the list is at its end and stays there (`follow_end`).
    pub fn following(l: *const VirtualList) bool {
        return if (l.body) |b| b.following else true;
    }

    /// The index of the row holding the reader's place, the first in view.
    pub fn top(l: *const VirtualList) ?usize {
        const b = l.body orelse return null;
        return if (b.anchor) |a| a.index else null;
    }

    /// Scrolls so the row with `key` starts `down` points below the view's
    /// top, measured or not. A key the list doesn't have moves nothing.
    pub fn scrollToKey(l: *VirtualList, c: *Context, key: u64, down: f32) void {
        l.pending = .{ .row = .{ .key = key }, .top = down };
        c.changed = true;
    }

    pub fn scrollToIndex(l: *VirtualList, c: *Context, index: usize, down: f32) void {
        l.pending = .{ .row = .{ .index = index }, .top = down };
        c.changed = true;
    }

    /// To the end, following it from there.
    pub fn scrollToEnd(l: *VirtualList, c: *Context) void {
        l.pending = null;
        if (l.body) |b| b.following = true;
        c.changed = true;
    }

    /// Frees everything and forgets the scroll offset the context keeps:
    /// for a room left for good, a sign-out, or the owner's `deinit`. The
    /// list is as new. Null once the context itself is gone.
    pub fn reset(l: *VirtualList, c: ?*Context) void {
        const b = l.body orelse {
            l.* = .{};
            return;
        };
        l.* = .{};
        if (c) |x| {
            if (std.mem.indexOfScalar(*Body, x.retain.lists.items, b)) |i| _ = x.retain.lists.swapRemove(i);
            _ = x.scroll.remove(b.id);
            _ = x.scroll_max.remove(b.id);
            _ = x.overscroll.remove(b.id);
            _ = x.scrollbars.remove(b.id);
            _ = x.overlay_bars.remove(b.id);
            if (x.scrollbar_drag) |d| if (d.id == b.id) {
                x.scrollbar_drag = null;
            };
        }
        b.free();
        b.built.deinit(b.gpa);
        b.gpa.destroy(b);
    }
};

const Anchor = struct {
    index: usize,
    /// Where it is, from the view's top: the row, or its held box, which is
    /// `inset` below the row's top.
    y: f32,
    inset: f32 = 0,
    held: bool = false,

    fn top(a: Anchor) f32 {
        return a.y - a.inset;
    }
};

const Built = struct { index: usize, node: u32, hold: u32 = none };

pub const Body = struct {
    gpa: std.mem.Allocator,
    /// The app's keys, and the same made unique.
    keys: []u64 = &.{},
    ids: []u64 = &.{},
    /// By item; NaN: never measured.
    heights: []f32 = &.{},
    estimate: f32 = 0,
    /// The mean of the rows last measured, which guesses how many fill a view.
    mean: f32 = std.math.inf(f32),
    padding: types.Edges = .{},
    follow_end: bool = false,
    lead: usize = 0,
    /// The box, its node in this frame, and its size in the last.
    id: u64 = 0,
    node: u32 = 0,
    size: types.Size = .{},
    /// The last frame with another width than the one before it.
    rewrapped: ?u64 = null,
    following: bool,
    anchor: ?Anchor = null,
    /// The row with the keyboard focus.
    pin: ?usize = null,
    /// The offset the list left: another one is the reader's or the app's.
    placed: f32 = 0,
    /// The window of rows built, and all rows built (the pin too).
    first: usize = 0,
    last: usize = 0,
    built: std.ArrayList(Built) = .empty,

    fn free(b: *Body) void {
        b.gpa.free(b.keys);
        b.gpa.free(b.ids);
        b.gpa.free(b.heights);
    }

    fn height(b: *const Body, i: usize) f32 {
        const h = b.heights[i];
        return if (std.math.isNan(h)) b.estimate else h;
    }

    /// A height to fill the view by: rather too many rows than too few.
    fn fill(b: *const Body, i: usize) f32 {
        const h = b.heights[i];
        return if (std.math.isNan(h)) @max(1, @min(b.estimate, b.mean)) else h;
    }

    // ponytail: a plain sum, run about three times a build: some 12 ns an
    // item a frame, 60 µs at 5,000 and 1.2 ms at 100,000 (where `sync` takes
    // 50 ms and an f32 offset is good to half a point). Past 50,000 or so
    // use a Fenwick tree and offsets of 64 bits.
    fn sum(b: *const Body, from: usize, to: usize) f32 {
        var s: f64 = 0;
        for (from..to) |i| s += b.height(i);
        return @floatCast(s);
    }

    /// Takes the app's keys: heights, the anchor and the pin follow theirs.
    /// On error nothing has changed.
    fn sync(b: *Body, keys: []const u64) !void {
        if (std.mem.eql(u64, b.keys, keys)) return;
        const gpa = b.gpa;
        const Place = struct { index: usize, copies: u64 = 0 };
        var places: std.AutoHashMapUnmanaged(u64, Place) = .empty;
        defer places.deinit(gpa);
        try places.ensureTotalCapacity(gpa, @intCast(keys.len));
        const own = try gpa.dupe(u64, keys);
        errdefer gpa.free(own);
        const ids = try gpa.alloc(u64, keys.len);
        errdefer gpa.free(ids);
        const heights = try gpa.alloc(f32, keys.len);
        @memset(heights, std.math.nan(f32));
        for (keys, ids, 0..) |key, *id, i| {
            id.* = key;
            const g = places.getOrPutAssumeCapacity(key);
            if (g.found_existing) {
                g.value_ptr.copies += 1;
                id.* = types.mixId(key, g.value_ptr.copies);
                places.putAssumeCapacity(id.*, .{ .index = i });
            } else g.value_ptr.* = .{ .index = i };
        }
        for (b.ids, b.heights) |id, h| if (places.get(id)) |p| {
            heights[p.index] = h;
        };
        if (b.pin) |i| b.pin = if (places.get(b.ids[i])) |p| p.index else null;
        if (b.anchor) |a| b.anchor = found: {
            // The anchor's own item, or else the nearest one still there.
            var y = a.top();
            for (a.index..b.ids.len) |i| {
                if (places.get(b.ids[i])) |p| break :found if (i == a.index)
                    .{ .index = p.index, .y = a.y, .inset = a.inset, .held = a.held }
                else
                    .{ .index = p.index, .y = y };
                y += b.height(i);
            }
            y = a.top();
            var i = a.index;
            while (i > 0) {
                i -= 1;
                y -= b.height(i);
                if (places.get(b.ids[i])) |p| break :found .{ .index = p.index, .y = y };
            }
            break :found null;
        };
        b.free();
        b.keys = own;
        b.ids = ids;
        b.heights = heights;
    }

    /// Takes a scroll since the last frame, or `target`, and chooses the rows
    /// to build and the offset they are likely to have.
    fn plan(b: *Body, c: *Context, target: ?Target, overscan: usize) void {
        const n = b.ids.len;
        const view_h = if (b.size.h > 0) b.size.h else c.size.h;
        const offset = c.scroll.get(b.id) orelse b.placed;
        var moved = offset - b.placed;
        if (moved != 0) b.following = offset >= (c.scroll_max.get(b.id) orelse 0) - 1;
        if (target) |t| {
            const index: ?usize = switch (t.row) {
                .key => |k| std.mem.indexOfScalar(u64, b.keys, k),
                .index => |i| if (i < n) i else null,
            };
            if (index) |i| {
                b.anchor = .{ .index = i, .y = t.top };
                b.following = false;
                moved = 0;
            }
        }

        const max = @max(0, b.sum(0, n) + b.padding.vertical() - view_h);
        var pos: f32 = max;
        // The row to fill the view from, up and down, and its top in the view.
        var from: usize = n;
        var y: f32 = view_h - b.padding.bottom;
        if (!b.following) {
            pos = std.math.clamp(offset, 0, max);
            if (b.anchor) |*a| {
                const row_y = b.padding.top + b.sum(0, a.index);
                pos = std.math.clamp(row_y - a.top() + moved, 0, max);
                y = row_y - pos;
                if (moved != 0) a.y = y + a.inset;
                from = a.index;
            }
            if (from == n or y >= view_h or y + b.height(from) <= 0) {
                // No anchor, or it has left the view: the row now at its top.
                from = 0;
                y = b.padding.top - pos;
                while (from + 1 < n and y + b.height(from) <= 0) : (from += 1) y += b.height(from);
                b.anchor = if (n > 0) .{ .index = from, .y = y } else null;
            }
        }
        b.first = from;
        b.last = from;
        var up = y;
        while (b.first > 0 and up > 0) {
            b.first -= 1;
            up -= b.fill(b.first);
        }
        while (b.last < n and y < view_h) : (b.last += 1) y += b.fill(b.last);
        b.first -|= overscan;
        b.last = @min(n, b.last + overscan);
        b.placed = pos;
        c.scroll.put(c.gpa, b.id, pos) catch {};
    }

    /// After layout: takes the heights of the rows built, and moves the rows
    /// to where the reader's place wants them. True when they leave a part of
    /// the view empty, or the app has scrolled meanwhile: build again.
    fn settle(b: *Body, c: *Context) bool {
        const box = c.node(b.node).*;
        // Hidden (a pane slid shut): nothing here is a row's real height.
        if (box.rect.w <= 0 or box.rect.h <= 0) return false;
        if (b.size.w > 0 and b.size.w != box.rect.w) b.rewrapped = c.frame;
        b.size = .{ .w = box.rect.w, .h = box.rect.h };
        var total: f32 = 0;
        for (b.built.items) |r| {
            const h = c.node(r.node).rect.h;
            b.heights[r.index] = h;
            total += h;
        }
        if (total > 0) b.mean = total / @as(f32, @floatFromInt(b.built.items.len));

        const max = c.scroll_max.get(b.id) orelse 0;
        const shown = c.scroll.get(b.id) orelse 0;
        if (c.scroll.contains(b.id) and shown != @min(b.placed, max)) return true;
        b.pin = b.focused(c);
        if (b.built.items.len == 0) {
            b.placed = shown;
            b.following = b.follow_end;
            return false;
        }

        var origin = c.node(box.first_child).rect.y - b.padding.top;
        var want = if (b.following) max else shown;
        if (!b.following) if (b.anchor) |a| for (b.built.items) |r| if (r.index == a.index) {
            const held = a.held and r.hold != none;
            const ref = c.node(if (held) r.hold else r.node).rect.y - origin;
            want = ref - if (held) a.y else a.top();
        };
        const to = std.math.clamp(want, 0, max);
        shift(c, b.node, shown - to);
        origin += shown - to;
        b.placed = to;
        c.scroll.put(c.gpa, b.id, to) catch {};

        var visible: ?Built = null;
        var gap = false;
        for (b.built.items) |r| {
            if (r.index < b.first or r.index >= b.last) continue;
            const rect = c.node(r.node).rect;
            const top = rect.y - origin - to;
            if (r.index == b.first and r.index > 0 and top > 0.5) gap = true;
            if (r.index + 1 == b.last and b.last < b.ids.len and top + rect.h < box.rect.h - 0.5) gap = true;
            if (rect.h > 0 and top + rect.h > 0.01 and (visible == null or (visible.?.index < b.lead and top < box.rect.h))) visible = r;
        }
        if (gap) return true;
        // Stopped by the end, not by new line breaks that another width undoes.
        if (max == 0 or (want > max + 0.5 and b.rewrapped != c.frame)) b.following = true;
        b.following = b.following and b.follow_end;
        if (visible) |r| {
            const held = r.hold != none;
            const row_y = c.node(r.node).rect.y - origin;
            const ref = if (held) c.node(r.hold).rect.y - origin else row_y;
            b.anchor = .{ .index = r.index, .y = ref - to, .inset = ref - row_y, .held = held };
        }
        return false;
    }

    /// The row built that the focused box is in.
    fn focused(b: *const Body, c: *Context) ?usize {
        if (c.focus == 0) return null;
        var i: u32 = for (c.nodes.items, 0..) |n, k| {
            if (n.id == c.focus) break @intCast(k);
        } else return null;
        while (c.node(i).parent != none) : (i = c.node(i).parent) {
            if (c.node(i).parent != b.node) continue;
            for (b.built.items) |r| if (r.node == i) return r.index;
        }
        return null;
    }
};

/// Moves what is inside box `index` down by `dy`; `fixed` boxes don't scroll.
fn shift(c: *Context, index: u32, dy: f32) void {
    if (dy == 0) return;
    var child = c.node(index).first_child;
    while (child != none) : (child = c.node(child).next) {
        if (c.node(child).style.absolute and c.node(child).style.fixed) continue;
        c.node(child).rect.y += dy;
        shift(c, child, dy);
    }
}

/// After a layout, before paint: every list of this build in its place. True
/// when the view has to be built again (`Body.settle`).
pub fn settle(c: *Context) bool {
    var again = false;
    for (c.retain.lists.items) |b| {
        if (b.settle(c)) again = true;
    }
    return again;
}

pub const Rows = struct {
    c: *Context,
    /// The scrolling box: its id and its node.
    id: u64,
    index: u32,
    /// Null when there was no memory: no rows this frame, all of them the next.
    body: ?*Body = null,
    /// The items before this one have their rows or a spacer.
    at: usize = 0,
    in_row: bool = false,

    /// The index of the next item to build, or null when the view is full.
    /// What is built until the next call is its row, a column as wide as the
    /// list: several boxes, one, or none for an item that shows nothing.
    pub fn next(r: *Rows) ?usize {
        r.close();
        const b = r.body orelse return null;
        const i = r.upcoming(b) orelse return null;
        b.built.ensureUnusedCapacity(b.gpa, 1) catch return null;
        r.spacer(b, i);
        // Its key, not its place, is a row's identity: hover, focus, animations.
        r.c.next_key = null;
        r.c.next_key_int = b.ids[i];
        const node = r.c.open(.{ .direction = .column, .width = .fill }, null);
        b.built.appendAssumeCapacity(.{ .index = i, .node = node });
        r.at = i + 1;
        r.in_row = true;
        return i;
    }

    fn upcoming(r: *const Rows, b: *const Body) ?usize {
        if (b.pin) |p| if (p >= r.at and p < b.first) return p;
        const i = @max(r.at, b.first);
        if (i < b.last) return i;
        if (b.pin) |p| if (p >= i) return p;
        return null;
    }

    /// While this row holds the reader's place, box `node` inside it is what
    /// stays put (a message's body, when the header over it may go).
    pub fn hold(r: *Rows, node: u32) void {
        const b = r.body orelse return;
        if (r.in_row) b.built.items[b.built.items.len - 1].hold = node;
    }

    /// `d` with this row's place among all the items, for `ui.access.describe`
    /// on the box of it that a screen reader should read.
    pub fn placed(r: *const Rows, d: Describe) Describe {
        const b = r.body orelse return d;
        var out = d;
        out.position = @intCast(r.at);
        out.set_size = @intCast(b.ids.len);
        return out;
    }

    /// Closes the list, after `next` returned null.
    pub fn end(r: *Rows) void {
        r.close();
        if (r.body) |b| r.spacer(b, b.ids.len);
        r.c.end();
    }

    fn close(r: *Rows) void {
        if (r.in_row) r.c.end();
        r.in_row = false;
    }

    /// The room of the items from `at` to `to`, which are not built.
    fn spacer(r: *Rows, b: *const Body, to: usize) void {
        if (to <= r.at) return;
        r.c.next_key = null;
        r.c.next_key_int = null;
        _ = r.c.leaf(.{ .height = .{ .px = b.sum(r.at, to) } }, .none, null);
        r.at = to;
    }
};

/// Opens the list in a scrolling box of its own (`ui.key` before it names
/// the box); build each row `next` asks for, then `end` it.
pub fn virtualList(c: *Context, l: *VirtualList, opts: Options) Rows {
    c.retain.virtual_list = true;
    const node = c.open(.{
        .direction = .column,
        .width = opts.width,
        .height = opts.height,
        .padding = opts.padding,
        .scroll = true,
    }, null);
    var rows: Rows = .{ .c = c, .id = c.node(node).id, .index = node };
    rows.body = begin(c, l, opts, rows.id, node) catch null;
    // The offset is lost on the empty box, but not the reader's place.
    if (rows.body == null) {
        if (l.body) |b| b.id = 0;
        c.animating = true;
    }
    return rows;
}

fn begin(c: *Context, l: *VirtualList, opts: Options, id: u64, node: u32) !*Body {
    if (l.body == null) {
        const b = try c.gpa.create(Body);
        b.* = .{ .gpa = c.gpa, .following = opts.follow_end };
        l.body = b;
    }
    const b = l.body.?;
    try b.sync(opts.keys);
    try c.retain.lists.append(c.gpa, b);
    if (b.id != id) _ = c.scroll.remove(id);
    b.id = id;
    b.node = node;
    b.estimate = @max(1, opts.estimate);
    b.padding = opts.padding;
    b.follow_end = opts.follow_end;
    b.lead = opts.lead;
    b.built.clearRetainingCapacity();
    b.plan(c, l.pending, opts.overscan);
    l.pending = null;
    return b;
}
