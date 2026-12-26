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

extern "c" fn zinc_mtl_prof_most(out: *[4]f64) void;
extern "c" fn zinc_mtl_fill_done() u64;
extern "c" fn zinc_mtl_fill_how(how: c_int) void;
extern "c" fn zinc_mtl_fill_hold(on: bool) void;
extern "c" fn zinc_mac_vm(out: *[4]u64) bool;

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
        if (std.c.getenv("ZINC_XGPU_TRY")) |w| block = std.fmt.parseInt(usize, std.mem.span(w), 10) catch 0;
        zinc_mtl_prof_set(if (each) 2 else @intFromBool(on));
        for (&uses0, &look.uses) |*a, *b| a.* = b.load(.monotonic);
    }
    if (!on) return;
    cur = .{};
    x = .{};
    zinc_mtl_prof_get(&c0);
    mem0 = if (os.macMem()) |m| m.swapins + m.swapouts else 0;
    faults0 = majors();
    n_legs = 0;
    n_kinds = 0;
    _ = zinc_mac_vm(&vm0);
    t0 = os.monoNs();
    if (last != 0) cur.between = ms(t0 - last);
    mark = t0;
    kind = .end;
}

// ---- the way of the experts through a token (xgpu.zig): from "go on" for a layer to the choice of the next one is
// that layer's experts and the next one's trunk, so a hole in the GPU's work shows between two layers
const Leg = struct { li: usize, chose: u64 = 0, went: u64 = 0, fill: [2]u64 = @splat(0) }; // (the filler's pieces done at both)
var legs: [128]Leg = undefined;
var n_legs: usize = 0;
var kinds: [128]Kind = @splat(.end); // [layer]
var n_kinds: usize = 0;
var vm0: [4]u64 = @splat(0);
var ple_faults: u64 = 0; // the token's until the end of the n-gram layers, and in all
var read_faults: u64 = 0;
var at_chose: u64 = 0;
var ple_began: u64 = 0;
var usual: f64 = 0; // a token without its reads and wiring, the slow ones left out
var slow_n: usize = 0;
var block: usize = 0; // ZINC_XGPU_TRY
const arms = 4;
const gap_ns = 10 * std.time.ns_per_ms;
const Sum = struct { n: f64 = 0, slow: f64 = 0, ms: f64 = 0, all: f64 = 0, missing: f64 = 0, faults: f64 = 0 };
var tried: [arms]Sum = @splat(.{});
var by_leg: [2]struct { n: f64 = 0, ms: f64 = 0 } = @splat(.{}); // [the next layer's kind] under 5 missing, not slow

/// Layer li's experts are known to the CPU.
pub fn chose(li: usize) void {
    if (!on or n_legs == legs.len) return;
    if (block > 0) zinc_mtl_fill_hold(false);
    legs[n_legs] = .{ .li = li, .chose = os.monoNs(), .fill = .{ zinc_mtl_fill_done(), 0 } };
    n_legs += 1;
    at_chose = majors();
}
/// And the GPU may go on.
pub fn went() void {
    if (!on or n_legs == 0) return;
    legs[n_legs - 1].went = os.monoNs();
    legs[n_legs - 1].fill[1] = zinc_mtl_fill_done();
    read_faults += majors() -| at_chose;
    if (block > 0) zinc_mtl_fill_hold(true); // (until the next choice the GPU has work of ours)
}
/// The CPU's part of an n-gram layer is over.
pub fn ngrams() void {
    if (on) ple_faults += majors() -| ple_began;
}

/// ZINC_XGPU_TRY=N with the profile: from word 61 on, by turns N words with the filler that keeps the GPU's clock up as
/// always (0), one piece of it sent at a time (1), also none from "go on" to the next choice (2), and none in a queue
/// of its own but a short piece at the end of each command buffer (3).
pub fn arm() void {
    if (!on or block == 0 or rows.items.len < 60) return;
    zinc_mtl_fill_how(@intCast((rows.items.len - 60) / block % arms));
}

fn epoch() f64 {
    var t: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &t) != 0) return 0;
    return @as(f64, @floatFromInt(t.sec)) + 1e-9 * @as(f64, @floatFromInt(t.nsec));
}

fn legsOver(r: Row) void {
    const own = r.wall - r.reads - r.wiring;
    const n = rows.items.len;
    const slow = usual > 0 and own > 1.3 * usual and own > usual + 10;
    if (!slow) usual = if (usual == 0 or n < 8) own else 0.9 * usual + 0.1 * own;
    for (legs[0..n_legs -| 1], legs[@min(1, n_legs)..n_legs]) |a, b| if (b.chose -| a.went > gap_ns) {
        // (when: seconds since 1970, to lay beside what else the machine did)
        const back = os.monoNs() -| b.chose;
        std.debug.print("  gap of {d:.1} ms before the choice of layer {d} in token {d}, way {d}, {d} filler pieces, at {d:.3}\n", .{ ms(b.chose - a.went), b.li, n, if (block > 0 and n > 60) (n - 61) / block % arms else 0, b.fill[0] -| a.fill[1], epoch() - ms(back) / 1e3 });
    };
    if (n > 8 and !slow and r.missing < 5) for (legs[0..n_legs -| 1], legs[@min(1, n_legs)..n_legs]) |a, b| {
        const k = @backingInt(kinds[b.li]);
        if (k > 1 or b.chose < a.went) continue;
        by_leg[k].n += 1;
        by_leg[k].ms += ms(b.chose - a.went);
    };
    if (block > 0 and n > 60 and (n - 61) % block >= 12) { // (what changed needs some words)
        const s = &tried[(n - 61) / block % arms];
        s.n += 1;
        s.all += r.wall;
        s.missing += r.missing;
        s.faults += r.faults;
        if (slow) s.slow += 1 else s.ms += own;
    }
    var m: [4]f64 = undefined;
    zinc_mtl_prof_most(&m);
    if (!slow or n < 8) return;
    slow_n += 1;
    var v: [4]u64 = undefined;
    _ = zinc_mac_vm(&v);
    var far: [2]struct { ms: f64 = 0, li: usize = 0, fill: u64 = 0 } = @splat(.{});
    for (legs[0..n_legs -| 1], legs[@min(1, n_legs)..n_legs]) |a, b| {
        const t = ms(b.chose -| a.went);
        if (t > far[0].ms) {
            far[1] = far[0];
            far[0] = .{ .ms = t, .li = b.li, .fill = b.fill[0] -| a.fill[1] };
        } else if (t > far[1].ms) far[1] = .{ .ms = t, .li = b.li };
    }
    const first = if (n_legs > 0) ms(legs[0].chose -| t0) else 0;
    std.debug.print("  slow, {d:.1} where {d:.1} is usual: to the choice of layer {d} ({t}) {d:.1} (filler pieces done meanwhile: {d}), of {d} ({t}) {d:.1}, of the first {d:.1}; longest command buffer {d:.0} of {d:.0}: driver {d:.1}, then {d:.1} to its start, GPU {d:.1}; pages compressed {d}, back {d}, written {d}, looked at {d}\n", .{ own, usual, far[0].li, kinds[far[0].li], far[0].ms, far[0].fill, far[1].li, kinds[far[1].li], far[1].ms, first, m[0] - c0[7], r.buffers, 1e3 * m[1], 1e3 * m[2], 1e3 * m[3], v[0] -| vm0[0], v[1] -| vm0[1], v[2] -| vm0[2], v[3] -| vm0[3] });
}

fn legsReport() void {
    std.debug.print("slow tokens: {d}; the others take {d:.1} ms without reads and wiring\n", .{ slow_n, usual });
    for (by_leg, [_][]const u8{ "GDN", "attention" }) |l, name| if (l.n > 0) std.debug.print("from a layer's go to the next one's choice, that a layer with {s}: {d:.2} ms (under 5 missing)\n", .{ name, l.ms / l.n });
    const all: f64 = @floatFromInt(rows.items.len);
    std.debug.print("faults a token: {d:.1} in the n-gram layers, {d:.1} in reading what was missing\n", .{ @as(f64, @floatFromInt(ple_faults)) / all, @as(f64, @floatFromInt(read_faults)) / all });
    if (block > 0) for (tried, [_][]const u8{ "as always", "one at a time", "held", "same queue" }) |s, name| if (s.n > 0) {
        std.debug.print("try {s: <14} {d:.0} tokens, {d:.1} ms, {d:.0} slow, the others {d:.1} without reads and wiring, {d:.1} missing, {d:.1} faults\n", .{ name, s.n, s.all / s.n, s.slow, s.ms / @max(1, s.n - s.slow), s.missing / s.n, s.faults / s.n });
    };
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
    if (k != .end and n_kinds < kinds.len) {
        kinds[n_kinds] = k;
        n_kinds += 1;
        ple_began = majors();
    }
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
    legsOver(cur);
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
    legsReport();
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
