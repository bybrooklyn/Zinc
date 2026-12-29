//! How far a server that starts has come, for the program that started it (`zn chat`): one short
//! line in the file ZINC_LOADING names, written anew eight times a second until it answers.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const warm = @import("../experts/loading/warm.zig");

/// The card's kernels are being compiled (the first start only).
pub var kernels: std.atomic.Value(bool) = .init(false);

var fd: libc.fd_t = -1;
var over: std.atomic.Value(bool) = .init(false);
var thread: ?std.Thread = null;

pub const size = 64;

pub fn begin() void {
    if (@import("builtin").os.tag == .windows) return;
    const p = libc.getenv("ZINC_LOADING") orelse return;
    fd = libc.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(libc.mode_t, 0o600));
    if (fd < 0) return;
    thread = std.Thread.spawn(.{}, run, .{}) catch null;
}

pub fn done() void {
    const t = thread orelse return;
    over.store(true, .release);
    t.join();
    thread = null;
    _ = libc.close(fd);
}

fn run() void {
    while (!over.load(.acquire)) {
        const s = warm.status();
        var b: [size]u8 = undefined;
        const l = line(&b, .{ .kernels = kernels.load(.acquire), .done = s.done_bytes, .total = s.total_bytes });
        _ = libc.pwrite(fd, l.ptr, l.len, 0);
        const ts: libc.timespec = .{ .sec = 0, .nsec = 125 * std.time.ns_per_ms };
        _ = libc.nanosleep(&ts, null);
    }
}

pub const State = struct { kernels: bool = false, done: u64 = 0, total: u64 = 0 };

fn line(b: *[size]u8, s: State) []const u8 {
    @memset(b, ' ');
    _ = std.fmt.bufPrint(b, "{d} {d} {d} .", .{ @intFromBool(s.kernels), s.done, s.total }) catch {};
    b[size - 1] = '\n';
    return b;
}

/// What it says, or nothing where that is not whole.
pub fn parse(s: []const u8) ?State {
    var it = std.mem.tokenizeAny(u8, s, " \n");
    const k = it.next() orelse return null;
    const d = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const t = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    if (!std.mem.eql(u8, it.next() orelse return null, ".")) return null;
    return .{ .kernels = std.mem.eql(u8, k, "1"), .done = @min(d, t), .total = t };
}

test "loading: what is written is what is read" {
    var b: [size]u8 = undefined;
    for ([_]State{ .{}, .{ .kernels = true, .done = 5 << 30, .total = 13 << 30 } }) |s| try std.testing.expectEqual(s, parse(line(&b, s)).?);
    for ([_][]const u8{ "", "1 2", "1 2 3", "1 x 3 ." }) |s| try std.testing.expect(parse(s) == null);
}
