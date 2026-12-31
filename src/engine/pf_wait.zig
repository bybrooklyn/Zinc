//! A prompt read on the processor where experts are pages of the model file (xpaged.zig): how long
//! the threads on them waited. ZINC_PF_PROF=1 prints it, a line a prompt. A thread's wait is its
//! wall time less its CPU time, so it holds the drive's reads and being set aside by macOS too.
const std = @import("std");
const builtin = @import("builtin");
const debug_env = @import("debug_env");
const xtier = @import("experts/loading/small_ram/xtier.zig");
const Gpu = @import("hardware/gpu.zig").Gpu;

var on = false;
var wall: std.atomic.Value(u64) = .init(0);
var cpu: std.atomic.Value(u64) = .init(0);

fn cpuNow() u64 {
    if (comptime builtin.os.tag == .windows) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// One expert's work on one thread (nothing unless a measured prompt runs).
pub const Job = struct {
    w: u64 = 0,
    c: u64 = 0,

    pub fn start() Job {
        if (!on) return .{};
        return .{ .w = Gpu.now(), .c = cpuNow() };
    }

    pub fn end(j: Job) void {
        if (j.w == 0) return;
        _ = wall.fetchAdd(Gpu.now() - j.w, .monotonic);
        _ = cpu.fetchAdd(cpuNow() - j.c, .monotonic);
    }
};

pub const Prompt = struct {
    t0: u64 = 0,
    read: u64 = 0,
    last: u64 = 0,
    longest: u64 = 0, // a piece is what Esc waits for
    pieces: usize = 0,

    pub fn piece(p: *Prompt) void {
        if (p.t0 == 0) return;
        const t = Gpu.now();
        p.longest = @max(p.longest, t - p.last);
        p.last = t;
        p.pieces += 1;
    }

    pub fn begin() Prompt {
        if (comptime builtin.os.tag == .windows) return .{};
        if (!debug_env.pfProf() or xtier.filePages() == null) return .{};
        on = true;
        wall.store(0, .monotonic);
        cpu.store(0, .monotonic);
        const t = Gpu.now();
        return .{ .t0 = t, .last = t, .read = readSoFar() };
    }

    pub fn end(p: Prompt, tokens: usize, threads: usize) void {
        if (p.t0 == 0) return;
        on = false;
        const all = Gpu.now() - p.t0;
        const waited = (wall.load(.monotonic) -| cpu.load(.monotonic)) / @max(threads, 1);
        std.debug.print("zn: prompt of {d} tokens: {d:.1} s in {d} pieces, the longest {d:.1} s, experts {d:.1} s of thread time, waited {d:.1} s a thread ({d:.1} % of the prompt), {d} MB asked of the drive\n", .{ tokens, s(all), p.pieces, s(p.longest), s(wall.load(.monotonic)), s(waited), s(waited) * 100 / @max(s(all), 1e-9), (readSoFar() - p.read) >> 20 });
    }
};

fn readSoFar() u64 {
    const t = xtier.filePages() orelse return 0;
    return if (t.ahead) |a| a.read.load(.monotonic) else 0;
}

fn s(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

test "a job's wait is counted only while a prompt is measured" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    Job.start().end();
    try std.testing.expectEqual(@as(u64, 0), wall.load(.monotonic));
    on = true;
    defer on = false;
    const j = Job.start();
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
    _ = std.c.nanosleep(&ts, &ts);
    j.end();
    try std.testing.expect(wall.load(.monotonic) > cpu.load(.monotonic));
    wall.store(0, .monotonic);
    cpu.store(0, .monotonic);
}
