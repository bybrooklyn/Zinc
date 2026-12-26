//! ZINC_METAL_PROF=1 on a Mac: where the time of a written token goes, a line a token and a table at the end.
//! GPU busy: between the start and the end of its command buffers (a wait for the CPU inside one counts as busy);
//! gaps: between them; driver: what macOS spends on them before they start; sending: our time to put the launches
//! in and hand them over; waiting: the CPU idle for the GPU. They overlap, so they do not add up to the token.
//! clock: a fixed piece of arithmetic on the GPU after the token: longer means the GPU runs slower, whatever it does.
//! =2: a command buffer for each launch, and a table by kernel (slower: only the parts compare).
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const os = @import("../sys/os.zig");
const xtier = @import("xtier.zig");
const look = @import("xpaged_look.zig");
const Gpu = @import("gpu.zig").Gpu;

extern "c" fn zinc_mtl_prof_set(on: c_int) void;
extern "c" fn zinc_mtl_prof_get(out: *[9]f64) void;
extern "c" fn zinc_mtl_thermal() c_int;
extern "c" fn zinc_mtl_prof_kernel(i: c_int, name: *[*:0]const u8, s: *f64, runs: *u64) bool;

const Kind = enum { gdn, attention, end };
/// Milliseconds and counts of a token, or their sums.
const Row = struct {
    wall: f64 = 0,
    between: f64 = 0, // since the last token: sampling, printing
    busy: f64 = 0,
    gap: f64 = 0,
    longest: f64 = 0,
    driver: f64 = 0,
    encode: f64 = 0,
    commit: f64 = 0,
    wait: f64 = 0,
    buffers: f64 = 0,
    launches: f64 = 0,
    cpu_experts: f64 = 0,
    ple: f64 = 0,
    wiring: f64 = 0,
    wired: f64 = 0, // experts that got addresses or lost them
    commits: f64 = 0,
    missing: f64 = 0,
    from_drive: f64 = 0, // of them, not wholly in the page cache
    reads: f64 = 0, // the GPU waits for these
    clock: f64 = 0,
    held: f64 = 0, // GB of experts wired for the GPU
    allowed: f64 = 0, // GB of them that may be (xroom.zig)
    back: f64 = 0, // how often that went back, since the start
    slow: f64 = 0, // pieces whose wiring waited for the drive
    free: f64 = 0, // GB macOS could hand out now
    pressure: f64 = 0, // 1 fine, 2 a warning, 4 critical
    swapped: f64 = 0, // MB in and out during the token
    faults: f64 = 0, // that waited for the drive
    heat: f64 = 0, // 0 to 3
    by_kind: [3]f64 = @splat(0),
    layers: [3]f64 = @splat(0),
};

pub var on: bool = false;
/// =2: nothing may be left waiting for the CPU when the next launch is sent.
pub var each: bool = false;
var asked = false;
/// What xgpu.zig adds to while on: nanoseconds and counts.
pub var x: struct { wiring: u64 = 0, slow: u64 = 0, back: u64 = 0, allowed: u64 = 0, wired: u64 = 0, commits: u64 = 0, missing: u64 = 0, from_drive: u64 = 0, reads: u64 = 0, wait: u64 = 0 } = .{};

var rows: std.ArrayList(Row) = .empty;
var cur: Row = .{};
var c0: [9]f64 = undefined;
var t0: u64 = 0;
var last: u64 = 0;
var mark: u64 = 0;
var kind: Kind = .end;
var mem0: u64 = 0; // pages swapped in and out, and faults, when the token began
var faults0: u64 = 0;
var word: hal.DevPtr = 0; // the yardstick's
var uses0: [3]u64 = undefined; // when the first token began

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn begin() void {
    if (comptime !hal.metal) return;
    if (!asked) {
        asked = true;
        const v = std.c.getenv("ZINC_METAL_PROF") orelse return;
        on = v[0] == '1' or v[0] == '2';
        each = v[0] == '2';
        zinc_mtl_prof_set(if (each) 2 else @intFromBool(on));
        for (&uses0, &look.uses) |*a, *b| a.* = b.load(.monotonic);
    }
    if (!on) return;
    cur = .{};
    x = .{};
    zinc_mtl_prof_get(&c0);
    mem0 = if (os.macMem()) |m| m.swapins + m.swapouts else 0;
    faults0 = majors();
    t0 = os.monoNs();
    if (last != 0) cur.between = ms(t0 - last);
    mark = t0;
    kind = .end;
}

/// The CPU comes to the next layer (it runs ahead of the GPU where nothing makes it wait).
pub fn layer(k: Kind) void {
    if (comptime !hal.metal) return;
    if (!on) return;
    const t = os.monoNs();
    cur.by_kind[@backingInt(kind)] += ms(t - mark);
    cur.layers[@backingInt(kind)] += 1;
    mark = t;
    kind = k;
}

/// The step is over; experts and ple: its nanoseconds on the CPU for them.
pub fn end(experts: u64, ple: u64, gpu: *Gpu) void {
    if (comptime !hal.metal) return;
    if (!on) return;
    layer(.end);
    last = os.monoNs();
    var c1: [9]f64 = undefined;
    zinc_mtl_prof_get(&c1);
    cur.wall = ms(last - t0);
    cur.busy = 1e3 * (c1[0] - c0[0]);
    cur.gap = 1e3 * (c1[1] - c0[1]);
    cur.longest = 1e3 * c1[2];
    cur.driver = 1e3 * (c1[3] - c0[3]);
    cur.encode = 1e3 * (c1[4] - c0[4]);
    cur.commit = 1e3 * (c1[5] - c0[5]);
    cur.wait = 1e3 * (c1[6] - c0[6]) + ms(x.wait);
    cur.buffers = c1[7] - c0[7];
    cur.launches = c1[8] - c0[8];
    cur.cpu_experts = ms(experts);
    cur.ple = ms(ple);
    cur.wiring = ms(x.wiring);
    cur.reads = ms(x.reads);
    cur.allowed = @as(f64, @floatFromInt(x.allowed)) / (1 << 30);
    inline for (.{ "wired", "commits", "missing", "from_drive", "back", "slow" }) |f| @field(cur, f) = @floatFromInt(@field(x, f));
    cur.faults = @floatFromInt(majors() -| faults0);
    cur.heat = @floatFromInt(zinc_mtl_thermal());
    if (os.macMem()) |m| {
        cur.held = @as(f64, @floatFromInt(@import("xpaged.zig").wired.load(.monotonic) -| @import("xpaged.zig").wired_trunk.load(.monotonic))) / (1 << 30);
        cur.free = @as(f64, @floatFromInt(m.avail)) / (1 << 30);
        cur.pressure = @floatFromInt(m.pressure);
        cur.swapped = @as(f64, @floatFromInt((m.swapins + m.swapouts -| mem0) * m.page_size)) / (1 << 20);
    }
    cur.clock = clock(gpu) catch 0;
    rows.append(std.heap.page_allocator, cur) catch return;
    var buf: [800]u8 = undefined;
    std.debug.print("{s}", .{line(&buf, rows.items.len, cur)});
}

pub fn majors() u64 {
    if (comptime @import("builtin").os.tag == .windows) return 0;
    var ru: std.c.rusage = undefined;
    return if (std.c.getrusage(0, &ru) == 0) @intCast(ru.majflt) else 0;
}

/// Milliseconds of the yardstick, alone on the GPU.
fn clock(gpu: *Gpu) !f64 {
    if (word == 0) word = try gpu.allocFor(.scratch, 1);
    try hal.Backend.syncStream(gpu.stream);
    var a: [9]f64 = undefined;
    zinc_mtl_prof_get(&a);
    var n: u32 = 4000;
    var p = [_]?*anyopaque{ &word, &n };
    try gpu.launch(try gpu.func("k_prof_clock"), .{ 256, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    try hal.Backend.syncStream(gpu.stream);
    var b: [9]f64 = undefined;
    zinc_mtl_prof_get(&b);
    return 1e3 * (b[0] - a[0]);
}

fn line(buf: []u8, n: usize, r: Row) []const u8 {
    return std.fmt.bufPrint(buf, "metal token {d}: {d:.1} ms (+{d:.1} between); GPU busy {d:.1}, gaps {d:.1} (longest {d:.1}), {d:.0} buffers, {d:.0} launches; driver {d:.1}, sending {d:.1} + {d:.1}, waiting {d:.1}; experts on the CPU {d:.1}, missing {d:.0} ({d:.0} from the drive) read in {d:.1}; wiring {d:.2} ({d:.0} moved, {d:.0} commits); n-grams {d:.1}; clock {d:.2}, held {d:.1} GB of {d:.1} ({d:.0} back, {d:.0} slow), free {d:.1} GB, pressure {d:.0}, swapped {d:.0} MB, {d:.0} faults, heat {d:.0}\n", .{
        n, r.wall, r.between, r.busy, r.gap, r.longest, r.buffers, r.launches, r.driver, r.encode, r.commit, r.wait, r.cpu_experts, r.missing, r.from_drive, r.reads, r.wiring, r.wired, r.commits, r.ple, r.clock, r.held, r.allowed, r.back, r.slow, r.free, r.pressure, r.swapped, r.faults, r.heat,
    }) catch "metal token: line too long\n";
}

fn mean(rs: []const Row) Row {
    var s: Row = .{};
    const n: f64 = @floatFromInt(@max(rs.len, 1));
    inline for (@typeInfo(Row).@"struct".field_names) |f| for (rs) |r| {
        if (@TypeOf(@field(r, f)) == f64) @field(s, f) += @field(r, f) / n else for (&@field(s, f), @field(r, f)) |*a, b| a.* += b / n;
    };
    return s;
}

/// The table, once, when the reply is written.
pub fn report() void {
    if (comptime !hal.metal) return;
    if (!on or rows.items.len < 4) return;
    const rs = rows.items[1..]; // (the first one makes buffers)
    const h = rs.len / 2;
    const f1 = rows.items[0];
    std.debug.print("\nthe first token: {d:.1} ms, of it wiring {d:.1} ({d:.0} experts, {d:.1} GB wired after it), {d:.0} missing read in {d:.1}\n", .{ f1.wall, f1.wiring, f1.wired, f1.held, f1.missing, f1.reads });
    const m = [3]Row{ mean(rs), mean(rs[0..h]), mean(rs[h..]) };
    std.debug.print("\nmetal: mean of {d} tokens (ms)          all   first half  second half\n", .{rs.len});
    inline for (.{
        .{ "the token", "wall" },                  .{ "between two tokens", "between" },           .{ "GPU busy", "busy" },               .{ "GPU gaps", "gap" },                    .{ "longest gap", "longest" },
        .{ "driver", "driver" },                   .{ "sending: launches", "encode" },             .{ "sending: buffers", "commit" },     .{ "CPU waits for the GPU", "wait" },      .{ "experts on the CPU", "cpu_experts" },
        .{ "missing experts read", "reads" },      .{ "wiring", "wiring" },                        .{ "n-grams on the CPU", "ple" },      .{ "command buffers (count)", "buffers" }, .{ "launches (count)", "launches" },
        .{ "missing experts (count)", "missing" }, .{ "  from the drive", "from_drive" },          .{ "experts moved (count)", "wired" }, .{ "wire commits (count)", "commits" },    .{ "clock: a fixed GPU job", "clock" },
        .{ "experts wired (GB)", "held" },         .{ "experts allowed (GB)", "allowed" },         .{ "slow wiring (count)", "slow" },    .{ "free memory (GB)", "free" },           .{ "pressure (1 is fine)", "pressure" },
        .{ "swapped (MB)", "swapped" },            .{ "faults from the drive (count)", "faults" }, .{ "heat (0 to 3)", "heat" },
    }) |f| std.debug.print("{s: <30} {d: >10.2} {d: >12.2} {d: >12.2}\n", .{ f[0], @field(m[0], f[1]), @field(m[1], f[1]), @field(m[2], f[1]) });
    for (std.enums.values(Kind), [_][]const u8{ "layers with a GDN", "layers with attention", "before and after them" }) |k, name| {
        const i = @backingInt(k);
        std.debug.print("{s: <30} {d: >10.2} ms of the CPU's way through a token, {d:.0} of them\n", .{ name, m[0].by_kind[i], m[0].layers[i] });
    }
    var u: [3]u64 = undefined;
    var all: u64 = 0;
    for (&u, uses0, &look.uses) |*a, b, *c| {
        a.* = c.load(.monotonic) - b;
        all += a.*;
    }
    if (all > 0) std.debug.print("experts used (ZINC_POOL_PROF=1): {d:.1} a token: {d} % in the tier, {d} % read just before, {d} % from the file\n", .{ @as(f64, @floatFromInt(all)) / @as(f64, @floatFromInt(rows.items.len)), u[0] * 100 / all, u[1] * 100 / all, u[2] * 100 / all });
    std.debug.print("wired beside the experts: {d} MB of the trunk\n", .{@import("xpaged.zig").wired_trunk.load(.monotonic) >> 20});
    if (xtier.current) |t| std.debug.print("tier: {d} MB in it, {d} MB allowed now, {d} in and {d} out so far\n", .{ t.resident.load(.monotonic) >> 20, t.budget.load(.monotonic) >> 20, t.moves, t.drops });
    kernels();
}

fn kernels() void {
    const K = struct { name: [*:0]const u8, s: f64, runs: u64 };
    var ks: [256]K = undefined;
    var n: usize = 0;
    while (n < ks.len) : (n += 1) if (!zinc_mtl_prof_kernel(@intCast(n), &ks[n].name, &ks[n].s, &ks[n].runs)) break;
    std.mem.sort(K, ks[0..n], {}, struct {
        fn f(_: void, a: K, b: K) bool {
            return a.s > b.s;
        }
    }.f);
    var all: f64 = 0;
    for (ks[0..n]) |k| all += k.s;
    if (all == 0) return;
    std.debug.print("by kernel (each launch alone, prompt included):\n", .{});
    for (ks[0..@min(n, 24)]) |k| if (k.runs > 0) std.debug.print("  {s: <24} {d: >9.1} ms, {d: >4.1} %, {d} launches, {d:.1} us each\n", .{ k.name, 1e3 * k.s, 100 * k.s / all, k.runs, 1e6 * k.s / @as(f64, @floatFromInt(k.runs)) });
}

test "a token's line and the mean of some" {
    var b: [800]u8 = undefined;
    const l = line(&b, 3, .{ .wall = 146.8, .missing = 12, .from_drive = 3, .launches = 1290 });
    try std.testing.expect(std.mem.startsWith(u8, l, "metal token 3: 146.8 ms (+0.0 between)") and std.mem.find(u8, l, "missing 12 (3 from the drive)") != null);
    const m = mean(&.{ .{ .wall = 2, .by_kind = .{ 1, 0, 0 } }, .{ .wall = 4, .by_kind = .{ 3, 0, 0 } } });
    try std.testing.expectEqual(@as(f64, 3), m.wall);
    try std.testing.expectEqual(@as(f64, 2), m.by_kind[0]);
}
