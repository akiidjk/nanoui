//! A font file's owned heap bytes on every target. File-backed pages are not
//! immutable while a font is updated in place; on Windows a live mapping also
//! blocks truncation with ERROR_USER_MAPPED_FILE. A private copy avoids both.
const std = @import("std");
const builtin = @import("builtin");
const font = @import("font.zig");
const cmap = @import("cmap.zig");

/// The largest font file read.
const max_file = 256 << 20;

pub const Bytes = struct {
    data: []const u8,
    /// The face within `data`.
    index: u32 = 0,
};

/// Reads `path` into storage owned until `freeBytes`.
pub fn readFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Bytes {
    return .{
        .data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file)),
    };
}

/// Reads face `index` of `path`, as `readFile` does. Of a collection only its
/// own tables, as a font file of one face: Inter's has 36, of 13 MB together.
/// Every table is kept, for DirectWrite is given these bytes too (hinting).
pub fn readFace(io: std.Io, gpa: std.mem.Allocator, path: []const u8, index: u32) !Bytes {
    // What isn't laid out as a collection should be is read whole.
    if (extractFace(io, gpa, path, index) catch null) |bytes| return bytes;
    var bytes = try readFile(io, gpa, path);
    bytes.index = index;
    return bytes;
}

fn extractFace(io: std.Io, gpa: std.mem.Allocator, path: []const u8, index: u32) !?Bytes {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var magic: [4]u8 = undefined;
    try readExact(io, file, &magic, 0);
    if (size >= max_file or !std.mem.eql(u8, &magic, "ttcf")) return null;
    const dir = try readDirectory(io, gpa, file, index);
    defer gpa.free(dir);
    // Tables lying over one another could add up to more than the file.
    var total: usize = dir.len;
    var at: usize = 12;
    while (at < dir.len) : (at += 16) {
        const off = be32(dir, at + 8);
        const len = be32(dir, at + 12);
        if (off == 0 or off > size or len > size - off) return null;
        total += std.mem.alignForward(usize, len, 4);
        if (total > size) return null;
    }
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    @memcpy(out[0..dir.len], dir);
    var end: usize = dir.len;
    at = 12;
    while (at < dir.len) : (at += 16) {
        const len = be32(dir, at + 12);
        const padded = std.mem.alignForward(usize, len, 4);
        try readExact(io, file, out[end..][0..len], be32(dir, at + 8));
        @memset(out[end + len .. end + padded], 0);
        std.mem.writeInt(u32, out[at + 8 ..][0..4], @intCast(end), .big);
        end += padded;
    }
    // A character map longer than its table says would lose characters.
    const t = try font.Tables.read(out, 0);
    const map = cmap.Cmap.pick(out[t.cmap..][0..t.cmap_len], 0) orelse return error.Unsupported;
    if (!map.complete()) return error.Truncated;
    return .{ .data = out };
}

/// What tells whether a face has a character, without its other tables.
pub const Probe = struct {
    table: []u8,
    cmap: cmap.Cmap,
    color: bool,
};

/// Reads the character map of face `index` of `path`; `table` is the caller's.
pub fn readCmap(io: std.Io, gpa: std.mem.Allocator, path: []const u8, index: u32) !Probe {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size >= max_file) return error.StreamTooLong;
    const dir = try readDirectory(io, gpa, file, index);
    defer gpa.free(dir);
    const t = try font.Tables.read(dir, 0);
    if (t.cmap >= size) return error.Unsupported;
    const rest: usize = @intCast(size - t.cmap);
    var len: usize = @min(t.cmap_len, rest);
    while (true) {
        const table = try gpa.alloc(u8, len);
        errdefer gpa.free(table);
        try readExact(io, file, table, t.cmap);
        const found = cmap.Cmap.pick(table, 0);
        // `Font` goes by what the table says, not by the length given for it.
        if (len == rest or (found != null and found.?.complete())) {
            return .{ .table = table, .cmap = found orelse return error.Unsupported, .color = t.color };
        }
        gpa.free(table);
        len = rest;
    }
}

/// The header and table records of face `index`, its offsets still the file's.
fn readDirectory(io: std.Io, gpa: std.mem.Allocator, file: std.Io.File, index: u32) ![]u8 {
    var head: [12]u8 = undefined;
    try readExact(io, file, &head, 0);
    var at: u64 = 0;
    if (std.mem.eql(u8, head[0..4], "ttcf")) {
        if (index >= be32(&head, 8)) return error.NotAFont;
        var off: [4]u8 = undefined;
        try readExact(io, file, &off, 12 + 4 * @as(u64, index));
        at = be32(&off, 0);
        try readExact(io, file, &head, at);
        if (std.mem.eql(u8, head[0..4], "ttcf")) return error.NotAFont;
    }
    const tables = std.mem.readInt(u16, head[4..6], .big);
    const dir = try gpa.alloc(u8, 12 + 16 * @as(usize, tables));
    errdefer gpa.free(dir);
    @memcpy(dir[0..12], &head);
    try readExact(io, file, dir[12..], at + 12);
    return dir;
}

/// Fills `buf`, or fails: a file may be cut short after its size was read.
fn readExact(io: std.Io, file: std.Io.File, buf: []u8, at: u64) !void {
    if (try file.readPositionalAll(io, buf, at) != buf.len) return error.Truncated;
}

fn be32(d: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

pub fn freeBytes(io: std.Io, gpa: std.mem.Allocator, bytes: *Bytes) void {
    _ = io;
    gpa.free(@constCast(bytes.data));
    bytes.* = undefined;
}

test "font reads are exact and release twenty times" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "read-only font mapping bytes";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plain.ttf", .data = text });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fs.path.join(gpa, &.{ root_buf[0..root_len], "plain.ttf" });
    defer gpa.free(path);

    // The testing allocator also proves that every iteration releases its copy.
    for (0..20) |_| {
        var bytes = try readFile(std.testing.io, gpa, path);
        defer freeBytes(std.testing.io, gpa, &bytes);
        try std.testing.expectEqualStrings(text, bytes.data);
    }
    var heap = try readFile(std.testing.io, gpa, path);
    defer freeBytes(std.testing.io, gpa, &heap);
    try std.testing.expectEqualStrings(text, heap.data);
    try std.testing.expectError(error.FileNotFound, readFile(std.testing.io, gpa, "no such font anywhere.ttf"));
}

test "heap fonts survive an in-place replacement" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.ttf", .data = "the original font bytes" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fs.path.join(gpa, &.{ root_buf[0..root_len], "same.ttf" });
    defer gpa.free(path);
    var bytes = try readFile(std.testing.io, gpa, path);
    defer freeBytes(std.testing.io, gpa, &bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.ttf", .data = "tiny" });
    try std.testing.expectEqualStrings("the original font bytes", bytes.data);
}

test "Windows can uninstall and replace a font while its bytes are live" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.ttf", .data = "old installed font" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fs.path.join(gpa, &.{ root_buf[0..root_len], "same.ttf" });
    defer gpa.free(path);
    var old = try readFile(std.testing.io, gpa, path);
    defer freeBytes(std.testing.io, gpa, &old);

    try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, path, .{}));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.ttf", .data = "new installed font" });
    try std.testing.expectEqualStrings("old installed font", old.data);
    var new = try readFile(std.testing.io, gpa, path);
    defer freeBytes(std.testing.io, gpa, &new);
    try std.testing.expectEqualStrings("new installed font", new.data);
}

test "font reads survive direct in-place replacement twenty times" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_text = "old installed font";
    const new_text = "new installed font";
    try std.testing.expectEqual(old_text.len, new_text.len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.ttf", .data = old_text });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fs.path.join(gpa, &.{ root_buf[0..root_len], "same.ttf" });
    defer gpa.free(path);

    for (0..20) |i| {
        const before = if (i % 2 == 0) old_text else new_text;
        const after = if (i % 2 == 0) new_text else old_text;
        var old = try readFile(std.testing.io, gpa, path);
        defer freeBytes(std.testing.io, gpa, &old);
        try std.testing.expectEqualStrings(before, old.data);

        // No unlink or rename: this is the same truncation a font update uses.
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = after });
        try std.testing.expectEqualStrings(before, old.data);
        var new = try readFile(std.testing.io, gpa, path);
        defer freeBytes(std.testing.io, gpa, &new);
        try std.testing.expectEqualStrings(after, new.data);
    }
}
