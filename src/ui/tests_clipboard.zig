//! The same editor receives each desktop backend's native shortcuts.
const ui = @import("ui.zig");
const testing = @import("std").testing;

pub const Editor = struct {
    buf: ui.TextBuffer = .{},
    claim: bool = true,
    taken: usize = 0,
    multiline: bool = false,
    password: bool = false,
    /// No field at all, so nothing to paste text into.
    bare: bool = false,
    image: ?[]u8 = null,
    image_limit: ?usize = null,

    pub fn view(self: *Editor, c: *ui.Context) void {
        if (self.claim and c.shortcut(.{ .key = 'v', .cmd = true })) self.taken += 1;
        if (self.image_limit) |n| c.clipboard.image_limit = n;
        if (c.pasteImage(testing.allocator) catch null) |png| self.image = png;
        if (self.bare) return;
        if (self.multiline) {
            _ = ui.textArea(c, &self.buf, .{});
        } else {
            _ = ui.textField(c, &self.buf, .{ .password = self.password });
        }
    }
};
