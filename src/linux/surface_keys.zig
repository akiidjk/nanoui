//! Keyboard and input-method handling for a Linux surface (extracted from
//! `surface.zig` to keep both files small and focused).
const std = @import("std");
const Allocator = std.mem.Allocator;
const clip = @import("../ui/clipboard.zig");
const wiping = @import("../ui/wiping.zig").wiping;
const normalizePaste = clip.normalizePaste;
const ime = @import("ime.zig");
const gtk = @import("gtk.zig");
const ui = @import("../ui/ui.zig");
const ctx_mod = @import("../ui/context.zig");
const Surface = @import("surface.zig").Surface;

fn of(data: ?*anyopaque) *Surface {
    return @ptrCast(@alignCast(data));
}

/// GDK key values of the keys that are not text.
fn keyOf(keyval: c_uint) ?ctx_mod.Key {
    return switch (keyval) {
        0xff08 => .backspace,
        0xffff, 0xff9f => .delete,
        0xff63, 0xff9e => .insert,
        0xff51 => .left,
        0xff52 => .up,
        0xff53 => .right,
        0xff54 => .down,
        0xff50 => .home,
        0xff57 => .end,
        0xff0d, 0xff8d => .enter,
        0xff09, 0xfe20 => .tab,
        0xff1b => .escape,
        0xff55 => .page_up,
        0xff56 => .page_down,
        0xffbe...0xffc9 => @fromBackingInt(@intCast(@backingInt(ctx_mod.Key.f1) + (keyval - 0xffbe))),
        else => null,
    };
}

pub fn onKey(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    var keyval: c_uint = 0;
    var state: c_uint = 0;
    _ = gtk.v3.gdk_event_get_keyval(e, &keyval);
    _ = gtk.v3.gdk_event_get_state(e, &state);
    return @intFromBool(keyPress(of(data), keyval, state, e));
}

pub fn onKeyRelease(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    return if (s.ctx.focused_text != null) gtk.v3.gtk_im_context_filter_keypress(s.im, e) else 0;
}

/// In GTK 3 a focused text field offers the key to the IM before shortcuts.
/// Other views get shortcuts and named keys first. In GTK 4 the controller
/// already filtered the key and passes no native event.
pub fn keyPress(s: *Surface, keyval: c_uint, state: c_uint, e: ?*gtk.Event) bool {
    const g = &gtk.api;
    const in = &s.ctx.input;
    in.shift = state & gtk.shift_mask != 0;
    in.cmd = false;
    const ctrl = state & gtk.control_mask != 0;
    const alt = state & gtk.alt_mask != 0;
    in.ctrl = ctrl;
    in.alt = alt;
    const editing = s.ctx.focused_text != null;
    const key = keyOf(keyval);
    if (ime.keyBefore(s, if (editing) e else null, key == .escape)) return true;
    // Key combinations go to the menus' accelerators, then the view.
    const special: ?u21 = if (key) |k| switch (k) {
        .up => ui.Shortcut.up,
        .down => ui.Shortcut.down,
        .left => ui.Shortcut.left,
        .right => ui.Shortcut.right,
        .tab => ui.Shortcut.tab,
        .escape => ui.Shortcut.escape,
        .enter => ui.Shortcut.enter,
        .page_up => ui.Shortcut.page_up,
        .page_down => ui.Shortcut.page_down,
        else => null,
    } else null;
    const cp: u21 = @intCast(g.gdk_keyval_to_unicode(keyval));
    const base: u21 = special orelse if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
    if (base != 0 and (ctrl or alt or (special != null and (base == ui.Shortcut.up or base == ui.Shortcut.down or base == ui.Shortcut.page_up or base == ui.Shortcut.page_down or base == ui.Shortcut.tab or base == ui.Shortcut.escape)))) {
        const sc: ui.Shortcut = .{ .key = base, .ctrl = ctrl, .alt = alt, .shift = in.shift };
        if (s.window.app.accelerator(sc)) return true;
        if (ctrl and s.ctx.focused_text != null and editShortcut(s, base)) return true;
        // Let the view claim a rich paste even when there is a text
        // representation too. Never redirect it to a newly focused field.
        const target = fieldId(s);
        s.ctx.shortcut_taken = false;
        in.shortcut = sc;
        s.frame();
        in.shortcut = null;
        if (s.ctx.shortcut_taken) return true;
        if (ctrl and !alt and base == 'v') return paste(s, target);
    }
    if (key) |k| {
        in.key = k;
        s.frame();
        return true;
    }
    if (ctrl or e == null) return false;
    return ime.keyAfter(s, if (editing) null else e, cp);
}

fn fieldId(s: *const Surface) ?u64 {
    return if (s.ctx.focused_text) |f| f.id else null;
}

/// Text goes into the field `target`. Without any, the view is asked again,
/// about images and files (`Context.pasteImage`), field or not.
fn paste(s: *Surface, target: ?u64) bool {
    if (s.paste_waiter != null or s.in_frame or !std.meta.eql(fieldId(s), target)) return true;
    var live = true;
    s.paste_waiter = &live;
    defer if (live) {
        s.paste_waiter = null;
    };
    const gpa = s.gpa;
    const pasted = @import("desktop.zig").clipboard.readText(gpa) catch return true;
    defer if (pasted) |text| gpa.free(text);
    if (!live or !std.meta.eql(fieldId(s), target)) return true;
    const text: []u8 = pasted orelse &.{};
    if (text.len == 0) {
        var held: Held = .read(gpa, s.ctx.clipboard);
        defer held.deinit(gpa);
        if (!live or !std.meta.eql(fieldId(s), target)) return true;
        s.ctx.clipboard = held.clipboard();
        s.ctx.input.paste_no_text = true;
        s.frame();
        if (live) {
            held.system.image_limit = s.ctx.clipboard.image_limit;
            s.ctx.clipboard = held.system;
        }
        return true;
    }
    if (s.ctx.focus != target orelse return false) return true;
    s.ctx.paste_op = true;
    return sendEdit(s, .{ .insert = normalizePaste(text, s.ctx.focused_multiline) });
}

/// The clipboard's image and files, read before the view is built: GTK runs
/// other events while it waits for their owner, and input that arrives in
/// the middle of a build is lost. The view gets copies.
const Held = struct {
    system: clip.Clipboard,
    files: Allocator.Error!?[][]u8,
    image: Allocator.Error!?[]u8,

    fn read(gpa: Allocator, system: clip.Clipboard) Held {
        return .{ .system = system, .files = system.readFiles(gpa), .image = system.readImage(gpa) };
    }

    fn deinit(h: *Held, gpa: Allocator) void {
        if (h.files catch null) |files| @import("dialog.zig").freePaths(gpa, files);
        if (h.image catch null) |image| wiping(&gpa).free(image);
    }

    fn clipboard(h: *Held) clip.Clipboard {
        return .{ .ctx = h, .write = write, .read_image = readImage, .read_files = readFiles, .image_limit = h.system.image_limit };
    }

    fn from(ctx: ?*anyopaque) *Held {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn write(ctx: ?*anyopaque, text: []const u8) void {
        const system = from(ctx).system;
        system.write(system.ctx, text);
    }

    fn readImage(ctx: ?*anyopaque, gpa: Allocator, max: usize, out: *?[]u8) bool {
        const image = from(ctx).image catch return false;
        const png = image orelse return true;
        if (png.len <= max) out.* = gpa.dupe(u8, png) catch return false;
        return true;
    }

    fn readFiles(ctx: ?*anyopaque, gpa: Allocator, out: *?[][]u8) bool {
        const files = from(ctx).files catch return false;
        var copy: clip.PathList = .{ .gpa = gpa };
        defer copy.deinit();
        for (files orelse return true) |path| copy.add(path) catch return false;
        out.* = copy.take() catch return false;
        return true;
    }
};

/// Ctrl+C, X and A in a text field: copy, cut, select all.
fn editShortcut(s: *Surface, key: u21) bool {
    const op: ctx_mod.TextOp = switch (key) {
        'c' => .{ .command = .copy },
        'x' => .{ .command = .cut },
        'a' => .{ .command = .select_all },
        else => return false,
    };
    return sendEdit(s, op);
}

fn sendEdit(s: *Surface, op: ctx_mod.TextOp) bool {
    var ops = [1]ctx_mod.TextOp{op};
    s.ctx.input.ops = &ops;
    s.frame();
    s.ctx.input.ops = &.{};
    return true;
}

test "Linux keyOf maps Insert and keypad Insert/Delete keysyms" {
    try std.testing.expectEqual(@as(?ctx_mod.Key, .insert), keyOf(0xff63));
    try std.testing.expectEqual(@as(?ctx_mod.Key, .insert), keyOf(0xff9e));
    try std.testing.expectEqual(@as(?ctx_mod.Key, .delete), keyOf(0xffff));
    try std.testing.expectEqual(@as(?ctx_mod.Key, .delete), keyOf(0xff9f));
    try std.testing.expectEqual(@as(?ctx_mod.Key, null), keyOf(0xffb6));
    try std.testing.expectEqual(@as(?ctx_mod.Key, null), keyOf(0xffb7));
}

test "a paste's image is held within the app's limit, and wiped" {
    const Source = struct {
        fn image(_: ?*anyopaque, gpa: Allocator, max: usize, out: *?[]u8) bool {
            if (max >= 9) out.* = gpa.dupe(u8, "png bytes") catch return false;
            return true;
        }
    };
    var watch: @import("../ui/wiping.zig").Watch = .{};
    const gpa = watch.allocator();
    var held: Held = .read(gpa, .{ .read_image = Source.image, .image_limit = 9 });
    var given = held.clipboard();
    const png = (try given.readImage(std.testing.allocator)).?;
    defer std.testing.allocator.free(png);
    try std.testing.expectEqualStrings("png bytes", png);
    // The view may lower it in the paste's own frame.
    given.image_limit = 8;
    try std.testing.expect(try given.readImage(gpa) == null);
    held.deinit(gpa);
    try watch.expectWiped();
    held = .read(gpa, .{ .read_image = Source.image, .image_limit = 8 });
    defer held.deinit(gpa);
    try std.testing.expect(try held.image == null);
}
