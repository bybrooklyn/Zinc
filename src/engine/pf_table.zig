//! ZINC_PF_PROF=1: where a prompt's piece goes, on the processor. The thread that reads the prompt calls
//! lap(row) as each part ends, so the rows add up to the piece's wall time. Beside each row, from the pool:
//! how much of the threads' time was inside a job's tasks (busy), how much of that they were not on a core
//! (off: page faults, the drive, set aside), and how long the caller waited for the last thread (tail).
//! Off, a lap and a pool job cost one test of a bool.
const std = @import("std");
const builtin = @import("builtin");
const debug_env = @import("debug_env");
const os = @import("../sys/os.zig");

pub const Row = enum { other, embed, ngram_rows, ngram_mix, matrices, pack, norms_mix, gdn, attn_keys, attn_pick, attend, route, expert_pack, experts, expert_sum, ask_drive };

pub var on: bool = false;
var owner: std.Thread.Id = undefined;
var last: u64 = 0;
var began: u64 = 0;
var work: std.atomic.Value(u64) = .init(0); // ns of all threads inside tasks
var cpu: std.atomic.Value(u64) = .init(0); // and of those on a core
var tail: u64 = 0; // the caller's waits for the last thread

const n_rows = std.enums.values(Row).len;
const Sum = struct { ns: u64 = 0, work: u64 = 0, cpu: u64 = 0, tail: u64 = 0 };
var sums: [n_rows]Sum = @splat(.{});
var seen: Sum = .{}; // the counters at the last lap

pub fn cpuNow() u64 {
    if (comptime builtin.os.tag == .windows) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A piece begins on this thread.
pub fn begin() void {
    if (comptime builtin.os.tag == .windows) return;
    if (!debug_env.pfProf()) return;
    start();
}

fn start() void {
    owner = std.Thread.getCurrentId();
    sums = @splat(.{});
    work.store(0, .monotonic);
    cpu.store(0, .monotonic);
    tail = 0;
    seen = .{};
    began = os.monoNs();
    last = began;
    on = true;
}

/// What has passed since the last lap was `row`'s.
pub inline fn lap(row: Row) void {
    if (on) take(row);
}

fn take(row: Row) void {
    if (std.Thread.getCurrentId() != owner) return;
    const now = os.monoNs();
    const at: Sum = .{ .ns = now, .work = work.load(.monotonic), .cpu = cpu.load(.monotonic), .tail = tail };
    const s = &sums[@backingInt(row)];
    s.ns += now - last;
    s.work += at.work - seen.work;
    s.cpu += at.cpu -| seen.cpu;
    s.tail += at.tail - seen.tail;
    seen = at;
    last = now;
}

/// A thread's tasks of one job took `wall` ns, `ran` of them on a core.
pub fn tasks(wall: u64, ran: u64) void {
    _ = work.fetchAdd(wall, .monotonic);
    _ = cpu.fetchAdd(@min(ran, wall), .monotonic);
}

/// The caller waited `ns` for a job's last thread.
pub fn waited(ns: u64) void {
    if (std.Thread.getCurrentId() == owner) tail += ns;
}

/// The piece ends: the table, for a long one.
pub fn end(n: usize, threads: usize) void {
    if (!on) return;
    take(.other);
    on = false;
    if (n < 256) return;
    const all = last - began;
    var sum: u64 = 0;
    for (sums) |s| sum += s.ns;
    std.debug.print("zn: piece of {d} tokens: {d:.2} s, rows add up to {d:.2} ({d} threads)\n  {s: <12}{s: >7}{s: >7}{s: >7}{s: >7}{s: >8}\n", .{ n, secs(all), secs(sum), threads, "part", "s", "%", "busy%", "off%", "tail s" });
    for (std.enums.values(Row), sums) |r, s| {
        if (s.ns == 0) continue;
        const busy = pct(s.work, s.ns * threads);
        std.debug.print("  {s: <12}{d:>7.2}{d:>7.1}{d:>7.0}{d:>7.0}{d:>8.2}\n", .{ @tagName(r), secs(s.ns), pct(s.ns, all), busy, pct(s.work - s.cpu, s.work), secs(s.tail) });
    }
}

fn pct(a: u64, b: u64) f64 {
    return @as(f64, @floatFromInt(a)) * 100 / @as(f64, @floatFromInt(@max(b, 1)));
}

fn secs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

test "a piece's rows add up to its time, and a lap off the reading thread counts nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    lap(.matrices); // off: nothing
    start();
    defer on = false;
    tasks(100, 250);
    lap(.matrices);
    const t = try std.Thread.spawn(.{}, take, .{Row.experts});
    t.join();
    lap(.experts);
    try std.testing.expectEqual(@as(u64, 100), sums[@backingInt(Row.matrices)].work);
    try std.testing.expectEqual(@as(u64, 100), sums[@backingInt(Row.matrices)].cpu);
    var sum: u64 = 0;
    for (sums) |s| sum += s.ns;
    try std.testing.expectEqual(last - began, sum);
}
