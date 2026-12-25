//! Where nanoui's own text (`text_tt.zig`) breaks lines.
const std = @import("std");
const tt = @import("text_tt.zig");
const types = @import("types.zig");

test "a closing mark takes the character before it to the next line" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "中文中文中文。";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(s, style) - ts.width("。", style) / 2);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("文。", s[lines[1].start..lines[1].end]);
}

test "ideographs after a Latin word fill the line instead of breaking at its space" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "连接 Agent 或 API，然后继续发送中文消息并等待回复完成";
    const first = "连接 Agent 或 API，然后继续";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(first, style) + 1);
    try std.testing.expect(lines.len >= 2);
    try std.testing.expectEqualStrings(first, s[lines[0].start..lines[0].end]);
}

test "Latin text still wraps only at spaces" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "alpha beta gamma";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width("alpha beta", style) + 1);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("gamma", s[lines[1].start..lines[1].end]);
}
