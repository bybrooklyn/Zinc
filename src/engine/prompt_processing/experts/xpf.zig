//! Prefill's routed experts on the GPU, for chunks of ZINC_XPF_MIN tokens or more. Each
//! layer's experts stream from RAM in pieces through a ring of VRAM slots on a copy stream
//! while earlier pieces compute; the kernels read the file's bitplane tiles as they are
//! (matvec.cu k_xpf_gu, k_xpf_dn). A real layer is ~348 MB (256 experts of 1.36 MB), ~15 ms
//! over PCIe 4.0: a chunk's experts take ~0.6 s whatever its length. A share of the experts
//! (ZINC_XPF_CPU; unset, picked by chunk: autoEg) stays on the CPU, which runs them beside
//! the GPU: the coldest by a route profile (ZINC_XPF_HOT, xhot.zig), else the highest ids.
//! Positions: ids[p] is the expert in place p; [0, eg) stream, in ascending id.
//! ZINC_XPF_SKIP=1: a layer's first je pieces copy ahead as before, the rest wait for its
//! routing and copy only the experts a token routes to (xpf_cost.earlyPieces).
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../../hardware/hal.zig");
const xpf_wide = @import("xpf_wide.zig");
const xcache = @import("../../experts/vram_cache/xcache.zig");
const B = hal.Backend;
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const bpx = @import("../../experts/loading/bpx.zig");
const moe = @import("../../experts/choosing/moe.zig");
const Stager = @import("xpf_stage.zig").Stager;
const Seg = @import("xpf_stage.zig").Seg;
const xhot = @import("xhot.zig");
const xcost = @import("xpf_cost.zig");
const diag = @import("../../hardware/diag.zig");
const xl = @import("../../experts/loading/file/xlayout.zig");
const gpu_mix = @import("../../hardware/nvidia/gpu_mix.zig");
const pp = @import("../pf_prof.zig");

const Ptr = hal.DevPtr;
const TN = 32; // slots a work item (matvec.cu XP_TN)
pub const max_ring = 64;
const rot_max = 2048; // matvec.cu ROT_MAX

/// The host-to-device copy rate measured once at the first streamer init (a few ms of
/// pinned copies, cached for the process; null: not measured yet or measurement
/// refused, the modelled default stands). Tests read it to see the measurement ran.
pub var measured_copy_gbs: ?f64 = null;
/// Probes taken of a rate under `copy_low`: one taken while the link or the machine was busy
/// says 6.8 GB/s of a 26.8 GB/s slot (12-22: 160 of 256 experts a layer to the CPU, every
/// long prompt until a restart), so recheckCopy asks again, up to copy_tries_max times.
pub var copy_tries: usize = 0;
const copy_low = 0.75 * 26.0;
const copy_tries_max = 5;
const probe_bytes: usize = 32 << 20;
var copy_lock: std.atomic.Mutex = .unlocked;

fn measuredCopyGbs() ?f64 {
    while (!copy_lock.tryLock()) std.atomic.spinLoopHint();
    defer copy_lock.unlock();
    if (measured_copy_gbs) |r| return r;
    measured_copy_gbs = saneRate();
    copy_tries = 1;
    return measured_copy_gbs;
}

/// Another probe if the rate kept is low and probes are left; the best one stands.
fn betterCopyGbs() ?f64 {
    while (!copy_lock.tryLock()) std.atomic.spinLoopHint();
    defer copy_lock.unlock();
    const had = measured_copy_gbs orelse return null;
    if (had >= copy_low or copy_tries >= copy_tries_max) return had;
    copy_tries += 1;
    measured_copy_gbs = @max(had, saneRate() orelse had);
    return measured_copy_gbs;
}

/// Tests: probe the copy rate (set before the first init; unset in production). The
/// runner resets leaked globals between tests, so a test's probe never sticks.
pub var copy_probe: ?*const fn () ?f64 = null;

fn saneRate() ?f64 {
    const probe = (if (copy_probe) |p| p() else measureCopy() catch null) orelse return null;
    if (!(probe > 0)) return null;
    return xcost.saneCopyRate(probe);
}

/// One timed pinned copy each way up (a scratch piece: the ring's own slots are not
/// granted yet at init): warm-up first, best of three timed copies at ~26 GB/s the
/// model's piece would take, GB/s of the fastest. A few ms, once per process (a low rate:
/// a few times more, recheckCopy).
fn measureCopy() !f64 {
    const bytes = probe_bytes;
    var ring = try B.allocHostRing(bytes);
    defer B.freeHostRing(&ring);
    const host: [*]u8 = @ptrCast(ring.host_ptr.?);
    @memset(host[0..bytes], 0x5a);
    const dst = try B.allocFor(.prefill, bytes);
    defer B.free(dst);
    const s = B.createStream() orelse return error.NoGpu;
    defer B.destroyStream(s);
    const a = B.createTimedEvent() orelse return error.GpuEventFailed;
    defer B.destroyEvent(a);
    const b = B.createTimedEvent() orelse return error.GpuEventFailed;
    defer B.destroyEvent(b);
    try B.upload(dst, host[0..bytes], s); // warm-up: first copies run slow
    try B.syncStream(s);
    var best: f64 = 0;
    for (0..3) |_| {
        try B.recordEvent(a, s);
        try B.upload(dst, host[0..bytes], s);
        try B.recordEvent(b, s);
        try B.syncStream(s);
        best = @max(best, xcost.copyRate(bytes, B.elapsedMs(a, b), 0));
    }
    return best;
}

/// Hook for the VRAM placement planner: bytes granted (refused if below `min`). Unset:
/// free VRAM less `reserve`.
pub var planner: ?*const fn (min: u64, want: u64) u64 = null;
/// What the planner keeps free beside the ring (unset: `reserve`, as without a planner).
pub var planner_keep: ?*const fn () u64 = null;

/// Free VRAM (placement.avail) that must be left once the ring has its own, or it is refused.
pub fn spare() u64 {
    return if (planner_keep) |k| @max(reserve, k() -| @import("../../memory_planner/placement.zig").keepBytes()) else reserve;
}
const reserve: u64 = 300 << 20;
/// VRAM another owner lends for one prefill (prefill_dev: the lm_head's); acquire carves
/// the ring, and the work buffers if they fit, from it. Released before the lender's back.
pub var lent: ?struct { dev: Ptr, bytes: usize } = null;
const carve_align = 256;

/// `copy_gbs` measured once at startup (measuredCopyGbs); an env `ZINC_XPF_COST` rate
/// is explicit intent and wins, a refused measurement keeps the modelled default, so
/// a machine whose link measures at the old constant splits exactly as before.
fn measuredCost() xcost.Cost {
    var c = xcost.Cost.fromEnv();
    const modelled = (xcost.Cost{}).copy_gbs;
    if (c.copy_gbs == modelled) {
        if (measuredCopyGbs()) |r| c.copy_gbs = r;
    }
    return c;
}

pub const Opts = struct {
    min_tokens: usize = 256, // ZINC_XPF_MIN (zn bench experts --prefill-gpu)
    piece: usize = 32, // experts a piece, ZINC_XPF_PIECE
    cpu: ?f32 = null, // share of experts left to the CPU, ZINC_XPF_CPU; null: by chunk (autoEg)
    pin: bool = true, // page-lock the experts' RAM; ZINC_XPF_PIN=0 copies through a pinned ring
    mb: ?u64 = null, // VRAM budget, ZINC_XPF_MB
    hot: ?[:0]const u8 = null, // route profile (xhot.zig), ZINC_XPF_HOT
    adapt: bool = true, // the CPU also takes what the prompt's last chunk used least; ZINC_XPF_ADAPT=0
    order: xcost.Order = .auto, // coldest to the CPU (hot), highest ids (id), by layer (auto); ZINC_XPF_ORDER
    skip: bool = false, // late pieces copy only routed experts; ZINC_XPF_SKIP=1
    early: ?u16 = null, // skip: pieces a layer copied before routing; ZINC_XPF_EARLY (null: by the gap)
    q46: bool = true, // also Q4/Q6/TCQ4 gate_up and Q6/TCQ4 down (the sm_80 kernels)

    /// Tests set this in place of the environment.
    pub var override: ?Opts = null;

    pub fn fromEnv() ?Opts {
        if (override) |o| return o;
        var o: Opts = .{};
        if (env("ZINC_XPF_MIN")) |v| o.min_tokens = std.fmt.parseInt(usize, v, 10) catch o.min_tokens;
        if (env("ZINC_XPF_PIECE")) |v| o.piece = @max(1, std.fmt.parseInt(usize, v, 10) catch o.piece);
        if (env("ZINC_XPF_CPU")) |v| {
            o.cpu = std.math.clamp(std.fmt.parseFloat(f32, v) catch 0, 0, 1);
        } else if (@import("../../text_generation/many_chats/exact.zig").on()) o.cpu = 0;
        if (env("ZINC_XPF_PIN")) |v| o.pin = !std.mem.eql(u8, v, "0");
        if (env("ZINC_XPF_MB")) |v| o.mb = std.fmt.parseInt(u64, v, 10) catch null;
        if (std.c.getenv("ZINC_XPF_HOT")) |v| o.hot = std.mem.span(v);
        if (env("ZINC_XPF_ADAPT")) |v| o.adapt = !std.mem.eql(u8, v, "0");
        if (env("ZINC_XPF_ORDER")) |v| o.order = std.meta.stringToEnum(xcost.Order, v) orelse .auto;
        if (env("ZINC_XPF_SKIP")) |v| o.skip = std.mem.eql(u8, v, "1");
        if (env("ZINC_XPF_EARLY")) |v| o.early = std.fmt.parseInt(u16, v, 10) catch null;
        return o;
    }
    fn env(name: [*:0]const u8) ?[]const u8 {
        return if (libc.getenv(name)) |v| std.mem.span(v) else null;
    }
};

/// A layer's experts as four spans, each every expert's back to back: gate_up planes and
/// scales, down nibbles and scales (the file's layout). Other formats run on the CPU.
const Spans = [4][]const u8;

/// A layer's gate_up and down formats. BP3/Q4 always; with Opts.q46 (the default) also gate_up
/// BP3, Q4, Q6 or TCQ4 with down Q4, Q6 or TCQ4 (the sm_80 kernels only, else the CPU: one pair a
/// streamer, the first layer's). Prefill KL gate was ambiguous (near-tie flips); text read coherently, not compared token by token.
pub const Fmt = [2]bpx.Kind;
const fmt_base: Fmt = .{ .bp3, .q4 };

fn fmtOf(l: bpx.Layer, q46: bool) ?Fmt {
    if (l.gu.len == 0 or l.dn.len == 0) return null;
    if (bpx.onMix(l)) return if ((q46 or hal.vulkan()) and rowTrellis(l)) fmtMix(&.{l}, null).? else null; // (one layer's: init takes every layer's)
    const f: Fmt = .{ l.gu[0].kind, l.dn[0].kind };
    if (std.meta.eql(f, fmt_base)) return f;
    if (!q46) return null;
    const gu_ok = f[0] == .bp3 or f[0] == .q4 or f[0] == .q6 or f[0] == .tcq4;
    const dn_ok = f[1] == .q4 or f[1] == .q6 or f[1] == .tcq4;
    return if (gu_ok and dn_ok) f else null;
}

/// Every expert of the layer in the row trellises (tcq3r, tcq4): matvec_mix80.cu's kernels take it.
fn rowTrellis(l: bpx.Layer) bool {
    for (l.gu, l.dn) |g, d| if (!g.kind.rowTrellis() or !d.kind.rowTrellis()) return false;
    return l.gu.len > 0;
}

/// With a layer that has tcq3r experts (on Vulkan any trellis: bpx.onMix), the streamer takes every row trellis layer, each expert in its own
/// format, and this is the larger format of each half: the VRAM cache's slot (XPf.mix). Wide layers it takes (`wide`: their shape)
/// go the same way, and widen it. Else null.
fn fmtMix(layers: []const ?bpx.Layer, wide: ?struct { E: usize, H: usize, I: usize }) ?Fmt {
    var any = false;
    var f: Fmt = .{ .tcq3r, .tcq3r };
    for (layers) |ol| {
        const l = ol orelse continue;
        const w = if (wide) |d| bpx.isWide(l) and xpf_wide.eligible(l, d.E, d.H, d.I, rot_max) else false;
        if (!rowTrellis(l) and !w) continue;
        any = any or bpx.onMix(l) or w;
        for (l.gu, l.dn) |g, d| for (&f, [2]bpx.Kind{ g.kind, d.kind }) |*v, k| {
            if (k.bits() > v.bits()) v.* = k;
        };
    }
    return if (any) f else null;
}

/// A wide layer's experts in a packed resident layer: `at` is XCache.rat's map (place / wide_align | formats).
const Packed = struct {
    at: []const u32,
    start: []const u32,
    H: usize,
    I: usize,
    len: usize,

    pub fn get(p: Packed, e: usize) ?xpf_wide.Expert {
        const v = p.at[e];
        const count = p.start[e + 1] - p.start[e];
        if (count == 0) return null;
        const code = [2]u32{ v >> 29, (v >> xcache.XCache.id_shift) & 7 };
        const gu: u64 = @as(u64, v & xcache.XCache.id_mask) * xcache.XCache.wide_align;
        const dn = gu + xcache.XCache.offsets(p.H, p.I, .{ xpf_wide.bitsOf(code[0]), xpf_wide.bitsOf(code[1]) })[2];
        return .{ .code = code, .tiles = .{ @intCast(gu / 128), @intCast(dn / 128) }, .sc = .{ @intCast(gu / 16), @intCast(dn / 16) }, .first = p.start[e], .count = count };
    }
};

/// A wide layer's experts in a streamed piece, placed as places() and issue() lay them out.
const Piece = struct {
    x: *const XPf,
    li: usize,
    ids: []const u16,
    pst: []const u32,
    len: usize,

    pub fn get(p: Piece, j: usize) ?xpf_wide.Expert {
        const count = p.pst[j + 1] - p.pst[j];
        if (count == 0) return null;
        const c = p.x.wcode[p.li * p.x.E + p.ids[j]];
        const at: u32 = @intCast(j);
        return .{ .code = .{ c >> 3, c & 7 }, .tiles = .{ p.x.ppos[j], p.x.ppos[p.x.pe + 1 + j] }, .sc = .{ at, at }, .first = p.pst[j], .count = count };
    }
};

fn perOf(f: Fmt, H: usize, I: usize) [4]usize {
    return .{ 2 * I / 8 * (H / 128) * f[0].tileBytes(), 2 * I * (H / 128) * 2, H / 8 * (I / 128) * f[1].tileBytes(), H * (I / 128) * 2 };
}

/// Q4 and Q6 beside BP3/Q4: CUDA's sm_80 kernels only.
fn q46On() bool {
    return if (Opts.fromEnv()) |o| o.q46 and !hal.vulkan() else false;
}

/// Bytes of one expert of the first layer GPU prefill takes, if its formats are not BP3/Q4
/// (Opts.q46); else null.
pub fn expertBytesOf(layers: []const ?bpx.Layer, E: usize, H: usize, I: usize) ?usize {
    const q46 = q46On();
    if (!q46 and !hal.vulkan()) return null;
    if (fmtMix(layers, if (q46 and !hal.vulkan()) .{ .E = E, .H = H, .I = I } else null)) |f| {
        var n: usize = 0;
        for (perOf(f, H, I)) |p| n += p;
        return n;
    }
    for (layers) |l| if (layerEligibleAs(l, E, H, I, null, q46)) {
        if (std.meta.eql(fmtOf(l.?, q46).?, fmt_base)) return null;
        var n: usize = 0;
        for (perOf(fmtOf(l.?, q46).?, H, I)) |p| n += p;
        return n;
    };
    return null;
}

/// The VRAM expert cache as the streamer sees it (xcache.zig adapts XCache to this):
/// `held` is the device pointer of (model layer, expert) if already in VRAM, null if
/// not; `held_share` the fraction of the layer's experts held (resident: 1, else
/// landed slots/E: the cost model's held experts, xcost.heldShare). Provider state is the
/// caller's (prefill_dev owns both). Held experts copy on the main stream after
/// `ready` (the main stream waits for fills still uploading, D3): fills wait on the main
/// stream's tail, and resizes and frees sync it, so none races the copy. The copy
/// stream would race all three (and the stager queues its copies late).
pub const CacheSrc = struct {
    ctx: *anyopaque,
    held: *const fn (ctx: *anyopaque, li: usize, e: usize) ?Ptr,
    held_share: *const fn (ctx: *anyopaque, li: usize) f32,
    ready: *const fn (ctx: *anyopaque) anyerror!void,
    /// Whether layer li's held experts lie in slots of their own size (two slot sizes): their pieces back to back.
    tight: *const fn (ctx: *anyopaque, li: usize) bool = never,

    fn never(_: *anyopaque, _: usize) bool {
        return false;
    }
};

pub const XPf = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    E: usize,
    H: usize,
    I: usize,
    k: usize,
    eg: usize, // experts in places [0, eg) on the GPU
    auto: bool = false, // eg by chunk (Opts.cpu null)
    rank: []u16 = &.{}, // [layer][E] hottest first by pshare + last (ties: lower id)
    pshare: []f32 = &.{}, // [layer][E] the profile's shares by id (uniform without one)
    last: []u32 = &.{}, // [layer][E] this prompt's last chunk's choices
    adapt: bool = true, // rank by the last chunk too (Opts.adapt)
    pend: ?usize = null, // streamed layer launched, its CPU share not yet finished
    profiled: bool = false, // setHot ran
    ids: []u16 = &.{}, // [layer][E] place -> expert: hottest eg first (xhot.split), or id order
    ranked: []bool = &.{}, // [layer] ids hottest first (else id order: fewer copy runs)
    order: xcost.Order = .auto,
    fresh: bool = true, // orders not yet chosen for this prompt or share
    n_last: usize = 0, // the last launch's tokens
    hsc: []f32 = &.{}, // [layer][E] expected route shares by id (profile, chunk before)
    skip: bool = false, // Opts.skip
    early: ?u16 = null, // Opts.early
    je: []u16 = &.{}, // [layer] pieces copied before its routing (ppl without skip)
    tr: []f32 = &.{}, // [layer] measured gap to its routing, ms a token (0: unknown)
    known: [2]u64 = .{ 0, 0 }, // pieces whose layer's routing (used) is known
    used: []bool = &.{}, // [E] the launched layer's experts some token routes to
    copied: u64 = 0, // bytes queued for copy (tests, bench)
    /// VRAM expert cache to reuse (audit B3): `held(li, e)` is the device pointer of the
    /// expert if the cache already holds it, else null. Set by the caller after init
    /// (prefill_dev), so the streamer's spans and the cache's slots must agree: same
    /// H/I/E, slot bytes equal to one expert's four spans, spans at the slot's offsets.
    /// A held expert is copied device-to-device into the ring (no PCIe traffic); a
    /// resident layer's every expert is held. `reused` counts the experts so spared a
    /// host copy (tests, bench); the cost model leaves held experts out of the copy
    /// bytes (decide/autoEg via `heldShare`).
    cache: ?CacheSrc = null,
    near: bool = true, // this chunk takes what the cache holds from there (set before begin)
    reused: u64 = 0, // experts copied from the cache instead of RAM (tests, bench)
    ev_beg: []hal.Event = &.{}, // [layer] timed: routing known (launch)
    ev_end: []hal.Event = &.{}, // [layer] timed: its experts done (finish)
    last_ix: ?usize = null, // the layer finish ran last, this chunk
    ev_l: [2]hal.Event = .{ null, null }, // timed, copy stream: a layer's late copies start, end
    late_ix: ?usize = null, // the layer whose late copies ev_l time
    late_t: [3]f64 = .{ 0, 0, 0 }, // late copies: ms copying, ms queued behind earlier copies, layers
    from_ix: ?usize = null, // the launched layer's gap starts at this one's end
    pst: []u32 = &.{}, // [E + 1] a launch's places' first slots in its order
    segs: []Seg = &.{}, // a piece's copies (4 a run of adjacent experts)
    cost: xcost.Cost = .{},
    cpu_k: f64 = 1, // the CPU share's measured time over the model's (noteCpu), on its rates
    cpu_t: [2]f64 = .{ 0, 0 }, // this chunk's CPU shares: ms measured, ms modelled
    pe: usize, // experts a piece
    ppl: usize, // pieces a layer
    R: usize, // ring slots
    per: [4]usize, // bytes an expert in each span (mix: at most, its tiles; off a piece's span is this times pe)
    mix: bool = false, // fmtMix: experts of two sizes, back to back in the file and in a piece
    toff: []u32 = &.{}, // mix: [layer][2][E + 1] where an expert's gate_up and down tiles start, in 128-byte units
    ppos: []u32 = &.{}, // mix: [2][pe + 1] a piece's places, in the same units (places)
    xb: usize = 0, // bytes an expert, on average
    tcq4_bytes: [2]usize = .{ 0, 0 }, // a tcq4 expert's gate_up and down tiles
    res_four: []u8 = &.{}, // mix: [model layer][E] a resident expert's formats: bit 0 gate_up is tcq4, bit 1 down is
    slot_bytes: usize,
    lix: []i32, // model layer -> streamed layer, or -1
    spans: []Spans,
    seeds: []?[2]u32,
    res: []Ptr = &.{}, // model layer -> resident VRAM experts (XCache.res), 0 if not resident
    res_live: []const Ptr = &.{}, // live XCache.res slice, checked against xadapt eviction
    res_elig: []bool = &.{}, // model layer eligible for GPU prefill once resident (resEligible)
    res_gu4: []bool = &.{}, // model layer runs k_res_gu4 (gu4Resident)
    res_seeds: []?[2]u32 = &.{},
    res_stride: usize = 0,
    res_off: [4]usize = .{ 0, 0, 0, 0 },
    n_res: usize = 0,
    wide: []bool = &.{}, // model layer is a wide one (xpf_wide.zig), resident or streamed
    wcode: []u8 = &.{}, // [model layer][E] a wide layer's formats: gate_up's code << 3 | down's
    rat: ?*const [][]u32 = null, // XCache.rat: where a packed layer's experts lie, and in what formats
    k_wide: ?xpf_wide.Kernels = null,
    wlists: []xpf_wide.Lists = &.{}, // a wide layer's work lists, a piece each (resident: the first)
    ring: Ptr = 0,
    copy: hal.Stream = null,
    ev_free: [max_ring]hal.Event = @splat(null),
    ev_copied: [max_ring]hal.Event = @splat(null),
    job: [max_ring]u32 = @splat(0), // stager job of the piece in each slot
    cur: u64 = 0, // next piece to compute
    issued: u64 = 0, // next piece to copy
    reg: ?[]const u8 = null,
    /// Not pinned because the experts were still moving into RAM (warm.zig): made again after.
    unpinned_warm: bool = false,
    stager: ?*Stager = null,
    carve: bool = false, // the ring in `lent`
    own: u8 = 0, // buffers from the driver (bits of bufs()), freed by release
    skip_copy: bool = false, // bench: compute only (the slots hold whatever they hold)
    min_tokens: usize = 0, // the caller's: chunks below run on the CPU
    act: usize, // bytes of work buffers
    min_r: usize, // ring slots: fewest and most
    want_r: usize,
    mb: ?u64,
    cap: usize,
    xq: Ptr = 0,
    xs: Ptr = 0,
    gu: Ptr = 0,
    aq: Ptr = 0,
    as: Ptr = 0,
    yk: Ptr = 0,
    tab: Ptr = 0, // [work uint4 * wmax | order | inv | wts]
    all: Ptr = 0, // a u32 count no slot reaches (k_xc_act's)
    host: []u32,
    // Vulkan, resident layers: the picks and weights come down here while the shared expert
    // runs (routeAhead, routeLand); ev_rt is recorded behind the copy, ev_go behind a launch
    rt_ring: hal.HostRing = .{},
    ev_rt: hal.Event = null,
    ev_go: hal.Event = null,
    wmax: usize,
    wstart: []u32, // a launch's first work item of each piece
    k_: [7]hal.Func = undefined, // quant_x, rot_quant_xn, xpf_gu, xc_act, xc_act_rot, xpf_dn, xpf_sum
    k_res: [2]hal.Func = .{ null, null }, // k_xpf_gu_res[_tc], k_xpf_dn_res[_tc]
    k_res_gu4: hal.Func = null, // k_xpf_gu4_res[_tc, _tcf] (Vulkan)
    res_rows: [2]u32 = .{ 64, 64 }, // rows a workgroup of k_res_gu4, k_res[1] (the _tcf kernels: 128)
    tc120_pair: ?[2]hal.Func = null, // k_xpf_gu/dn_tc120 when tn=64 (both pairs or neither)
    res_tc120_pair: ?[2]hal.Func = null,
    k_sum_120: ?hal.Func = null, // k_xpf_sum_120 (256-bit streaming sum)
    tn: usize = TN, // slots per work item (64 on sm_120/Vulkan TC, 32 otherwise)
    xpf_smem: u32 = 0, // dynamic smem for 3-stage sm_120 expert kernels

    pub const Res = struct { ptrs: []const Ptr, stride: usize, off: [4]usize, rat: ?*const [][]u32 = null };

    /// Layers launched (tests check the experts streamed).
    pub var launches: usize = 0;
    /// The last init's null was VRAM refused (a later prompt may get it), not the formats.
    pub var short: bool = false;
    /// Tests: the fewest ring slots (else a layer's pieces), so a small lender holds a ring.
    pub var min_ring: ?usize = null;
    /// Rings carved from lent VRAM (tests check the lent path ran).
    pub var carves: usize = 0;
    /// Tests that read x.gu after down has overwritten x.yk set this to keep them separate.
    pub var no_alias_gu: bool = false;

    /// For chunks of up to `cap` tokens over `layers` (null: on the CPU); null if no layer
    /// streams or the budget refuses. `io` runs the pinned ring when pinning fails.
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, io: ?std.Io, layers: []const ?bpx.Layer, E: usize, H: usize, I: usize, k: usize, cap: usize, o: Opts) !?*XPf {
        return initRes(gpa, gpu, io, layers, E, H, I, k, cap, o, null, true);
    }

    /// init with optional VRAM-resident layers (XCache.res) run directly without PCIe copies;
    /// want_ring false allocates only work buffers for resident layers (short prompts).
    pub fn initRes(gpa: std.mem.Allocator, gpu: *Gpu, io: ?std.Io, layers: []const ?bpx.Layer, E: usize, H: usize, I: usize, k: usize, cap: usize, o: Opts, res: ?Res, want_ring: bool) !?*XPf {
        short = false;
        if (E > xl.max_experts) return refuse("experts past the stack buffers");
        const P = cap * k;
        if (P == 0 or P > 65535 or H % 128 != 0 or I % 128 != 0) return refuse("chunk or expert shape out of range");
        const any_wide = for (layers) |l| {
            if (l) |ly| if (bpx.isWide(ly)) break true;
        } else false;
        // the streamer's formats: the first eligible layer's; layers in others stay on the CPU
        const q46 = o.q46 and !hal.vulkan(); // (Vulkan streams BP3/Q4 and the trellises)
        // (wide layers: CUDA's tensor cores, resident or streamed; streamed ones as the trellis mix, q46)
        const k_wide = if (any_wide and !hal.vulkan() and !hal.metal) try xpf_wide.load(gpu) else null;
        const wide_streams = k_wide != null and q46;
        const mixed = if (q46 or hal.vulkan()) fmtMix(layers, if (wide_streams) .{ .E = E, .H = H, .I = I } else null) else null;
        const fmt: Fmt = mixed orelse for (layers) |l| {
            if (layerEligibleAs(l, E, H, I, null, q46)) break fmtOf(l.?, q46).?;
        } else fmt_base;
        const base_fmt = std.meta.eql(fmt, fmt_base);
        if (!base_fmt and !(hal.vulkan() and mixed != null) and !(gpu.hasTc() and !@import("../../hardware/gpu.zig").tc_off and gpu.mod80 != null))
            return refuse("Q4/Q6 experts need the sm_80 tensor-core kernels (this GPU has none)");
        const per = perOf(fmt, H, I);
        const eg = E - @as(usize, @intFromFloat(@round((o.cpu orelse 0) * @as(f32, @floatFromInt(E)))));
        if (eg == 0 and res == null) return refuse("every expert on the CPU (ZINC_XPF_CPU=1)");
        const pe = @max(1, @min(o.piece, @max(1, eg)));
        const ppl = if (eg > 0) (eg + pe - 1) / pe else 1;
        const slot_bytes = pe * (per[0] + per[1] + per[2] + per[3]);
        // (wide layers keep two work lists a chunk, one a half)
        const wmax = (P / TN + E) * @as(usize, if (any_wide) 2 else 1);
        const tab_words = 4 * wmax + 3 * P;
        const gu_b: usize = if (!no_alias_gu and 2 * I <= H) 0 else 8 * I;
        const act = P / k * (H + H / 16) + P * (gu_b + I + I / 16 + 4 * H) + 4 * tab_words + 4;
        const want_r = @min(2 * ppl, max_ring);
        // a ring of less than a layer leaves most copies outside the trunk: slower than the
        // CPU in the bench below 512 tokens
        const min_r = if (min_ring) |r| @max(1, r) else @max(2, @min(ppl, max_ring));
        const x = try gpa.create(XPf);
        x.* = .{ .gpa = gpa, .gpu = gpu, .E = E, .H = H, .I = I, .k = k, .eg = eg, .auto = o.cpu == null, .pe = pe, .ppl = ppl, .R = 0, .per = per, .slot_bytes = slot_bytes, .lix = &.{}, .spans = &.{}, .seeds = &.{}, .cap = cap, .host = &.{}, .wstart = &.{}, .wmax = wmax, .act = act, .min_r = min_r, .want_r = want_r, .mb = o.mb };
        errdefer x.deinit();
        x.mix = mixed != null;
        x.ppos = try gpa.alloc(u32, if (x.mix) 2 * (pe + 1) else 0);
        x.tcq4_bytes = .{ perOf(.{ .tcq4, .tcq4 }, H, I)[0], perOf(.{ .tcq4, .tcq4 }, H, I)[2] };
        if (x.mix) {
            x.res_four = try gpa.alloc(u8, layers.len * E);
            @memset(x.res_four, 0);
            for (layers, 0..) |ol, li| if (ol) |l| if (l.gu.len == E and l.dn.len == E) for (l.gu, l.dn, x.res_four[li * E ..][0..E]) |g, d, *v| {
                v.* = @as(u8, @intFromBool(g.kind == .tcq4)) | @as(u8, @intFromBool(d.kind == .tcq4)) << 1;
            };
        }
        x.lix = try gpa.alloc(i32, layers.len);
        x.res = try gpa.alloc(Ptr, layers.len);
        @memset(x.res, 0);
        x.res_elig = try gpa.alloc(bool, layers.len);
        @memset(x.res_elig, false);
        x.res_gu4 = try gpa.alloc(bool, layers.len);
        @memset(x.res_gu4, false);
        x.res_seeds = try gpa.alloc(?[2]u32, layers.len);
        @memset(x.res_seeds, null);
        const can_res = res != null and !hal.metal;
        x.wide = try gpa.alloc(bool, layers.len);
        @memset(x.wide, false);
        x.k_wide = k_wide;
        if (k_wide != null) {
            x.wcode = try gpa.alloc(u8, layers.len * E);
            x.wlists = try gpa.alloc(xpf_wide.Lists, ppl);
            for (layers, 0..) |ol, li| if (xpf_wide.eligible(ol, E, H, I, rot_max)) {
                for (x.wcode[li * E ..][0..E], 0..) |*v, e| v.* = bpx.wideCode(ol.?, e);
            };
            if (can_res) x.rat = res.?.rat;
        }
        var n: usize = 0;
        for (layers, x.lix, 0..) |l, *ix, li| {
            ix.* = -1;
            const streams = if (x.mix) mixEligible(l, E, H, I) else layerEligibleAs(l, E, H, I, fmt, q46);
            if (x.k_wide != null and xpf_wide.eligible(l, E, H, I, rot_max)) {
                x.wide[li] = true;
                x.res_elig[li] = x.rat != null;
                if (x.rat != null and li < res.?.ptrs.len and res.?.ptrs[li] != 0) {
                    x.res[li] = res.?.ptrs[li];
                    x.res_seeds[li] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
                    x.n_res += 1;
                } else if (eg > 0 and wide_streams and backToBack(l.?, E, H, I)) {
                    ix.* = @intCast(n);
                    n += 1;
                }
            } else if (streams or gu4Resident(l, E, H, I)) {
                x.res_elig[li] = true;
                x.res_gu4[li] = gu4Resident(l, E, H, I);
                if (can_res and li < res.?.ptrs.len and res.?.ptrs[li] != 0) {
                    x.res[li] = res.?.ptrs[li];
                    x.res_seeds[li] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
                    x.n_res += 1;
                } else if (eg > 0 and streams) {
                    ix.* = @intCast(n);
                    n += 1;
                }
            }
        }
        if ((n == 0 and x.n_res == 0) or (n > 0 and !o.pin and io == null)) {
            x.deinit();
            return refuse("no layer's experts in the streamable formats");
        }
        const use_tc = gpu.hasTc() and !@import("../../hardware/gpu.zig").tc_off;
        var use_tc120 = use_tc and gpu.mod120 != null and base_fmt;
        if (use_tc120) { // the 120 tiles need tn=64 (below); commit only when both streamed and resident pairs load
            const gu = try gpu.func120("k_xpf_gu_tc120");
            const dn = try gpu.func120("k_xpf_dn_tc120");
            const nofn: hal.Func = null;
            const gu_r = if (x.n_res > 0) try gpu.func120("k_xpf_gu_res_tc120") else nofn;
            const dn_r = if (x.n_res > 0) try gpu.func120("k_xpf_dn_res_tc120") else nofn;
            if (gu == null or dn == null or (x.n_res > 0 and (gu_r == null or dn_r == null))) {
                use_tc120 = false;
            } else {
                x.tc120_pair = .{ gu.?, dn.? };
                if (x.n_res > 0) x.res_tc120_pair = .{ gu_r.?, dn_r.? };
            }
        }
        if (x.n_res > 0) {
            x.res_live = res.?.ptrs;
            x.res_stride = res.?.stride;
            x.res_off = res.?.off;
            if (use_tc120) {
                x.k_res = x.res_tc120_pair.?;
            } else if (x.mix) {
                x.k_res = try gpu_mix.prompt(gpu) orelse return refuseX(x);
            } else if (!base_fmt) {
                x.k_res = .{ (try gpu.func80(fmtName(fmt, 0, true))).?, (try gpu.func80(fmtName(fmt, 1, true))).? };
            } else if (use_tc) {
                x.k_res[0] = (try gpu.func80("k_xpf_gu_res_tc80")) orelse try gpu.func("k_xpf_gu_res_tc");
                x.k_res[1] = (try gpu.func80("k_xpf_dn_res_tc80")) orelse try gpu.func("k_xpf_dn_res_tc");
            } else {
                x.k_res[0] = try gpu.func("k_xpf_gu_res");
                x.k_res[1] = try gpu.func("k_xpf_dn_res");
            }
            if (hal.vulkan()) x.k_res_gu4 = try gpu.func(if (use_tc) "k_xpf_gu4_res_tc" else "k_xpf_gu4_res");
            if (hal.vulkan() and use_tc and !x.mix and !@import("../../hardware/gpu.zig").tcf_off) f16: { // f16 cooperative matrices, where the device has them
                const gu = gpu.func("k_xpf_gu4_res_tcf") catch break :f16;
                const dn = gpu.func("k_xpf_dn_res_tcf") catch break :f16;
                if (2 * I % 128 == 0) {
                    x.k_res_gu4 = gu;
                    x.res_rows[0] = 128;
                }
                if (H % 128 == 0) {
                    x.k_res[1] = dn;
                    x.res_rows[1] = 128;
                }
            }
        }
        if (n == 0) {
            x.min_r = 0;
            x.want_r = 0;
        }
        x.spans = try gpa.alloc(Spans, n);
        x.seeds = try gpa.alloc(?[2]u32, n);
        x.toff = try gpa.alloc(u32, if (x.mix) n * 2 * (E + 1) else 0);
        for (per) |p| x.xb += p;
        if (x.mix and n > 0) {
            var sum: u64 = 0;
            for (layers, x.lix) |l, ix| if (ix >= 0) {
                sum += tileStarts(l.?, x.toff[@as(usize, @intCast(ix)) * 2 * (E + 1) ..][0 .. 2 * (E + 1)]) / E;
            };
            x.xb = @intCast(sum / n + per[1] + per[3]);
        }
        for (layers, x.lix) |l, ix| if (ix >= 0) {
            x.spans[@intCast(ix)] = if (x.mix) mixSpans(l.?, x.toff[@as(usize, @intCast(ix)) * 2 * (E + 1) ..][0 .. 2 * (E + 1)]) else spansOf(l.?, E, H, I, fmt).?;
            x.seeds[@intCast(ix)] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
        };
        x.rank = try gpa.alloc(u16, n * E);
        x.ids = try gpa.alloc(u16, n * E);
        x.hsc = try gpa.alloc(f32, n * E);
        x.ranked = try gpa.alloc(bool, n);
        x.pst = try gpa.alloc(u32, E + 1);
        x.segs = try gpa.alloc(Seg, 4 * pe);
        x.pshare = try gpa.alloc(f32, n * E);
        x.last = try gpa.alloc(u32, n * E);
        x.je = try gpa.alloc(u16, n);
        x.tr = try gpa.alloc(f32, n);
        x.used = try gpa.alloc(bool, E);
        @memset(x.je, @intCast(ppl));
        @memset(x.tr, 0);
        x.ev_beg = try gpa.alloc(hal.Event, n);
        @memset(x.ev_beg, null);
        x.ev_end = try gpa.alloc(hal.Event, n);
        @memset(x.ev_end, null);
        x.skip = o.skip;
        x.early = o.early;
        if (o.skip and n > 0) for (x.ev_beg, x.ev_end) |*a, *b| {
            a.* = B.createTimedEvent() orelse return error.GpuEventFailed;
            b.* = B.createTimedEvent() orelse return error.GpuEventFailed;
        };
        if (o.skip and n > 0) for (&x.ev_l) |*e| {
            e.* = B.createTimedEvent() orelse return error.GpuEventFailed;
        };
        x.cost = measuredCost();
        x.adapt = o.adapt;
        x.order = o.order;
        @memset(x.pshare, 1 / @as(f32, @floatFromInt(E)));
        x.forget();
        if (o.hot) |p| if (n > 0) x.loadHot(p);
        x.host = try gpa.alloc(u32, tab_words);
        x.wstart = try gpa.alloc(u32, ppl + 1);
        x.all = try gpu.allocFor(.prefill, 1);
        try gpu.put(x.all, &.{@bitCast(@as(u32, 0xffffffff))});
        if (n > 0) {
            x.copy = B.createStream() orelse return error.NoGpu;
            for (x.ev_free[0..want_r], x.ev_copied[0..want_r]) |*a, *b| {
                a.* = B.createEvent() orelse return error.GpuEventFailed;
                b.* = B.createEvent() orelse return error.GpuEventFailed;
            }
        }
        inline for (.{ "k_quant_x", "k_rot_quant_xn", "k_xpf_gu", "k_xc_act", "k_xc_act_rot", "k_xpf_dn", "k_xpf_sum" }, 0..) |name, i| x.k_[i] = try gpu.func(name);
        if (use_tc120) {
            x.k_[2] = x.tc120_pair.?[0];
            x.k_[5] = x.tc120_pair.?[1];
            x.tn = 64;
            x.xpf_smem = 47616;
        } else if (x.mix) {
            const km = try gpu_mix.prompt(gpu) orelse return refuseX(x);
            x.k_[2], x.k_[5] = km;
        } else if (!base_fmt) {
            x.k_[2] = (try gpu.func80(fmtName(fmt, 0, false))).?;
            x.k_[5] = (try gpu.func80(fmtName(fmt, 1, false))).?;
        } else if (use_tc) { // the tensor cores, same floats
            x.k_[2] = (try gpu.func80("k_xpf_gu_tc80")) orelse try gpu.func("k_xpf_gu_tc");
            x.k_[5] = (try gpu.func80("k_xpf_dn_tc80")) orelse try gpu.func("k_xpf_dn_tc");
            if (hal.vulkan()) x.tn = 64;
        }
        if (gpu.mod120 != null and H % 8 == 0 and k <= 64) {
            x.k_sum_120 = try gpu.func120("k_xpf_sum_120");
        }
        const need_ring = n > 0 and want_ring;
        var ok = try x.acquireMode(need_ring);
        x.syncRes();
        if (!ok and need_ring and x.n_res > 0) {
            ok = try x.acquireMode(false);
            x.syncRes();
        }
        if (!ok) {
            x.deinit();
            short = true;
            return null;
        }
        if (n > 0) {
            // no page-lock over pages warm.zig or xtier is about to replace (mremap, mmap)
            x.unpinned_warm = o.pin and @import("../../experts/loading/warm.zig").pinUnsafe();
            if (o.pin and !x.unpinned_warm) x.pin();
            if (x.reg == null) {
                const i = io orelse {
                    x.deinit();
                    return refuse("cannot page-lock the experts, and no thread pool for the pinned ring");
                };
                x.stager = try Stager.init(gpa, i, x.copy, 4 * pe);
            }
        }
        return x;
    }

    /// The ring (if with_ring) and work buffers, as many slots as the budget gives (false: refused).
    fn acquireMode(x: *XPf, with_ring: bool) !bool {
        if (!with_ring or x.spans.len == 0) {
            x.R = 0;
            const lb = if (lent) |l| l.bytes else 0;
            x.carve = lb >= x.act + 8 * carve_align;
            if (!x.carve) {
                const got: u64 = if (planner) |p| p(x.act, x.act) else if (x.mb) |mb| mb << 20 else @import("../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
                if (got < x.act) {
                    diag.set("{d} MB of VRAM for the work buffers, {d} MB granted", .{ x.act >> 20, got >> 20 });
                    return false;
                }
            }
            x.allocAll() catch |e| {
                x.release();
                if (e != error.GpuOom) return e;
                diag.set("{d} MB of VRAM for the work buffers refused", .{x.act >> 20});
                return false;
            };
            if (x.carve) carves += 1;
            return true;
        }
        const lb = if (lent) |l| l.bytes else 0;
        const carve_min = @min(x.min_r, @max(2, x.ppl / 2));
        const beside = @min(x.want_r, (lb -| (x.act + 8 * carve_align)) / x.slot_bytes);
        const alone = @min(x.want_r, lb / x.slot_bytes);
        x.carve = beside >= carve_min or alone >= carve_min;
        if (x.carve) {
            x.R = if (beside >= carve_min) beside else alone;
            const drv = x.driverBytes();
            const got: u64 = if (drv == 0) 0 else if (planner) |p| p(drv, drv) else if (x.mb) |mb| mb << 20 else @import("../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
            if (got < drv) {
                diag.set("{d} MB of VRAM for the work buffers, {d} MB granted", .{ drv >> 20, got >> 20 });
                x.carve = false;
                return false;
            }
        } else {
            const min = x.act + x.min_r * x.slot_bytes;
            const want = x.act + x.want_r * x.slot_bytes;
            const got: u64 = if (planner) |p| p(min, want) else if (x.mb) |mb| mb << 20 else @import("../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
            if (got < min) {
                diag.set("{d} MB of VRAM for the ring and buffers, {d} MB granted", .{ min >> 20, got >> 20 });
                return false;
            }
            x.R = @intCast(@min(x.want_r, (got - x.act) / x.slot_bytes));
        }
        x.allocAll() catch |e| {
            x.release();
            if (e != error.GpuOom) return e;
            // (VRAM taken since it was counted: the chunk's experts run on the CPU)
            diag.set("{d} MB of VRAM for the ring and buffers refused", .{(x.act + x.R * x.slot_bytes) >> 20});
            return false;
        };
        if (x.carve) carves += 1;
        return true;
    }

    fn bufs(x: *XPf) [8]*Ptr {
        return .{ &x.ring, &x.xq, &x.xs, &x.gu, &x.aq, &x.as, &x.yk, &x.tab };
    }

    fn aliasGu(x: *const XPf) bool {
        return !no_alias_gu and 2 * x.I <= x.H;
    }

    fn sizes(x: *const XPf) [8]usize {
        const P = x.cap * x.k;
        return .{ x.R * x.slot_bytes, x.cap * x.H, x.cap * x.H / 16, if (x.aliasGu()) 0 else P * 8 * x.I, P * x.I, P * x.I / 16, P * 4 * x.H, 4 * x.host.len };
    }

    /// Where each buffer sits in the lent VRAM, as offset + 1 (0: the driver's), ring first.
    fn carved(x: *const XPf) [8]usize {
        var r: [8]usize = @splat(0);
        if (!x.carve) return r;
        const lb = lent.?.bytes;
        var at: usize = 0;
        for (x.sizes(), &r) |sz, *o| {
            if (sz == 0) continue;
            const a = std.mem.alignForward(usize, at, carve_align);
            if (a + sz > lb) continue;
            o.* = a + 1;
            at = a + sz;
        }
        return r;
    }

    fn driverBytes(x: *const XPf) usize {
        var n: usize = 0;
        for (x.sizes(), x.carved()) |sz, cv| n += if (cv == 0) sz else 0;
        return n;
    }

    fn allocAll(x: *XPf) !void {
        const cv = x.carved();
        x.own = 0;
        for (x.bufs(), x.sizes(), cv, 0..) |p, sz, o, i| {
            if (sz == 0) {
                p.* = 0;
                continue;
            }
            if (o > 0) {
                p.* = lent.?.dev + (o - 1);
            } else {
                p.* = try B.allocFor(.prefill, sz);
                x.own |= @as(u8, 1) << @intCast(i);
            }
        }
        if (x.aliasGu()) x.gu = x.yk;
        // xpTile reads rows of xq and aq (H, I multiples of 128) 16 bytes at a time
        if (comptime !hal.metal) if (!hal.vulkan()) std.debug.assert(x.xq % 16 == 0 and x.aq % 16 == 0);
    }

    /// Give the VRAM back between prefills (decode's cache and attention want it); the next
    /// begin asks again. Lent VRAM is the lender's again once this returns (every stream
    /// that wrote it synced).
    pub fn release(x: *XPf) void {
        B.syncStream(x.gpu.stream) catch {};
        if (x.stager) |st| {
            const n = st.pushed.load(.acquire);
            if (n > 0) st.wait(n - 1) catch {};
        }
        if (x.copy != null) B.syncStream(x.copy) catch {};
        for (x.bufs(), 0..) |p, i| {
            if (x.own & (@as(u8, 1) << @intCast(i)) != 0) B.free(p.*);
            p.* = 0;
        }
        x.own = 0;
        x.carve = false;
        x.rewind();
        x.forget(); // the next prefill is another prompt
    }

    /// Nothing in flight (the streams drained): the ring from its start.
    pub fn rewind(x: *XPf) void {
        x.cur = 0;
        x.issued = 0;
        x.known = .{ 0, 0 };
        x.last_ix = null;
        x.from_ix = null;
        x.late_ix = null;
    }

    /// Page-lock the RAM every span lies in (one range: the experts file).
    fn pin(x: *XPf) void {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(x.gpu.gpa);
        for (x.spans) |sp| for (sp) |s| all.append(x.gpu.gpa, s) catch return;
        const r = @import("../../experts/loading/file/xrange.zig").block(x.gpu.gpa, all.items, &.{}) orelse return;
        if (@import("../../experts/loading/file/xhost.zig").acquire(r)) x.reg = r;
    }

    /// k_route_n's picks and weights ([n][k] each) on their way to the host, and an event
    /// behind them: later launches run meanwhile. False: no ring, the caller gets them itself.
    pub fn routeAhead(x: *XPf, n: usize, rsel: Ptr, rw: Ptr) !bool {
        const bytes = n * x.k * 4;
        if (x.rt_ring.host_ptr == null or x.rt_ring.bytes < 2 * bytes) {
            try B.syncStream(x.gpu.stream); // (a copy into the old one is over)
            if (x.rt_ring.host_ptr != null) B.freeHostRing(&x.rt_ring);
            x.rt_ring = .{};
            x.rt_ring = B.allocHostRing(2 * @max(n, x.cap) * x.k * 4) catch return false;
        }
        if (x.ev_rt == null) x.ev_rt = B.createEvent();
        if (x.ev_go == null) x.ev_go = B.createEvent();
        if (x.ev_rt == null or x.ev_go == null) return false;
        try x.gpu.segEnd();
        try B.copy(x.rt_ring.dev_ptr, rsel, bytes, x.gpu.stream);
        try B.copy(x.rt_ring.dev_ptr + bytes, rw, bytes, x.gpu.stream);
        try B.recordEvent(x.ev_rt, x.gpu.stream);
        return true;
    }

    /// routeAhead's rows, once they are down (everything launched before them is done too).
    pub fn routeLand(x: *XPf, sel: []u32, wts: []f32) !void {
        try x.gpu.segEnd();
        try B.recordEvent(x.ev_go, x.gpu.stream); // (what was launched since starts now)
        try B.syncEvent(x.ev_rt);
        const bytes = sel.len * 4;
        const from = @as([*]const u8, @ptrCast(x.rt_ring.host_ptr.?));
        @memcpy(std.mem.sliceAsBytes(sel), from[0..bytes]);
        @memcpy(std.mem.sliceAsBytes(wts), from[bytes..][0..bytes]);
        x.gpu.trips += 1;
    }

    pub fn deinit(x: *XPf) void {
        x.release();
        if (x.rt_ring.host_ptr != null) B.freeHostRing(&x.rt_ring);
        if (x.ev_rt != null) B.destroyEvent(x.ev_rt);
        if (x.ev_go != null) B.destroyEvent(x.ev_go);
        if (x.stager) |s| s.deinit();
        if (x.copy != null) {
            B.syncStream(x.copy) catch {};
            B.destroyStream(x.copy);
        }
        if (x.reg) |r| @import("../../experts/loading/file/xhost.zig").release(r);
        for (x.ev_free, x.ev_copied) |a, b| {
            if (a != null) B.destroyEvent(a);
            if (b != null) B.destroyEvent(b);
        }
        for (x.ev_l) |e| if (e != null) B.destroyEvent(e);
        for ([_][]hal.Event{ x.ev_beg, x.ev_end }) |s| {
            for (s) |e| if (e != null) B.destroyEvent(e);
            x.gpa.free(s);
        }
        x.gpa.free(x.je);
        x.gpa.free(x.tr);
        x.gpa.free(x.used);
        B.free(x.all);
        x.gpa.free(x.lix);
        x.gpa.free(x.res);
        x.gpa.free(x.res_elig);
        x.gpa.free(x.res_gu4);
        x.gpa.free(x.wide);
        x.gpa.free(x.wcode);
        x.gpa.free(x.wlists);
        x.gpa.free(x.res_seeds);
        x.gpa.free(x.spans);
        x.gpa.free(x.toff);
        x.gpa.free(x.ppos);
        x.gpa.free(x.res_four);
        x.gpa.free(x.seeds);
        x.gpa.free(x.host);
        x.gpa.free(x.wstart);
        for ([_][]u16{ x.rank, x.ids }) |s| x.gpa.free(s);
        for ([_][]f32{ x.hsc, x.pshare }) |s| x.gpa.free(s);
        x.gpa.free(x.ranked);
        x.gpa.free(x.last);
        x.gpa.free(x.pst);
        x.gpa.free(x.segs);
        x.gpa.destroy(x);
    }

    /// Whether model layer li streams.
    pub fn has(x: *const XPf, li: usize) bool {
        return li < x.lix.len and x.lix[li] >= 0;
    }

    /// Model layer of streamed layer ix (the inverse of lix); ix itself if the table
    /// does not cover it (tests build partial streamers).
    fn li_of(x: *const XPf, ix: usize) usize {
        for (x.lix, 0..) |v, li| if (v >= 0 and @as(usize, @intCast(v)) == ix) return li;
        return ix;
    }

    /// Attach the VRAM expert cache to reuse (audit B3): held experts copy
    /// device-to-device into the ring. Between chunks only (prefill_dev sets it at
    /// streamer creation); null detaches. The caller guarantees the spans agree
    /// (H/I/E and slot layout; prefill_dev checks).
    pub fn attachCache(x: *XPf, cs: ?CacheSrc) void {
        x.cache = cs;
        x.fresh = true;
    }

    /// Whether model layer li runs directly from VRAM-resident experts (live-checked against eviction).
    pub fn hasRes(x: *const XPf, li: usize) bool {
        return li < x.res.len and x.res[li] != 0 and li < x.res_live.len and x.res_live[li] == x.res[li];
    }

    fn syncRes(x: *XPf) void {
        if (x.n_res == 0) return;
        for (x.res, 0..) |*p, li| {
            if (p.* != 0 and (li >= x.res_live.len or x.res_live[li] != p.*)) {
                p.* = 0;
                x.n_res -= 1;
            }
        }
    }

    /// Whether cached resident pointers still match XCache's current resident layers.
    pub fn matchesRes(x: *const XPf, res: ?Res) bool {
        if (res == null) return x.n_res == 0;
        const r = res.?;
        if (x.n_res > 0 and (x.res_stride != r.stride or !std.mem.eql(usize, &x.res_off, &r.off))) return false;
        for (x.res, 0..) |p, li| {
            const cur: Ptr = if (li < x.res_elig.len and x.res_elig[li] and li < r.ptrs.len) r.ptrs[li] else 0;
            if (p != cur) return false;
        }
        return true;
    }

    /// At a chunk of n tokens' start: get the first layer's pieces copying under the trunk.
    /// False: no VRAM for it now (the chunk's experts run on the CPU).
    pub fn begin(x: *XPf, n: usize) !bool {
        return x.beginMode(n, true);
    }

    pub fn beginMode(x: *XPf, n: usize, want_stream: bool) !bool {
        const need_ring = want_stream and x.spans.len > 0;
        if (x.xq == 0 or (need_ring and x.ring == 0)) {
            if (x.xq != 0) x.release();
            var ok = try x.acquireMode(need_ring);
            x.syncRes();
            if (!ok and need_ring and x.n_res > 0) {
                ok = try x.acquireMode(false);
                x.syncRes();
            }
            if (!ok) return false;
        } else {
            x.syncRes();
        }
        if (need_ring and x.ring != 0) {
            x.settle();
            if (x.auto) try x.share(autoEg(x, n));
            if (x.fresh) { // nothing in flight: each layer's order for this chunk
                for (0..x.spans.len) |ix| x.decide(ix, n);
                x.fresh = false;
            }
            try x.seek(0);
        }
        return true;
    }

    /// Whether the ring and its buffers are held or can be had now (a streamer kept from the
    /// last prompt holds none: release); they are taken here, before the first chunk.
    pub fn takeRing(x: *XPf) !bool {
        if (x.spans.len == 0 or x.ring != 0) return true;
        if (x.xq != 0) x.release();
        const ok = try x.acquireMode(true);
        x.syncRes();
        return ok;
    }

    /// Places [0, eg) on the GPU from now on; copies in flight are drained first.
    pub fn share(x: *XPf, eg: usize) !void {
        if (eg == x.eg) return;
        try x.drain();
        x.eg = eg;
        x.ppl = (eg + x.pe - 1) / x.pe;
        x.retable();
        x.fresh = true;
    }

    fn drain(x: *XPf) !void {
        try x.drainCopies();
        try B.syncStream(x.gpu.stream);
        x.rewind();
    }

    /// Rank each streamed layer's experts by a route profile (model layers; a layer it
    /// lacks keeps id order). Between chunks only.
    pub fn setHot(x: *XPf, h: *const xhot.Hot) !void {
        if (h.experts != x.E) return error.ShapeMismatch;
        try x.drain();
        for (x.lix, 0..) |ix, li| if (ix >= 0 and li < h.layers) {
            const o = @as(usize, @intCast(ix)) * x.E;
            var id: [xl.max_experts]u16 = undefined;
            for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
            xcost.shares(h.row(li), id[0..x.E], x.cost.trust, x.pshare[o..][0..x.E]);
        };
        x.profiled = true;
        x.forget();
    }

    /// A new prompt: rank by the profile alone.
    fn forget(x: *XPf) void {
        if (x.last.len != x.spans.len * x.E) return; // (init failed partway)
        @memset(x.last, 0);
        x.pend = null;
        for (0..x.spans.len) |ix| x.rerank(ix);
        @memset(x.ranked, false);
        x.retable();
        x.fresh = true;
    }

    /// Streamed layer ix's rank and shares from the profile and, with adapt, the last chunk
    /// (half each; without a profile, trust of the chunk and the rest uniform: chunks drift).
    /// Equal scores keep id order: no profile, no chunk yet is today's order.
    fn rerank(x: *XPf, ix: usize) void {
        const o = ix * x.E;
        const last = x.last[o..][0..x.E];
        var tot: f64 = 0;
        for (last) |v| tot += @floatFromInt(v);
        const w: f64 = if (!x.adapt or tot == 0) 0 else if (x.profiled) 0.5 else x.cost.trust;
        var sc: [xl.max_experts]u32 = undefined;
        for (sc[0..x.E], x.pshare[o..][0..x.E], last) |*s, p, v| {
            s.* = @intFromFloat(@round(1e8 * ((1 - w) * p + w * @as(f64, @floatFromInt(v)) / @max(tot, 1))));
        }
        xhot.rankOf(sc[0..x.E], x.rank[o..][0..x.E]);
        var id: [xl.max_experts]u16 = undefined;
        for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
        xcost.shares(sc[0..x.E], id[0..x.E], 1, x.hsc[o..][0..x.E]);
    }

    fn loadHot(x: *XPf, path: [:0]const u8) void {
        var h = xhot.load(x.gpa, path) catch |e| {
            std.debug.print("ZINC_XPF_HOT: cannot use {s} ({s}); experts stay in id order\n", .{ path, @errorName(e) });
            return;
        };
        defer h.deinit(x.gpa);
        x.setHot(&h) catch |e| std.debug.print("ZINC_XPF_HOT: {s} ({s})\n", .{ path, @errorName(e) });
    }

    fn retable(x: *XPf) void {
        for (0..x.spans.len) |ix| x.place(ix);
    }

    /// Layer ix's places at eg in its order (with skip, the hottest early ones first).
    fn place(x: *XPf, ix: usize) void {
        const ids = x.ids[ix * x.E ..][0..x.E];
        const early = if (x.skip) @min(x.eg, @as(usize, x.je[ix]) * x.pe) else x.eg;
        if (x.ranked[ix]) return xhot.split(x.rank[ix * x.E ..][0..x.E], early, x.eg, ids);
        for (ids, 0..) |*v, e| v.* = @intCast(e);
    }

    /// Fraction of a layer's experts the attached VRAM cache holds (0 without one:
    /// the cost model then picks exactly as before). Resident layers hold all;
    /// slot layers hold only the experts a slot has landed (occupancy, not quota).
    fn heldShareLayer(x: *const XPf, ix: usize) f32 {
        const cs = x.cache orelse return 0;
        return if (x.near) cs.held_share(cs.ctx, x.li_of(ix)) else 0;
    }

    /// Layer ix's order for chunks of n: hottest first where the model says it pays; with
    /// skip, its pieces copied before its routing.
    fn decide(x: *XPf, ix: usize, n: usize) void {
        const o = ix * x.E;
        const s = x.shape();
        const c = x.rates();
        const sc = x.hsc[o..][0..x.E];
        const rk = x.rank[o..][0..x.E];
        const ahead = xcost.layerBest(c, s, sc, rk, n, x.eg, x.pe, x.order, xcost.heldShare(x.heldShareLayer(ix), x.eg));
        x.ranked[ix] = ahead.hot;
        x.je[ix] = @intCast(x.ppl);
        defer x.place(ix);
        if (!x.skip) return;
        const t: ?f64 = if (x.tr[ix] > 0) x.tr[ix] * @as(f64, @floatFromInt(n)) else null;
        const j = if (x.early) |e| std.math.clamp(@as(usize, e), 1, x.ppl) else xcost.earlyPieces(c, s, n, x.eg, x.pe, t);
        var od: [xl.max_experts]f32 = undefined; // the odds a token routes to each, by the chunk before
        xcost.odds(x.last[o..][0..x.E], sc, n, x.k, od[0..x.E]);
        const sk = xcost.skipBest(c, s, sc, od[0..x.E], rk, n, x.eg, x.pe, j, x.order, null, xcost.heldShare(x.heldShareLayer(ix), x.eg));
        // where the model has it faster than copying ahead (both on its trunk; always at a
        // fixed ZINC_XPF_EARLY)
        if (x.early == null and sk.ms >= ahead.ms) return;
        x.ranked[ix] = sk.hot;
        x.je[ix] = @intCast(j);
    }

    /// At a long prompt's start: a copy rate that was measured low is measured again (not
    /// one set by ZINC_XPF_COST), where the probe's VRAM is free: it is nobody's to ask for.
    pub fn recheckCopy(x: *XPf) void {
        const had = measured_copy_gbs orelse return;
        if (x.cost.copy_gbs != had or had >= copy_low) return;
        if (x.gpu.freeVram() < 2 * probe_bytes) return;
        x.cost.copy_gbs = betterCopyGbs() orelse return;
        if (x.cost.copy_gbs > had and !@import("builtin").is_test) std.debug.print("prefill: the copy to VRAM measures {d:.1} GB/s now, {d:.1} before\n", .{ x.cost.copy_gbs, had });
    }

    /// The cost model's rates, the CPU's scaled by its measured time.
    pub fn rates(x: *const XPf) xcost.Cost {
        var c = x.cost;
        c.slot_us *= x.cpu_k;
        c.read_us *= x.cpu_k;
        return c;
    }

    /// The caller's CPU share of model layer li (cpuIds) took ms (summed over the chunk).
    pub fn noteCpu(x: *XPf, li: usize, b: *const moe.Batch, ms: f64) void {
        x.cpu_t[0] += ms;
        x.cpu_t[1] += xcost.cpuUs(x.cost, x.shape(), b.start, x.cpuIds(li)) / 1e3;
    }

    /// Between chunks: cpu_k half way to the last chunk's measured over modelled CPU time,
    /// so the split follows this machine and its load, not one layer's noise. No ceiling
    /// (xpf_cost.nextCpuK): a slow CPU's factor is respected, not clamped to 4x.
    pub fn settle(x: *XPf) void {
        defer x.cpu_t = .{ 0, 0 };
        x.cpu_k = xcost.nextCpuK(x.cpu_k, x.cpu_t[0], x.cpu_t[1]);
    }

    fn shape(x: *const XPf) xcost.Shape {
        return xcost.Shape.of(x.E, x.k, x.H, x.I, if (x.xb > 0) x.xb else x.per[0] + x.per[1] + x.per[2] + x.per[3]);
    }

    /// Model layer li's experts on the GPU (ascending), then the CPU's.
    pub fn gpuIds(x: *const XPf, li: usize) []const u16 {
        return x.ids[@as(usize, @intCast(x.lix[li])) * x.E ..][0..x.eg];
    }
    pub fn cpuIds(x: *const XPf, li: usize) []const u16 {
        return x.ids[@as(usize, @intCast(x.lix[li])) * x.E ..][x.eg..x.E];
    }

    /// Mean held share over the streamed layers (0 with no cache): the split's copy
    /// term shrinks by it, so a cache holding a quarter of a layer streams more.
    pub fn heldMean(x: *const XPf) f32 {
        if (x.cache == null or x.spans.len == 0) return 0;
        var t: f64 = 0;
        for (0..x.spans.len) |ix| t += x.heldShareLayer(ix);
        return @floatCast(t / @as(f64, @floatFromInt(x.spans.len)));
    }

    /// The GPU's experts for a chunk of n: the least summed layer time (xpf_cost.zig) over
    /// whole pieces, each layer in its faster order, from hsc (profile and chunk before;
    /// uniform without either). The current eg stays unless 2% slower: a change drains the
    /// copies in flight.
    pub fn autoEg(x: *const XPf, n: usize) usize {
        const s = x.shape();
        var u: [xl.max_experts]f32 = undefined;
        var id: [xl.max_experts]u16 = undefined;
        @memset(u[0..x.E], 1 / @as(f32, @floatFromInt(x.E)));
        for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
        const one = x.hsc.len == 0;
        const sc = if (one) u[0..x.E] else x.hsc;
        const rk = if (one) id[0..x.E] else x.rank;
        const c = x.rates();
        const eg = xcost.pick(c, s, sc, rk, n, x.pe, x.order, x.heldMean());
        if (eg == x.eg or x.eg == 0 or x.eg > x.E) return eg;
        const t = xcost.total(c, s, sc, rk, n, eg, x.pe, x.order, x.heldMean());
        return if (t < 0.98 * xcost.total(c, s, sc, rk, n, x.eg, x.pe, x.order, x.heldMean())) eg else x.eg;
    }

    /// The ring's queued uploads done (the stager's jobs queued, the copy stream idle).
    fn drainCopies(x: *XPf) !void {
        if (x.stager) |st| {
            const n = st.pushed.load(.acquire);
            if (n > 0) try st.wait(n - 1);
        }
        if (x.copy != null) try B.syncStream(x.copy);
    }

    /// Make piece (layer ix, 0) the next to compute, and keep the ring's copies going.
    fn seek(x: *XPf, ix: usize) !void {
        const cycle = x.spans.len * x.ppl;
        if (x.cur % cycle != ix * x.ppl) {
            // skipped layers (a short chunk, an error): their copies in flight go unused.
            // Held experts copy on the main stream, unordered with those uploads into the
            // same slots: let them land first
            if (x.cache != null) try x.drainCopies();
            var g = x.issued - x.issued % cycle + ix * x.ppl;
            if (g < x.issued) g += cycle;
            x.cur = g;
            x.issued = g;
        }
        try x.fill();
    }

    fn fill(x: *XPf) !void {
        return x.fillTo(std.math.maxInt(u64));
    }

    /// Copies queued up to piece `end` at most.
    fn fillTo(x: *XPf, end: u64) !void {
        while (x.issued < @min(end, x.cur + x.R) and !x.waits(x.issued)) : (x.issued += 1) {
            if (!x.skip_copy) try x.issue(x.issued);
        }
    }

    /// Piece g is late (skip) and its layer's routing is not known yet.
    fn waits(x: *const XPf, g: u64) bool {
        if (!x.skip or g < x.known[1]) return false;
        return g % x.ppl >= x.je[(g / x.ppl) % x.spans.len];
    }

    fn slot(x: *const XPf, s: usize) Ptr {
        return x.ring + s * x.slot_bytes;
    }

    fn off(x: *const XPf, i: usize) usize {
        var o: usize = 0;
        for (x.per[0..i]) |p| o += x.pe * p;
        return o;
    }

    /// Span i's offset in the cache's slot: the same cumsums as `off` at one expert
    /// (the ring packs pe experts span-major; a cache slot packs one expert's spans).
    /// Equal when the cache's slot bits match the file's (prefill_dev checks).
    fn cache_off(x: *const XPf, i: usize) usize {
        var o: usize = 0;
        for (x.per[0..i]) |p| o += p;
        return o;
    }

    /// Is (model layer, expert) in the attached cache? One provider call, for issue's
    /// run splitting (a host run stops at a held expert, which copies on its own).
    fn heldAt(cs: CacheSrc, li: usize, e: usize) bool {
        return cs.held(cs.ctx, li, e) != null;
    }

    /// mix: whether half h of expert e is tcq4 (else tcq3r: three quarters of its tiles).
    fn is4(x: *const XPf, ix: usize, h: usize, e: usize) bool {
        return x.srcOf(ix, 2 * h, e)[1] == x.tcq4_bytes[h];
    }

    /// Expert e's bytes in span i of streamed layer ix, and where they start there.
    fn srcOf(x: *const XPf, ix: usize, i: usize, e: usize) [2]usize {
        if (!x.mix or i & 1 != 0) return .{ e * x.per[i], x.per[i] };
        const o = x.toff[(ix * 2 + i / 2) * (x.E + 1) ..];
        return .{ @as(usize, o[e]) * 128, @as(usize, o[e + 1] - o[e]) * 128 };
    }

    /// mix: where the tiles of the piece's np places from e0 on lie in it (ppos); both issue and launch lay them out so.
    fn places(x: *XPf, ix: usize, e0: usize, np: usize) void {
        if (!x.mix) return;
        for (0..2) |h| {
            const pos = x.ppos[h * (x.pe + 1) ..][0 .. x.pe + 1];
            pos[0] = 0;
            for (x.ids[ix * x.E + e0 ..][0..np], 0..) |e, j| pos[j + 1] = pos[j] + @as(u32, @intCast(x.srcOf(ix, 2 * h, e)[1] / 128));
        }
    }

    /// Where place j of a piece starts in its span i (after `places`).
    fn dstOf(x: *const XPf, i: usize, j: usize) usize {
        return if (x.mix and i & 1 == 0) @as(usize, x.ppos[i / 2 * (x.pe + 1) + j]) * 128 else j * x.per[i];
    }

    /// Queue piece g's copy into its slot (the bench calls it alone, to time copies).
    pub fn issue(x: *XPf, g: u64) !void {
        const ix = (g / x.ppl) % x.spans.len;
        const e0 = (g % x.ppl) * x.pe;
        const np = @min(x.pe, x.eg - e0);
        const s = g % x.R;
        const ids = x.ids[ix * x.E ..][0..x.E];
        // routing known (skip): only the experts some token routes to; the others' places
        // keep stale bytes no work item reads
        const sel = x.skip and g >= x.known[0] and g < x.known[1];
        const li = x.li_of(ix);
        const cache = if (x.near) x.cache else null;
        x.places(ix, e0, np);
        var ns: usize = 0;
        var p = e0;
        var ready = false;
        while (p < e0 + np) { // a run of adjacent experts: one copy a span
            if (sel and !x.used[ids[p]]) {
                p += 1;
                continue;
            }
            const held = if (cache) |cs| cs.held(cs.ctx, li, ids[p]) else null;
            if (held) |hp| { // VRAM cache holds it: device-to-device, no PCIe bytes (B3)
                // on the main stream, now: after the fills land (ready), before any later
                // fill, resize or free, and after this ring slot's last reader (queued on
                // main before the slot came round: ev_free, then cur, then fill)
                if (!ready) {
                    try x.gpu.segEnd();
                    try cache.?.ready(cache.?.ctx);
                    ready = true;
                }
                const tight = cache.?.tight(cache.?.ctx, li);
                var at: usize = 0;
                for (0..4) |i| {
                    const n = x.srcOf(ix, i, ids[p])[1];
                    try B.copy(x.slot(s) + x.off(i) + x.dstOf(i, p - e0), hp + if (tight) at else x.cache_off(i), n, x.gpu.stream);
                    at += n;
                }
                x.reused += 1;
                p += 1;
                continue;
            }
            var q = p + 1;
            while (q < e0 + np and ids[q] == ids[q - 1] + 1 and (!sel or x.used[ids[q]]) and (cache == null or !heldAt(cache.?, li, ids[q]))) q += 1;
            for (0..4) |i| {
                const last = x.srcOf(ix, i, ids[q - 1]);
                x.segs[ns] = .{ .src = x.spans[ix][i][x.srcOf(ix, i, ids[p])[0]..][0 .. last[0] + last[1] - x.srcOf(ix, i, ids[p])[0]], .dst = x.slot(s) + x.off(i) + x.dstOf(i, p - e0) };
                x.copied += x.segs[ns].src.len;
                ns += 1;
            }
            p = q;
        }
        if (x.stager) |st| {
            x.job[s] = st.push(.{ .segs = x.segs[0..ns], .free = x.ev_free[s], .done = x.ev_copied[s] });
            return;
        }
        try B.waitEvent(x.copy, x.ev_free[s]);
        pp.copyMark(x.copy);
        for (x.segs[0..ns]) |sg| try B.upload(sg.dst, sg.src, x.copy);
        pp.copyMark(x.copy);
        try B.recordEvent(x.ev_copied[s], x.copy);
    }

    /// Queue model layer li's GPU experts (gpuIds) for the n tokens of x (device, [n][H]),
    /// routed and grouped in b (moe.group). The slots of the others (cpuIds) are the caller's.
    pub fn launch(x: *XPf, li: usize, b: *const moe.Batch, n: usize, xd: Ptr) !void {
        const gpu = x.gpu;
        const ix: usize = @intCast(x.lix[li]);
        const H = x.H;
        const I = x.I;
        const P = n * x.k;
        std.debug.assert(n <= x.cap);
        launches += 1;
        try x.seek(ix);
        if (x.skip) { // the late pieces now, routed experts only
            for (x.used, 0..) |*u, e| u.* = b.start[e + 1] > b.start[e];
            x.known = .{ x.cur, x.cur + x.ppl };
            try gpu.segEnd();
            if (x.late_ix) |p| x.timeLate(p); // (done by now)
            try B.recordEvent(x.ev_beg[ix], gpu.stream);
            x.from_ix = x.last_ix;
        }
        // tables: work items, order (the GPU's slots by place), inv (slot -> its index
        // there, ~0 on the CPU), wts
        const Pc = x.cap * x.k;
        const work = x.host[0 .. 4 * x.wmax];
        const order = x.host[4 * x.wmax ..][0..Pc];
        const inv = x.host[4 * x.wmax + Pc ..][0..Pc];
        const wts = x.host[4 * x.wmax + 2 * Pc ..][0..Pc];
        const ids = x.ids[ix * x.E ..][0..x.E];
        const pst = x.pst;
        var q: u32 = 0;
        for (ids[0..x.eg], 0..) |e, p| {
            pst[p] = q;
            const run = b.order[b.start[e]..b.start[e + 1]];
            @memcpy(order[q..][0..run.len], run);
            q += @intCast(run.len);
        }
        pst[x.eg] = q;
        @memcpy(wts[0..P], @as([]const u32, @ptrCast(b.wts[0..P])));
        @memset(inv[0..P], 0xffffffff);
        for (order[0..q], 0..) |sl, i| inv[sl] = @intCast(i);
        const li_ = x.li_of(ix);
        const wide = li_ < x.wide.len and x.wide[li_];
        var nw: u32 = 0;
        for (0..x.ppl) |j| {
            x.wstart[j] = nw;
            const e0 = j * x.pe;
            x.places(ix, e0, @min(x.eg, e0 + x.pe) -| e0);
            if (wide) {
                const np = @min(x.eg, e0 + x.pe) -| e0;
                x.wlists[j] = .fill(work[4 * nw ..], Piece{ .x = x, .li = li_, .ids = ids[e0..][0..np], .pst = pst[e0..][0 .. np + 1], .len = np });
                nw += x.wlists[j].len();
            } else for (e0..@min(x.eg, e0 + x.pe)) |p| {
                var t = pst[p];
                while (t < pst[p + 1]) : (t += @intCast(x.tn)) {
                    const cnt: u32 = @intCast(@min(x.tn, pst[p + 1] - t));
                    work[4 * nw ..][0..4].* = if (x.mix) mixItem(p - e0, x.is4(ix, 0, ids[p]), x.is4(ix, 1, ids[p]), t, cnt, x.ppos[p - e0], x.ppos[x.pe + 1 + p - e0]) else .{ @intCast(p - e0), t, cnt, 0 };
                    nw += 1;
                }
            }
        }
        x.wstart[x.ppl] = nw;
        try gpu.put(x.tab, @ptrCast(x.host));
        // x to int8 per 64, rotated with the layer's signs if it has them
        var px = xd;
        var pq = x.xq;
        var ps = x.xs;
        const seeds = x.seeds[ix];
        if (seeds) |sd| {
            var cols: u32 = @intCast(H);
            var seed = sd[0];
            var p = [_]?*anyopaque{ &px, &pq, &ps, &cols, &seed };
            try gpu.launch(x.k_[1], .{ @intCast(n), 1, 1 }, .{ @intCast(@min(1024, H / 2)), 1, 1 }, 0, &p);
        } else {
            var flat: u32 = @intCast(n * H);
            var p = [_]?*anyopaque{ &px, &pq, &ps, &flat };
            try gpu.launch(x.k_[0], .{ @intCast((n * H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        if (x.skip) { // the late copies after the tables: their upload would queue behind them
            try gpu.segEnd();
            const timed = x.stager == null; // (the stager's thread queues them)
            if (timed) try B.recordEvent(x.ev_l[0], x.copy);
            try x.fillTo(x.known[1]); // (the next layer's early pieces go between its kernels)
            if (timed) try B.recordEvent(x.ev_l[1], x.copy);
            x.late_ix = if (timed) ix else null;
        }
        for (0..x.ppl) |j| {
            const s = x.cur % x.R;
            if (!x.skip_copy) {
                if (x.stager) |st| try st.wait(x.job[s]);
                try gpu.segEnd();
                pp.mark(.xker);
                try B.waitEvent(gpu.stream, x.ev_copied[s]);
                pp.mark(.xwait);
            }
            const w0 = x.wstart[j];
            const nwj = x.wstart[j + 1] - w0;
            if (nwj > 0) {
                const e0 = j * x.pe;
                const p0 = pst[e0];
                const np = pst[@min(x.eg, e0 + x.pe)] - p0;
                var w = x.slot(s);
                var sc = w + x.off(1);
                var wk = x.tab + 16 * w0;
                var ord = x.tab + 16 * x.wmax;
                var kk: u32 = @intCast(x.k);
                var out = if (x.aliasGu()) x.yk + p0 * (4 * H - 8 * I) else x.gu;
                var rows: u32 = @intCast(2 * I);
                var cols: u32 = @intCast(H);
                var scs = [2]u64{ x.per[1], x.per[3] }; // (mix's kernels: from one place's scales to the next)
                var p1 = [_]?*anyopaque{ &w, &sc, &wk, &pq, &ps, &ord, &kk, &out, &rows, &cols, &scs[0] };
                const wio: xpf_wide.Io = .{ .xq = pq, .xs = ps, .out = out, .rows = rows, .cols = cols, .order = ord, .k = kk };
                if (wide) try xpf_wide.launch(gpu, x.k_wide.?, x.wlists[j], 0, .{ .w = w, .sc = sc, .sc_stride = scs[0], .resident = false }, wk, wio) else try gpu.launch(x.k_[2], .{ rows / 64, nwj, 1 }, .{ 256, 1, 1 }, x.xpf_smem, p1[0..if (x.mix) 11 else 10]);
                var g = if (x.aliasGu()) x.yk + p0 * 4 * H else x.gu + p0 * 8 * I;
                var all = x.all;
                var a = x.aq + p0 * I;
                var as = x.as + p0 * I / 16;
                var Iu: u32 = @intCast(I);
                if (seeds) |sd| {
                    var seed = sd[1];
                    var p2 = [_]?*anyopaque{ &g, &all, &a, &as, &Iu, &seed };
                    try gpu.launch(x.k_[4], .{ np, 1, 1 }, .{ @intCast(@min(1024, I / 2)), 1, 1 }, 0, &p2);
                } else {
                    var p2 = [_]?*anyopaque{ &g, &all, &a, &as, &Iu };
                    try gpu.launch(x.k_[3], .{ @intCast((I / 64 + 7) / 8), np, 1 }, .{ 256, 1, 1 }, 0, &p2);
                }
                var wd = x.slot(s) + x.off(2);
                var sd2 = x.slot(s) + x.off(3);
                var aq = x.aq;
                var asd = x.as;
                var yk = x.yk;
                var rows2: u32 = @intCast(H);
                var cols2: u32 = @intCast(I);
                var p3 = [_]?*anyopaque{ &wd, &sd2, &wk, &aq, &asd, &yk, &rows2, &cols2, &scs[1] };
                const dio: xpf_wide.Io = .{ .xq = aq, .xs = asd, .out = yk, .rows = rows2, .cols = cols2, .order = ord, .k = kk };
                if (wide) try xpf_wide.launch(gpu, x.k_wide.?, x.wlists[j], 1, .{ .w = wd, .sc = sd2, .sc_stride = scs[1], .resident = false }, wk, dio) else try gpu.launch(x.k_[5], .{ rows2 / 64, nwj, 1 }, .{ 256, 1, 1 }, x.xpf_smem, p3[0..if (x.mix) 9 else 8]);
            }
            try gpu.segEnd();
            try B.recordEvent(x.ev_free[s], gpu.stream);
            x.cur += 1;
            try x.fill();
        }
        for (x.last[ix * x.E ..][0..x.E], 0..) |*c, e| c.* = b.start[e + 1] - b.start[e];
        x.pend = ix;
        x.n_last = n;
        pp.mark(.xker);
    }

    /// Queue all E experts of VRAM-resident layer li (zero PCIe copy, single launch per stage).
    pub fn launchRes(x: *XPf, li: usize, b: *const moe.Batch, n: usize, xd: Ptr) !void {
        const gpu = x.gpu;
        const H = x.H;
        const I = x.I;
        const P = n * x.k;
        std.debug.assert(n <= x.cap and x.hasRes(li));
        launches += 1;
        const Pc = x.cap * x.k;
        const work = x.host[0 .. 4 * x.wmax];
        const order = x.host[4 * x.wmax ..][0..Pc];
        const inv = x.host[4 * x.wmax + Pc ..][0..Pc];
        const wts = x.host[4 * x.wmax + 2 * Pc ..][0..Pc];
        @memcpy(order[0..P], b.order[0..P]);
        @memcpy(wts[0..P], @as([]const u32, @ptrCast(b.wts[0..P])));
        for (order[0..P], 0..) |sl, i| inv[sl] = @intCast(i);
        var nw: u32 = 0;
        const wide: ?xpf_wide.Lists = if (x.wide[li]) .fill(work, Packed{ .at = x.rat.?.*[li], .start = b.start, .H = H, .I = I, .len = x.E }) else null;
        if (wide == null) for (0..x.E) |e| {
            var t = b.start[e];
            const end = b.start[e + 1];
            const at: u32 = if (x.mix) @intCast(e * x.res_stride / 128) else 0; // both halves' tiles a slot apart
            while (t < end) : (t += @intCast(x.tn)) {
                const cnt: u32 = @intCast(@min(x.tn, end - t));
                work[4 * nw ..][0..4].* = if (x.mix) mixItem(e, x.res_four[li * x.E + e] & 1 != 0, x.res_four[li * x.E + e] & 2 != 0, t, cnt, at, at) else .{ @intCast(e), t, cnt, 0 };
                nw += 1;
            }
        };
        try gpu.put(x.tab, @ptrCast(x.host));
        var px = xd;
        var pq = x.xq;
        var ps = x.xs;
        const seeds = x.res_seeds[li];
        if (seeds) |sd| {
            var cols: u32 = @intCast(H);
            var seed = sd[0];
            var p = [_]?*anyopaque{ &px, &pq, &ps, &cols, &seed };
            try gpu.launch(x.k_[1], .{ @intCast(n), 1, 1 }, .{ @intCast(@min(1024, H / 2)), 1, 1 }, 0, &p);
        } else {
            var flat: u32 = @intCast(n * H);
            var p = [_]?*anyopaque{ &px, &pq, &ps, &flat };
            try gpu.launch(x.k_[0], .{ @intCast((n * H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        if (wide) |lists| {
            const at: xpf_wide.Half = .{ .w = x.res[li], .sc = x.res[li], .sc_stride = 16, .resident = true };
            const ord = x.tab + 16 * x.wmax;
            const Iu: u32 = @intCast(I);
            try xpf_wide.launch(gpu, x.k_wide.?, lists, 0, at, x.tab, .{ .xq = x.xq, .xs = x.xs, .out = x.gu, .rows = 2 * Iu, .cols = @intCast(H), .order = ord, .k = @intCast(x.k) });
            try x.resAct(P, seeds);
            try xpf_wide.launch(gpu, x.k_wide.?, lists, 1, at, x.tab, .{ .xq = x.aq, .xs = x.as, .out = x.yk, .rows = @intCast(H), .cols = Iu, .order = ord, .k = @intCast(x.k) });
        } else if (nw > 0) {
            const base = x.res[li];
            var w = base + x.res_off[0];
            var sc = base + x.res_off[1];
            var wk = x.tab;
            var ord = x.tab + 16 * x.wmax;
            var kk: u32 = @intCast(x.k);
            var out = x.gu;
            var rows: u32 = @intCast(2 * I);
            var cols: u32 = @intCast(H);
            var stride: u64 = x.res_stride;
            var p1 = [_]?*anyopaque{ &w, &sc, &wk, &pq, &ps, &ord, &kk, &out, &rows, &cols, &stride };
            try gpu.launch(if (x.res_gu4[li]) x.k_res_gu4 else x.k_res[0], .{ rows / (if (x.res_gu4[li]) x.res_rows[0] else 64), nw, 1 }, .{ 256, 1, 1 }, x.xpf_smem, &p1);
            try x.resAct(P, seeds);
            var wd = base + x.res_off[2];
            var sd2 = base + x.res_off[3];
            var aq = x.aq;
            var asd = x.as;
            var yk = x.yk;
            var rows2: u32 = @intCast(H);
            var cols2: u32 = @intCast(I);
            var p3 = [_]?*anyopaque{ &wd, &sd2, &wk, &aq, &asd, &yk, &rows2, &cols2, &stride };
            try gpu.launch(x.k_res[1], .{ rows2 / x.res_rows[1], nw, 1 }, .{ 256, 1, 1 }, x.xpf_smem, &p3);
        }
        x.pend = null;
        pp.mark(.xker);
    }

    /// act over every slot's gate_up of a resident layer, quantized for down.
    fn resAct(x: *XPf, P: usize, seeds: ?[2]u32) !void {
        var g = x.gu;
        var all = x.all;
        var a = x.aq;
        var as = x.as;
        var Iu: u32 = @intCast(x.I);
        if (seeds) |sd| {
            var seed = sd[1];
            var p = [_]?*anyopaque{ &g, &all, &a, &as, &Iu, &seed };
            try x.gpu.launch(x.k_[4], .{ @intCast(P), 1, 1 }, .{ @intCast(@min(1024, x.I / 2)), 1, 1 }, 0, &p);
        } else {
            var p = [_]?*anyopaque{ &g, &all, &a, &as, &Iu };
            try x.gpu.launch(x.k_[3], .{ @intCast((x.I / 64 + 7) / 8), @intCast(P), 1 }, .{ 256, 1, 1 }, 0, &p);
        }
    }

    /// Layer p's late copies: how long they copied, and how long they queued behind earlier
    /// copies after its routing (tests, bench).
    fn timeLate(x: *XPf, p: usize) void {
        x.late_ix = null;
        const a = B.elapsedMs(x.ev_l[0], x.ev_l[1]);
        if (a <= 0) return;
        x.late_t[0] += a;
        x.late_t[1] += @max(0, B.elapsedMs(x.ev_beg[p], x.ev_l[0]));
        x.late_t[2] += 1;
    }

    /// After the caller's CPU share (cpuIds): the next chunk's places for the layer just
    /// launched, if its copies are not queued yet (a ring under the rest of the cycle).
    fn adaptLast(x: *XPf) void {
        const ix = x.pend orelse return;
        x.pend = null;
        if (x.skip) if (x.from_ix) |f| { // the gap before this layer's routing, measured
            const t = B.elapsedMs(x.ev_end[f], x.ev_beg[ix]);
            if (t > 0) x.tr[ix] = t / @as(f32, @floatFromInt(x.n_last));
        };
        if (!(x.adapt or x.skip) or x.R + x.ppl > x.spans.len * x.ppl) return;
        if (x.adapt) x.rerank(ix);
        x.decide(ix, x.n_last);
    }

    /// y (device, [n][H]) = the weighted sums of the experts launch queued, plus y if acc
    /// (the CPU's share, uploaded in between).
    pub fn finish(x: *XPf, n: usize, y: Ptr, acc: bool) !void {
        const ix = x.pend;
        x.adaptLast();
        const Pc = x.cap * x.k;
        var yk = x.yk;
        var w = x.tab + 4 * (4 * x.wmax + 2 * Pc);
        var inv = x.tab + 4 * (4 * x.wmax + Pc);
        var py = y;
        var H: u32 = @intCast(x.H);
        var k: u32 = @intCast(x.k);
        var nn: u32 = @intCast(n);
        var a: u32 = @intFromBool(acc);
        var p = [_]?*anyopaque{ &yk, &w, &inv, &py, &H, &k, &nn, &a };
        if (x.k_sum_120) |fs| if (x.yk % 32 == 0 and y % 32 == 0) {
            try x.gpu.launch(fs, .{ @intCast(n), @intCast((x.H + 2047) / 2048), 1 }, .{ 256, 1, 1 }, 0, &p);
        } else try x.gpu.launch(x.k_[6], .{ @intCast((n * x.H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p) else try x.gpu.launch(x.k_[6], .{ @intCast((n * x.H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        if (ix) |i| if (x.skip) { // the next layer's gap starts here
            try x.gpu.segEnd();
            try B.recordEvent(x.ev_end[i], x.gpu.stream);
            x.last_ix = i;
        };
    }
};

/// A work item of matvec_mix80.cu: place, formats, slots, and where the halves' tiles start (128-byte units).
fn mixItem(place: usize, gu4: bool, dn4: bool, first: u32, cnt: u32, gu_at: u32, dn_at: u32) [4]u32 {
    return .{ @as(u32, @intCast(place)) | @as(u32, @intFromBool(gu4)) << 31 | @as(u32, @intFromBool(dn4)) << 30, first, cnt | dn_at << 8, gu_at };
}

fn refuseX(x: *XPf) ?*XPf {
    x.deinit();
    return refuse("trellis experts need kernels this GPU has not (CUDA: the sm_80 tensor cores)");
}

fn refuse(why: []const u8) ?*XPf {
    diag.set("{s}", .{why});
    return null;
}

/// Whether a model layer's experts can run on GPU prefill from VRAM where the expert cache
/// holds them all: the streamable formats, and on Vulkan Q4 gate_up too (k_xpf_gu4_res).
pub fn resEligible(l: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    return layerEligible(l, E, H, I) or gu4Resident(l, E, H, I) or (!hal.vulkan() and xpf_wide.eligible(l, E, H, I, rot_max));
}

/// Vulkan's Q4 gate_up and down, which run resident but never stream (the ring's slots are BP3's).
fn gu4Resident(l: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    const ly = l orelse return false;
    if (!hal.vulkan() or (ly.rot != null and (H > rot_max or I > rot_max))) return false;
    if (ly.gu.len != E or ly.dn.len != E) return false;
    for (ly.gu, ly.dn) |g, d| {
        if (g.kind != .q4 or d.kind != .q4) return false;
        if (g.rows != 2 * I or g.cols != H or g.n_groups != H / 128 or g.n_row_tiles != 2 * I / 8) return false;
        if (d.rows != H or d.cols != I or d.n_groups != I / 128 or d.n_row_tiles != H / 8) return false;
    }
    return true;
}

/// Whether a model layer's experts can stream to GPU prefill (and so also run resident).
pub fn layerEligible(l: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    return layerEligibleAs(l, E, H, I, null, q46On());
}

/// layerEligible in formats `want` (null: any GPU prefill takes, `q46` as Opts.q46).
fn layerEligibleAs(l: ?bpx.Layer, E: usize, H: usize, I: usize, want: ?Fmt, q46: bool) bool {
    const ly = l orelse return false;
    if (bpx.isWide(ly)) return false; // (experts of several sizes: resident only, xpf_wide.zig)
    const f = fmtOf(ly, q46) orelse return false;
    if (bpx.onMix(ly)) return want == null and mixEligible(ly, E, H, I);
    if (want) |w| if (!std.meta.eql(f, w)) return false;
    return spansOf(ly, E, H, I, f) != null and (ly.rot == null or (H <= rot_max and I <= rot_max));
}

/// Whether the mixed streamer takes the layer: row trellises only, its matrices back to back in the file.
fn mixEligible(ol: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    const l = ol orelse return false;
    if (l.gu.len != E or l.dn.len != E or !rowTrellis(l) or !(l.rot == null or (H <= rot_max and I <= rot_max))) return false;
    return backToBack(l, E, H, I);
}

/// Every expert of the layer of the model's shape, its matrices back to back in the file.
fn backToBack(l: bpx.Layer, E: usize, H: usize, I: usize) bool {
    if (l.gu.len != E or l.dn.len != E) return false;
    var at = [4][*]const u8{ l.gu[0].data, @ptrCast(l.gu[0].scales), l.dn[0].data, @ptrCast(l.dn[0].scales) };
    for (l.gu, l.dn) |g, d| {
        if (g.rows != 2 * I or g.cols != H or g.n_groups != H / 128 or g.n_row_tiles != 2 * I / 8) return false;
        if (d.rows != H or d.cols != I or d.n_groups != I / 128 or d.n_row_tiles != H / 8) return false;
        const here = [4][*]const u8{ g.data, @ptrCast(g.scales), d.data, @ptrCast(d.scales) };
        for (&at, here, perOf(.{ g.kind, d.kind }, H, I)) |*a, p, sz| {
            if (a.* != p) return false;
            a.* += sz;
        }
    }
    return true;
}

/// [2][E + 1] where each expert's gate_up and down tiles start in their spans (128-byte units); the tiles' bytes in all.
fn tileStarts(l: bpx.Layer, out: []u32) u64 {
    var n: u64 = 0;
    for ([_][]const bpx.XMat{ l.gu, l.dn }, 0..) |ms, h| {
        const o = out[h * (ms.len + 1) ..][0 .. ms.len + 1];
        o[0] = 0;
        for (ms, 0..) |*m, e| o[e + 1] = o[e] + @as(u32, @intCast(m.n_row_tiles * m.n_groups * m.kind.tileBytes() / 128));
        n += @as(u64, o[ms.len]) * 128;
    }
    return n;
}

fn mixSpans(l: bpx.Layer, starts: []const u32) Spans {
    const E = l.gu.len;
    const sb = [2]usize{ l.gu[0].rows * l.gu[0].n_groups * 2, l.dn[0].rows * l.dn[0].n_groups * 2 };
    return .{
        l.gu[0].data[0 .. @as(usize, starts[E]) * 128],
        @as([*]const u8, @ptrCast(l.gu[0].scales))[0 .. E * sb[0]],
        l.dn[0].data[0 .. @as(usize, starts[2 * E + 1]) * 128],
        @as([*]const u8, @ptrCast(l.dn[0].scales))[0 .. E * sb[1]],
    };
}

/// The sm_80 kernel of a non-BP3/Q4 pair: gate_up (i 0) or down (1), resident or streamed.
fn fmtName(f: Fmt, i: usize, res: bool) [*:0]const u8 {
    const k = f[i];
    if (i == 0) return switch (k) {
        .bp3 => if (res) "k_xpf_gu_res_tc80" else "k_xpf_gu_tc80",
        .q4 => if (res) "k_xpf_gu4_res_tc80" else "k_xpf_gu4_tc80",
        .tcq4 => if (res) "k_xpf_gu14_res_tc80" else "k_xpf_gu14_tc80",
        else => if (res) "k_xpf_gu6_res_tc80" else "k_xpf_gu6_tc80",
    };
    return switch (k) {
        .q4 => if (res) "k_xpf_dn_res_tc80" else "k_xpf_dn_tc80",
        .tcq4 => if (res) "k_xpf_dn14_res_tc80" else "k_xpf_dn14_tc80",
        else => if (res) "k_xpf_dn6_res_tc80" else "k_xpf_dn6_tc80",
    };
}

/// The four spans of a layer in formats f (every expert alike, no zeros), or null.
fn spansOf(l: bpx.Layer, E: usize, H: usize, I: usize, f: Fmt) ?Spans {
    if (l.gu.len != E or l.dn.len != E) return null;
    const per = perOf(f, H, I);
    const base = [4][*]const u8{ l.gu[0].data, @ptrCast(l.gu[0].scales), l.dn[0].data, @ptrCast(l.dn[0].scales) };
    for (l.gu, l.dn, 0..) |g, d, e| {
        if (g.kind != f[0] or d.kind != f[1]) return null;
        if (g.rows != 2 * I or g.cols != H or g.n_groups != H / 128 or g.n_row_tiles != 2 * I / 8) return null;
        if (d.rows != H or d.cols != I or d.n_groups != I / 128 or d.n_row_tiles != H / 8) return null;
        const at = [4][*]const u8{ g.data, @ptrCast(g.scales), d.data, @ptrCast(d.scales) };
        for (at, base, per) |p, b0, sz| if (p != b0 + e * sz) return null;
    }
    var s: Spans = undefined;
    for (&s, base, per) |*sp, b0, sz| sp.* = b0[0 .. E * sz];
    return s;
}
