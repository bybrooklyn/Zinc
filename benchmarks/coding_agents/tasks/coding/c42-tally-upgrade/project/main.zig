const std = @import("std");
const parse = @import("parse.zig");
const Money = @import("money.zig").Money;

const Row = struct {
    name: []const u8,
    qty: i64,
    value: i64,
};

fn order(_: void, a: Row, b: Row) std.math.Order {
    if (a.value != b.value) return std.math.order(b.value, a.value);
    return std.mem.order(u8, a.name, b.name);
}

fn die(code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("tally: " ++ fmt ++ "\n", args) catch {};
    std.process.exit(code);
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    var top: usize = std.math.maxInt(usize);
    if (args.len == 4 and std.mem.eql(u8, args[2], "--top")) {
        top = std.fmt.parseInt(usize, args[3], 10) catch die(64, "usage: tally FILE [--top N]", .{});
    } else if (args.len != 2) die(64, "usage: tally FILE [--top N]", .{});

    const text = std.fs.cwd().readFileAlloc(allocator, args[1], 1 << 24) catch die(1, "cannot read {s}", .{args[1]});
    defer allocator.free(text);

    var bad: usize = 0;
    const moves = parse.parseAll(allocator, text, &bad) catch die(2, "line {d}: bad line", .{bad});
    defer moves.deinit();

    var sums = std.StringArrayHashMap(Row).init(allocator);
    defer sums.deinit();
    for (moves.items) |m| {
        const entry = try sums.getOrPut(m.item);
        if (!entry.found_existing) entry.value_ptr.* = .{ .name = m.item, .qty = 0, .value = 0 };
        entry.value_ptr.qty += m.qty;
        entry.value_ptr.value += m.qty * m.cents;
    }

    var queue = std.PriorityQueue(Row, void, order).init(allocator, {});
    defer queue.deinit();
    var total: i64 = 0;
    for (sums.values()) |row| {
        try queue.add(row);
        total += row.value;
    }

    var buffered = std.io.bufferedWriter(std.io.getStdOut().writer());
    const out = buffered.writer();
    var printed: usize = 0;
    while (queue.removeOrNull()) |row| {
        if (printed == top) break;
        try out.print("{s} {d} {}\n", .{ row.name, row.qty, Money{ .cents = row.value } });
        printed += 1;
    }
    try out.print("total {}\n", .{Money{ .cents = total }});
    try buffered.flush();
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
