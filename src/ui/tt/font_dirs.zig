//! Where the user's own font folders are.
const std = @import("std");
const builtin = @import("builtin");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

pub fn env(name: [*:0]const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const v = getenv(name) orelse return null;
    return std.mem.span(v);
}

extern "kernel32" fn ExpandEnvironmentStringsW(src: [*:0]const u16, dst: [*]u16, size: u32) callconv(.winapi) u32;

/// The current user's own fonts on Windows, `%LOCALAPPDATA%\Microsoft\Windows\Fonts`,
/// in `buf`; null where there is no such folder to name.
pub fn userFontDir(buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    // A code unit is at most three bytes of WTF-8: no more than `buf` takes.
    var wide: [341]u16 = undefined;
    const room: u32 = @intCast(@min(wide.len, buf.len / 3));
    const n = ExpandEnvironmentStringsW(std.unicode.utf8ToUtf16LeStringLiteral("%LOCALAPPDATA%\\Microsoft\\Windows\\Fonts"), &wide, room);
    // The count includes the terminator; a variable not set stays unexpanded.
    if (n < 2 or n > room or wide[0] == '%') return null;
    const dir = buf[0..std.unicode.wtf16LeToWtf8(buf, wide[0 .. n - 1])];
    return if (std.fs.path.isAbsolute(dir)) dir else null;
}
