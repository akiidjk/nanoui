//! The search for a face that has a character: the fallback families, then
//! any face. A face's character map answers; the rest of the font is read
//! only when it has the character and nanoui is to draw it.
const std = @import("std");
const font = @import("font.zig");
const fontmap = @import("fontmap.zig");
const families = @import("font_families.zig");
const emoji = @import("../glyph_fallback.zig").presentsEmoji;
const Db = @import("fontdb.zig").Db;

/// `host`: what the system draws in color is passed by.
pub fn find(db: *Db, cp: u21, weight: u16, host: bool) ?u32 {
    for (families.fallbacks) |n| if (db.family(n, weight, false)) |face| {
        const has = draws(db, face, cp, host) orelse continue;
        // Only a new face: adding one may put the map, searched below, in another order.
        if (!db.loaded.contains(face)) db.loaded.put(db.gpa, face, null) catch continue;
        if (has and usable(db, face, cp)) return face;
    };
    // Any face at all: those known first, then the rest.
    var it = db.loaded.keyIterator();
    while (it.next()) |key| {
        const face = key.*;
        if (db.faces.items[face].private) continue;
        if ((draws(db, face, cp, host) orelse false) and usable(db, face, cp)) return face;
    }
    // A few dozen at most.
    var tries: usize = 0;
    for (0..db.faces.items.len) |i| {
        if (tries >= 48) break;
        if (db.loaded.contains(@intCast(i)) or db.faces.items[i].private) continue;
        if (host and emoji(cp) and db.faces.items[i].memory == null) {
            db.passed_by = true;
            continue;
        }
        if (i > 0 and std.mem.eql(u8, db.faces.items[i - 1].style.name(), db.faces.items[i].style.name())) continue;
        tries += 1;
        if ((draws(db, @intCast(i), cp, host) orelse false) and usable(db, @intCast(i), cp)) return @intCast(i);
    }
    return null;
}

/// Whether the face, read whole, is a font and still has `cp`: its file may
/// have changed since its character map was read.
fn usable(db: *Db, face: u32, cp: u21) bool {
    const f = db.load(face) orelse return false;
    return f.glyphIndex(cp) != 0;
}

/// Whether `Db.fallback` may answer with `face` for `cp`, null when it can't
/// be read. A color font the app brought is the app's to draw, not the system's.
fn draws(db: *Db, face: u32, cp: u21, host: bool) ?bool {
    const f = db.faces.items[face];
    const color = color: {
        if (db.loaded.get(face)) |held| if (held) |l| {
            if (l.font.glyphIndex(cp) == 0) return false;
            break :color l.font.t.color;
        };
        if (f.memory) |m| {
            const brought = font.Font.init(m, f.index) catch return null;
            if (brought.glyphIndex(cp) == 0) return false;
            break :color brought.t.color;
        }
        if (cp > 0x10ffff) return false;
        if (db.blocks.getPtr(face)) |b| if (!b.isSet(cp / 64)) return false;
        const probe = fontmap.readCmap(db.io, db.gpa, f.path, f.index) catch {
            db.discardFailedFace(face);
            return null;
        };
        defer db.gpa.free(probe.table);
        if (!db.blocks.contains(face)) db.blocks.put(db.gpa, face, probe.cmap.blocks()) catch {};
        if (probe.cmap.glyph(cp) == 0) return false;
        break :color probe.color;
    };
    const left = host and (color or emoji(cp)) and f.memory == null;
    db.passed_by = db.passed_by or left;
    return !left;
}
