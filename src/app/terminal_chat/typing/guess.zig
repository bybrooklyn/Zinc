//! How well a name answers what was typed of it, for the menu (menu.zig): its start, a word's start
//! in it, letters anywhere in it, its letters in order, and, for a command, one slip of the hand.
const std = @import("std");
const letters = @import("../../../agent_tools/files/letters.zig");
const off = @import("../slash_commands/commands.zig").off;

/// How well `name` answers `q`, higher is better; null: not at all. First its start, then a
/// word's start in it, then anywhere, then the letters in order.
pub fn score(name: []const u8, q: []const u8) ?i32 {
    if (q.len == 0) return 0;
    const len: i32 = @intCast(@min(name.len, 200));
    if (std.ascii.startsWithIgnoreCase(name, q)) return 1000 - len;
    if (std.ascii.findIgnoreCase(name, q)) |i|
        return (if (std.mem.indexOfScalar(u8, "/_-. ", name[i - 1]) != null) @as(i32, 800) else 600) - len;
    if (q.len < 2) return null;
    var k: usize = 0;
    var gaps: i32 = 0;
    for (name) |c| {
        if (k < q.len and std.ascii.toLower(c) == std.ascii.toLower(q[k])) k += 1 else if (k > 0 and k < q.len) gaps += 1;
    }
    return if (k == q.len) @max(300 - 4 * gaps - @divTrunc(len, 4), 1) else null;
}

/// The same, also when one of them has its marks apart (letters.zig).
pub fn alike(name: []const u8, q: []const u8) ?i32 {
    if (score(name, q)) |s| return s;
    if (letters.plain(q) or letters.plain(name)) return null;
    var b: [2][2048]u8 = undefined;
    return score(letters.apart(&b[0], name) orelse return null, letters.apart(&b[1], q) orelse return null);
}

pub fn inWords(desc: []const u8, q: []const u8) bool {
    if (q.len < 3) return false;
    const i = std.ascii.findIgnoreCase(desc, q) orelse return false;
    return i == 0 or desc[i - 1] == ' ';
}

/// One letter too many, too few, wrong or swapped with the next, in the name or in its beginning.
pub fn slip(name: []const u8, q: []const u8) bool {
    var b: [2][24]u8 = undefined;
    if (q.len < 3 or q.len > b[0].len) return false;
    const typed = std.ascii.lowerString(&b[0], q);
    const whole = std.ascii.lowerString(&b[1], name[0..@min(name.len, b[1].len)]);
    var n = q.len - 1;
    while (n <= @min(q.len + 1, whole.len)) : (n += 1) if (off(typed, whole[0..n]) == 1) return true;
    return false;
}

test "one slip of the hand still names it, two do not" {
    for ([_][2][]const u8{ .{ "model", "modle" }, .{ "model", "mdoe" }, .{ "compact", "conpact" }, .{ "compact", "comppa" }, .{ "undo", "undp" }, .{ "resume", "Resmue" }, .{ "clear", "xclear" } }) |x| {
        errdefer std.debug.print("{s}\n", .{x[1]});
        try std.testing.expect(slip(x[0], x[1]));
    }
    for ([_][2][]const u8{ .{ "model", "mo" }, .{ "find", "files" }, .{ "stats", "style" }, .{ "undo", "red" }, .{ "compact", "deploy" } }) |x| try std.testing.expect(!slip(x[0], x[1]));
}
