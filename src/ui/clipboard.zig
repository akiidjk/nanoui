//! The clipboard as a view sees it (`Context.clipboard`): where copied text
//! goes, and the images and files a paste brings (`Context.pasteImage`,
//! `Context.pasteFiles`). What another program put there is untrusted: past
//! the limits here it counts as nothing at all, never as a part of it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const platform = @import("../platform.zig");

/// The largest PNG a paste brings: three 4K screens, uncompressed, fit.
pub const max_image_bytes = 128 * 1024 * 1024;
pub const max_image_pixels = 64 * 1024 * 1024;
pub const max_files = 4096;
/// All of a paste's paths together.
pub const max_path_bytes = 8 * 1024 * 1024;

/// The system's clipboard, or the Tester's own.
pub const Clipboard = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (ctx: ?*anyopaque, text: []const u8) void = systemWrite,
    /// Optional: a host without one has no image, or no files, to give.
    /// `out` is left null where there is none. False: out of memory, said
    /// with a flag since errors don't pass between an app and the macOS
    /// runtime library (docs/macos-runtime.md).
    /// An image of more than `max` bytes counts as none.
    read_image: ?*const fn (ctx: ?*anyopaque, gpa: Allocator, max: usize, out: *?[]u8) bool = null,
    read_files: ?*const fn (ctx: ?*anyopaque, gpa: Allocator, out: *?[][]u8) bool = null,
    /// The most bytes an image may have, both as the clipboard holds it and
    /// as the PNG `readImage` and `pasteImage` give; at most
    /// `max_image_bytes`. An app that takes less says so here, in its view or
    /// before: a larger one is then refused before it is converted.
    image_limit: usize = max_image_bytes,

    pub const system: Clipboard = .{ .read_image = systemImage, .read_files = systemFiles };

    /// The image on the clipboard now, as PNG, or null when it holds none
    /// that can be used. The caller owns the bytes: `gpa.free`. On Linux
    /// this and `readFiles` run GTK's loop until the owner answers (GTK 4:
    /// a second at most), and input arriving meanwhile is lost if a view is
    /// being built: there, prefer `Context.pasteImage`, which has it read.
    pub fn readImage(clip: Clipboard, gpa: Allocator) Allocator.Error!?[]u8 {
        const read = clip.read_image orelse return null;
        var out: ?[]u8 = null;
        return if (read(clip.ctx, gpa, @min(clip.image_limit, max_image_bytes), &out)) out else error.OutOfMemory;
    }

    /// The absolute UTF-8 paths of the files on the clipboard now, or null
    /// when it holds none. The caller owns the list and each path:
    /// `dialog.freePaths`.
    pub fn readFiles(clip: Clipboard, gpa: Allocator) Allocator.Error!?[][]u8 {
        const read = clip.read_files orelse return null;
        var out: ?[][]u8 = null;
        return if (read(clip.ctx, gpa, &out)) out else error.OutOfMemory;
    }

    fn systemWrite(_: ?*anyopaque, s: []const u8) void {
        platform.clipboard.writeText(s);
    }

    fn systemImage(_: ?*anyopaque, gpa: Allocator, max: usize, out: *?[]u8) bool {
        out.* = platform.clipboard.readImageWithin(gpa, max) catch |err| return @as(anyerror, err) != error.OutOfMemory;
        return true;
    }

    fn systemFiles(_: ?*anyopaque, gpa: Allocator, out: *?[][]u8) bool {
        out.* = platform.clipboard.readFiles(gpa) catch |err| return @as(anyerror, err) != error.OutOfMemory;
        return true;
    }
};

/// The image of a paste that had no text: Ctrl+V (⌘V, the menu's Paste)
/// that the view didn't take, whichever field has the keyboard. PNG bytes
/// the caller owns (`gpa.free`); null in every other frame, and when there
/// is no image. Each paste is given once: ask for files before the image
/// to prefer them where the clipboard has both.
pub fn pasteImage(c: *Context, gpa: Allocator) Allocator.Error!?[]u8 {
    if (!c.input.paste_no_text) return null;
    const image = try c.clipboard.readImage(gpa) orelse return null;
    given(c);
    return image;
}

/// The files of a paste that had no text, as `pasteImage`: paths the caller
/// owns (`dialog.freePaths`). A file manager may offer the paths as text
/// too, which a field then gets; a view that wants the files all the same
/// looks for the shortcut itself and calls `c.clipboard.readFiles`.
pub fn pasteFiles(c: *Context, gpa: Allocator) Allocator.Error!?[][]u8 {
    if (!c.input.paste_no_text) return null;
    const files = try c.clipboard.readFiles(gpa) orelse return null;
    given(c);
    return files;
}

fn given(c: *Context) void {
    c.input.paste_no_text = false;
    c.changed = true;
}

/// A clipboard's file paths as a backend gathers them, within the limits.
pub const PathList = struct {
    gpa: Allocator,
    list: std.ArrayList([]u8) = .empty,
    bytes: usize = 0,
    too_large: bool = false,

    pub fn deinit(self: *PathList) void {
        for (self.list.items) |path| self.gpa.free(path);
        self.list.deinit(self.gpa);
    }

    /// Copies `path`.
    pub fn add(self: *PathList, path: []const u8) Allocator.Error!void {
        if (self.too_large or self.list.items.len == max_files or path.len > max_path_bytes - self.bytes) {
            self.too_large = true;
            return;
        }
        try self.list.ensureUnusedCapacity(self.gpa, 1);
        self.list.appendAssumeCapacity(try self.gpa.dupe(u8, path));
        self.bytes += path.len;
    }

    /// The paths, now the caller's; null when there are none, or too many.
    pub fn take(self: *PathList) Allocator.Error!?[][]u8 {
        if (self.too_large or self.list.items.len == 0) return null;
        return try self.list.toOwnedSlice(self.gpa);
    }
};

/// Desktop text paste. A single-line field replaces each CR and LF with
/// a space. A multiline editor treats CRLF and bare CR as one line break.
pub fn normalizePaste(text: []u8, multiline: bool) []u8 {
    var n: usize = 0;
    const newline: u8 = if (multiline) '\n' else ' ';
    var cr = false;
    for (text) |ch| {
        if (!(multiline and cr and ch == '\n')) {
            text[n] = if (ch == '\n' or ch == '\r') newline else ch;
            n += 1;
        }
        cr = ch == '\r';
    }
    return text[0..n];
}

test "Desktop clipboard preserves lines only for multiline fields" {
    var one = "中\r\n文\rA\nB".*;
    var many = one;
    try std.testing.expectEqualStrings("中  文 A B", normalizePaste(&one, false));
    try std.testing.expectEqualStrings("中\n文\nA\nB", normalizePaste(&many, true));
}

test "a clipboard's paths past a limit are none, not some" {
    const gpa = std.testing.allocator;
    var many: PathList = .{ .gpa = gpa };
    defer many.deinit();
    for (0..max_files) |_| try many.add("/a");
    try std.testing.expect(!many.too_large);
    try many.add("/a");
    try std.testing.expect(try many.take() == null);

    var long: PathList = .{ .gpa = gpa };
    defer long.deinit();
    try long.add("/a");
    const path = try gpa.alloc(u8, max_path_bytes);
    defer gpa.free(path);
    @memset(path, 'a');
    try long.add(path);
    try std.testing.expect(try long.take() == null);
}
