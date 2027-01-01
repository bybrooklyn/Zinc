const std = @import("std");

pub const Move = struct {
    item: []const u8,
    qty: i64,
    cents: i64,
};

/// null for a line that says nothing
pub fn parseLine(raw: []const u8) !?Move {
    const line = std.mem.trimRight(u8, raw, "\r");
    if (line.len == 0 or line[0] == '#') return null;
    var it = std.mem.split(u8, line, ";");
    const item = it.next() orelse return error.BadLine;
    const qty = it.next() orelse return error.BadLine;
    const cents = it.next() orelse return error.BadLine;
    if (it.next() != null or item.len == 0) return error.BadLine;
    return Move{
        .item = item,
        .qty = std.fmt.parseInt(i64, qty, 10) catch return error.BadLine,
        .cents = std.fmt.parseInt(i64, cents, 10) catch return error.BadLine,
    };
}

/// All moves of a text; `bad` gets the number of the line that could not be read.
pub fn parseAll(allocator: std.mem.Allocator, text: []const u8, bad: *usize) !std.ArrayList(Move) {
    var list = std.ArrayList(Move).init(allocator);
    errdefer list.deinit();
    var lines = std.mem.split(u8, text, "\n");
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        const move = parseLine(line) catch |e| {
            bad.* = n;
            return e;
        };
        if (move) |m| try list.append(m);
    }
    return list;
}

test "a line" {
    const m = (try parseLine("lamp;2;1250\r")).?;
    try std.testing.expectEqualStrings("lamp", m.item);
    try std.testing.expectEqual(@as(i64, 1250), m.cents);
}

test "a text" {
    var bad: usize = 0;
    var list = try parseAll(std.testing.allocator, "a;1;2\n# c\n\nb;-1;3\n", &bad);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectError(error.BadLine, parseAll(std.testing.allocator, "a;1;2\nb;x;3\n", &bad));
    try std.testing.expectEqual(@as(usize, 2), bad);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
