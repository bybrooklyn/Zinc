//! What the providers cost, by the day: a line for each reply in ~/.zinc/spent/2026-12.log,
//! "24 anthropic 0.0123". For the Models screen; the status line counts a chat by itself.
const std = @import("std");
const pc = @import("../../sys/pc.zig");
const Pen = @import("../../sys/pen.zig").Pen;
const Allocator = std.mem.Allocator;

pub const Day = struct { year: u32, month: u32, day: u32 };

/// Today where the user is.
pub fn today() Day {
    var ts: pc.c.timespec = undefined;
    _ = pc.c.clock_gettime(.REALTIME, &ts);
    var tm: pc.Tm = undefined;
    const s: i64 = @intCast(ts.sec);
    if (pc.localtime_r(&s, &tm) == null) return .{ .year = 1970, .month = 1, .day = 1 };
    return .{ .year = @intCast(tm.year + 1900), .month = @intCast(tm.mon + 1), .day = @intCast(tm.mday) };
}

fn file(a: Allocator, data: []const u8, d: Day) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/spent/{d:0>4}-{d:0>2}.log", .{ data, d.year, d.month });
}

/// `by`: "anthropic/claude-x". Two chats may write at the same time: each waits for the other.
pub fn add(gpa: Allocator, io: std.Io, pen: ?*Pen, data: []const u8, by: []const u8, dollars: f64, d: Day) !void {
    if (!(dollars > 0 and dollars < 1e6)) return;
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try file(a, data, d);
    const l = try std.fmt.allocPrint(a, "{d} {s} {d:.6}\n", .{ d.day, std.mem.sliceTo(by, '/'), dollars });
    if (pen) |x| x.give(put, p, l) else try put(gpa, io, p, l); // (the next step does not wait for it)
}

fn put(_: Allocator, io: std.Io, p: []const u8, l: []const u8) anyerror!void {
    const dir = std.Io.Dir.cwd();
    dir.createDirPath(io, std.fs.path.dirname(p).?) catch return;
    const f = dir.createFile(io, p, .{ .truncate = false, .lock = .exclusive }) catch return;
    defer f.close(io);
    f.writePositionalAll(io, l, (f.stat(io) catch return).size) catch {}; // (only a sum less on the Models screen)
}

pub const Spent = struct { today: f64 = 0, month: f64 = 0 };

/// What one provider cost.
pub fn of(all: []const u8, provider: []const u8, d: Day) Spent {
    var s: Spent = .{};
    var it = std.mem.splitScalar(u8, all, '\n');
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        const day = std.fmt.parseInt(u32, w.next() orelse continue, 10) catch continue;
        if (!std.mem.eql(u8, w.next() orelse continue, provider)) continue;
        const x = std.fmt.parseFloat(f64, w.next() orelse continue) catch continue;
        s.month += x;
        if (day == d.day) s.today += x;
    }
    return s;
}

/// This month's lines.
pub fn month(a: Allocator, io: std.Io, data: []const u8, d: Day) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, file(a, data, d) catch return "", a, .limited(32 << 20)) catch "";
}

test "spent: by the day and the month, each provider for itself" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const data = try t.dir.realPathFileAlloc(io, ".", a);
    const d: Day = .{ .year = 2026, .month = 12, .day = 24 };
    for ([_]struct { []const u8, f64, u32 }{ .{ "anthropic/x", 0.5, 23 }, .{ "anthropic/x", 1.2, 24 }, .{ "anthropic/y", 0.01, 24 }, .{ "openai/z", 9, 24 }, .{ "openai/z", 0, 24 } }) |x| try add(a, io, null, data, x[0], x[1], .{ .year = 2026, .month = 12, .day = x[2] });
    const all = month(a, io, data, d);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, all, "\n"));
    const s = of(all, "anthropic", d);
    try std.testing.expectApproxEqAbs(@as(f64, 1.21), s.today, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.71), s.month, 1e-9);
    try std.testing.expect(of(all, "groq", d).month == 0 and of("bad\n1\n24 x", "x", d).month == 0);
    const n = today();
    try std.testing.expect(n.year >= 2026 and n.month >= 1 and n.month <= 12 and n.day >= 1 and n.day <= 31);
}
