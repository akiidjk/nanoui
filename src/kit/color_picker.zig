//! Choosing a color: a field for saturation and brightness, a slider for the
//! hue, a field for the hex form, and swatches of the caller and of what was
//! chosen last. The app keeps the state, as with `Toaster`:
//!
//!     picker: kit.ColorPicker = .{}, // and `picker.deinit()`
//!     if (s.picker.view(c, &s.color, .{ .swatches = &mine })) save();
//!
//! Arrow keys move the focused field or slider by a hundredth, with Shift by
//! a tenth. A screen reader finds the saturation, the brightness and the hue
//! as three sliders.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const gpu = @import("../ui/gpu.zig");
const Color = ui.Color;

/// Hue, saturation and value (brightness), each from 0 to 1.
pub const Hsv = struct {
    h: f32 = 0,
    s: f32 = 0,
    v: f32 = 0,

    pub fn color(self: Hsv) Color {
        const pure = [3]f32{ 5, 3, 1 };
        var out: [3]f32 = undefined;
        for (&out, pure) |*to, n| {
            const k = @mod(n + self.h * 6, 6);
            to.* = self.v - self.v * self.s * std.math.clamp(@min(k, 4 - k), 0, 1);
        }
        return .{ .r = out[0], .g = out[1], .b = out[2] };
    }

    pub fn of(c: Color) Hsv {
        const v = @max(c.r, c.g, c.b);
        const range = v - @min(c.r, c.g, c.b);
        if (range <= 0) return .{ .v = v };
        const h = if (v == c.r) (c.g - c.b) / range else if (v == c.g) (c.b - c.r) / range + 2 else (c.r - c.g) / range + 4;
        return .{ .h = @mod(h, 6) / 6, .s = range / v, .v = v };
    }
};

pub fn toHex(color: Color) u24 {
    var value: u24 = 0;
    for ([_]f32{ color.r, color.g, color.b }) |part| value = value << 8 | @as(u24, @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255)));
    return value;
}

/// `#rgb` or `#rrggbb`, with or without the `#`.
pub fn parseHex(typed: []const u8) ?u24 {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    const digits = if (std.mem.startsWith(u8, trimmed, "#")) trimmed[1..] else trimmed;
    if (digits.len != 3 and digits.len != 6) return null;
    var value: u24 = 0;
    for (digits) |char| {
        const digit = std.fmt.charToDigit(char, 16) catch return null;
        value = value << 4 | digit;
        if (digits.len == 3) value = value << 4 | digit;
    }
    return value;
}

pub const Swatch = struct {
    color: u24,
    /// What a screen reader calls it; the hex form if empty.
    label: []const u8 = "",
};

/// The texts, for an app in another language.
pub const Labels = struct {
    saturation: []const u8 = "Saturation",
    brightness: []const u8 = "Brightness",
    hue: []const u8 = "Hue",
    hex: []const u8 = "Hex color",
    invalid: []const u8 = "Write it like #2F6 or #2F6FED.",
    swatches: []const u8 = "Colors",
    recent: []const u8 = "Recent",
};

pub const Options = struct {
    width: f32 = 232,
    /// The height of the field for saturation and brightness.
    height: f32 = 132,
    swatches: []const Swatch = &.{},
    labels: Labels = .{},
};

const knob: f32 = 16;
const max_recent = 8;

pub const ColorPicker = struct {
    /// Kept apart from the color, as black has no hue and gray no saturation.
    hsv: Hsv = .{},
    text: ui.TextBuffer = .{},
    /// The color that `text` was written for.
    written: ?u24 = null,
    typing: bool = false,
    invalid: bool = false,
    dragging: bool = false,
    recent: [max_recent]u24 = undefined,
    recent_len: usize = 0,

    pub fn deinit(p: *ColorPicker) void {
        p.text.deinit();
        p.* = .{};
    }

    /// Draws the picker for `color`; true when it changed it.
    pub fn view(p: *ColorPicker, c: *ui.Context, color: *Color, opts: Options) bool {
        const before = toHex(color.*);
        // Another one than this picker chose.
        if (toHex(p.hsv.color()) != before) {
            p.hsv = keep(p.hsv, color.*);
            p.typing = false;
        }
        const box = ui.div(c).column().w(opts.width).gap(10);
        defer box.end();
        const plane = p.viewPlane(c, opts);
        const hue = p.viewHue(c, opts);
        var now = toHex(p.hsv.color());
        // A drag is one choice, however many colors it went through.
        const dragging = plane or hue;
        if (p.dragging and !dragging) p.remember(now);
        p.dragging = dragging;

        if (p.viewHex(c, now, opts)) |typed| now = typed;
        if (pick(c, opts.labels.swatches, "swatch", opts.swatches, now)) |chosen| now = chosen;
        if (p.recent_len > 0) {
            ui.text(c, opts.labels.recent, .{ .size = kit.Size.xs.text(), .color = kit.tokens(c).muted });
            var shown: [max_recent]Swatch = undefined;
            for (p.recent[0..p.recent_len], shown[0..p.recent_len]) |value, *swatch| swatch.* = .{ .color = value };
            if (pick(c, opts.labels.recent, "recent", shown[0..p.recent_len], now)) |chosen| now = chosen;
        }
        if (now == before) return false;
        color.* = .hex(now);
        c.changed = true;
        return true;
    }

    fn remember(p: *ColorPicker, value: u24) void {
        const kept = p.recent[0..p.recent_len];
        const at = std.mem.indexOfScalar(u24, kept, value) orelse at: {
            p.recent_len = @min(p.recent_len + 1, max_recent);
            break :at p.recent_len - 1;
        };
        std.mem.copyBackwards(u24, p.recent[1 .. at + 1], p.recent[0..at]);
        p.recent[0] = value;
    }

    /// True while the pointer drags in it.
    fn viewPlane(p: *ColorPicker, c: *ui.Context, opts: Options) bool {
        ui.key(c, "plane");
        const box = ui.div(c).wFull().h(opts.height).control();
        defer box.end();
        const it = c.interact(box.index, .{ .focusable = true });
        c.adjustable(box.index, .{ .label = opts.labels.saturation, .value = percent(c, p.hsv.s) });
        const step = arrows(c, it);
        p.hsv.s = std.math.clamp(p.hsv.s + step.x + tenths(it.a11y_step), 0, 1);
        p.hsv.v = std.math.clamp(p.hsv.v + step.y, 0, 1);
        const place = pointer(c, it);
        if (place) |at| {
            p.hsv.s = at.x;
            p.hsv.v = 1 - at.y;
        }
        const r = it.rect orelse ui.Rect{ .w = opts.width, .h = opts.height };
        {
            const inner = ui.div(c).sizeFull().rounded(8).clip();
            defer inner.end();
            // The brightness has no box of its own to be found by.
            c.adjustable(inner.index, .{ .label = opts.labels.brightness, .value = percent(c, p.hsv.v) });
            if (c.input.a11y_step) |asked| if (asked.id == inner.id()) {
                p.hsv.v = std.math.clamp(p.hsv.v + tenths(asked.dir), 0, 1);
                c.changed = true;
            };
            columns(c, opts.height, Hsv{ .h = p.hsv.h, .s = 1, .v = 1 }, .plane);
        }
        marker(c, .{ .x = p.hsv.s * r.w, .y = (1 - p.hsv.v) * r.h }, r, p.hsv.color());
        ring(c, it, 8);
        return place != null;
    }

    fn viewHue(p: *ColorPicker, c: *ui.Context, opts: Options) bool {
        ui.key(c, "hue");
        const box = ui.div(c).wFull().h(knob).control();
        defer box.end();
        const it = c.interact(box.index, .{ .focusable = true });
        c.adjustable(box.index, .{ .label = opts.labels.hue, .value = c.print("{d:.0}°", .{p.hsv.h * 360}) });
        const step = arrows(c, it);
        // Just short of the end, which would be red again and jump to the start.
        p.hsv.h = std.math.clamp(p.hsv.h + step.x + step.y + tenths(it.a11y_step), 0, 0.999);
        const place = pointer(c, it);
        if (place) |at| p.hsv.h = @min(at.x, 0.999);
        const r = it.rect orelse ui.Rect{ .w = opts.width, .h = knob };
        {
            const inner = ui.div(c).sizeFull().rounded(knob / 2).clip();
            defer inner.end();
            columns(c, knob, .{}, .hue);
        }
        marker(c, .{ .x = p.hsv.h * r.w, .y = r.h / 2 }, r, (Hsv{ .h = p.hsv.h, .s = 1, .v = 1 }).color());
        ring(c, it, knob / 2);
        return place != null;
    }

    fn viewHex(p: *ColorPicker, c: *ui.Context, now: u24, opts: Options) ?u24 {
        const t = kit.tokens(c);
        // What is typed stays as it is until the field is left.
        if (p.written != now and !p.typing) {
            p.text.set(c.print("#{X:0>6}", .{now}));
            p.written = now;
            p.invalid = false;
        }
        var chosen: ?u24 = null;
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        {
            defer row.end();
            ui.div(c).size(30, 30).rounded(6).bg(.hex(now)).border(t.border).end();
            ui.key(c, "hex");
            const field = ui.textField(c, &p.text, .{ .label = opts.labels.hex, .placeholder = "#RRGGBB", .width = .fill, .size = kit.Size.sm.text(), .mono = true, .filter = hexOnly });
            if (field.changed) {
                p.invalid = false;
                chosen = parseHex(p.text.text());
                if (chosen) |value| p.hsv = keep(p.hsv, .hex(value));
            }
            if (field.submitted) p.invalid = parseHex(p.text.text()) == null;
            if ((p.typing and !field.focused) or field.submitted) if (parseHex(p.text.text())) |value| p.remember(value);
            if (p.typing and !field.focused) {
                // Written anew in the next frame, which drops what was no color.
                p.written = null;
                c.changed = true;
            }
            p.typing = field.focused;
        }
        if (p.invalid) ui.text(c, opts.labels.invalid, .{ .size = kit.Size.xs.text(), .color = t.danger, .wrap = true });
        return chosen;
    }
};

/// `color` with the hue and the saturation of `old` where it has none.
fn keep(old: Hsv, color: Color) Hsv {
    const next = Hsv.of(color);
    return .{ .h = if (next.s == 0) old.h else next.h, .s = if (next.v == 0) old.s else next.s, .v = next.v };
}

fn hexOnly(char: u21) ?u21 {
    return switch (char) {
        '#', '0'...'9', 'a'...'f', 'A'...'F' => char,
        else => null,
    };
}

fn percent(c: *ui.Context, value: f32) []const u8 {
    return c.print("{d:.0}%", .{value * 100});
}

fn tenths(steps: i8) f32 {
    return @as(f32, @floatFromInt(steps)) / 10;
}

/// Where in the box the pointer drags, from 0 to 1 in both directions.
fn pointer(c: *ui.Context, it: ui.Interaction) ?ui.Point {
    if (!it.pressed) return null;
    const r = it.rect orelse return null;
    return .{
        .x = std.math.clamp((c.input.mouse.x - r.x) / @max(1, r.w), 0, 1),
        .y = std.math.clamp((c.input.mouse.y - r.y) / @max(1, r.h), 0, 1),
    };
}

fn arrows(c: *ui.Context, it: ui.Interaction) ui.Point {
    var by: ui.Point = .{};
    if (it.a11y_step != 0) c.changed = true;
    if (!it.focused) return by;
    for ([_]bool{ false, true }) |shift| {
        const amount: f32 = if (shift) 0.1 else 0.01;
        if (c.shortcut(.{ .key = ui.Shortcut.left, .shift = shift })) by.x -= amount;
        if (c.shortcut(.{ .key = ui.Shortcut.right, .shift = shift })) by.x += amount;
        if (c.shortcut(.{ .key = ui.Shortcut.up, .shift = shift })) by.y += amount;
        if (c.shortcut(.{ .key = ui.Shortcut.down, .shift = shift })) by.y -= amount;
    }
    return by;
}

/// Boxes only fade downwards, so what changes sideways is drawn in columns.
fn columns(c: *ui.Context, height: f32, pure: Hsv, kind: enum { plane, hue }) void {
    const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = height } });
    const count = @ceil(cv.size.w / 2);
    if (count < 1) return;
    const w = cv.size.w / count;
    for (0..@intFromFloat(count)) |i| {
        const x = @as(f32, @floatFromInt(i)) * w;
        const t = (x + w / 2) / cv.size.w;
        const top: Color = switch (kind) {
            .plane => (Hsv{ .h = pure.h, .s = t, .v = 1 }).color(),
            .hue => (Hsv{ .h = t, .s = 1, .v = 1 }).color(),
        };
        cv.shapes.append(c.alloc(), .{
            // Under the next one, so that no seam shows.
            .rect = .{ x, 0, w + 1, height },
            .color = gpu.color4(top),
            .uv = if (kind == .plane) gpu.gradientUv(false, .black) else .{ 0, 0, 0, 0 },
        }) catch return;
    }
}

fn marker(c: *ui.Context, at: ui.Point, r: ui.Rect, color: Color) void {
    const x = std.math.clamp(at.x - knob / 2, 0, @max(0, r.w - knob));
    const y = std.math.clamp(at.y - knob / 2, 0, @max(0, r.h - knob));
    ui.div(c).absolute().offset(x, y).size(knob, knob).roundedFull().bg(color).border(.white).borderW(2).shadow(.{ .color = Color.black.alpha(0.6), .blur = 3, .y = 0 }).end();
}

/// The focus ring just outside a box whose children cover its border.
fn ring(c: *ui.Context, it: ui.Interaction, radius: f32) void {
    if (!it.focus_visible) return;
    const look = c.focus_ring orelse return;
    const r = it.rect orelse return;
    const out = look.width + 1;
    ui.div(c).absolute().offset(-out, -out).size(r.w + 2 * out, r.h + 2 * out).rounded(radius + out).border(look.color).borderW(look.width).end();
}

fn pick(c: *ui.Context, label: []const u8, comptime key: []const u8, swatches: []const Swatch, now: u24) ?u24 {
    if (swatches.len == 0) return null;
    const t = kit.tokens(c);
    var chosen: ?u24 = null;
    ui.key(c, key);
    const row = ui.div(c).row().wFull().wrapRows(6).gap(6);
    defer row.end();
    c.addA11y(row.index, .group, label, "", false, true);
    for (swatches, 0..) |swatch, i| {
        ui.key(c, c.print(key ++ "-{d}", .{i}));
        const on = swatch.color == now;
        const color: Color = .hex(swatch.color);
        const dot = ui.div(c).size(24, 24).roundedFull().center().bg(color).border(t.border).control();
        defer dot.end();
        const it = c.interact(dot.index, .{ .focusable = true });
        c.addA11y(dot.index, .button, if (swatch.label.len > 0) swatch.label else c.print("#{X:0>6}", .{swatch.color}), "", on, true);
        if (on) ui.div(c).size(8, 8).roundedFull().bg(if (color.contrast(.white) >= color.contrast(.black)) .white else .black).end();
        if (it.clicked) chosen = swatch.color;
    }
    return chosen;
}
