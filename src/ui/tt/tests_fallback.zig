//! Which face answers for a character its font lacks, how little of the
//! fonts is read to know, and that broken files are passed by.
const std = @import("std");
const testing = std.testing;
const font = @import("font.zig");
const fontdb = @import("fontdb.zig");
const fontmap = @import("fontmap.zig");
const families = @import("font_families.zig");
const testfont = @import("testfont.zig");
const emoji = @import("../glyph_fallback.zig").presentsEmoji;

/// A folder of fonts, and a database that reads only them.
const Folder = struct {
    tmp: testing.TmpDir,
    buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn make(f: *Folder) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}) };
        f.len = try f.tmp.dir.realPath(testing.io, &f.buf);
    }

    fn add(f: *Folder, name: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    /// Adds the font `o` describes, with `extra` bytes nothing refers to.
    fn addFont(f: *Folder, name: []const u8, extra: usize, o: testfont.Options) !void {
        const made = try testfont.build(testing.allocator, o);
        defer testing.allocator.free(made);
        const data = try testing.allocator.alloc(u8, made.len + extra);
        defer testing.allocator.free(data);
        @memcpy(data[0..made.len], made);
        @memset(data[made.len..], 0x5a);
        try f.add(name, data);
    }

    fn db(f: *const Folder, gpa: std.mem.Allocator) fontdb.Db {
        var d = fontdb.Db.init(gpa, testing.io);
        d.fonts_dir = f.buf[0..f.len];
        // Not the fonts other tests registered.
        d.bundled = @import("../font_registry.zig").registered().len;
        d.system_draws_color = false;
        return d;
    }
};

/// The faces, one after another, as a collection.
fn collection(gpa: std.mem.Allocator, faces: []const []const u8) ![]u8 {
    var size: usize = 12 + 4 * faces.len;
    for (faces) |f| size += f.len;
    const out = try gpa.alloc(u8, size);
    @memcpy(out[0..8], "ttcf\x00\x01\x00\x00");
    std.mem.writeInt(u32, out[8..12], @intCast(faces.len), .big);
    var at: usize = 12 + 4 * faces.len;
    for (faces, 0..) |f, i| {
        std.mem.writeInt(u32, out[12 + 4 * i ..][0..4], @intCast(at), .big);
        @memcpy(out[at..][0..f.len], f);
        for (0..std.mem.readInt(u16, f[4..6], .big)) |t| {
            const off = out[at + 12 + 16 * t + 8 ..][0..4];
            std.mem.writeInt(u32, off, std.mem.readInt(u32, off, .big) + @as(u32, @intCast(at)), .big);
        }
        at += f.len;
    }
    return out;
}

test "a face of a collection is held without the others" {
    const gpa = testing.allocator;
    const big = try testfont.build(gpa, .{ .family = "Big", .ranges = &.{.{ 0x4e00, 0x5e00 }} });
    defer gpa.free(big);
    const small = try testfont.build(gpa, .{ .family = "Small", .weight = 700, .advance = 640 });
    defer gpa.free(small);
    const pair = try collection(gpa, &.{ big, small });
    defer gpa.free(pair);
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    try dir.add("pair.ttc", pair);
    var db = dir.db(gpa);
    defer db.deinit();
    for ([_][]const u8{ "Big", "Small" }, [_][]const u8{ big, small }, [_]u21{ 0x4e01, 'A' }) |name, alone, cp| {
        const f = db.load(db.family(name, 400, false).?).?;
        const g = f.glyphIndex(cp);
        try testing.expect(g != 0);
        try testing.expect(f.data.len <= alone.len + 64);
        // The same font as when all of the file is read, hinting tables too.
        const whole = try font.Font.init(alone, 0);
        try testing.expectEqual(whole.glyphIndex(cp), g);
        try testing.expectEqual(whole.advance(g), f.advance(g));
        try testing.expectEqual(whole.bounds(g), f.bounds(g));
        try testing.expectEqual(whole.style.weight, f.style.weight);
        try testing.expectEqual(std.mem.readInt(u16, alone[4..6], .big), std.mem.readInt(u16, f.data[4..6], .big));
    }
}

test "looking for a character reads character maps, not fonts" {
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    const mb = 1 << 20;
    try dir.addFont("a.ttf", mb, .{ .family = "Noto Sans" });
    try dir.addFont("b.ttf", mb, .{ .family = "DejaVu Sans" });
    try dir.addFont("c.ttf", mb, .{ .family = "Other" });
    try dir.addFont("d.ttf", mb, .{ .family = "Thai", .ranges = &.{.{ 0xe01, 0xe3a }} });
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var db = dir.db(counted.allocator());
    defer db.deinit();
    db.scan();

    // One no font has, among characters the fonts have and among those none does.
    for ([_]u21{ 0xa0, 0x1230 }) |cp| {
        const before = counted.allocated_bytes;
        for ([_]u16{ 400, 700 }) |w| try testing.expectEqual(null, db.fallback(cp, w));
        try testing.expect(counted.allocated_bytes - before < mb / 4);
    }
    // What was learnt answers for the next one without the files.
    const files = db.faces.items.len;
    try testing.expectEqual(@as(usize, 4), files);
    const known = counted.allocated_bytes;
    try testing.expectEqual(null, db.fallback(0x1231, 400));
    try testing.expect(counted.allocated_bytes - known < 4096);

    // Only the font that has it is held.
    const thai = db.fallback(0xe01, 400).?;
    try testing.expectEqualStrings("Thai", db.faces.items[thai].style.name());
    try testing.expect(counted.allocated_bytes - counted.freed_bytes < 3 * mb);
}

/// The search as it was when every font asked was read whole, kept to compare.
const Whole = struct {
    db: *fontdb.Db,
    /// The map the search goes through: it puts those known in its own order.
    loaded: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn has(w: *Whole, i: u32, cp: u21, host: bool) ?bool {
        const face = w.db.faces.items[i];
        const data = std.Io.Dir.cwd().readFileAlloc(testing.io, face.path, testing.allocator, .limited(1 << 26)) catch return null;
        defer testing.allocator.free(data);
        const f = font.Font.init(data, face.index) catch return null;
        return f.glyphIndex(cp) != 0 and !(host and (f.t.color or emoji(cp)));
    }

    fn find(w: *Whole, cp: u21, weight: u16, host: bool) !?u32 {
        for (families.fallbacks) |n| if (w.db.family(n, weight, false)) |i| {
            const answer = w.has(i, cp, host) orelse continue;
            if (!w.loaded.contains(i)) try w.loaded.put(testing.allocator, i, {});
            if (answer) return i;
        };
        var known = w.loaded.keyIterator();
        while (known.next()) |i| if (w.has(i.*, cp, host) orelse false) return i.*;
        var tries: usize = 0;
        for (w.db.faces.items, 0..) |f, i| {
            if (tries >= 48) break;
            if (w.loaded.contains(@intCast(i)) or (host and emoji(cp))) continue;
            if (i > 0 and std.mem.eql(u8, w.db.faces.items[i - 1].style.name(), f.style.name())) continue;
            tries += 1;
            if (w.has(@intCast(i), cp, host) orelse false) {
                try w.loaded.put(testing.allocator, @intCast(i), {});
                return @intCast(i);
            }
        }
        return null;
    }
};

test "the same face answers as when every font was read whole" {
    const gpa = testing.allocator;
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    try dir.addFont("n4.ttf", 0, .{ .family = "Noto Sans", .ranges = &.{ .{ 0x20, 0x7e }, .{ 0x410, 0x44f } } });
    try dir.addFont("n7.ttf", 0, .{ .family = "Noto Sans", .weight = 700 });
    try dir.addFont("sym.ttf", 0, .{ .family = "Symbola", .ranges = &.{ .{ 0x2190, 0x21ff }, .{ 0x2b50, 0x2b50 } } });
    try dir.addFont("color.ttf", 0, .{ .family = "Color", .colr = true, .ranges = &.{ .{ 0x2700, 0x27bf }, .{ 0x2b50, 0x2b50 } } });
    try dir.addFont("cff.ttf", 0, .{ .family = "Outlines", .cff = true, .ranges = &.{ .{ 0xe01, 0xe3a }, .{ 0x2190, 0x2192 } } });
    try dir.addFont("cff2.ttf", 0, .{ .family = "Newer Outlines", .cff2 = true, .ranges = &.{.{ 0x5d0, 0x5ea }} });
    const cjk = try testfont.build(gpa, .{ .family = "Noto Sans CJK SC", .ranges = &.{.{ 0x4e00, 0x4e80 }} });
    defer gpa.free(cjk);
    const kana = try testfont.build(gpa, .{ .family = "Kana", .ranges = &.{.{ 0x3041, 0x30ff }} });
    defer gpa.free(kana);
    const pair = try collection(gpa, &.{ cjk, kana });
    defer gpa.free(pair);
    try dir.add("pair.ttc", pair);
    // Outlines that can't be read, in a font whose character map can.
    const broken = try testfont.build(gpa, .{ .family = "Broken", .cff = true, .ranges = &.{.{ 0x900, 0x97f }} });
    defer gpa.free(broken);
    const outlines = (try font.Tables.read(broken, 0)).cff;
    broken[outlines] = 9;
    try dir.add("a-broken.ttf", broken);
    try dir.addFont("devanagari.ttf", 0, .{ .family = "Zeta", .ranges = &.{.{ 0x900, 0x97f }} });
    // A character map longer than the font says it is.
    const lying = try testfont.build(gpa, .{ .family = "Lying", .ranges = &.{ .{ 0x1200, 0x1240 }, .{ 0x1300, 0x1310 } } });
    defer gpa.free(lying);
    std.mem.writeInt(u32, lying[std.mem.indexOf(u8, lying, "cmap").? + 12 ..][0..4], 20, .big);
    try dir.add("lying.ttf", lying);
    const lying_pair = try collection(gpa, &.{ kana, lying });
    defer gpa.free(lying_pair);
    try dir.add("lying.ttc", lying_pair);

    for ([_]bool{ false, true }) |host| for ([_]u16{ 400, 700 }) |weight| {
        var db = dir.db(gpa);
        defer db.deinit();
        db.system_draws_color = host;
        db.scan();
        var whole: Whole = .{ .db = &db };
        defer whole.loaded.deinit(gpa);
        for ([_]u21{ 'a', 0x416, 0x2191, 0x2713, 0x2b50, 0xe01, 0x5d0, 0x4e01, 0x3042, 0x905, 0x1201, 0x1305, 0x1250, 0xffff, 0x1f600, 0x10ffff, 'b' }) |cp| {
            const found = db.fallback(cp, weight);
            try testing.expectEqual(try whole.find(cp, weight, host), found);
            if (found) |f| try testing.expect(db.load(f).?.glyphIndex(cp) != 0);
        }
    };
}

test "of several known fonts that have a character, the same one answers" {
    const gpa = testing.allocator;
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    var name_buf: [32]u8 = undefined;
    for ([_][]const u8{ "Noto Sans", "DejaVu Sans", "Symbola" }) |name| {
        try dir.addFont(try std.fmt.bufPrint(&name_buf, "{s}.ttf", .{name}), 0, .{ .family = name });
    }
    // Each has a character of its own, and all have those of one block.
    const others = 24;
    for (0..others) |i| {
        var family: [16]u8 = undefined;
        const own: u16 = @intCast(0x3000 + 0x40 * i);
        try dir.addFont(try std.fmt.bufPrint(&name_buf, "o{d}.ttf", .{i}), 0, .{
            .family = try std.fmt.bufPrint(&family, "Other {d}", .{i}),
            .ranges = &.{ .{ 0x2200, 0x2200 + others }, .{ own, own } },
        });
    }
    var db = dir.db(gpa);
    defer db.deinit();
    db.scan();
    var whole: Whole = .{ .db = &db };
    defer whole.loaded.deinit(gpa);
    // One more font is known each time, so the map grows along the way.
    for (0..others) |i| for ([_]usize{ 0x3000 + 0x40 * i, 0x2200 + i }) |cp| {
        try testing.expectEqual(try whole.find(@intCast(cp), 400, false), db.fallback(@intCast(cp), 400));
    };
}

test "a font cut short, emptied or gone while looked for is passed by" {
    const gpa = testing.allocator;
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    try dir.addFont("a.ttf", 0, .{ .family = "First", .ranges = &.{.{ 0xe01, 0xe3a }} });
    try dir.addFont("b.ttf", 0, .{ .family = "Second", .ranges = &.{.{ 0xe01, 0xe3a }} });
    var db = dir.db(gpa);
    defer db.deinit();
    db.scan();
    // Which is found first is the folder's order.
    const first = db.faces.items[0].path;
    const cwd = std.Io.Dir.cwd();
    const whole = try cwd.readFileAlloc(testing.io, first, gpa, .limited(1 << 20));
    defer gpa.free(whole);
    // It is asked, and has none of this character's block.
    try testing.expectEqual(null, db.fallback(0x1230, 400));
    // Its character map is read again, then the rest: each may fail.
    for ([_]usize{ 0, 4, 11, 12, 100, 300, whole.len / 2 }, 0..) |len, i| {
        try cwd.writeFile(testing.io, .{ .sub_path = first, .data = whole[0..len] });
        try testing.expectEqual(@as(?u32, 1), db.fallback(@intCast(0xe01 + i), 400));
    }
    try cwd.deleteFile(testing.io, first);
    try testing.expectEqual(@as(?u32, 1), db.fallback(0xe20, 400));
}

test "a table said to be near 4 GB in is no font, not a crash" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "head", "hhea", "hmtx", "maxp", "cmap", "loca", "glyf", "name", "OS/2" }) |tag| {
        const data = try testfont.build(gpa, .{});
        defer gpa.free(data);
        std.mem.writeInt(u32, data[std.mem.indexOf(u8, data, tag).? + 8 ..][0..4], 0xffffffff, .big);
        try testing.expectError(error.Truncated, font.Font.init(data, 0));
    }
}

test "damaged collections are read as the whole file is" {
    const gpa = testing.allocator;
    const a = try testfont.build(gpa, .{ .family = "One", .ranges = &.{ .{ 0x20, 0x7e }, .{ 0x400, 0x4ff } } });
    defer gpa.free(a);
    const b = try testfont.build(gpa, .{ .family = "Two", .cff = true });
    defer gpa.free(b);
    const good = try collection(gpa, &.{ a, b });
    defer gpa.free(good);
    var dir: Folder = undefined;
    try dir.make();
    defer dir.tmp.cleanup();
    const path = try std.fs.path.join(gpa, &.{ dir.buf[0..dir.len], "x.ttc" });
    defer gpa.free(path);
    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);
    var prng: std.Random.DefaultPrng = .init(0x466f6e74);
    const r = prng.random();
    const odd = [_]u32{ 0, 1, 12, 0x7fffffff, 0x80000000, 0xfffffff0, 0xffffffff, @intCast(good.len) };
    // Each face's header and table records, where every offset and count is.
    const starts = [_]usize{ 0, 20, 20 + a.len };
    for (0..500) |round| {
        @memcpy(bad, good);
        for (0..1 + round % 3) |_| {
            const at = starts[r.uintLessThan(usize, 3)] + 4 * r.uintLessThan(usize, 45);
            const v = if (r.boolean()) odd[r.uintLessThan(usize, odd.len)] else r.uintLessThan(u32, @intCast(good.len));
            std.mem.writeInt(u32, bad[at..][0..4], v, .big);
        }
        const len = if (round % 5 == 0) r.uintLessThan(usize, bad.len) else bad.len;
        try dir.add("x.ttc", bad[0..len]);
        for (0..3) |i| {
            const index: u32 = @intCast(i);
            const whole: ?font.Font = font.Font.init(bad[0..len], index) catch null;
            var bytes = try fontmap.readFace(testing.io, gpa, path, index);
            defer fontmap.freeBytes(testing.io, gpa, &bytes);
            const part: ?font.Font = font.Font.init(bytes.data, bytes.index) catch null;
            try testing.expectEqual(whole == null, part == null);
            // The character map alone also stands for fonts whose outlines are bad.
            const probe: ?fontmap.Probe = fontmap.readCmap(testing.io, gpa, path, index) catch null;
            defer if (probe) |p| gpa.free(p.table);
            const f = whole orelse continue;
            const blocks = probe.?.cmap.blocks();
            try testing.expectEqual(f.t.color, probe.?.color);
            for ([_]u21{ 0, 0x20, 'A', 0x7e, 0x7f, 0x400, 0x4ff, 0x500, 0xffff, 0x10ffff }) |cp| {
                const g = f.glyphIndex(cp);
                try testing.expectEqual(g, part.?.glyphIndex(cp));
                try testing.expectEqual(g, probe.?.cmap.glyph(cp));
                if (g != 0) try testing.expect(blocks.isSet(cp / 64));
            }
        }
    }
}
