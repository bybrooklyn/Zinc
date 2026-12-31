//! The planned-vs-measured RSS check: after a load RssAnon/VmRSS from /proc/<pid>/status against the plan's RAM split
//! (ram_budget.Budget when --ram is in force, else placement's planned figures).
//! The plan is a ceiling, not a prediction: held accounts may lag it (a cold tier, an
//! empty KV), so the check is one-sided -- measured must not pass planned by more than
//! the stated tolerance; `runtime` (RssAnon less the anonymous accounts) is what the
//! plan's `fixed` share has to cover.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("../../../engine/models/qwen4/model.zig");
const mem = @import("../../../engine/memory_planner/mem.zig");
const builtin_linux = builtin.os.tag == .linux;

/// Overshoot the plan may carry past its ceiling before the check fails.
pub const tol_pct: u64 = 10;
pub const tol_floor: u64 = 64 << 20; // tiny models: a percent of nothing is nothing

pub const Measured = struct { rss_anon: ?u64 = null, vm_rss: ?u64 = null, vm_swap: ?u64 = null };

/// The plan's RAM ceiling in bytes: the --ram budget when one is in force, else the
/// placement plan's RAM accounts (experts + PLE + conversations).
pub fn ceiling() ?u64 {
    if (engine.ram_budget.current) |b| return b.total;
    const p = engine.placement.current orelse return null;
    const pl = engine.placement.planned(p);
    if (p.ram == null) return null;
    return (pl.experts_ram orelse 0) + (pl.ple orelse 0) + (pl.conversations orelse 0);
}

/// Measured anonymous RSS of this process (+swap: swapped pages are still its memory).
pub fn selfMeasured() Measured {
    if (!builtin_linux) return .{};
    var buf: [8 * 1024]u8 = undefined;
    const text = readStatus(&buf, std.c.getpid());
    return .{ .rss_anon = mem.field(text, "RssAnon"), .vm_rss = mem.field(text, "VmRSS"), .vm_swap = mem.field(text, "VmSwap") };
}

/// Another process's measured RSS (the server a test started): same /proc/<pid>/status.
pub fn measured(pid: std.c.pid_t) Measured {
    if (!builtin_linux) return .{};
    var buf: [8 * 1024]u8 = undefined;
    const text = readStatus(&buf, pid);
    if (text.len == 0) return .{};
    return .{ .rss_anon = mem.field(text, "RssAnon"), .vm_rss = mem.field(text, "VmRSS"), .vm_swap = mem.field(text, "VmSwap") };
}

fn readStatus(buf: []u8, pid: std.c.pid_t) []const u8 {
    var pb: [48]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/status", .{pid}, 0) catch return "";
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return "";
    defer _ = std.c.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = std.c.read(fd, buf[n..].ptr, buf.len - n);
        if (got <= 0) break;
        n += @intCast(got);
    }
    return buf[0..n];
}

fn mib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 20);
}

/// One-sided: does `m` stay within plan + tolerance? Null plan or unreadable /proc: false.
pub fn withinPlan(plan: ?u64, m: Measured) bool {
    const p = plan orelse return false;
    const a = (m.rss_anon orelse return false) +| (m.vm_swap orelse 0);
    const tol = @max(tol_floor, p / 100 * tol_pct + (p % 100) * tol_pct / 100);
    return a <= p +| tol;
}

/// The line: planned vs measured, RssAnon and VmRSS, at a named point (after load / after gen).
pub fn report(out: *std.Io.Writer, when: []const u8, plan: ?u64, m: Measured) !void {
    const a = m.rss_anon orelse {
        try out.print("zn: RSS vs plan ({s}): /proc unreadable (Linux only)\n", .{when});
        return;
    };
    const tot = a + (m.vm_swap orelse 0);
    if (plan) |p| {
        const ok = withinPlan(p, m);
        try out.print("zn: RSS vs plan ({s}): RssAnon {d:.1} MiB (+swap {d:.1}) = {d:.1} MiB, VmRSS {d:.1} MiB, planned {d:.1} MiB, tolerance {d:.1} MiB: {s}\n", .{
            when, mib(a), mib(m.vm_swap orelse 0), mib(tot), mib(m.vm_rss orelse a), mib(p), mib(@max(tol_floor, p / 100 * tol_pct + (p % 100) * tol_pct / 100)), if (ok) "within plan" else "OVER PLAN",
        });
    } else {
        try out.print("zn: RSS vs plan ({s}): RssAnon {d:.1} MiB (+swap {d:.1}), VmRSS {d:.1} MiB, no RAM plan (pass --ram N)\n", .{
            when, mib(a), mib(m.vm_swap orelse 0), mib(m.vm_rss orelse a),
        });
    }
}

/// The startup debug line, when a RAM budget is in force (serve): planned vs measured.
pub fn serveLine(out: *std.Io.Writer) !void {
    if (engine.ram_budget.current == null) return;
    try report(out, "after load", ceiling(), selfMeasured());
    try out.flush();
}

test "withinPlan: at, over and under the ceiling, nulls fail closed" {
    const M = Measured{ .rss_anon = 100 << 20, .vm_swap = 0 };
    try std.testing.expect(withinPlan(100 << 20, M));
    try std.testing.expect(withinPlan(100 << 20, .{ .rss_anon = 90 << 20 })); // a ceiling, not a prediction
    try std.testing.expect(withinPlan(100 << 20, .{ .rss_anon = 110 << 20 })); // inside the 64 MiB floor
    try std.testing.expect(!withinPlan(100 << 20, .{ .rss_anon = 200 << 20 }));
    try std.testing.expect(!withinPlan(null, M));
    try std.testing.expect(!withinPlan(100 << 20, .{}));
    // 10% of a real budget: 12 GiB plan tolerates 1.2 GiB, not 2
    try std.testing.expect(withinPlan(12 << 30, .{ .rss_anon = (12 << 30) + (1 << 30) }));
    try std.testing.expect(!withinPlan(12 << 30, .{ .rss_anon = (12 << 30) + (2 << 30) }));
    // swapped pages still count
    try std.testing.expect(!withinPlan(100 << 20, .{ .rss_anon = 100 << 20, .vm_swap = 100 << 20 }));
}

test "report names planned vs measured and the verdict" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try report(&w, "after load", 1 << 30, .{ .rss_anon = 512 << 20, .vm_rss = 600 << 20 });
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "RSS vs plan (after load)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "within plan") != null);
    var buf2: [512]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&buf2);
    try report(&w2, "after generation", null, .{ .rss_anon = 1 << 20 });
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "no RAM plan") != null);
}

test "withinPlan: exactly at a large plan's 10% tolerance, and a max-size plan does not overflow" {
    const p: u64 = 20 << 30;
    try std.testing.expect(withinPlan(p, .{ .rss_anon = p + (p / 10) }));
    try std.testing.expect(!withinPlan(p, .{ .rss_anon = p + (p / 10) + 1 }));
    const mx = std.math.maxInt(u64);
    try std.testing.expect(withinPlan(mx, .{ .rss_anon = mx }));
    try std.testing.expect(withinPlan(mx, .{ .rss_anon = mx, .vm_swap = 0 }));
    // a zero plan still carries only the floor
    try std.testing.expect(withinPlan(0, .{ .rss_anon = tol_floor }));
    try std.testing.expect(!withinPlan(0, .{ .rss_anon = tol_floor + 1 }));
}
