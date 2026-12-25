//! `gif_decode.zig` against real encoders' files, hand-built ones and damage.
const std = @import("std");
const gif = @import("gif_decode.zig");
const decode = gif.decode;
const matches = gif.matches;
const size = gif.size;
const Decoded = gif.Decoded;
const Size = gif.Size;
const max_codes = 4096;
const testing = std.testing;

/// A byte stream under construction, with a real LZW encoder's code widths:
/// it sends literals only, growing its width exactly as the decoder must.
pub const TestGif = struct {
    list: std.ArrayList(u8) = .empty,

    pub fn deinit(g: *TestGif) void {
        g.list.deinit(testing.allocator);
    }

    pub fn add(g: *TestGif, b: []const u8) !void {
        try g.list.appendSlice(testing.allocator, b);
    }

    pub fn lzw(g: *TestGif, min_size: u8, pixels: []const u8) !void {
        const gpa = testing.allocator;
        try g.list.append(gpa, min_size);
        var packed_bytes: std.ArrayList(u8) = .empty;
        defer packed_bytes.deinit(gpa);
        const clear: u32 = @as(u32, 1) << @intCast(min_size);
        var width: u5 = @intCast(min_size + 1);
        var avail: u32 = clear + 2;
        var bits: u64 = clear;
        var count: u6 = width;
        var started = false;
        for (pixels) |p| {
            if (started and avail < max_codes) {
                avail += 1;
            }
            bits |= @as(u64, p) << count;
            count += width;
            if (started and avail == @as(u32, 1) << width and width < 12) width += 1;
            started = true;
            while (count >= 8) {
                try packed_bytes.append(gpa, @truncate(bits));
                bits >>= 8;
                count -= 8;
            }
        }
        bits |= @as(u64, clear + 1) << count;
        count += width;
        while (count > 0) {
            try packed_bytes.append(gpa, @truncate(bits));
            bits >>= 8;
            count -|= 8;
        }
        var rest = packed_bytes.items;
        while (rest.len > 0) {
            const n = @min(rest.len, 255);
            try g.list.append(gpa, @intCast(n));
            try g.add(rest[0..n]);
            rest = rest[n..];
        }
        try g.list.append(gpa, 0);
        try g.list.append(gpa, 0x3B);
    }
};

fn expectPixel(d: Decoded, x: u32, y: u32, bgra: [4]u8) !void {
    try testing.expectEqualSlices(u8, &bgra, d.bgra[(@as(usize, y) * d.width + x) * 4 ..][0..4]);
}

/// The worked example of the format's usual explanation, a real encoder's bytes.
pub const sample = [_]u8{
    'G',  'I',  'F',  '8',  '9',  'a',  10,   0,    10,   0,    0x91, 0,    0,
    0xFF, 0xFF, 0xFF, 0xFF, 0,    0,    0,    0,    0xFF, 0,    0,    0,    0x21,
    0xF9, 4,    0,    0,    0,    0,    0,    0x2C, 0,    0,    0,    0,    10,
    0,    10,   0,    0,    2,    22,   0x8C, 0x2D, 0x99, 0x87, 0x2A, 0x1C, 0xDC,
    0x33, 0xA0, 0x02, 0x75, 0xEC, 0x95, 0xFA, 0xA8, 0xDE, 0x60, 0x8C, 0x04, 0x91,
    0x4C, 0x01, 0,    0x3B,
};

test "a real encoder's GIF, palette and LZW and its clear and end codes" {
    const gpa = testing.allocator;
    try testing.expect(matches(&sample));
    try testing.expect(!matches("GIF88a"));
    const s = size(&sample).?;
    try testing.expectEqual(@as(u32, 10), s.width);
    const d = try decode(gpa, &sample);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u32, 10), d.width);
    try testing.expectEqual(@as(u32, 10), d.height);
    const rows = [10]*const [10]u8{
        "1111122222", "1111122222", "1111122222", "1110000222", "1110000222",
        "2220000111", "2220000111", "2222211111", "2222211111", "2222211111",
    };
    const colors = [3][4]u8{ .{ 255, 255, 255, 255 }, .{ 0, 0, 255, 255 }, .{ 255, 0, 0, 255 } };
    for (rows, 0..) |row, y| for (row, 0..) |ch, x| try expectPixel(d, @intCast(x), @intCast(y), colors[ch - '0']);
}

pub fn header(g: *TestGif, w: u8, h: u8, palette: []const u8, table_bits: u8) !void {
    try g.add("GIF89a");
    try g.add(&.{ w, 0, h, 0, 0x80 | table_bits, 0, 0 });
    try g.add(palette);
}

test "a frame at an offset, its transparency index, and an interlaced frame's row order" {
    const gpa = testing.allocator;
    const palette = [_]u8{ 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120 };

    var g: TestGif = .{};
    defer g.deinit();
    try header(&g, 4, 3, &palette, 1);
    try g.add(&.{ 0x21, 0xF9, 4, 1, 0, 0, 2, 0 }); // index 2 is transparent
    try g.add(&.{ 0x2C, 1, 0, 1, 0, 2, 0, 2, 0, 0 });
    try g.lzw(2, &.{ 0, 1, 2, 3 });
    const d = try decode(gpa, g.list.items);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u32, 4), d.width);
    try testing.expectEqual(@as(u32, 3), d.height);
    try expectPixel(d, 0, 0, .{ 0, 0, 0, 0 });
    try expectPixel(d, 1, 1, .{ 30, 20, 10, 255 });
    try expectPixel(d, 2, 1, .{ 60, 50, 40, 255 });
    try expectPixel(d, 1, 2, .{ 0, 0, 0, 0 });
    try expectPixel(d, 2, 2, .{ 120, 110, 100, 255 });
    try expectPixel(d, 3, 2, .{ 0, 0, 0, 0 });

    // Nine rows in the order 0 8, 4, 2 6, 1 3 5 7: coded index is the true row mod 4.
    var il: TestGif = .{};
    defer il.deinit();
    try header(&il, 1, 9, &palette, 1);
    try il.add(&.{ 0x2C, 0, 0, 0, 0, 1, 0, 9, 0, 0x40 });
    const order = [_]u8{ 0, 8, 4, 2, 6, 1, 3, 5, 7 };
    var coded: [9]u8 = undefined;
    for (order, &coded) |row, *c| c.* = row % 4;
    try il.lzw(2, &coded);
    const di = try decode(gpa, il.list.items);
    defer di.deinit(gpa);
    for (0..9) |y| try testing.expectEqual(palette[(y % 4) * 3 + 2], di.bgra[y * 4]);
}

test "a local palette, a full dictionary without a clear, a cut-short frame, a frame past the screen" {
    const gpa = testing.allocator;
    const palette = [_]u8{ 1, 1, 1, 2, 2, 2 };
    const local = [_]u8{ 9, 8, 7, 6, 5, 4 };

    var g: TestGif = .{};
    defer g.deinit();
    try header(&g, 100, 100, &palette, 0);
    try g.add(&.{ 0x2C, 0, 0, 0, 0, 100, 0, 100, 0, 0x80 });
    try g.add(&local);
    var noise: [10000]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1);
    for (&noise) |*n| n.* = rng.random().int(u1);
    try g.lzw(2, &noise);
    const d = try decode(gpa, g.list.items);
    defer d.deinit(gpa);
    for (noise, 0..) |n, i| try testing.expectEqual(local[@as(usize, n) * 3 + 2], d.bgra[i * 4]);

    const cut = try decode(gpa, g.list.items[0 .. g.list.items.len / 2]);
    defer cut.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), cut.bgra[3]);
    try testing.expectEqual(@as(u8, 0), cut.bgra[cut.bgra.len - 1]);

    var big: TestGif = .{};
    defer big.deinit();
    try header(&big, 1, 1, &palette, 0);
    try big.add(&.{ 0x2C, 1, 0, 0, 0, 2, 0, 1, 0, 0 });
    try big.lzw(2, &.{ 0, 1 });
    try testing.expectEqual(@as(u32, 3), size(big.list.items).?.width);
    const db = try decode(gpa, big.list.items);
    defer db.deinit(gpa);
    try testing.expectEqual(@as(u32, 3), db.width);
    try expectPixel(db, 2, 0, .{ 2, 2, 2, 255 });
}

test "refusals" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotGif, decode(gpa, "PNG"));
    try testing.expectError(error.Corrupt, decode(gpa, "GIF89a"));
    try testing.expectEqual(@as(?Size, null), size("GIF89a"));
    var g: TestGif = .{};
    defer g.deinit();
    try g.add("GIF89a");
    try g.add(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2 });
    try testing.expectError(error.TooLarge, decode(gpa, g.list.items));
    try testing.expectEqual(@as(u32, 65535), size(g.list.items).?.width);
}

/// PIL's encoder: 32x20, interlaced, index 3 transparent, a pattern of 16 colors.
const real_interlaced = [_]u8{
    0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x20, 0x00, 0x14, 0x00, 0x83, 0x00, 0x00, 0x00, 0xFF, 0x00, 0x10, 0xEF, 0x08, 0x20, 0xDF, 0x10, 0x30, 0xCF,
    0x18, 0x40, 0xBF, 0x20, 0x50, 0xAF, 0x28, 0x60, 0x9F, 0x30, 0x70, 0x8F, 0x38, 0x80, 0x7F, 0x40, 0x90, 0x6F, 0x48, 0xA0, 0x5F, 0x50, 0xB0, 0x4F,
    0x58, 0xC0, 0x3F, 0x60, 0xD0, 0x2F, 0x68, 0xE0, 0x1F, 0x70, 0xF0, 0x0F, 0x78, 0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x03, 0x00, 0x2C, 0x00, 0x00,
    0x00, 0x00, 0x20, 0x00, 0x14, 0x00, 0x40, 0x08, 0xF1, 0x00, 0x01, 0x08, 0x0C, 0x40, 0x50, 0x80, 0xC1, 0x01, 0x08, 0x09, 0x28, 0x2C, 0xC0, 0xD0,
    0x80, 0xC3, 0x03, 0x10, 0x11, 0x48, 0x4C, 0x40, 0x51, 0x81, 0x02, 0x85, 0x04, 0x18, 0x16, 0x70, 0x68, 0x00, 0xE2, 0x01, 0x89, 0x08, 0x28, 0x26,
    0xB0, 0xA8, 0x60, 0x81, 0x49, 0x06, 0x28, 0x1B, 0xA8, 0x74, 0xE0, 0x00, 0xA4, 0x48, 0x92, 0x26, 0x17, 0xA0, 0x64, 0xA0, 0xB2, 0x01, 0x4B, 0x07,
    0x0F, 0x72, 0x0A, 0x04, 0x40, 0x30, 0x80, 0xC1, 0x9F, 0x08, 0x07, 0x60, 0xD4, 0xC8, 0xD1, 0xA3, 0xCB, 0x8A, 0x16, 0x63, 0xA2, 0x2C, 0x1A, 0x71,
    0x22, 0xD2, 0x92, 0x27, 0x53, 0xAE, 0x64, 0x99, 0xF3, 0xC1, 0xC0, 0x82, 0x07, 0x13, 0x2E, 0x6C, 0xF8, 0xB0, 0x69, 0xC8, 0xA7, 0x26, 0x83, 0x0E,
    0xE5, 0xDA, 0xD1, 0xEB, 0xCB, 0xA4, 0x51, 0x69, 0x36, 0x20, 0xDA, 0xF5, 0xA3, 0xD3, 0x91, 0x68, 0x65, 0x4A, 0xB5, 0x49, 0xF5, 0x81, 0xD1, 0xB7,
    0x30, 0xD3, 0xD6, 0xBC, 0x59, 0x75, 0x27, 0xC1, 0xB3, 0x50, 0xE5, 0xAA, 0xA5, 0x8B, 0x53, 0xE7, 0x55, 0x9F, 0x59, 0xFD, 0x62, 0x15, 0x20, 0x76,
    0xEB, 0xC6, 0xB6, 0x47, 0xE1, 0xF6, 0x04, 0xAA, 0x35, 0x23, 0xD9, 0xBB, 0x5F, 0xE1, 0x42, 0xA5, 0x2C, 0xD4, 0x31, 0x53, 0xB7, 0x99, 0xF3, 0xCA,
    0x6D, 0x6C, 0xF9, 0x71, 0x59, 0xD0, 0x80, 0x95, 0x4A, 0x1D, 0x6B, 0x1A, 0x73, 0x6A, 0xBD, 0x53, 0xD9, 0x9E, 0x8E, 0x2C, 0x7A, 0xE6, 0xDE, 0xBA,
    0x9F, 0x69, 0xC7, 0xB5, 0x3D, 0xB5, 0xB0, 0x55, 0x00, 0xAE, 0xC1, 0xC2, 0x26, 0xDC, 0xF7, 0xAA, 0xEE, 0xC0, 0xBC, 0x89, 0x1B, 0xE6, 0x89, 0xF5,
    0xB5, 0xE0, 0xDB, 0xBE, 0x15, 0x23, 0x66, 0x3C, 0x20, 0x20, 0x00, 0x3B,
};

/// PIL's encoder: 12x10 of random indices.
const real_noise = [_]u8{
    0x47, 0x49, 0x46, 0x38, 0x37, 0x61, 0x0C, 0x00, 0x0A, 0x00, 0x83, 0x00, 0x00, 0x00, 0xFF, 0x00, 0x10, 0xEF, 0x08, 0x20, 0xDF, 0x10, 0x30, 0xCF,
    0x18, 0x40, 0xBF, 0x20, 0x50, 0xAF, 0x28, 0x60, 0x9F, 0x30, 0x70, 0x8F, 0x38, 0x80, 0x7F, 0x40, 0x90, 0x6F, 0x48, 0xA0, 0x5F, 0x50, 0xB0, 0x4F,
    0x58, 0xC0, 0x3F, 0x60, 0xD0, 0x2F, 0x68, 0xE0, 0x1F, 0x70, 0xF0, 0x0F, 0x78, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x0A, 0x00, 0x00, 0x08,
    0x79, 0x00, 0x11, 0x2C, 0x00, 0xE0, 0xE0, 0x40, 0x80, 0x02, 0x03, 0x16, 0x3C, 0x38, 0xC0, 0x60, 0xC0, 0x01, 0x00, 0x06, 0x1A, 0x20, 0x28, 0xC0,
    0xA0, 0x80, 0x00, 0x02, 0x0E, 0x08, 0x10, 0x00, 0x00, 0xD1, 0x40, 0x81, 0x02, 0x09, 0x14, 0x18, 0xF0, 0x68, 0x80, 0x41, 0x02, 0x00, 0x0B, 0x1A,
    0x14, 0x20, 0x80, 0x40, 0x80, 0x82, 0x93, 0x0A, 0x04, 0x24, 0x58, 0x90, 0xE0, 0x81, 0x82, 0x02, 0x0F, 0x1E, 0x14, 0x08, 0x80, 0x00, 0x25, 0x03,
    0x00, 0x0D, 0x16, 0xFC, 0x74, 0x70, 0xD0, 0x80, 0x43, 0x07, 0x0B, 0x16, 0x20, 0x70, 0x90, 0x30, 0x41, 0x80, 0x06, 0x02, 0x0C, 0x28, 0x58, 0x40,
    0x40, 0x41, 0xCB, 0x90, 0x09, 0x2C, 0x12, 0xA8, 0xB9, 0x53, 0x00, 0x83, 0x00, 0x07, 0x94, 0x3A, 0x68, 0x40, 0x20, 0x40, 0x00, 0x9B, 0x06, 0x08,
    0x04, 0x04, 0x00, 0x3B,
};

test "a real interlaced, transparent GIF" {
    const gpa = testing.allocator;
    const d = try decode(gpa, &real_interlaced);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u32, 32), d.width);
    try testing.expectEqual(@as(u32, 20), d.height);
    for (0..20) |y| for (0..32) |x| {
        const i: u8 = @intCast((x / 3 + y / 2) % 16);
        const want: [4]u8 = if (i == 3) .{ 0, 0, 0, 0 } else .{ i * 8, 255 - i * 16, i * 16, 255 };
        try expectPixel(d, @intCast(x), @intCast(y), want);
    };
}

fn mustNotCrash(gpa: std.mem.Allocator, bytes: []const u8) void {
    _ = matches(bytes);
    _ = size(bytes);
    const d = decode(gpa, bytes) catch return;
    std.debug.assert(d.bgra.len == @as(usize, d.width) * d.height * 4);
    d.deinit(gpa);
}

test "every byte mutated and every truncation of real files: no crash, no leak" {
    const gpa = testing.allocator;
    for ([_][]const u8{ &sample, &real_interlaced, &real_noise }) |file| {
        const copy = try gpa.dupe(u8, file);
        defer gpa.free(copy);
        for (copy, 0..) |*b, i| {
            const was = b.*;
            for ([_]u8{ was ^ 0xFF, was ^ 0x01, was ^ 0x80, 0xFF, 0x00 }) |v| {
                b.* = v;
                mustNotCrash(gpa, copy);
            }
            b.* = was;
            mustNotCrash(gpa, copy[0..i]);
        }
    }
}
