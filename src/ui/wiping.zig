//! An allocator over another one that zeroes what it gives back, for
//! pictures and text that may be private (a message, a screenshot): freed
//! memory keeps its bytes until something else is put there. A block may
//! come from either allocator and go back to the other.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// `child` is only pointed at, so it has to stay where it is while the
/// allocator is used; what was allocated may outlive it.
pub fn wiping(child: *const Allocator) Allocator {
    return .{ .ptr = @constCast(child), .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn of(ctx: *anyopaque) Allocator {
    return @as(*const Allocator, @ptrCast(@alignCast(ctx))).*;
}

fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
    return of(ctx).rawAlloc(len, a, ra);
}

/// Only grows. What a block shrinks by can't be wiped before the child
/// agrees nor touched after, so the caller copies and frees instead.
fn resize(ctx: *anyopaque, mem: []u8, a: Alignment, len: usize, ra: usize) bool {
    return len >= mem.len and of(ctx).rawResize(mem, a, len, ra);
}

/// In place or not at all: a child that moves a block frees the old one.
fn remap(ctx: *anyopaque, mem: []u8, a: Alignment, len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, mem, a, len, ra)) mem.ptr else null;
}

fn free(ctx: *anyopaque, mem: []u8, a: Alignment, ra: usize) void {
    std.crypto.secureZero(u8, mem);
    of(ctx).rawFree(mem, a, ra);
}

/// For tests: counts the blocks of `at_least` bytes given back, and those
/// not wiped. A plain `Allocator.free` is seen in a safe build too: it fills
/// a block with 0xaa, not zeros.
pub const Watch = struct {
    child: Allocator = std.testing.allocator,
    at_least: usize = 1,
    freed: usize = 0,
    unwiped: usize = 0,

    pub fn allocator(w: *Watch) Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = watchAlloc, .resize = watchResize, .remap = watchRemap, .free = watchFree } };
    }

    /// Something was freed, all of it wiped.
    pub fn expectWiped(w: *const Watch) !void {
        try std.testing.expect(w.freed > 0);
        try std.testing.expectEqual(0, w.unwiped);
    }

    fn see(w: *Watch, mem: []const u8) void {
        if (mem.len < w.at_least) return;
        w.freed += 1;
        if (!std.mem.allEqual(u8, mem, 0)) w.unwiped += 1;
    }

    fn watchAlloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, a, ra);
    }

    fn watchResize(_: *anyopaque, mem: []u8, _: Alignment, len: usize, _: usize) bool {
        return len == mem.len;
    }

    fn watchRemap(ctx: *anyopaque, mem: []u8, a: Alignment, len: usize, ra: usize) ?[*]u8 {
        return if (watchResize(ctx, mem, a, len, ra)) mem.ptr else null;
    }

    fn watchFree(ctx: *anyopaque, mem: []u8, a: Alignment, ra: usize) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.see(mem);
        w.child.rawFree(mem, a, ra);
    }
};

test "what a wiping allocator gives back is zeroed: freed, grown and shrunk" {
    var watch: Watch = .{};
    const child = watch.allocator();
    const gpa = wiping(&child);
    var list: std.ArrayList(u8) = .empty;
    for (0..2000) |_| try list.append(gpa, 'x');
    list.shrinkAndFree(gpa, 1500);
    const bytes = try list.toOwnedSlice(gpa);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 'x'));
    const less = try gpa.realloc(bytes, 10);
    try std.testing.expectEqualStrings("xxxxxxxxxx", less);
    gpa.free(less);
    try watch.expectWiped();
}

test "a block from the child goes back through the wiping allocator, and the other way" {
    const child = std.testing.allocator;
    const gpa = wiping(&child);
    gpa.free(try child.alloc(u8, 100));
    child.free(try gpa.alloc(u8, 100));
}
