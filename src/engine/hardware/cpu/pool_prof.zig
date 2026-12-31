//! ZINC_POOL_PROF=1: where the worker pool's time goes, a line for each kind of job, printed at the
//! first token (the prompt) and when the pool ends (the reply): how long the jobs took, how much of
//! the threads' time in them was work, and how long the caller stood idle for the others at the end.
//! Off, a job costs one test of a bool.
const std = @import("std");
const os = @import("../../../operating_systems/os.zig");

pub const Func = *const fn (*anyopaque, usize) void;
pub var on: bool = false;

const Row = struct {
    func: ?Func = null,
    jobs: u64 = 0,
    tasks: u64 = 0,
    wall: u64 = 0,
    idle: u64 = 0, // the caller's, after its last task
    work: std.atomic.Value(u64) = .init(0), // all threads'
};
var rows: [48]Row = @splat(.{});
var since: u64 = 0;
var threads: usize = 1; // of the largest pool

pub fn start(n: usize) void {
    threads = @max(threads, n);
    on = std.c.getenv("ZINC_POOL_PROF") != null;
    if (on and since == 0) since = os.monoNs();
}

/// The caller's (one at a time runs jobs; a second pool's caller may lose a count).
pub fn row(f: Func) *Row {
    for (&rows) |*r| {
        if (r.func == f) return r;
        if (r.func == null) {
            r.func = f;
            return r;
        }
    }
    return &rows[rows.len - 1];
}

pub fn ran(f: Func, tasks: usize, t0: u64, own_end: u64) void {
    const r = row(f);
    const t = os.monoNs();
    r.jobs += 1;
    r.tasks += tasks;
    r.wall += t -| t0;
    r.idle += t -| own_end;
}

/// Tasks taken with the clock running (a worker's, or the caller's).
pub fn task(f: Func, ctx: *anyopaque, i: usize) void {
    const t0 = os.monoNs();
    f(ctx, i);
    for (&rows) |*r| if (r.func == f) {
        _ = r.work.fetchAdd(os.monoNs() -| t0, .monotonic);
        return;
    };
}

pub fn report(what: []const u8) void {
    if (!on) return;
    const t = os.monoNs();
    const all = t -| since;
    var in_jobs: u64 = 0;
    for (&rows) |*r| in_jobs += r.wall;
    std.debug.print("pool, {s}: {d:.0} ms, {d:.0} of them in jobs of {d} threads\n", .{ what, ms(all), ms(in_jobs), threads });
    while (true) {
        var top: ?*Row = null;
        for (&rows) |*r| if (r.jobs > 0 and (top == null or r.wall > top.?.wall)) {
            top = r;
        };
        const r = top orelse break;
        const w = r.work.load(.monotonic);
        std.debug.print("  {d:>8.1} ms in {d:>6} jobs of {d:>3} tasks: {d:>3.0}% of the threads' time is work, the caller waits {d:.1} ms  {s}\n", .{
            ms(r.wall), r.jobs, r.tasks / r.jobs, 100 * ms(w) / @max(0.001, ms(r.wall) * @as(f64, @floatFromInt(threads))), ms(r.idle), name(r.func.?),
        });
        r.* = .{ .func = r.func };
    }
    since = os.monoNs();
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

const Info = extern struct { file: ?[*:0]const u8, base: ?*anyopaque, sym: ?[*:0]const u8, at: ?*anyopaque };
extern "c" fn dladdr(at: *const anyopaque, info: *Info) c_int;

fn name(f: Func) []const u8 {
    if (comptime !os.darwin) return "";
    var i: Info = undefined;
    if (dladdr(@ptrCast(f), &i) == 0) return "?";
    return if (i.sym) |s| std.mem.span(s) else "?";
}

test "a pool's jobs are counted by kind, with the threads' work in them" {
    const Pool = @import("pool.zig").Pool;
    const pool = try Pool.create(std.testing.allocator, std.testing.io, 3);
    defer pool.destroy();
    on = true;
    defer on = false;
    const J = struct {
        fn f(_: *anyopaque, _: usize) void {
            const t0 = os.monoNs();
            while (os.monoNs() - t0 < 20_000) std.atomic.spinLoopHint();
        }
    };
    var x: u8 = 0;
    for (0..3) |_| pool.run(5, &x, J.f);
    const r = row(J.f);
    defer r.* = .{ .func = r.func };
    try std.testing.expectEqual(@as(u64, 3), r.jobs);
    try std.testing.expectEqual(@as(u64, 15), r.tasks);
    try std.testing.expect(r.work.load(.monotonic) >= 15 * 20_000 and r.wall >= 3 * 20_000);
}
