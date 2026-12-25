//! Emoji drawn by DirectWrite and Direct2D: Segoe UI Emoji's colors, which
//! nanoui's TrueType reader can't draw, and what is shaped from several
//! characters (skin tones, joined people, keycaps). Any other character
//! nanoui finds no font for comes here too, as DirectWrite's fallback may
//! have one. What DirectWrite has no glyph for, and everything where color
//! text is missing (before Windows 8.1), stays with nanoui's own outlines, as
//! does what is too large to be kept as pixels.
//! Used from the UI thread only: the factory is a single-threaded one.
//! COM is called by vtable slot, in the order dwrite.h and d2d1.h declare.
const std = @import("std");
const w = @import("win32.zig");
const d3d = @import("d3d.zig");
const glyph_fallback = @import("../ui/glyph_fallback.zig");
const Com = d3d.Com;
const Guid = d3d.Guid;
const Raster = glyph_fallback.Raster;
const enabled = @import("../ui/dwrite.zig").enabled;

const HRESULT = d3d.HRESULT;
/// IDWriteFactory2 (dwrite_2.h) came with Windows 8.1's color fonts.
const iid_write_factory2: Guid = .{ .a = 0x0439fc60, .b = 0xca44, .c = 0x4994, .d = .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec } };
const iid_d2d_factory: Guid = .{ .a = 0x06152247, .b = 0x6f50, .c = 0x465a, .d = .{ 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };

extern "dwrite" fn DWriteCreateFactory(kind: u32, iid: *const Guid, out: *?*Com) callconv(.winapi) HRESULT;
extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?w.HINSTANCE;
extern "gdi32" fn CreateCompatibleDC(dc: ?w.HDC) callconv(.winapi) ?w.HDC;
extern "gdi32" fn DeleteDC(dc: w.HDC) callconv(.winapi) w.BOOL;
extern "gdi32" fn CreateDIBSection(dc: ?w.HDC, info: *const w.BITMAPINFOHEADER, usage: u32, bits: *?[*]u8, section: ?*anyopaque, offset: u32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn SelectObject(dc: w.HDC, obj: *anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn DeleteObject(obj: *anyopaque) callconv(.winapi) w.BOOL;
extern "gdi32" fn GdiFlush() callconv(.winapi) w.BOOL;

const TargetProperties = extern struct {
    kind: u32 = 1, // D2D1_RENDER_TARGET_TYPE_SOFTWARE
    format: u32 = 87, // DXGI_FORMAT_B8G8R8A8_UNORM
    alpha: u32 = 1, // D2D1_ALPHA_MODE_PREMULTIPLIED
    /// A layout's unit is a pixel, whatever the screen's scale.
    dpi_x: f32 = 96,
    dpi_y: f32 = 96,
    usage: u32 = 0,
    min_level: u32 = 0,
};
const Point = extern struct { x: f32, y: f32 };
const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    width_with_trailing: f32,
    height: f32,
    layout_width: f32,
    layout_height: f32,
    bidi_depth: u32,
    lines: u32,
};
const LineMetrics = extern struct { length: u32, trailing: u32, newline: u32, height: f32, baseline: f32, trimmed: w.BOOL };
/// How far the ink reaches out of the layout's box, which here has no size.
pub const Overhang = extern struct { left: f32, top: f32, right: f32, bottom: f32 };
const GlyphRun = extern struct {
    face: ?*Com,
    em_size: f32,
    count: u32,
    indices: [*]const u16,
    advances: ?[*]const f32,
    offsets: ?*const anyopaque,
    sideways: w.BOOL,
    bidi_level: u32,
};

/// One window's; `install` lends it to the window's text by address.
pub const Glyphs = struct {
    tried: bool = false,
    write: ?*Com = null,
    target: ?*Com = null,
    brush: ?*Com = null,

    /// Before the first layout. Nothing is loaded until a character needs it.
    pub fn install(self: *Glyphs, text: *@import("../ui/text_tt.zig").TextSystem) void {
        if (!enabled) return;
        text.fallback_glyphs = .{ .ctx = self, .measure = measure, .box = box, .draw = draw, .premultiplied = true };
        text.db.system_draws_color = true;
    }

    pub fn deinit(self: *Glyphs) void {
        for ([_]?*Com{ self.brush, self.target, self.write }) |object| if (object) |o| o.release();
        self.* = .{};
    }

    /// Whether everything it takes to draw is here; tried once.
    fn ready(self: *Glyphs) bool {
        if (!self.tried) {
            self.open() catch self.deinit();
            self.tried = true;
        }
        return self.brush != null;
    }

    fn open(self: *Glyphs) !void {
        try ok(DWriteCreateFactory(0, &iid_write_factory2, &self.write));
        // Loaded by the first emoji, not by every app that starts; from the
        // system's folder only. It stays: Windows' own text uses it too.
        const lib = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("d2d1.dll"), null, 0x800) orelse return error.Missing;
        const proc = w.GetProcAddress(lib, "D2D1CreateFactory") orelse return error.Missing;
        const create: *const fn (u32, *const Guid, ?*const anyopaque, *?*Com) callconv(.winapi) HRESULT = @ptrCast(@alignCast(proc));
        // The target keeps the factory for as long as it needs it.
        var factory: ?*Com = null;
        defer if (factory) |f| f.release();
        try ok(create(0, &iid_d2d_factory, null, &factory));
        const f = factory orelse return error.Missing;
        // ID2D1Factory::CreateDCRenderTarget
        try ok(f.slot(*const fn (*Com, *const TargetProperties, *?*Com) callconv(.winapi) HRESULT, 16)(f, &.{}, &self.target));
        const t = self.target orelse return error.Missing;
        // SetTextAntialiasMode, grayscale: ClearType needs an opaque background.
        t.slot(*const fn (*Com, u32) callconv(.winapi) void, 34)(t, 2);
        // CreateSolidColorBrush, white: text that isn't an emoji is its coverage.
        try ok(t.slot(*const fn (*Com, *const [4]f32, ?*const anyopaque, *?*Com) callconv(.winapi) HRESULT, 8)(t, &.{ 1, 1, 1, 1 }, null, &self.brush));
    }

    /// `text` on one line at `px` pixels, the caller's to release; null when
    /// no font has all of it.
    fn shape(self: *Glyphs, text: []const u8, px: f32) ?*Com {
        if (!self.ready()) return null;
        var wide: [256]u16 = undefined;
        if (text.len > wide.len) return null; // never more units than bytes
        const units = std.unicode.utf8ToUtf16Le(&wide, text) catch return null;
        const emoji = glyph_fallback.asksForEmoji(text);
        // A selector for text has said all it can by the font and the colors
        // chosen for it: a font without it would show a box.
        var len: u32 = 0;
        for (wide[0..units]) |unit| if (unit != 0xfe0e and (emoji or unit != 0xfe0f)) {
            wide[len] = unit;
            len += 1;
        };
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        // A digit is Segoe UI Emoji's to make a keycap of; with the text
        // selector, a character both have is Segoe UI Symbol's.
        const family: [*:0]const u16 = if (emoji) L("Segoe UI Emoji") else L("Segoe UI Symbol");
        const write = self.write.?;
        var format: ?*Com = null;
        // IDWriteFactory::CreateTextFormat: regular, upright, of normal width.
        ok(write.slot(*const fn (*Com, [*:0]const u16, ?*Com, u32, u32, u32, f32, [*:0]const u16, *?*Com) callconv(.winapi) HRESULT, 15)(write, family, null, 400, 0, 5, px, L(""), &format)) catch return null;
        const f = format orelse return null;
        defer f.release();
        // IDWriteTextFormat::SetWordWrapping, DWRITE_WORD_WRAPPING_NO_WRAP
        ok(f.slot(*const fn (*Com, u32) callconv(.winapi) HRESULT, 5)(f, 1)) catch return null;
        var layout: ?*Com = null;
        // IDWriteFactory::CreateTextLayout
        ok(write.slot(*const fn (*Com, [*]const u16, u32, *Com, f32, f32, *?*Com) callconv(.winapi) HRESULT, 18)(write, &wide, len, f, 0, 0, &layout)) catch return null;
        const l = layout orelse return null;
        var finder: MissingFinder = .{};
        // IDWriteTextLayout::Draw
        const hr = l.slot(*const fn (*Com, ?*anyopaque, *MissingFinder, f32, f32) callconv(.winapi) HRESULT, 58)(l, null, &finder, 0, 0);
        if (hr >= 0 and !finder.missing) return l;
        l.release();
        return null;
    }

    fn measure(ctx: ?*anyopaque, text: []const u8, size: f32) f32 {
        const self: *Glyphs = @ptrCast(@alignCast(ctx.?));
        const l = self.shape(text, size) orelse return 0;
        defer l.release();
        return if (textMetrics(l)) |m| m.width_with_trailing else 0;
    }

    fn box(ctx: ?*anyopaque, text: []const u8, px: f32) ?Raster {
        const self: *Glyphs = @ptrCast(@alignCast(ctx.?));
        const l = self.shape(text, px) orelse return null;
        defer l.release();
        const m = textMetrics(l) orelse return null;
        const line = lineMetrics(l) orelse return null;
        var ink: Overhang = undefined;
        ok(l.slot(*const fn (*Com, *Overhang) callconv(.winapi) HRESULT, 61)(l, &ink)) catch return null;
        // The ink measured is the plain outline's, and a glyph's color layers
        // may reach out of it. ponytail: a guess of how far, some 3 pixels
        // of a 40-pixel emoji; measure the layers if one is ever cut off.
        if (glyph_fallback.asksForEmoji(text)) inline for (.{ "left", "top", "right", "bottom" }) |side| {
            @field(ink, side) += line.height / 16;
        };
        return bounds(m.width_with_trailing, line.height, line.baseline, ink);
    }

    /// The answer is kept, so a failure that may pass (the target is not
    /// drawn with again after one, D2DERR_RECREATE_TARGET) gets a second try
    /// with everything opened anew.
    fn draw(ctx: ?*anyopaque, text: []const u8, px: f32, r: Raster, rgba: []u8) bool {
        const self: *Glyphs = @ptrCast(@alignCast(ctx.?));
        for (0..2) |_| {
            if (!self.ready()) return false;
            if (self.drawOnce(text, px, r, rgba)) return true;
            self.deinit();
        }
        return false;
    }

    fn drawOnce(self: *Glyphs, text: []const u8, px: f32, r: Raster, rgba: []u8) bool {
        const l = self.shape(text, px) orelse return false;
        defer l.release();
        const line = lineMetrics(l) orelse return false;
        const dc = CreateCompatibleDC(null) orelse return false;
        defer _ = DeleteDC(dc);
        const width: i32 = @intCast(r.width);
        const height: i32 = @intCast(r.height);
        var bits: ?[*]u8 = null;
        const bitmap = CreateDIBSection(dc, &.{ .biWidth = width, .biHeight = -height }, 0, &bits, null, 0) orelse return false;
        defer _ = DeleteObject(bitmap);
        const old = SelectObject(dc, bitmap) orelse return false;
        defer _ = SelectObject(dc, old);
        const t = self.target.?;
        // ID2D1DCRenderTarget::BindDC
        ok(t.slot(*const fn (*Com, w.HDC, *const w.RECT) callconv(.winapi) HRESULT, 57)(t, dc, &.{ .left = 0, .top = 0, .right = width, .bottom = height })) catch return false;
        // D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT, unless it is to be text. A
        // glyph without colors is the brush's in either; Wine leaves it out of
        // the first, so what shows nothing is drawn once more without.
        const passes: []const u32 = if (glyph_fallback.asksForEmoji(text)) &.{ 4, 0 } else &.{0};
        for (passes) |options| {
            // BeginDraw, Clear, DrawTextLayout, EndDraw
            t.slot(*const fn (*Com) callconv(.winapi) void, 48)(t);
            t.slot(*const fn (*Com, *const [4]f32) callconv(.winapi) void, 47)(t, &.{ 0, 0, 0, 0 });
            t.slot(*const fn (*Com, Point, *Com, *Com, u32) callconv(.winapi) void, 28)(t, .{ .x = r.left, .y = r.ascent - line.baseline }, l, self.brush.?, options);
            ok(t.slot(*const fn (*Com, ?*u64, ?*u64) callconv(.winapi) HRESULT, 49)(t, null, null)) catch return false;
            _ = GdiFlush();
            toRgba((bits orelse return false)[0..rgba.len], rgba);
            if (!std.mem.allEqual(u8, rgba, 0)) break;
        }
        return true;
    }
};

/// Set by a test: which call from now is to have failed; 0 for none.
pub var fail_in: usize = 0;

fn ok(hr: HRESULT) !void {
    if (hr < 0) return error.Failed;
    if (@import("builtin").is_test and fail_in > 0) {
        fail_in -= 1;
        if (fail_in == 0) return error.Failed;
    }
}

fn textMetrics(l: *Com) ?TextMetrics {
    var m: TextMetrics = undefined;
    ok(l.slot(*const fn (*Com, *TextMetrics) callconv(.winapi) HRESULT, 60)(l, &m)) catch return null;
    return m;
}

/// The only line's; null for several.
fn lineMetrics(l: *Com) ?LineMetrics {
    var m: LineMetrics = undefined;
    var count: u32 = 0;
    ok(l.slot(*const fn (*Com, *LineMetrics, u32, *u32) callconv(.winapi) HRESULT, 59)(l, &m, 1, &count)) catch return null;
    return if (count == 1) m else null;
}

/// The pixels around the line's box and the ink together.
pub fn bounds(width: f32, height: f32, baseline: f32, ink: Overhang) ?Raster {
    const px = struct {
        fn f(v: f32) i32 {
            return std.math.lossyCast(i32, v);
        }
    }.f;
    return glyph_fallback.around(
        px(@floor(@min(0, -ink.left))),
        px(@floor(@min(0, -ink.top) - baseline)),
        px(@ceil(@max(width, ink.right))),
        px(@ceil(@max(height, ink.bottom) - baseline)),
    );
}

/// A DIB's BGRA as RGBA, both premultiplied.
pub fn toRgba(bgra: []const u8, rgba: []u8) void {
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) rgba[i..][0..4].* = .{ bgra[i + 2], bgra[i + 1], bgra[i], bgra[i + 3] };
}

/// An IDWriteTextRenderer that draws nothing: it looks for glyph 0, the box
/// a font shows for a character it lacks. It lives on the stack for one
/// `Draw`, which keeps no reference to it.
const MissingFinder = extern struct {
    vtable: *const Vtable = &.{},
    missing: bool = false,

    const Vtable = extern struct {
        query: *const fn (*MissingFinder, *const Guid, *?*anyopaque) callconv(.winapi) HRESULT = queryInterface,
        add_ref: *const fn (*MissingFinder) callconv(.winapi) u32 = count,
        release: *const fn (*MissingFinder) callconv(.winapi) u32 = count,
        is_pixel_snapping_disabled: *const fn (*MissingFinder, ?*anyopaque, *w.BOOL) callconv(.winapi) HRESULT = isPixelSnappingDisabled,
        get_current_transform: *const fn (*MissingFinder, ?*anyopaque, *[6]f32) callconv(.winapi) HRESULT = getCurrentTransform,
        get_pixels_per_dip: *const fn (*MissingFinder, ?*anyopaque, *f32) callconv(.winapi) HRESULT = getPixelsPerDip,
        draw_glyph_run: *const fn (*MissingFinder, ?*anyopaque, f32, f32, u32, *const GlyphRun, ?*const anyopaque, ?*anyopaque) callconv(.winapi) HRESULT = drawGlyphRun,
        draw_underline: *const fn (*MissingFinder, ?*anyopaque, f32, f32, ?*const anyopaque, ?*anyopaque) callconv(.winapi) HRESULT = drawLine,
        draw_strikethrough: *const fn (*MissingFinder, ?*anyopaque, f32, f32, ?*const anyopaque, ?*anyopaque) callconv(.winapi) HRESULT = drawLine,
        draw_inline_object: *const fn (*MissingFinder, ?*anyopaque, f32, f32, ?*anyopaque, w.BOOL, w.BOOL, ?*anyopaque) callconv(.winapi) HRESULT = drawInlineObject,
    };

    fn queryInterface(self: *MissingFinder, iid: *const Guid, out: *?*anyopaque) callconv(.winapi) HRESULT {
        for ([_]Guid{
            .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } }, // IUnknown
            .{ .a = 0xeaf3a2da, .b = 0xecf4, .c = 0x4d24, .d = .{ 0xb6, 0x44, 0xb3, 0x4f, 0x68, 0x42, 0x02, 0x4b } }, // IDWritePixelSnapping
            .{ .a = 0xef8a8135, .b = 0x5cc6, .c = 0x45fe, .d = .{ 0x88, 0x25, 0xc5, 0xa0, 0x72, 0x4e, 0xb8, 0x19 } }, // IDWriteTextRenderer
        }) |known| if (std.meta.eql(iid.*, known)) {
            out.* = self;
            return 0;
        };
        out.* = null;
        return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
    }
    fn count(_: *MissingFinder) callconv(.winapi) u32 {
        return 1;
    }
    fn isPixelSnappingDisabled(_: *MissingFinder, _: ?*anyopaque, out: *w.BOOL) callconv(.winapi) HRESULT {
        out.* = 1;
        return 0;
    }
    fn getCurrentTransform(_: *MissingFinder, _: ?*anyopaque, out: *[6]f32) callconv(.winapi) HRESULT {
        out.* = .{ 1, 0, 0, 1, 0, 0 };
        return 0;
    }
    fn getPixelsPerDip(_: *MissingFinder, _: ?*anyopaque, out: *f32) callconv(.winapi) HRESULT {
        out.* = 1;
        return 0;
    }
    fn drawGlyphRun(self: *MissingFinder, _: ?*anyopaque, _: f32, _: f32, _: u32, run: *const GlyphRun, _: ?*const anyopaque, _: ?*anyopaque) callconv(.winapi) HRESULT {
        for (run.indices[0..run.count], 0..) |glyph, i| {
            // A selector the font lacks takes no room: nothing shows there.
            if (glyph == 0 and (run.advances == null or run.advances.?[i] != 0)) self.missing = true;
        }
        return 0;
    }
    fn drawLine(_: *MissingFinder, _: ?*anyopaque, _: f32, _: f32, _: ?*const anyopaque, _: ?*anyopaque) callconv(.winapi) HRESULT {
        return 0;
    }
    fn drawInlineObject(_: *MissingFinder, _: ?*anyopaque, _: f32, _: f32, _: ?*anyopaque, _: w.BOOL, _: w.BOOL, _: ?*anyopaque) callconv(.winapi) HRESULT {
        return 0;
    }
};
