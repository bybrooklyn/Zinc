//! `--ram N` / `--lite`: one resident-RAM budget split among the experts' RAM tier, the PLE row
//! cache, the KV of live conversations and the fixed overheads. One conversation's KV is
//! capped at the KV + other-conversations shares (kv_room.check), and serve's default
//! context is what they hold (kv_room.budgetFit); the spill store is not wired to the pages.
const std = @import("std");
const placement = @import("placement.zig");

const MiB = 1 << 20;
const GiB = 1 << 30;
/// With a budget the governor's ladder acts under this much free RAM (not placement.ram_margin).
pub const ladder_target: u64 = GiB;
/// `--lite`'s budget.
pub const lite: u64 = 8 * GiB;
/// Below this much total RAM the experts (13 GiB) cannot sit beside the working set in
/// full, so `--lite` is taken automatically unless ZINC_NO_LITE=1 or --ram was given.
pub const auto_lite_ram: u64 = 20 * GiB;
/// The budget automatic lite uses on such a machine: most of a 16 GiB box, leaving the
/// desktop its share (the split itself refuses anything below `minimum`).
pub const auto_lite_budget: u64 = 12 * GiB;
/// What of a small machine stays with everything else (a Mac: placement_mac.keep).
const others: u64 = if (@import("builtin").os.tag.isDarwin()) 5 * GiB else 4 * GiB;

/// Automatic lite for `total` GiB of RAM: the budget, or null on a machine with room.
pub fn autoLite(total: u64) ?u64 {
    if (std.c.getenv("ZINC_NO_LITE")) |v| if (v[0] != 0 and !std.mem.eql(u8, std.mem.span(v), "0")) return null; // 0 or empty: not set
    // below `others` the budget is 0 (refused downstream), never an underflowed huge number
    return if (total > 0 and total < auto_lite_ram) @min(auto_lite_budget, total -| others) else null;
}

/// The trunk as a processor reads it from a package, measured there (memory table of `zn serve`):
/// more than on the card, for the package keeps the hyper-connections in BF16.
pub const mac_trunk: u64 = 2611 * MiB;
/// `fixed` on a Mac (placement_mac.zig): the trunk and half a GiB for the rest (0.25 measured after a
/// load on Linux).
pub const mac_fixed: u64 = mac_trunk + 512 * MiB;

pub const Params = struct {
    fixed: u64 = if (@import("builtin").os.tag.isDarwin()) mac_fixed else 5 * GiB / 2, // int8 trunk 2.2 GiB, runtime, buffers (modelled, not measured)
    /// Trunk uploaded to the GPU (gpu_opt.setup, release_host): its host pages are
    /// released by offload's dontNeed after the upload, so they no longer count.
    trunk_on_gpu: bool = false,
    ple_min: u64 = 64 * MiB,
    ple_max: u64 = 512 * MiB,
    min_experts: u64 = 512 * MiB, // xtier_plan.min_tier
    min_ctx: usize = 8192, // KV the smallest runnable budget holds
};

/// `fixed` with the GPU trunk's host bytes (Sizes.trunk[0], the int8 size) removed.
/// A trunk that did not fit/be skipped on the GPU keeps the CPU count (no caller
/// subtracts partial uploads: dontNeed runs per matrix, but a skipped matrix
/// stays host-resident and the budget stays safe).
fn fixedOf(z: placement.Sizes, p: Params) u64 {
    return if (p.trunk_on_gpu) @max(p.fixed -| z.trunk[0], runtime_floor) else p.fixed;
}

/// What stays in RAM once the trunk is on the GPU, measured on an 8 GiB card under `zn serve`: the
/// driver's pinned rings 1.0 GiB, the runtime's own 1.3, recurrent state. That is what the trunk's
/// host pages gave back: nothing goes to the experts. (Booked as 1 GiB, a 9 GiB budget took 10.8.)
pub const runtime_floor: u64 = 5 * GiB / 2;

/// Whether `bytes` of experts may be locked, floored or copied into RAM with `avail` free before the
/// card is set up: afterwards 4 GiB stay free beside the runtime and pinned rings and 1 GiB of
/// conversations. (Locked without this, `zn serve` was killed by the kernel with 13 GiB locked.)
pub fn mayHold(avail: u64, bytes: u64) bool {
    return avail >= bytes +| (placement.ram_margin + runtime_floor + GiB);
}

test "mayHold: 13 GiB of experts stay unlocked with 19 GiB free, are held with 27" {
    const experts = 13 * GiB;
    try t.expect(!mayHold(19 * GiB, experts));
    try t.expect(mayHold(27 * GiB, experts));
    try t.expect(!mayHold(0, std.math.maxInt(u64))); // no overflow
}

pub const Budget = struct {
    total: u64,
    fixed: u64,
    experts: u64, // resident (the hottest by routing counts)
    experts_file: u64,
    hot_per_layer: usize,
    ple: u64,
    kv: u64, // the first conversation's KV in RAM
    sessions: u64, // the other conversations and the prefix cache
};

fn conv(z: placement.Sizes, ctx: usize) u64 {
    return @as(u64, @min(ctx, placement.working)) * z.conv_tok + z.conv_fixed;
}

/// Smallest total that can run.
pub fn minimum(z: placement.Sizes, p: Params) u64 {
    return fixedOf(z, p) + p.ple_min + z.conv_fixed + p.min_ctx * z.conv_tok + @min(p.min_experts, z.experts_file);
}

/// Every share grows with `n`; they sum to at most `n`. Spare past the whole file goes to sessions.
pub fn split(z: placement.Sizes, n: u64, ctx: usize, p: Params) error{TooSmall}!Budget {
    if (n < minimum(z, p)) return error.TooSmall;
    const kv_min = z.conv_fixed + p.min_ctx * z.conv_tok;
    const ple = std.math.clamp(n / 16, p.ple_min, p.ple_max);
    const kv = std.math.clamp(n / 16, kv_min, @max(kv_min, conv(z, ctx)));
    const sess0 = n / 32;
    const fixed = fixedOf(z, p);
    const room = n -| fixed -| ple -| kv; // (n/16 can pass ple_min by more than a tiny experts file)
    const experts = @min(z.experts_file, room -| sess0);
    const sessions = room - experts;
    return .{ .total = n, .fixed = fixed, .experts = experts, .experts_file = z.experts_file, .hot_per_layer = if (z.experts_file == 0) 0 else @intCast(@as(u128, experts) * z.experts / z.experts_file), .ple = ple, .kv = kv, .sessions = sessions };
}

/// "8", "12.5", "16G", "16GB" (GiB) to bytes.
pub fn parse(s: []const u8) ?u64 {
    var x = s;
    if (std.ascii.endsWithIgnoreCase(x, "gb")) x = x[0 .. x.len - 2] else if (std.ascii.endsWithIgnoreCase(x, "g")) x = x[0 .. x.len - 1];
    const f = std.fmt.parseFloat(f64, x) catch return null;
    if (!(f > 0) or f > 1 << 20) return null;
    return @intFromFloat(f * GiB);
}

test "split: a tiny experts file just above the minimum does not underflow" {
    const z: placement.Sizes = .{ .trunk = .{ 0, 0, 0 }, .mirror_tok = 0, .mtp_dense = 0, .mtp_tok = 0, .slot = 0, .layers = 1, .experts = 1, .experts_file = 32 * MiB, .conv_tok = 1024, .conv_fixed = 0 };
    const p: Params = .{};
    const n = minimum(z, p);
    const b = try split(z, n, 8192, p);
    try t.expect(b.sessions <= n and b.experts <= b.experts_file);
}

test "auto lite: small RAM takes the budget, big RAM and ZINC_NO_LITE do not" {
    try t.expectEqual(@as(?u64, @min(auto_lite_budget, 16 * GiB - others)), autoLite(16 * GiB));
    try t.expectEqual(@as(?u64, null), autoLite(24 * GiB));
    try t.expectEqual(@as(?u64, null), autoLite(0));
    // below 4 GiB: no underflow, and no absurd huge budget
    try t.expectEqual(@as(?u64, 0), autoLite(2 * GiB));
    try t.expectEqual(@as(?u64, 0), autoLite(1));
    try t.expectEqual(@as(?u64, 1 * GiB), autoLite(1 * GiB + others));
    const pc = @import("../../operating_systems/pc.zig");
    const un = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer _ = un.unsetenv("ZINC_NO_LITE");
    _ = pc.setenv("ZINC_NO_LITE", "1", 1);
    try t.expectEqual(@as(?u64, null), autoLite(16 * GiB));
    _ = pc.setenv("ZINC_NO_LITE", "0", 1);
    try t.expectEqual(@as(?u64, @min(auto_lite_budget, 16 * GiB - others)), autoLite(16 * GiB));
    _ = pc.setenv("ZINC_NO_LITE", "", 1);
    try t.expectEqual(@as(?u64, @min(auto_lite_budget, 16 * GiB - others)), autoLite(16 * GiB));
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / GiB;
}

/// The budget line; `fit`: the context its KV + other-conversations shares hold (kv_room.budgetFit).
pub fn format(b: Budget, fit: ?usize, out: *std.Io.Writer) !void {
    try out.print("zn: RAM budget {d:.1} GB: experts {d:.2} GB resident ({d}/256 per layer hot, the rest read from the file), PLE cache {d:.2} GB, KV {d:.2} GB before eviction, other conversations {d:.2} GB, fixed {d:.2} GB", .{ gib(b.total), gib(b.experts), b.hot_per_layer, gib(b.ple), gib(b.kv), gib(b.sessions), gib(b.fixed) });
    if (fit) |f| try out.print("; context: about {d} tokens fit", .{f});
    try out.writeAll("\n");
}

/// Tokens the KV + other-conversations shares hold at `per_tok` bytes a token (an estimate
/// for `zn plan`, which has no model; serve counts with the model: kv_room.budgetFit).
pub fn fitAt(b: Budget, per_tok: u64) usize {
    return @intCast(@min((b.kv +| b.sessions) / @max(1, per_tok), std.math.maxInt(usize)));
}

/// Why no budget would do on this machine, a whole line (mac_start.zig); "": the figures below say it.
pub var says: []const u8 = "";

pub fn refusal(z: placement.Sizes, n: u64, p: Params, out: *std.Io.Writer) !void {
    if (says.len > 0) return out.writeAll(says);
    try out.print("zn: --ram {d:.1} GB is below the {d:.1} GB the engine needs to run (fixed {d:.1}, PLE {d:.2}, KV for {d} tokens, 0.5 GB of experts); use --ram {d:.0} or more\n", .{ gib(n), gib(minimum(z, p)), gib(fixedOf(z, p)), gib(p.ple_min), p.min_ctx, @ceil(gib(minimum(z, p))) });
}

/// --force (`zn serve --force`, or a chat's /model qwen force): the user asks to try
/// anyway. Skipped then: automatic lite and a Mac's busy estimate (mac_start.zig).
/// Kept, because it cannot run at all: a budget below `minimum` still refuses in
/// `split`, with its numbers (refusal, below).
pub var force_start: bool = false;
/// The requested budget (flags), and its plan once the experts file is known (load.zig).
pub var request: ?u64 = null;
/// `request` is ours, for a computer with little RAM (autoLite), and not the user's wish.
pub var picked: bool = false;
pub var current: ?Budget = null;
/// `--ram auto` (docs/38): the budget is free RAM at load (the whole box minus the OS's
/// share, so 16 GB total sizes like `--ram 16` minus what the desktop already holds).
pub var auto: bool = false;
var auto_sampled: ?u64 = null; // free RAM at the first effective() (--ram auto, sampled once)

/// Free RAM (the same source placement/load use), at most our cgroup's headroom (any
/// ancestor's limit counts), or 0 if unknown.
pub fn freeRam() u64 {
    return @import("../kv_cache/kv_room.zig").capped(hostFree(), "");
}

fn hostFree() u64 {
    if (@import("../../operating_systems/os.zig").macMem()) |m| return m.avail;
    var buf: [8192]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(std.Io.Threaded.global_single_threaded.io(), "/proc/meminfo", &buf) catch return 0;
    const m = @import("psi.zig").meminfo(text) orelse return 0;
    return m.avail;
}

/// The effective request: --ram N, else --ram auto's free RAM sampled once (the first
/// call; every later call returns the same number, so startup, attach and plan agree
/// on one budget instead of re-reading /proc/meminfo as RAM moves).
pub fn effective() ?u64 {
    if (request) |r| return r;
    if (auto) {
        if (auto_sampled) |s| return s;
        const f = freeRam();
        auto_sampled = if (f > 0) f else null;
        return auto_sampled;
    }
    return null;
}

/// Take `--ram N`, `--lite` and `--force` out of `args`, set `request`/`force_start`. Null: a bad value (said on `err`).
pub fn strip(a: std.mem.Allocator, args: []const []const u8, err: *std.Io.Writer) !?[]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--lite")) {
            if (request == null) request = lite;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force_start = true;
        } else if (std.mem.eql(u8, args[i], "--ram")) {
            i += 1;
            if (i < args.len and std.mem.eql(u8, args[i], "auto")) {
                auto = true;
                request = null;
                auto_sampled = null;
            } else {
                request = if (i < args.len) parse(args[i]) else null;
                if (request == null) {
                    try err.writeAll("zn: --ram needs a size in GB (for example --ram 8, or --ram auto)\n");
                    return null;
                }
            }
        } else try v.append(a, args[i]);
    }
    return v.items;
}

const t = std.testing;

test "strip: --force is taken out and sets force_start, a --ram beside it stays" {
    const saved = .{ request, auto, force_start };
    defer request = saved[0];
    defer auto = saved[1];
    defer force_start = saved[2];
    request = null;
    auto = false;
    force_start = false;
    var sink: std.Io.Writer.Allocating = .init(t.allocator);
    defer sink.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    _ = (try strip(ar.allocator(), &.{ "--force", "--ram", "8", "x" }, &sink.writer)).?;
    try t.expect(force_start);
    try t.expectEqual(@as(?u64, 8 * GiB), request);
}

test "--ram auto keeps request unset, which main's automatic lite must not override" {
    const saved = .{ request, auto };
    defer {
        request = saved[0];
        auto = saved[1];
    }
    request = null;
    auto = false;
    var sink: std.Io.Writer.Allocating = .init(t.allocator);
    defer sink.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    _ = (try strip(ar.allocator(), &.{ "--ram", "auto", "x" }, &sink.writer)).?;
    try t.expect(request == null and auto); // main.zig gates automatic lite on !auto
}

test "budget: monotonic, sums within N, minimums, refusal" {
    const z = placement.qwen4;
    const p: Params = .{};
    try t.expectError(error.TooSmall, split(z, minimum(z, p) - 1, 1 << 20, p));
    var prev: Budget = try split(z, minimum(z, p), 1 << 20, p);
    var n = minimum(z, p);
    while (n < 40 * GiB) : (n += 256 * MiB) {
        const b = try split(z, n, 1 << 20, p);
        try t.expect(b.fixed + b.experts + b.ple + b.kv + b.sessions <= n);
        try t.expect(b.experts >= prev.experts and b.ple >= prev.ple and b.kv >= prev.kv and b.sessions >= prev.sessions);
        try t.expect(b.experts <= z.experts_file and b.ple >= p.ple_min and b.experts > 0);
        try t.expect(b.hot_per_layer <= z.experts);
        prev = b;
    }
    try t.expectEqual(z.experts_file, prev.experts); // 40 GB: all of them, spare to sessions
    try t.expect(prev.sessions > 20 * GiB);
}

test "budget: a GPU run books the pinned rings and the runtime, not only the trunk it gave up" {
    const z = placement.qwen4;
    const gp = try split(z, 9 * GiB, 1 << 20, .{ .trunk_on_gpu = true });
    try t.expect(gp.fixed >= 1022 * MiB + 1290 * MiB); // as measured: staging, runtime
    try t.expect(gp.fixed + gp.ple + gp.kv + gp.experts + gp.sessions <= gp.total);
}

test "budget: trunk on GPU frees its host bytes to experts; CPU split unchanged" {
    const z = placement.qwen4;
    const p: Params = .{ .fixed = 4 * GiB }; // above the floor, so there is something to free
    const cpu = try split(z, 12 * GiB, 1 << 20, p);
    const gp = try split(z, 12 * GiB, 1 << 20, .{ .fixed = p.fixed, .trunk_on_gpu = true });
    try t.expectEqual(p.fixed, cpu.fixed);
    const freed = cpu.fixed - gp.fixed; // the trunk, less what the runtime floor keeps
    try t.expectEqual(runtime_floor, gp.fixed);
    try t.expectEqual(cpu.experts + freed, gp.experts);
    try t.expect(gp.hot_per_layer > cpu.hot_per_layer);
    try t.expectEqual(minimum(z, p) - freed, minimum(z, .{ .fixed = p.fixed, .trunk_on_gpu = true }));
    // whole file resident: the freed bytes go to sessions, so the KV fit grows
    const cpu_big = try split(z, 40 * GiB, 1 << 20, p);
    const gpu_big = try split(z, 40 * GiB, 1 << 20, .{ .fixed = p.fixed, .trunk_on_gpu = true });
    try t.expectEqual(cpu_big.experts, gpu_big.experts);
    try t.expectEqual(cpu_big.sessions + freed, gpu_big.sessions);
    try t.expect(fitAt(gpu_big, z.conv_tok) > fitAt(cpu_big, z.conv_tok));
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(gp, null, &w);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "fixed 2.50 GB") != null);
}

test "a Mac's keep is one number" {
    const pm = @import("placement_mac.zig");
    try t.expectEqual(pm.keep, 5 * GiB);
    try t.expectEqual(mac_fixed, pm.params.fixed);
}

test "budget: lite is a real plan; strip and parse" {
    const b = try split(placement.qwen4, lite, 1 << 20, .{});
    try t.expect(b.experts > 3 * GiB and b.experts < placement.qwen4.experts_file);
    try t.expectEqual(@as(?u64, 12 * GiB + GiB / 2), parse("12.5GB"));
    try t.expectEqual(@as(?u64, null), parse("x"));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const saved = request;
    defer request = saved;
    request = null;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const out = (try strip(arena.allocator(), &[_][]const u8{ "--ram", "12", "--port", "1" }, &w)).?;
    try t.expectEqual(@as(usize, 2), out.len);
    try t.expectEqual(@as(?u64, 12 * GiB), request);
    try t.expect((try strip(arena.allocator(), &[_][]const u8{"--ram"}, &w)) == null);
}

test "budget: --ram auto samples free RAM once; explicit and unset requests are untouched" {
    const saved = .{ request, auto, auto_sampled };
    defer request = saved[0];
    defer auto = saved[1];
    defer auto_sampled = saved[2];
    request = null;
    auto = true;
    auto_sampled = null;
    const a = effective();
    const b = effective();
    try t.expectEqual(a, b); // one sample, reused by every caller
    try t.expectEqual(auto_sampled, a);
    if (a) |n| try t.expect(n > 0);
    request = 12 * GiB;
    try t.expectEqual(@as(?u64, 12 * GiB), effective());
    request = null;
    auto = false;
    try t.expectEqual(@as(?u64, null), effective());
}
