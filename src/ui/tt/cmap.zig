//! A font's character map (`cmap`): its Unicode subtable, read in place, and
//! which blocks of characters it may have.
const std = @import("std");

fn be16(d: []const u8, at: usize) u16 {
    if (at + 2 > d.len) return 0;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

fn be32(d: []const u8, at: usize) u32 {
    if (at + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

/// A bit for every 64 characters: clear when a font has none of them.
pub const Blocks = std.StaticBitSet(0x110000 / 64);

pub const Cmap = struct {
    data: []const u8,
    /// Where the subtable chosen starts, and its format (4 or 12).
    at: usize,
    format: u16,

    /// The Unicode subtable, full repertoire (format 12) first, of the table
    /// at `table`. Null when there is none this reads.
    pub fn pick(d: []const u8, table: usize) ?Cmap {
        var found: ?Cmap = null;
        for (0..be16(d, table + 2)) |i| {
            const r = table + 4 + 8 * i;
            const platform = be16(d, r);
            const encoding = be16(d, r + 2);
            const off = table + be32(d, r + 4);
            const format = be16(d, off);
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode or (format != 4 and format != 12)) continue;
            if (found == null or format > found.?.format) found = .{ .data = d, .at = off, .format = format };
        }
        return found;
    }

    /// The glyph of a character, 0 (the missing glyph) when it has none.
    pub fn glyph(c: Cmap, cp: u21) u16 {
        const d = c.data;
        const at = c.at;
        if (c.format == 12) {
            var lo: u32 = 0;
            var hi: u32 = be32(d, at + 12);
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = at + 16 + 12 * @as(usize, mid);
                const start = be32(d, g);
                const end = be32(d, g + 4);
                if (cp < start) {
                    hi = mid;
                } else if (cp > end) {
                    lo = mid + 1;
                } else return @truncate(be32(d, g + 8) +% (cp - start));
            }
            return 0;
        }
        if (cp > 0xffff) return 0;
        const s: Segments = .of(c);
        var lo: usize = 0;
        var hi: usize = s.count;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (be16(d, s.ends + 2 * mid) < cp) lo = mid + 1 else hi = mid;
        }
        if (lo >= s.count) return 0;
        const start = be16(d, s.starts + 2 * lo);
        if (cp < start) return 0;
        const delta = be16(d, s.deltas + 2 * lo);
        const range = be16(d, s.ranges + 2 * lo);
        if (range == 0) return @truncate(@as(u32, cp) +% delta);
        const g = be16(d, s.ranges + 2 * lo + range + 2 * (@as(usize, cp) - start));
        return if (g == 0) 0 else g +% delta;
    }

    /// Format 4's parallel arrays.
    const Segments = struct {
        count: usize,
        ends: usize,
        starts: usize,
        deltas: usize,
        ranges: usize,

        fn of(c: Cmap) Segments {
            const n: usize = be16(c.data, c.at + 6) / 2;
            const ends = c.at + 14;
            return .{ .count = n, .ends = ends, .starts = ends + 2 * n + 2, .deltas = ends + 4 * n + 2, .ranges = ends + 6 * n + 2 };
        }
    };

    /// The blocks with a character some segment names: every one `glyph` can
    /// find is in them, however the segments are ordered.
    pub fn blocks(c: Cmap) Blocks {
        const d = c.data;
        var b: Blocks = .empty;
        if (c.format == 12) {
            const n = be32(d, c.at + 12);
            // More groups than characters: not worth reading.
            if (n > 0x110000) return .full;
            for (0..n) |i| {
                const g = c.at + 16 + 12 * i;
                if (g >= d.len) break;
                add(&b, be32(d, g), be32(d, g + 4));
            }
        } else {
            const s: Segments = .of(c);
            for (0..s.count) |i| add(&b, be16(d, s.starts + 2 * i), be16(d, s.ends + 2 * i));
        }
        return b;
    }

    fn add(b: *Blocks, first: u32, last: u32) void {
        if (first > last or first >= 0x110000) return;
        b.setRangeValue(.{ .start = first / 64, .end = @min(last, 0x10ffff) / 64 + 1 }, true);
    }

    /// Whether all that choosing this subtable and searching it can read is
    /// in the data, which starts with the table.
    pub fn complete(c: Cmap) bool {
        const d = c.data;
        for (0..be16(d, 2)) |i| {
            const r = 4 + 8 * i;
            if (r + 8 > d.len or @as(usize, be32(d, r + 4)) + 2 > d.len) return false;
        }
        if (c.at + 16 > d.len) return false;
        if (c.format == 12) return be32(d, c.at + 12) <= (d.len - c.at - 16) / 12;
        const s: Segments = .of(c);
        if (s.ranges + 2 * s.count > d.len) return false;
        for (0..s.count) |i| {
            const start = be16(d, s.starts + 2 * i);
            const end = be16(d, s.ends + 2 * i);
            const at = s.ranges + 2 * i;
            const range = be16(d, at);
            if (range != 0 and start <= end and at + range + 2 * (@as(usize, end) - start) + 2 > d.len) return false;
        }
        return true;
    }
};
