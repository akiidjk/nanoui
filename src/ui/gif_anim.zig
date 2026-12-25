//! A GIF's frames, one at a time, on every platform (`images_anim.zig` shows
//! them). A player keeps the picture as it is now, not every frame of it: what
//! a GIF costs is its size, however many frames it has.
//!
//! The file is a stranger's. What bounds it:
//! - `max_pixels`: a larger GIF never plays (its first frame shows, still), and
//!   a later frame larger than that ends the animation before it.
//! - `max_frames`: the animation is cut there, and loops from its start.
//! - Memory: the canvas, as much again once a frame asks to be undone
//!   (`cost` counts both), and a byte a pixel while a frame is read.
//! - Time: one step reads one frame, whose codes `drawFrame` limits; `work`
//!   adds up what steps cost, for `images_anim.zig` to rest after.
//! A later frame that is cut short or corrupt ends the animation before it: it
//! is read whole before the canvas is touched.
const std = @import("std");
const gif = @import("gif_decode.zig");
const Allocator = std.mem.Allocator;

/// The most pixels a GIF that plays has: 1280 × 720, and a little more.
pub const max_pixels = 1024 * 1024;
pub const max_frames = 2048;

/// What a player of this size may hold, in bytes, itself included.
pub fn cost(s: gif.Size) u64 {
    return @as(u64, s.width) * s.height * 8 + 1024;
}

/// Seconds a frame is shown for. 0 and 10 ms are browsers' 100 ms (files that
/// say so were made for viewers that couldn't go faster); every other delay is
/// kept, so none is under 20 ms.
pub fn seconds(hundredths: u32) f32 {
    return if (hundredths < 2) 0.1 else @as(f32, @floatFromInt(hundredths)) / 100;
}

/// What walking past `n` bytes costs, in pixels read.
pub fn walked(n: usize) u64 {
    return n / 16;
}

const Rect = struct { x0: usize = 0, y0: usize = 0, x1: usize = 0, y1: usize = 0 };

pub const Player = struct {
    size: gif.Size,
    /// The picture now: premultiplied BGRA, `width * 4` bytes a row.
    canvas: []u8,
    /// The canvas before a frame that is to be undone; empty until one is.
    saved: []u8 = &.{},
    /// The frame shown, from 0, and for how many seconds.
    index: u32 = 0,
    delay: f32 = 0,
    /// The last frame of the last loop is shown: nothing follows.
    done: bool = false,
    /// Where the blocks after the frame shown start.
    at: usize = 0,
    disposal: gif.Disposal = .keep,
    rect: Rect = .{},
    /// Times to play it again after the first (0: forever); null, without a
    /// loop count in the file, is once, as in browsers.
    loops: ?u16,
    replayed: u16 = 0,
    /// What was done since the owner last cleared it, in pixels read.
    work: u64 = 0,

    /// The first frame, ready. `Static` if there is no other.
    pub fn init(gpa: Allocator, bytes: []const u8) error{ Static, TooLarge, OutOfMemory }!Player {
        const screen = gif.readScreen(bytes) orelse return error.Static;
        const first = gif.nextFrame(bytes, screen, screen.next) catch return error.Static;
        const after = gif.skipBlocks(bytes, first.data + 1) catch return error.Static;
        const second = gif.nextFrame(bytes, screen, after) catch return error.Static;
        const s = gif.canvas(screen, first);
        if (s.width == 0 or s.height == 0) return error.Static;
        if (@as(u64, s.width) * s.height > max_pixels) return error.TooLarge;
        var p: Player = .{
            .size = s,
            .canvas = try gpa.alloc(u8, @as(usize, s.width) * s.height * 4),
            .loops = second.loops orelse first.loops,
        };
        errdefer p.deinit(gpa);
        try p.restart(gpa, bytes);
        return p;
    }

    pub fn deinit(p: *Player, gpa: Allocator) void {
        gpa.free(p.canvas);
        gpa.free(p.saved);
        p.* = undefined;
    }

    /// Back to the first frame. On error nothing changed.
    pub fn restart(p: *Player, gpa: Allocator, bytes: []const u8) error{OutOfMemory}!void {
        const screen = gif.readScreen(bytes) orelse return p.stop();
        const f = gif.nextFrame(bytes, screen, screen.next) catch return p.stop();
        try p.reserve(gpa, f);
        p.work += walked(f.data) + p.canvas.len / 4;
        @memset(p.canvas, 0);
        p.place(bytes, f);
        // Cut short or bad, it keeps the rows that were read, as a still does.
        var painter = p.brush(bytes, f);
        _ = gif.drawFrame(bytes, f, &painter);
        p.index = 0;
        p.done = false;
    }

    /// The next frame, or the first again if the GIF loops; else `done`. On
    /// error nothing changed.
    pub fn advance(p: *Player, gpa: Allocator, bytes: []const u8) error{OutOfMemory}!void {
        if (p.done) return;
        p.next(gpa, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => {
                const again = if (p.loops) |n| n == 0 or p.replayed < n else false;
                if (p.index == 0 or !again) return p.stop();
                try p.restart(gpa, bytes);
                p.replayed +|= 1;
            },
        };
    }

    fn stop(p: *Player) void {
        p.done = true;
    }

    fn next(p: *Player, gpa: Allocator, bytes: []const u8) error{ Corrupt, OutOfMemory }!void {
        if (p.index + 1 >= max_frames) return error.Corrupt;
        const screen = gif.readScreen(bytes) orelse return error.Corrupt;
        const f = gif.nextFrame(bytes, screen, p.at) catch |e| {
            p.work += walked(bytes.len - p.at);
            return e;
        };
        p.work += walked(f.data - p.at);
        const area = @as(u64, f.width) * f.height;
        if (area > max_pixels) return error.Corrupt;
        var read: Indices = .{ .buf = try gpa.alloc(u8, @intCast(area)) };
        defer gpa.free(read.buf);
        // Either may be the larger; reading and showing share the price.
        p.work += @max(area, p.canvas.len / 4);
        if (!gif.drawFrame(bytes, f, &read)) return error.Corrupt;
        try p.reserve(gpa, f);
        switch (p.disposal) {
            .keep => {},
            .background => p.clear(),
            .previous => p.copy(p.canvas, p.saved),
        }
        p.place(bytes, f);
        var painter = p.brush(bytes, f);
        for (read.buf[0..read.len]) |i| painter.put(i);
        p.index += 1;
    }

    /// Room to undo `f` with, before anything changes.
    fn reserve(p: *Player, gpa: Allocator, f: gif.Frame) error{OutOfMemory}!void {
        if (f.disposal == .previous and p.saved.len == 0) p.saved = try gpa.alloc(u8, p.canvas.len);
    }

    /// Makes `f`, about to be drawn, the frame shown.
    fn place(p: *Player, bytes: []const u8, f: gif.Frame) void {
        const w = p.size.width;
        const h = p.size.height;
        p.rect = .{ .x0 = @min(f.x, w), .y0 = @min(f.y, h), .x1 = @min(f.x + f.width, w), .y1 = @min(f.y + f.height, h) };
        p.disposal = f.disposal;
        p.delay = seconds(f.delay);
        p.at = gif.skipBlocks(bytes, f.data + 1) catch bytes.len;
        p.work += walked(p.at - f.data);
        if (f.disposal == .previous) p.copy(p.saved, p.canvas);
    }

    fn brush(p: *Player, bytes: []const u8, f: gif.Frame) gif.Painter {
        return .{ .bytes = bytes, .frame = f, .out = p.canvas, .canvas = p.size };
    }

    fn row(p: *const Player, y: usize) [2]usize {
        const start = y * p.size.width * 4;
        return .{ start + p.rect.x0 * 4, start + p.rect.x1 * 4 };
    }

    fn clear(p: *Player) void {
        for (p.rect.y0..p.rect.y1) |y| {
            const r = p.row(y);
            @memset(p.canvas[r[0]..r[1]], 0);
        }
    }

    fn copy(p: *const Player, to: []u8, from: []const u8) void {
        for (p.rect.y0..p.rect.y1) |y| {
            const r = p.row(y);
            @memcpy(to[r[0]..r[1]], from[r[0]..r[1]]);
        }
    }
};

/// A frame's palette indices, kept until all of them are known to be good.
const Indices = struct {
    buf: []u8,
    len: usize = 0,
    full: bool = false,

    pub fn put(s: *Indices, index: u8) void {
        if (s.full) return;
        s.buf[s.len] = index;
        s.len += 1;
        s.full = s.len == s.buf.len;
    }
};

test {
    _ = @import("gif_anim_test.zig");
}
