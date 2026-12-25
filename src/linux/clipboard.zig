//! The desktop CLIPBOARD selection, on GTK's main thread.
const std = @import("std");
const gtk = @import("gtk.zig");
const native = @import("clipboard_gtk.zig");
const Read = native.Read;
const limits = @import("../ui/clipboard.zig");
const PathList = limits.PathList;
const wiping = @import("../ui/wiping.zig").wiping;
const jpeg = @import("../ui/jpeg_decode.zig");
const png = @import("../ui/png.zig");
const png_decode = @import("../ui/png_decode.zig");
const dibPixelsWithin = @import("../windows/clipboard_image.zig").dibPixelsWithin;
const Pixels = @import("../ui/gpu.zig").Pixels;
const Allocator = std.mem.Allocator;
const Obj = *anyopaque;

fn board() ?Obj {
    if (!gtk.ready()) return null;
    if (gtk.v4) return gtk.v4api.gdk_display_get_clipboard(gtk.api.gdk_display_get_default() orelse return null);
    return gtk.v3.gtk_clipboard_get(gtk.v3.gdk_atom_intern("CLIPBOARD", 0));
}

var observed: ?Obj = null;
var changes: isize = 0;
// GTK 3 on X11 queues one owner-change per write, even for the same owner.
var local_owner: ?Obj = null;
var pending_writes: usize = 0;

fn changed(b: Obj, _: ?Obj) callconv(.c) void {
    if (b == observed) changes +%= 1;
}

fn ownerChanged(b: Obj, event: *const gtk.EventOwnerChange, data: ?Obj) callconv(.c) void {
    if (b != observed) return;
    if (pending_writes != 0 and event.reason == 0 and event.owner == local_owner) {
        pending_writes -= 1;
        return;
    }
    changed(b, data);
}

fn gone(_: ?Obj, b: Obj) callconv(.c) void {
    if (b != observed) return;
    observed = null;
    pending_writes = 0;
    local_owner = null;
}

/// Process-local generation since the first call. Compare for inequality
/// after GTK has dispatched events, not for the exact number of writes.
pub fn changeCount() isize {
    const b = board() orelse return 0;
    if (observed != b) {
        if (gtk.v4) gtk.connect(b, "changed", @ptrCast(&changed), null) else gtk.connect(b, "owner-change", @ptrCast(&ownerChanged), null);
        gtk.api.g_object_weak_ref(b, gone, null);
        observed = b;
    }
    return changes;
}

fn text4(b: Obj) ?[*:0]u8 {
    var r: Read = undefined;
    if (!r.begin()) return null;
    defer r.end();
    gtk.v4api.gdk_clipboard_read_text_async(b, r.cancel, Read.done, r.ticket());
    const result = r.wait() orelse return null;
    defer gtk.api.g_object_unref(result);
    return gtk.v4api.gdk_clipboard_read_text_finish(b, result, null);
}

pub fn readText(gpa: Allocator) !?[]u8 {
    const b = board() orelse return null;
    const text = (if (gtk.v4) text4(b) else gtk.v3.gtk_clipboard_wait_for_text(b)) orelse return null;
    defer gtk.api.g_free(text);
    return try gpa.dupe(u8, std.mem.span(text));
}

pub fn writeText(text: []const u8) void {
    const b = board() orelse return;
    const before = changes;
    if (gtk.v4) {
        const buf = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return;
        defer std.heap.c_allocator.free(buf);
        gtk.v4api.gdk_clipboard_set_text(b, buf);
    } else gtk.v3.gtk_clipboard_set_text(b, text.ptr, @intCast(text.len));
    // GTK 3 on Wayland may not notify the owner of its own writes.
    if (b != observed or changes != before) return;
    changes +%= 1;
    if (!gtk.v4 and gtk.v3.gdk_display_supports_selection_notification(gtk.api.gdk_display_get_default().?) != 0) {
        local_owner = gtk.v3.gdk_selection_owner_get(gtk.v3.gdk_atom_intern("CLIPBOARD", 0)) orelse return;
        pending_writes +|= 1;
    }
}

const Types = [:null]const ?[*:0]const u8;

/// What the clipboard has of the first of `types` it offers, or null past
/// `max` bytes. GTK 4 stops reading there. GTK 3 only hands over the whole.
fn readBytes(gpa: Allocator, b: Obj, types: Types, max: usize) !?[]u8 {
    if (gtk.v4) {
        const api = native.load(native.Stream4) orelse return null;
        var r: Read = undefined;
        if (!r.begin()) return null;
        defer r.end();
        return stream(gpa, api, b, &r, types, max);
    }
    const api = native.load(native.Contents3) orelse return null;
    for (types) |name| {
        const data = api.gtk_clipboard_wait_for_contents(b, gtk.v3.gdk_atom_intern(name.?, 0)) orelse continue;
        defer api.gtk_selection_data_free(data);
        const len = std.math.cast(usize, api.gtk_selection_data_get_length(data)) orelse continue;
        const bytes = api.gtk_selection_data_get_data(data) orelse continue;
        if (len == 0) continue;
        return if (len > max) null else try gpa.dupe(u8, bytes[0..len]);
    }
    return null;
}

fn stream(gpa: Allocator, api: native.Stream4, b: Obj, r: *Read, types: Types, max: usize) !?[]u8 {
    api.gdk_clipboard_read_async(b, types.ptr, 0, r.cancel, Read.done, r.ticket());
    const opened = r.wait() orelse return null;
    defer gtk.api.g_object_unref(opened);
    var selected: ?[*:0]const u8 = null;
    const input = api.gdk_clipboard_read_finish(b, opened, &selected, null) orelse return null;
    defer gtk.api.g_object_unref(input);
    // The producer may itself need this thread to supply the next chunk.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    while (true) {
        api.g_input_stream_read_bytes_async(input, 16384, 0, r.cancel, Read.done, r.ticket());
        const result = r.wait() orelse return null;
        defer gtk.api.g_object_unref(result);
        const chunk = api.g_input_stream_read_bytes_finish(input, result, null) orelse return null;
        defer api.g_bytes_unref(chunk);
        var len: usize = 0;
        const bytes = api.g_bytes_get_data(chunk, &len);
        if (len == 0) return try raw.toOwnedSlice(gpa);
        if (raw.items.len + len > max) return null;
        try raw.appendSlice(gpa, (bytes orelse return null)[0..len]);
    }
}

/// PNG, including alpha, or null for one past `ui/clipboard.zig`'s limits.
/// JPEG and BMP are converted; an owner with none of the three has no image.
/// Caller frees it.
pub fn readImage(gpa: Allocator) !?[]u8 {
    return readImageWithin(gpa, limits.max_image_bytes);
}

/// As `readImage`, and null for one of more than `max` bytes, as the
/// clipboard has it or as PNG.
pub fn readImageWithin(caller: Allocator, max: usize) !?[]u8 {
    // The copies made here are wiped; the caller frees what it gets.
    const gpa = wiping(&caller);
    const b = board() orelse return null;
    const data = try readBytes(gpa, b, &.{ "image/png", "image/jpeg", "image/bmp" }, max) orelse return null;
    return toPng(gpa, data, max);
}

/// Takes `data`. Its header says how large the image is before any of it is
/// decoded: a few bytes can stand for gigabytes of pixels. `encode` doesn't
/// compress, so the PNG is no smaller than those.
fn toPng(gpa: Allocator, data: []u8, max: usize) !?[]u8 {
    if (png_decode.validHeader(data)) {
        errdefer gpa.free(data);
        const len = png_decode.validatedLength(gpa, data) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            gpa.free(data);
            return null;
        };
        return try gpa.realloc(data, len);
    }
    defer gpa.free(data);
    const pixels: Pixels = if (jpeg.size(data)) |size| decoded: {
        if (@as(u64, size.width) * size.height > max / 4) return null;
        const d = jpeg.decode(gpa, data) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        break :decoded .{ .bytes = d.bgra, .width = d.width, .height = d.height };
    } else if (data.len > 14 and std.mem.startsWith(u8, data, "BM"))
        // After the file header, a BMP is what Windows has on its clipboard.
        try dibPixelsWithin(gpa, data[14..], max) orelse return null
    else
        return null;
    defer pixels.deinit(gpa);
    const encoded = try png.encode(gpa, pixels);
    if (encoded.len <= max) return encoded;
    gpa.free(encoded);
    return null;
}

/// Adds the local path of `uri`; one that is remote or malformed is skipped.
fn addUri(paths: *PathList, uri: []const u8) !void {
    if (!std.ascii.startsWithIgnoreCase(uri, "file:/")) return;
    var path = uri["file:".len..];
    if (std.mem.startsWith(u8, path, "//")) {
        path = path[2..];
        if (std.ascii.startsWithIgnoreCase(path, "localhost/")) path = path["localhost".len..];
    }
    if (path.len == 0 or path[0] != '/') return;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(paths.gpa);
    try decoded.ensureTotalCapacity(paths.gpa, path.len);
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var ch = path[i];
        if (ch == '?' or ch == '#') return;
        if (ch == '%') {
            if (path.len - i < 3) return;
            const hi = std.fmt.charToDigit(path[i + 1], 16) catch return;
            const lo = std.fmt.charToDigit(path[i + 2], 16) catch return;
            ch = (hi << 4) | lo;
            if (ch == '/') return;
            i += 2;
        }
        if (ch == 0) return;
        decoded.appendAssumeCapacity(ch);
    }
    if (std.unicode.utf8ValidateSlice(decoded.items)) try paths.add(decoded.items);
}

fn parseUris(paths: *PathList, raw: []const u8) !void {
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| try addUri(paths, line);
}

fn fileList(b: Obj, r: *Read, paths: *PathList) !void {
    const api = native.load(native.Files4) orelse return;
    api.gdk_clipboard_read_value_async(b, api.gdk_file_list_get_type(), 0, r.cancel, Read.done, r.ticket());
    const result = r.wait() orelse return;
    defer gtk.api.g_object_unref(result);
    const value = api.gdk_clipboard_read_value_finish(b, result, null) orelse return;
    const boxed = api.g_value_get_boxed(value) orelse return;
    const files = api.gdk_file_list_get_files(boxed);
    defer gtk.api.g_slist_free(files);
    var it = files;
    while (it) |node| : (it = node.next) {
        const uri = api.g_file_get_uri(node.data orelse continue) orelse continue;
        defer gtk.api.g_free(uri);
        try addUri(paths, std.mem.span(uri));
    }
}

const mime = "text/uri-list";

/// Absolute local UTF-8 paths in clipboard order. Free with dialog.freePaths.
pub fn readFiles(gpa: Allocator) !?[][]u8 {
    const b = board() orelse return null;
    var paths: PathList = .{ .gpa = gpa };
    defer paths.deinit();
    if (gtk.v4) {
        var r: Read = undefined;
        if (!r.begin()) return null;
        defer r.end();
        // Prefer the original URI authority before GFile can normalize it
        // away. This also works on GTK versions without GdkFileList.
        if (native.load(native.Stream4)) |api| {
            if (api.gdk_content_formats_contain_mime_type(api.gdk_clipboard_get_formats(b), mime) != 0) {
                const raw = try stream(gpa, api, b, &r, &.{mime}, limits.max_path_bytes) orelse return null;
                defer gpa.free(raw);
                try parseUris(&paths, raw);
                return paths.take();
            }
        }
        try fileList(b, &r, &paths);
    } else {
        const api = native.load(native.Files3) orelse return null;
        const uris = api.gtk_clipboard_wait_for_uris(b) orelse return null;
        defer api.g_strfreev(uris);
        var i: usize = 0;
        while (uris[i]) |uri| : (i += 1) try addUri(&paths, std.mem.span(uri));
    }
    return paths.take();
}

test "Linux clipboard GTK 4 reads the typed file list without URI negotiation" {
    const fixtures = @import("tests_clipboard.zig");
    try fixtures.offerNativeFiles();
    defer fixtures.clearNativeFiles();
    // GTK can advertise text/uri-list for a native offer too. Exercise
    // the typed fallback directly, even when readFiles prefers the URI.
    var paths: PathList = .{ .gpa = std.testing.allocator };
    defer paths.deinit();
    var r: Read = undefined;
    try std.testing.expect(r.begin());
    defer r.end();
    try fileList(board().?, &r, &paths);
    try std.testing.expectEqual(1, paths.list.items.len);
    try std.testing.expectEqualStrings("/tmp/文件 #1", paths.list.items[0]);
}

test "Linux clipboard filters remote and malformed URIs and decodes local paths once" {
    const gpa = std.testing.allocator;
    var paths: PathList = .{ .gpa = gpa };
    defer paths.deinit();
    try parseUris(&paths, "# comment\r\nhttps://host/img\nfile://remote/a\nfile:relative\nfile://\nfile:///a%00b\nfile:///bad%2Fname\nfile:///bad%gg\nfile:///%FF\n");
    try std.testing.expect(try paths.take() == null);
    try parseUris(&paths, "file:///tmp/%E4%B8%AD%20a%23%25\r\nfile://LOCALHOST/tmp/folder/\nfile:/tmp/%2520+");
    const result = (try paths.take()).?;
    defer @import("../dialog_types.zig").freePaths(gpa, result);
    try std.testing.expectEqual(3, result.len);
    try std.testing.expectEqualStrings("/tmp/中 a#%", result[0]);
    try std.testing.expectEqualStrings("/tmp/folder/", result[1]);
    try std.testing.expectEqualStrings("/tmp/%20+", result[2]);
}

test "Linux clipboard releases partially built file lists on allocation failure" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var paths: PathList = .{ .gpa = gpa };
            defer paths.deinit();
            try parseUris(&paths, "file:///tmp/one\nfile:///tmp/two%20three");
            const result = (try paths.take()).?;
            @import("../dialog_types.zig").freePaths(gpa, result);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "Linux clipboard judges an image by its header, before decoding it" {
    // Room for the file, not for pixels.
    var memory: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const gpa = fixed.allocator();
    var pixel = [_]u8{ 0, 0, 255, 255 };
    const small = try png.encode(gpa, .{ .bytes = &pixel, .width = 1, .height = 1 });
    const huge = try gpa.dupe(u8, small);
    std.mem.writeInt(u32, huge[16..20], 30000, .big);
    std.mem.writeInt(u32, huge[20..24], 30000, .big);
    std.mem.writeInt(u32, huge[29..33], std.hash.Crc32.hash(huge[12..29]), .big);
    try std.testing.expect(try toPng(gpa, huge, limits.max_image_bytes) == null);
    const frame = "\xff\xd8\xff\xc0\x00\x11\x08\x75\x30\x75\x30\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01";
    try std.testing.expectEqual(30000, jpeg.size(frame).?.width);
    try std.testing.expect(try toPng(gpa, try gpa.dupe(u8, frame), limits.max_image_bytes) == null);
    try std.testing.expect(try toPng(gpa, try gpa.dupe(u8, "II*\x00 a TIFF"), limits.max_image_bytes) == null);
    // A PNG stays as it is, less what follows its end.
    const padded = try std.mem.concat(gpa, u8, &.{ small, "extra" });
    try std.testing.expectEqualStrings(small, (try toPng(gpa, padded, limits.max_image_bytes)).?);
}

test "Linux clipboard converts a bitmap, and frees it when memory runs out" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            const bmp = @import("tests_clipboard.zig").bmp;
            const image = (try toPng(gpa, try gpa.dupe(u8, &bmp), limits.max_image_bytes)).?;
            defer gpa.free(image);
            const px = try png.decode(gpa, image);
            defer px.deinit(gpa);
            try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, px.bgra);
            const same = (try toPng(gpa, try gpa.dupe(u8, image), limits.max_image_bytes)).?;
            gpa.free(same);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "Linux clipboard refuses an image over the app's limit before converting it, and wipes it" {
    const Watch = @import("../ui/wiping.zig").Watch;
    const frame = "\xff\xd8\xff\xc0\x00\x11\x08\x00\x40\x00\x40\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01";
    const bmp = &@import("tests_clipboard.zig").bmp;
    for ([_]struct { []const u8, usize }{ .{ frame, 64 * 64 * 4 - 1 }, .{ bmp, 3 } }) |case| {
        var watch: Watch = .{};
        const child = watch.allocator();
        const gpa = wiping(&child);
        try std.testing.expect(try toPng(gpa, try gpa.dupe(u8, case[0]), case[1]) == null);
        // The source alone: nothing was decoded.
        try std.testing.expectEqual(1, watch.freed);
        try std.testing.expectEqual(0, watch.unwiped);
    }
    // Within it, the copies made on the way are wiped too.
    var watch: Watch = .{};
    const child = watch.allocator();
    const gpa = wiping(&child);
    const image = (try toPng(gpa, try gpa.dupe(u8, bmp), 1024)).?;
    try watch.expectWiped();
    gpa.free(image);
}
