//! Pictures that move: GIFs with more than one frame, of `images.zig`. When a
//! paint ends, each one in view shows the frame its clock is at, written over
//! the last one where it is in the atlas, and `Images.next_in` says when the
//! soonest next one is due (`frame.zig` asks for that frame).
//!
//! One that isn't in view stands still and asks for nothing; it goes on from
//! where it was. One drawn only in the retained-scroll skirt keeps the scene
//! from being shifted (`Images.skipped`): shifted into view it wouldn't be
//! painted, and so never start.
//!
//! All players together hold at most `max_bytes`. When a GIF in view needs room
//! those not drawn go, the longest unseen first, and start over when they come
//! back; if that isn't enough it shows its first frame, still.
//!
//! What the worst files take of the UI's thread is a part of it: a paint reads
//! no more frames once it did `max_read` of work, and after it none is read for
//! `rest` seconds a pixel. The longest due goes first, so all go on, but large
//! GIFs with short delays play slower than they ask.
const std = @import("std");
const gif = @import("gif_decode.zig");
const anim = @import("gif_anim.zig");
const decode = @import("images_decode.zig");
const images = @import("images.zig");
const Images = images.Images;

pub const max_bytes: u64 = 16 * 1024 * 1024;
/// Reading a pixel takes up to about 25 ns (noise, the worst there is). At a
/// twentieth of a second a megapixel, 500 × 300 still plays at any delay.
const rest: f64 = 50e-9;
/// The work after which a paint begins no other frame, in pixels: two of the
/// largest at most.
const max_read: u64 = anim.max_pixels;
/// The longest rest, whatever was read and wherever the clock went.
const max_rest: f64 = 1;
/// The soonest a frame is asked for: many GIFs, each due at its own moment,
/// don't build the view more often than this.
const min_wait: f64 = 1.0 / 60.0;
/// A timer may fire this much early: the frame is due all the same.
pub const early: f64 = 0.002;
/// GIFs known not to play, remembered at most.
const max_stills = 2048;

const Playing = struct {
    player: anim.Player,
    /// When the next frame is due; null once the last one shows.
    due: ?f64,
    /// Which picture this is, unlike any other step of any GIF.
    step: u64,
    /// The last paint that drew it.
    last_frame: u64,
};

pub const State = struct {
    /// By picture key.
    players: std.AutoHashMapUnmanaged(u64, Playing) = .empty,
    stills: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// What the players may hold (`gif_anim.cost`).
    bytes: u64 = 0,
    steps: u64 = 0,
    /// The work of this paint in pixels read, and when the next may read.
    read: u64 = 0,
    rest_until: f64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        var it = s.players.valueIterator();
        while (it.next()) |p| p.player.deinit(gpa);
        s.players.deinit(gpa);
        s.stills.deinit(gpa);
    }

    fn nextStep(s: *State) u64 {
        s.steps += 1;
        return s.steps;
    }

    /// Whether another frame may be read now.
    fn ready(s: *const State, now: f64) bool {
        return s.read < max_read and now + early >= s.rest_until;
    }

    /// Those yet to start first, then the longest due.
    fn before(s: *const State, a: images.Drawn, b: images.Drawn) bool {
        return s.dueOf(a) < s.dueOf(b);
    }

    fn dueOf(s: *const State, d: images.Drawn) f64 {
        const p = s.players.getPtr(d.sk.key) orelse return -std.math.inf(f64);
        return p.due orelse std.math.inf(f64);
    }

    /// Lets go of players this paint doesn't draw until `need` bytes fit.
    fn makeRoom(s: *State, gpa: std.mem.Allocator, need: u64, frame: u64) bool {
        while (s.bytes + need > max_bytes) {
            var oldest: ?u64 = null;
            var age: u64 = 0;
            var it = s.players.iterator();
            while (it.next()) |kv| {
                const unseen = frame -% kv.value_ptr.last_frame;
                if (unseen <= age) continue;
                age = unseen;
                oldest = kv.key_ptr.*;
            }
            var gone = s.players.fetchRemove(oldest orelse return false).?.value;
            s.bytes -= anim.cost(gone.player.size);
            gone.player.deinit(gpa);
        }
        return true;
    }

    /// The player of `key`, made on its first use. Null: it shows still.
    fn get(s: *State, gpa: std.mem.Allocator, key: u64, bytes: []const u8, frame: u64, now: f64) ?*Playing {
        if (s.players.getPtr(key)) |p| return p;
        if (s.stills.contains(key)) return null;
        const screen = gif.readScreen(bytes) orelse return null;
        const first = gif.nextFrame(bytes, screen, screen.next) catch return null;
        s.read += anim.walked(first.data);
        const size = gif.canvas(screen, first);
        // One too large by itself is `init`'s to refuse, for good.
        const need = anim.cost(size);
        if (need < max_bytes and !s.makeRoom(gpa, need, frame)) return null;
        s.players.ensureUnusedCapacity(gpa, 1) catch return null;
        // The search for a second frame may walk the whole file.
        s.read += anim.walked(bytes.len);
        var player = anim.Player.init(gpa, bytes) catch |e| {
            if (e == error.OutOfMemory) return null;
            if (s.stills.count() >= max_stills) s.stills.clearRetainingCapacity();
            s.stills.put(gpa, key, {}) catch {};
            return null;
        };
        s.bytes += need;
        s.took(&player);
        s.players.putAssumeCapacity(key, .{ .player = player, .due = now + player.delay, .step = s.nextStep(), .last_frame = frame });
        return s.players.getPtr(key);
    }

    fn took(s: *State, player: *anim.Player) void {
        s.read += player.work;
        player.work = 0;
    }

    /// Goes on to the frame due at `now`: one at most, so a GIF back in view,
    /// or late, goes on from where it was.
    fn advance(s: *State, gpa: std.mem.Allocator, p: *Playing, bytes: []const u8, now: f64) void {
        const due = p.due orelse return;
        if (now + early >= due) {
            if (!s.ready(now)) return;
            // Out of memory: the same frame, once more.
            p.player.advance(gpa, bytes) catch {};
            s.took(&p.player);
            if (p.player.done) {
                p.due = null;
                return;
            }
            p.step = s.nextStep();
            const next = due + p.player.delay;
            p.due = if (next > now) next else now + p.player.delay;
        } else {
            // The clock may be another window's, or a test's, begun again.
            p.due = @min(due, now + p.player.delay);
        }
    }
};

/// Ends a paint for the pictures that move, those the atlas has.
pub fn update(im: *Images) void {
    const gpa = im.pixelGpa();
    const s = &im.anims;
    for (im.drawn.items) |d| if (s.players.getPtr(d.sk.key)) |p| {
        p.last_frame = im.frame;
    };
    s.read = 0;
    if (im.clock) |now| s.rest_until = @min(s.rest_until, now + max_rest);
    if (s.players.count() > 0) std.mem.sort(images.Drawn, im.drawn.items, @as(*const State, s), State.before);
    for (im.drawn.items) |d| {
        const bytes = switch (d.src) {
            .encoded => |b| b,
            else => continue,
        };
        if (!gif.matches(bytes)) continue;
        const ke = im.entries.getPtr(d.sk) orelse continue;
        if (ke.entry == null) continue;
        const now = im.clock orelse {
            // Reduce Motion: the first frame, which is what was packed.
            if (ke.step == 0) continue;
            const p = s.get(gpa, d.sk.key, bytes, im.frame, 0) orelse continue;
            if (p.player.index != 0) {
                p.player.restart(gpa, bytes) catch continue;
                p.player.replayed = 0;
                p.due = 0;
                p.step = s.nextStep();
            }
            show(im, ke, p);
            continue;
        };
        if (!d.shown) {
            const over = if (s.players.getPtr(d.sk.key)) |p| p.due == null else s.stills.contains(d.sk.key);
            if (!over) im.skipped = true;
            continue;
        }
        if (!s.ready(now) and !s.players.contains(d.sk.key)) {
            if (!s.stills.contains(d.sk.key)) ask(im, min_wait);
            continue;
        }
        const p = s.get(gpa, d.sk.key, bytes, im.frame, now) orelse continue;
        s.advance(gpa, p, bytes, now);
        show(im, ke, p);
        if (p.due) |due| ask(im, @max(due - now, min_wait));
    }
    const now = im.clock orelse return;
    if (s.read > 0) s.rest_until = now + @min(rest * @as(f64, @floatFromInt(s.read)), max_rest);
    if (im.next_in) |wait| im.next_in = @max(wait, @as(f32, @floatCast(s.rest_until - now)));
}

fn ask(im: *Images, wait: f64) void {
    im.next_in = @min(im.next_in orelse std.math.inf(f32), @as(f32, @floatCast(wait)));
}

/// Writes the frame `p` is at over what the atlas shows of it.
fn show(im: *Images, ke: *images.KeptEntry, p: *const Playing) void {
    if (ke.step == p.step) return;
    const w = ke.at[2];
    const h = ke.at[3];
    const from = p.player.size;
    const canvas = p.player.canvas;
    if (w == from.width and h == from.height) {
        im.write(canvas, ke.at, true);
    } else {
        const gpa = im.pixelGpa();
        const scaled = gpa.alloc(u8, @as(usize, w) * h * 4) catch return;
        defer gpa.free(scaled);
        decode.scale(scaled, w, h, canvas, from.width, from.height);
        im.write(scaled, ke.at, true);
    }
    ke.step = p.step;
}

test {
    _ = @import("tests_images_anim.zig");
}
