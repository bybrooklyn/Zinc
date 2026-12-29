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
pub const B = hal.Backend;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const bpx = @import("../../experts/loading/bpx.zig");
pub const moe = @import("../../experts/choosing/moe.zig");
pub const Stager = @import("xpf_stage.zig").Stager;
pub const Seg = @import("xpf_stage.zig").Seg;
const xhot = @import("xhot.zig");
const xcost = @import("xpf_cost.zig");
const diag = @import("../../hardware/diag.zig");
pub const xl = @import("../../experts/loading/file/xlayout.zig");
const gpu_mix = @import("../../hardware/nvidia/gpu_mix.zig");
const pp = @import("../pf_prof.zig");
const start_and_end = @import("streaming/start_and_end.zig");
const planning = @import("streaming/planning.zig");
const copying = @import("streaming/copying.zig");
const running = @import("streaming/running.zig");

pub const Ptr = hal.DevPtr;
pub const TN = 32; // slots a work item (matvec.cu XP_TN)
pub const max_ring = 64;
pub const rot_max = 2048; // matvec.cu ROT_MAX

/// The host-to-device copy rate measured once at the first streamer init (a few ms of
/// pinned copies, cached for the process; null: not measured yet or measurement
/// refused, the modelled default stands). Tests read it to see the measurement ran.
pub var measured_copy_gbs: ?f64 = null;
/// Probes taken of a rate under `copy_low`: one taken while the link or the machine was busy
/// says 6.8 GB/s of a 26.8 GB/s slot (12-22: 160 of 256 experts a layer to the CPU, every
/// long prompt until a restart), so recheckCopy asks again, up to copy_tries_max times.
pub var copy_tries: usize = 0;
pub const copy_low = 0.75 * 26.0;
const copy_tries_max = 5;
pub const probe_bytes: usize = 32 << 20;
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
pub fn betterCopyGbs() ?f64 {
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
pub const reserve: u64 = 300 << 20;
/// VRAM another owner lends for one prefill (prefill_dev: the lm_head's); acquire carves
/// the ring, and the work buffers if they fit, from it. Released before the lender's back.
pub var lent: ?struct { dev: Ptr, bytes: usize } = null;
pub const carve_align = 256;

/// `copy_gbs` measured once at startup (measuredCopyGbs); an env `ZINC_XPF_COST` rate
/// is explicit intent and wins, a refused measurement keeps the modelled default, so
/// a machine whose link measures at the old constant splits exactly as before.
pub fn measuredCost() xcost.Cost {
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
pub const Spans = [4][]const u8;

/// A layer's gate_up and down formats. BP3/Q4 always; with Opts.q46 (the default) also gate_up
/// BP3, Q4, Q6 or TCQ4 with down Q4, Q6 or TCQ4 (the sm_80 kernels only, else the CPU: one pair a
/// streamer, the first layer's). Prefill KL gate was ambiguous (near-tie flips); text read coherently, not compared token by token.
pub const Fmt = [2]bpx.Kind;
pub const fmt_base: Fmt = .{ .bp3, .q4 };

pub fn fmtOf(l: bpx.Layer, q46: bool) ?Fmt {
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
pub fn fmtMix(layers: []const ?bpx.Layer, wide: ?struct { E: usize, H: usize, I: usize }) ?Fmt {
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
pub const Packed = struct {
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
pub const Piece = struct {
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

pub fn perOf(f: Fmt, H: usize, I: usize) [4]usize {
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

    /// Whether model layer li streams.
    pub fn has(x: *const XPf, li: usize) bool {
        return li < x.lix.len and x.lix[li] >= 0;
    }

    /// Model layer of streamed layer ix (the inverse of lix); ix itself if the table
    /// does not cover it (tests build partial streamers).
    pub fn li_of(x: *const XPf, ix: usize) usize {
        for (x.lix, 0..) |v, li| if (v >= 0 and @as(usize, @intCast(v)) == ix) return li;
        return ix;
    }

    // What streaming needs on the card, made at the start and given back at the end (streaming/start_and_end.zig)
    pub const initRes = start_and_end.initRes;
    pub const acquireMode = start_and_end.acquireMode;
    pub const bufs = start_and_end.bufs;
    pub const aliasGu = start_and_end.aliasGu;
    pub const sizes = start_and_end.sizes;
    pub const carved = start_and_end.carved;
    pub const driverBytes = start_and_end.driverBytes;
    pub const allocAll = start_and_end.allocAll;
    pub const release = start_and_end.release;
    pub const rewind = start_and_end.rewind;
    pub const pin = start_and_end.pin;
    pub const routeAhead = start_and_end.routeAhead;
    pub const routeLand = start_and_end.routeLand;
    pub const deinit = start_and_end.deinit;

    // Which experts the card takes, and which the processor (streaming/planning.zig)
    pub const attachCache = planning.attachCache;
    pub const hasRes = planning.hasRes;
    pub const syncRes = planning.syncRes;
    pub const matchesRes = planning.matchesRes;
    pub const begin = planning.begin;
    pub const beginMode = planning.beginMode;
    pub const takeRing = planning.takeRing;
    pub const share = planning.share;
    pub const drain = planning.drain;
    pub const setHot = planning.setHot;
    pub const forget = planning.forget;
    pub const rerank = planning.rerank;
    pub const loadHot = planning.loadHot;
    pub const retable = planning.retable;
    pub const place = planning.place;
    pub const heldShareLayer = planning.heldShareLayer;
    pub const decide = planning.decide;
    pub const recheckCopy = planning.recheckCopy;
    pub const rates = planning.rates;
    pub const noteCpu = planning.noteCpu;
    pub const settle = planning.settle;
    pub const shape = planning.shape;
    pub const gpuIds = planning.gpuIds;
    pub const cpuIds = planning.cpuIds;
    pub const heldMean = planning.heldMean;
    pub const autoEg = planning.autoEg;

    // Experts on their way to the card (streaming/copying.zig)
    pub const drainCopies = copying.drainCopies;
    pub const seek = copying.seek;
    pub const fill = copying.fill;
    pub const fillTo = copying.fillTo;
    pub const waits = copying.waits;
    pub const slot = copying.slot;
    pub const off = copying.off;
    pub const cache_off = copying.cache_off;
    const heldAt = copying.heldAt;
    pub const is4 = copying.is4;
    pub const srcOf = copying.srcOf;
    pub const places = copying.places;
    pub const dstOf = copying.dstOf;
    pub const issue = copying.issue;

    // The experts of a chunk, computed (streaming/running.zig)
    pub const launch = running.launch;
    pub const launchRes = running.launchRes;
    pub const resAct = running.resAct;
    pub const timeLate = running.timeLate;
    pub const adaptLast = running.adaptLast;
    pub const finish = running.finish;
};

/// A work item of matvec_mix80.cu: place, formats, slots, and where the halves' tiles start (128-byte units).
pub fn mixItem(place: usize, gu4: bool, dn4: bool, first: u32, cnt: u32, gu_at: u32, dn_at: u32) [4]u32 {
    return .{ @as(u32, @intCast(place)) | @as(u32, @intFromBool(gu4)) << 31 | @as(u32, @intFromBool(dn4)) << 30, first, cnt | dn_at << 8, gu_at };
}

pub fn refuseX(x: *XPf) ?*XPf {
    x.deinit();
    return refuse("trellis experts need kernels this GPU has not (CUDA: the sm_80 tensor cores)");
}

pub fn refuse(why: []const u8) ?*XPf {
    diag.set("{s}", .{why});
    return null;
}

/// Whether a model layer's experts can run on GPU prefill from VRAM where the expert cache
/// holds them all: the streamable formats, and on Vulkan Q4 gate_up too (k_xpf_gu4_res).
pub fn resEligible(l: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    return layerEligible(l, E, H, I) or gu4Resident(l, E, H, I) or (!hal.vulkan() and xpf_wide.eligible(l, E, H, I, rot_max));
}

/// Vulkan's Q4 gate_up and down, which run resident but never stream (the ring's slots are BP3's).
pub fn gu4Resident(l: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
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
pub fn layerEligibleAs(l: ?bpx.Layer, E: usize, H: usize, I: usize, want: ?Fmt, q46: bool) bool {
    const ly = l orelse return false;
    if (bpx.isWide(ly)) return false; // (experts of several sizes: resident only, xpf_wide.zig)
    const f = fmtOf(ly, q46) orelse return false;
    if (bpx.onMix(ly)) return want == null and mixEligible(ly, E, H, I);
    if (want) |w| if (!std.meta.eql(f, w)) return false;
    return spansOf(ly, E, H, I, f) != null and (ly.rot == null or (H <= rot_max and I <= rot_max));
}

/// Whether the mixed streamer takes the layer: row trellises only, its matrices back to back in the file.
pub fn mixEligible(ol: ?bpx.Layer, E: usize, H: usize, I: usize) bool {
    const l = ol orelse return false;
    if (l.gu.len != E or l.dn.len != E or !rowTrellis(l) or !(l.rot == null or (H <= rot_max and I <= rot_max))) return false;
    return backToBack(l, E, H, I);
}

/// Every expert of the layer of the model's shape, its matrices back to back in the file.
pub fn backToBack(l: bpx.Layer, E: usize, H: usize, I: usize) bool {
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
pub fn tileStarts(l: bpx.Layer, out: []u32) u64 {
    var n: u64 = 0;
    for ([_][]const bpx.XMat{ l.gu, l.dn }, 0..) |ms, h| {
        const o = out[h * (ms.len + 1) ..][0 .. ms.len + 1];
        o[0] = 0;
        for (ms, 0..) |*m, e| o[e + 1] = o[e] + @as(u32, @intCast(m.n_row_tiles * m.n_groups * m.kind.tileBytes() / 128));
        n += @as(u64, o[ms.len]) * 128;
    }
    return n;
}

pub fn mixSpans(l: bpx.Layer, starts: []const u32) Spans {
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
pub fn fmtName(f: Fmt, i: usize, res: bool) [*:0]const u8 {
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
pub fn spansOf(l: bpx.Layer, E: usize, H: usize, I: usize, f: Fmt) ?Spans {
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
