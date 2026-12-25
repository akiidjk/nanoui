//! GIF to pixels, where nanoui decodes images itself (Linux, Windows, Android,
//! and `-Dportable`): the first frame of a GIF87a or GIF89a, composited on
//! transparent at its offset in the logical screen. Global and local palettes,
//! interlacing and the transparency index are honored; the background color is
//! not (browsers ignore it too). Later frames are `gif_anim.zig`'s, which reads
//! them with what is here, on every platform. Out: premultiplied BGRA, as the
//! renderers draw.
//!
//! Bytes come from arbitrary web servers. The dictionary and its stack have
//! fixed sizes, every code is checked before use and decoding ends when the
//! frame is full, or has had more codes than its pixels can need, so a file
//! can't make this run past its data or the frame. A frame cut short or gone bad
//! keeps the rows that were read. A first frame larger than the logical screen grows the picture, as browsers do.
const std = @import("std");

pub const Decoded = struct {
    width: u32,
    height: u32,
    /// Premultiplied BGRA, `width * 4` bytes a row.
    bgra: []u8,

    pub fn deinit(d: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(d.bgra);
    }
};

pub const Size = struct { width: u32, height: u32 };

pub const Error = error{ NotGif, Corrupt, TooLarge, OutOfMemory };

/// Larger images are refused rather than decoded (64 megapixels).
const max_pixels = 64 * 1024 * 1024;

const max_codes = 4096;

/// Whether `bytes` start with a GIF signature and version.
pub fn matches(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a");
}

/// The picture's size, read from the headers without touching any pixels.
/// Null if the headers are cut short before any size is known.
pub fn size(bytes: []const u8) ?Size {
    const screen = readScreen(bytes) orelse return null;
    const frame = nextFrame(bytes, screen, screen.next) catch return if (screen.width > 0 and screen.height > 0) .{ .width = screen.width, .height = screen.height } else null;
    const s = canvas(screen, frame);
    return if (s.width > 0 and s.height > 0) s else null;
}

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (!matches(bytes)) return error.NotGif;
    const screen = readScreen(bytes) orelse return error.Corrupt;
    const frame = try nextFrame(bytes, screen, screen.next);
    const c = canvas(screen, frame);
    if (c.width == 0 or c.height == 0) return error.Corrupt;
    if (@as(u64, c.width) * c.height > max_pixels) return error.TooLarge;
    if (!codeSizeOk(bytes[frame.data])) return error.Corrupt;

    const out = try gpa.alloc(u8, @as(usize, c.width) * c.height * 4);
    errdefer gpa.free(out);
    @memset(out, 0);
    var painter: Painter = .{ .bytes = bytes, .frame = frame, .out = out, .canvas = c };
    _ = drawFrame(bytes, frame, &painter);
    return .{ .width = c.width, .height = c.height, .bgra = out };
}

pub const Screen = struct {
    width: u32,
    height: u32,
    /// Where the global palette starts and how many colors it has.
    palette_at: usize,
    colors: u32,
    /// Where the blocks after the header start.
    next: usize,
};

fn le16(b: []const u8) u32 {
    return std.mem.readInt(u16, b[0..2], .little);
}

pub fn readScreen(bytes: []const u8) ?Screen {
    if (!matches(bytes) or bytes.len < 13) return null;
    const flags = bytes[10];
    const colors: u32 = if (flags & 0x80 != 0) @as(u32, 2) << @intCast(flags & 7) else 0;
    return .{
        .width = le16(bytes[6..]),
        .height = le16(bytes[8..]),
        .palette_at = 13,
        .colors = colors,
        .next = 13 + @as(usize, colors) * 3,
    };
}

/// What becomes of a frame's box before the next one is drawn.
pub const Disposal = enum { keep, background, previous };

pub const Frame = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    interlaced: bool,
    transparent: ?u8,
    disposal: Disposal,
    /// Hundredths of a second it is shown for, as the file says.
    delay: u32,
    /// The loop count, if it was read on the way here: 0 is forever.
    loops: ?u16,
    palette_at: usize,
    colors: u32,
    /// The byte holding the LZW minimum code size.
    data: usize,
};

pub fn canvas(screen: Screen, frame: Frame) Size {
    return .{
        .width = @max(screen.width, frame.x + frame.width),
        .height = @max(screen.height, frame.y + frame.height),
    };
}

/// Walks past extensions from the block at `start` to an image's descriptor.
pub fn nextFrame(bytes: []const u8, screen: Screen, start: usize) error{Corrupt}!Frame {
    var at = @max(start, screen.next);
    var transparent: ?u8 = null;
    var disposal: Disposal = .keep;
    var delay: u32 = 0;
    var loops: ?u16 = null;
    while (true) {
        if (at >= bytes.len) return error.Corrupt;
        const kind = bytes[at];
        at += 1;
        switch (kind) {
            0x21 => {
                if (at >= bytes.len) return error.Corrupt;
                const label = bytes[at];
                at += 1;
                // A graphic control extension: its size, flags, a 2-byte delay, the index.
                if (label == 0xF9 and at + 5 <= bytes.len and bytes[at] == 4) {
                    transparent = if (bytes[at + 1] & 1 != 0) bytes[at + 4] else null;
                    delay = le16(bytes[at + 2 ..]);
                    disposal = switch (bytes[at + 1] >> 2 & 7) {
                        2 => .background,
                        // Some encoders wrote 4 for it: browsers take both.
                        3, 4 => .previous,
                        else => .keep,
                    };
                }
                // The loop count: the application's name, then 1 and the count.
                if (label == 0xFF and at + 16 <= bytes.len and bytes[at] == 11 and bytes[at + 12] >= 3 and bytes[at + 13] == 1) {
                    const name = bytes[at + 1 ..][0..11];
                    if (std.mem.eql(u8, name, "NETSCAPE2.0") or std.mem.eql(u8, name, "ANIMEXTS1.0")) loops = @intCast(le16(bytes[at + 14 ..]));
                }
                at = try skipBlocks(bytes, at);
            },
            0x2C => {
                if (at + 9 > bytes.len) return error.Corrupt;
                const d = bytes[at..][0..9];
                const flags = d[8];
                const colors: u32 = if (flags & 0x80 != 0) @as(u32, 2) << @intCast(flags & 7) else 0;
                const table = at + 9;
                const data = table + @as(usize, colors) * 3;
                if (data >= bytes.len) return error.Corrupt;
                const local = colors != 0;
                return .{
                    .x = le16(d[0..]),
                    .y = le16(d[2..]),
                    .width = le16(d[4..]),
                    .height = le16(d[6..]),
                    .interlaced = flags & 0x40 != 0,
                    .transparent = transparent,
                    .disposal = disposal,
                    .delay = delay,
                    .loops = loops,
                    .palette_at = if (local) table else screen.palette_at,
                    .colors = if (local) colors else screen.colors,
                    .data = data,
                };
            },
            else => return error.Corrupt, // The trailer, or not a GIF block: no frame here.
        }
    }
}

/// Past a chain of length-prefixed blocks and the empty block that ends it.
pub fn skipBlocks(bytes: []const u8, start: usize) error{Corrupt}!usize {
    var at = start;
    while (true) {
        if (at >= bytes.len) return error.Corrupt;
        const n = bytes[at];
        at += 1 + @as(usize, n);
        if (n == 0) return at;
    }
}

/// LSB-first codes out of a chain of sub-blocks; null when the chain ends.
const CodeReader = struct {
    bytes: []const u8,
    at: usize,
    left: u32 = 0,
    bits: u32 = 0,
    count: u5 = 0,
    ended: bool = false,
    /// It ended where the file does, not at the empty block.
    cut: bool = false,

    fn byte(r: *CodeReader) ?u8 {
        if (r.ended) return null;
        if (r.left == 0) {
            if (r.at >= r.bytes.len) return r.cutShort();
            r.left = r.bytes[r.at];
            r.at += 1;
            if (r.left == 0) return r.end();
        }
        if (r.at >= r.bytes.len) return r.cutShort();
        r.left -= 1;
        r.at += 1;
        return r.bytes[r.at - 1];
    }

    fn cutShort(r: *CodeReader) ?u8 {
        r.cut = true;
        return r.end();
    }

    fn end(r: *CodeReader) ?u8 {
        r.ended = true;
        return null;
    }

    fn code(r: *CodeReader, width: u4) ?u32 {
        while (r.count < width) {
            const b = r.byte() orelse return null;
            r.bits |= @as(u32, b) << r.count;
            r.count += 8;
        }
        const value = r.bits & ((@as(u32, 1) << width) - 1);
        r.bits >>= width;
        r.count -= width;
        return value;
    }
};

/// Where the next pixel of a frame goes, row by row and pass by pass.
pub const Painter = struct {
    bytes: []const u8,
    frame: Frame,
    out: []u8,
    /// The size of `out`: what a frame has beyond it is left out.
    canvas: Size,
    x: u32 = 0,
    y: u32 = 0,
    pass: u2 = 0,
    full: bool = false,

    /// Writes one palette index; sets `full` after the frame's last pixel.
    /// An index with no color, as well as the transparent one, leaves the
    /// canvas clear.
    pub fn put(p: *Painter, index: u8) void {
        if (p.full) return;
        const f = p.frame;
        const x = f.x + p.x;
        const y = f.y + p.y;
        if (index < f.colors and f.transparent != index and x < p.canvas.width and y < p.canvas.height) {
            const rgb = p.bytes[f.palette_at + @as(usize, index) * 3 ..][0..3];
            const o = (@as(usize, y) * p.canvas.width + x) * 4;
            const px = p.out[o..][0..4];
            px[0] = rgb[2];
            px[1] = rgb[1];
            px[2] = rgb[0];
            px[3] = 255;
        }
        p.x += 1;
        if (p.x == f.width) {
            p.x = 0;
            p.nextRow();
        }
    }

    fn nextRow(p: *Painter) void {
        const h = p.frame.height;
        if (!p.frame.interlaced) {
            p.y += 1;
            if (p.y >= h) p.full = true;
            return;
        }
        const steps = [4]u32{ 8, 8, 4, 2 };
        const starts = [4]u32{ 4, 2, 1, 0 };
        p.y += steps[p.pass];
        while (p.y >= h) {
            if (p.pass == 3) {
                p.full = true;
                return;
            }
            p.y = starts[p.pass];
            p.pass += 1;
        }
    }
};

fn codeSizeOk(min_size: u8) bool {
    return min_size >= 1 and min_size <= 8;
}

/// Decodes the frame's LZW data into `sink` (its `put`, until its `full`) until
/// the frame is full or the data ends or goes bad, whichever is first. False if
/// it went bad or the file ended in it; a frame its encoder ended early is good.
pub fn drawFrame(bytes: []const u8, f: Frame, sink: anytype) bool {
    const min_size = bytes[f.data];
    if (!codeSizeOk(min_size)) return false;
    if (f.width == 0 or f.height == 0) return true;
    const clear: u32 = @as(u32, 1) << @intCast(min_size);
    const eoi = clear + 1;

    var prefix: [max_codes]u16 = undefined;
    var suffix: [max_codes]u8 = undefined;
    var stack: [max_codes + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &stack);

    var reader: CodeReader = .{ .bytes = bytes, .at = f.data + 1 };
    var avail = clear + 2;
    var width: u4 = @intCast(min_size + 1);
    var old: ?u32 = null;
    var first: u8 = 0;

    // A pixel a code at worst, and a clear before each: a stream of nothing but
    // clears would otherwise keep this busy for as long as the file is.
    var codes = @as(u64, f.width) * f.height * 2 + 64;

    while (!sink.full) {
        codes -= 1;
        if (codes == 0) return false;
        const in = reader.code(width) orelse return !reader.cut;
        if (in == clear) {
            avail = clear + 2;
            width = @intCast(min_size + 1);
            old = null;
            continue;
        }
        if (in == eoi) return true;
        const prev = old orelse {
            if (in >= clear) return false;
            first = @intCast(in);
            sink.put(first);
            old = in;
            continue;
        };
        if (in > avail) return false;
        var depth: usize = 0;
        var c = in;
        if (c == avail) {
            // The one code the decoder hasn't made yet: the previous string plus its own start.
            stack[depth] = first;
            depth += 1;
            c = prev;
        }
        while (c >= clear) {
            stack[depth] = suffix[c];
            depth += 1;
            c = prefix[c];
        }
        first = @intCast(c);
        stack[depth] = first;
        depth += 1;
        if (avail < max_codes) {
            prefix[avail] = @intCast(prev);
            suffix[avail] = first;
            avail += 1;
            if (avail == @as(u32, 1) << width and width < 12) width += 1;
        }
        old = in;
        while (depth > 0) {
            depth -= 1;
            sink.put(stack[depth]);
        }
    }
    return true;
}

test {
    _ = @import("gif_decode_test.zig");
}
