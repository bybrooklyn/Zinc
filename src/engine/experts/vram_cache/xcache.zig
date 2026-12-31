//! VRAM expert cache. Routing is concentrated (the busiest 10% of a layer's experts take about
//! half its choices), so a few percent of the experts in VRAM serve much of the expert work on
//! the GPU while the CPU runs the rest. Each layer owns a fixed number of slots (docs/01 D24);
//! xslots.zig picks what they hold. A slot holds an expert as the file stores it (8x128 tiles
//! and f16 scales, BP2/BP3/Q4: bpx.cacheable), so a fill is a copy; the kernels (xexact.cuh)
//! decode the tiles and give the CPU's bits.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../../hardware/hal.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const bpx = @import("../loading/bpx.zig");
const xrot = @import("xrot.zig");
const xslots = @import("xslots.zig");
const xshares = @import("xshares.zig");
const xslab = @import("xslab.zig");
const xsizes = @import("xsizes.zig");
pub const NC = xslots.max_classes;
const xhost = @import("../loading/file/xhost.zig");
const gpu_mix = @import("../../hardware/nvidia/gpu_mix.zig");
pub const mem = @import("../../memory_planner/mem.zig");
const formats = @import("xcache/formats.zig");
const resident_zig = @import("xcache/resident.zig");
const quotas_zig = @import("xcache/quotas.zig");
const filling = @import("xcache/filling.zig");
const running = @import("xcache/running.zig");
const rounds = @import("xcache/rounds.zig");
const wide_layers = @import("xcache/wide_layers.zig");

pub const Ptr = hal.DevPtr;
pub const max_hits = 8;

/// Grouped multi-row launches (routeN/hitsGrouped) on CUDA; off (the batched path) unless
/// tests set it.
pub var xe_group: ?bool = null;
pub fn groupedOn() bool {
    // CUDA only: Vulkan, HIP and Metal keep the per-row path (the grouped kernels are
    // in the CUDA-only list of the Vulkan manifest test, gpu.zig).
    return (xe_group orelse false) and !hal.metal and hal.api == .cuda and !hal.hip;
}

/// Device work buffers of hitsGrouped, caller-owned (round_x.Scratch, tests): gate_up
/// [rows * max_hits][2I], act [rows * max_hits][I] i8 and its scales.
pub const GroupWs = struct { gu: Ptr, aq: Ptr, as_: Ptr };
/// Rows table/wts are sized for once, at init: a round's first reserveRows used to
/// free and realloc them, moving the pointers every plain-step graph segment had
/// hashed in - the next plain step re-recorded them all (80 on the 40-layer rig).
pub const max_route_rows = 66; // the widest round (spec_sel.max_rows)
/// Slab size of the slot pool (xslab.zig) and a slot stride other than slot_bytes (tests: a
/// slab a rank of slots on the tiny model).
pub var slab_bytes: usize = 64 << 20;
pub var slot_stride: ?usize = null;
/// Tests: that setQuotas copy (of the moved entries) fails.
pub var fail_copy: ?usize = null;
/// Tests, benches: one slot size for experts of every format, the largest one's.
pub var one_size = false;
/// Make a cache with no slots rather than none (serve, when xadapt may grow it).
pub var keep_empty = false;
/// ZINC_ROUTE_ROWS=0: a round routes a row a launch, as before (A/B); tests set it.
pub var route_rows_on: ?bool = null;

pub fn rowsBatched() bool {
    return route_rows_on orelse debug_env.routeRows();
}

/// ZINC_XCACHE_POLICY (lfu, lru2), ZINC_XCACHE_FILLS (a token), ZINC_XCACHE_HALF (tokens),
/// ZINC_XCACHE_WEIGHTED=1 (lfu counts router weight, not uses), ZINC_XCACHE_STRATA=N (Strata's
/// batched swaps, N fills a round), ZINC_XCACHE_REBAL=N (per-layer quotas every N tokens).
/// lru2 is the old cache exactly: 2 fills a token unless ZINC_XCACHE_FILLS says otherwise.
/// A chain of launches to run beside a multi-row experts call (Vulkan overlap): step i goes
/// in right after its launch i, without a barrier, so it may run alongside it. Step i may
/// read only what steps < i wrote, and nothing the routed launch i touches. The caller
/// runs what is left (finish) after the routed experts.
pub const Side = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, i: usize) anyerror!void,
    n: usize,
    done: usize = 0,

    pub fn after(sd: *Side, gpu: *Gpu) !void {
        if (sd.done >= sd.n) return;
        gpu.noBarrier();
        try sd.f(sd.ctx, sd.done);
        sd.done += 1;
    }

    /// The steps not yet run, in order (each after a barrier).
    pub fn finish(sd: *Side) !void {
        while (sd.done < sd.n) : (sd.done += 1) try sd.f(sd.ctx, sd.done);
    }
};
pub var side: ?*Side = null; // set around one multi-row experts call by its caller

pub fn envOpts() xslots.Opts {
    // STRATA is the base preset: the settings below still apply on top of it
    const strata = libc.getenv("ZINC_XCACHE_STRATA");
    var o: xslots.Opts = if (strata) |v| xslots.Opts.strata(@min(64, std.fmt.parseInt(usize, std.mem.span(v), 10) catch 16)) else .{}; // (rowbuf: fills x a slot, pinned)
    if (libc.getenv("ZINC_XCACHE_POLICY")) |v| o.policy = std.meta.stringToEnum(xslots.Policy, std.mem.span(v)) orelse o.policy;
    if (strata == null) {
        if (o.policy == .lru2) o.fills = 2 else o.empty_fills = 32;
    }
    if (libc.getenv("ZINC_XCACHE_FILLS")) |v| {
        o.fills = @min(64, std.fmt.parseInt(usize, std.mem.span(v), 10) catch o.fills);
        o.empty_fills = o.fills;
    }
    if (libc.getenv("ZINC_XCACHE_EMPTY_FILLS")) |v| o.empty_fills = @min(64, std.fmt.parseInt(usize, std.mem.span(v), 10) catch o.empty_fills);
    if (libc.getenv("ZINC_XCACHE_HALF")) |v| { // inf ok (no decay); 0/-1/NaN would NaN the counts
        const h = std.fmt.parseFloat(f32, std.mem.span(v)) catch 0;
        if (h > 0) o.half = h;
    }
    if (libc.getenv("ZINC_XCACHE_WEIGHTED")) |v| o.weighted = v[0] != '0';
    if (libc.getenv("ZINC_XCACHE_REBAL")) |v|
        o.rebal = std.fmt.parseInt(u32, std.mem.span(v), 10) catch 0
    else
        o.rebal = 128;
    if (libc.getenv("ZINC_XCACHE_FLOOR")) |v| xshares.floor = std.fmt.parseInt(usize, std.mem.span(v), 10) catch xshares.floor;
    if (libc.getenv("ZINC_XCACHE_REBAL_MARGIN")) |v| {
        const m = std.fmt.parseFloat(f32, std.mem.span(v)) catch 0;
        if (m >= 1.0) xshares.margin = m;
    }
    return o;
}

pub const XCache = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    layers: usize,
    experts: usize,
    hidden: usize,
    inter: usize,
    quota: usize, // slots per layer
    share: []usize = &.{}, // [L] each layer's slots after the last rebalance; empty: none yet
    slot_bytes: usize,
    pool: Ptr, // region.base: slot p at pool + p * stride
    stride: usize,
    region: xslab.Region,
    moves: u32 = 0, // times slots or resident layers changed place (setQuotas, setResident)
    phys: []u32 = &.{}, // [slots] xslots slot -> pool slot (resizing moves slots between slabs)
    res: []Ptr = &.{}, // [L] every expert of a resident layer, by expert; 0: not resident
    s: xslots.Slots, // what the slots hold; fills land after the step (flushFills)
    lbp: []bpx.Layer, // [L] each layer's experts, for its fills
    // per-layer work buffers in VRAM
    table: Ptr, // [count | slots..] u32; routeRows: [rows][1 + k]
    wts: Ptr, // [max_hits] f32; routeRows: [rows][k]
    route_rows: usize = max_route_rows, // rows table/wts hold (sized once at init, never moved)
    gu: Ptr, // [max_hits][2I] f32
    aq: Ptr, // [max_hits][I] i8
    as: Ptr, // [max_hits][I/64] f32
    yk: Ptr, // [max_hits][H] f32
    yg: Ptr, // [H] f32
    xq: Ptr, // [H] i8: x quantized as the CPU does it (quantIn)
    xs: Ptr, // [H/64] f32
    mix: Ptr, // [n | codes] u32, [w] f32 (max_hits each), [max_hits][H] f32 CPU rows: sumMixed
    mixbuf: []f32 = &.{}, // its host copy, in `putr` when the ring took it (else gpa'd)
    putr: hal.HostRing = .{}, // mixbuf + runEach's table, mapped: puts stay in the segment (k_fetch)
    putbuf: []f32 = &.{}, // runEach's table [1 + max_hits]; putHits stays on the stack (looped callers rewrite it per row within a segment)
    rowbuf: []u8, // [fills a token][slot_bytes], page-locked if it can be (async uploads)
    pin: hal.HostRing = .{},
    hreg: ?[]const u8 = null, // the experts' RAM, page-locked (xhost): fills upload from it, no staging copy
    hreg_again: bool = false, // not locked while the experts move (load, idle release): the next streamed prefill asks again
    n_staged: usize = 0, // pending fills copied into rowbuf already (prepFills)
    sent: hal.Event = null, // recorded after the last fills' uploads (rowbuf free again)
    fstream: hal.Stream = null, // fills upload here (D3): they overlap the next token's compute
    fdone: hal.Event = null, // recorded after the last queued fills on fstream
    fmain: hal.Event = null, // a token's main-stream tail, for the next fills to wait on
    fills_waited: bool = false, // the main stream has waited on fdone since the last flush (tests read it)
    /// Fills land once their uploads are done (fdone, asked at each step's start and end); until
    /// then their experts miss, and no kernel waits for a fill. One batch uploads at a time.
    background: bool = false,
    fill_pool: ?*@import("../../hardware/cpu/pool.zig").Pool = null, // worker pool for parallel fill staging
    k: [7]hal.Func,
    kg_bad: bool = false, // a grouped kernel is missing: groupedFor says no
    kg: [5]hal.Func = .{ null, null, null, null, null }, // grouped kernels, fetched on first grouped use (CUDA only)
    kl: hal.Func = null, // k_xloop_mv (CUDA only, made on first use: runEntries)
    kb: [9]hal.Func = .{ null, null, null, null, null, null, null, null, null }, // k_xe_group_rows, k_xe_mv_grp, k_xe_act_rows, k_xe_sum_routed_rows, k_xe_rot_x_rows, k_xe_act_rot_rows, k_xe_tp4, k_xe_tp6
    /// Layers with tcq3r experts (bpx.Layer.mix_): their kernels k_xm_mv and k_xm_mv_grp, the class of every expert (cls:
    /// 1 is tcq4 beside tcq3r ones), which goes with a slot's number as bit 30, and the resident mixed layers' classes in
    /// VRAM (rcls: their tables name experts, not slots). A slot takes the larger format, whichever expert it holds.
    km: [2]?hal.Func = .{ null, null },
    cls: []u8 = &.{},
    rcls: []Ptr = &.{},
    /// Slots of several sizes (xsizes.zig), when the file has experts at 3 and at 4 bits, or wide layers: a slot number
    /// then counts sh.unit bytes, and quotas count the largest slots a layer's bytes would hold.
    two: ?Two = null,
    /// Wide layers (bpx.isWide): matvec_wide.cu's kernels kz, which layers those are (wide [L], empty: none), and the
    /// resident ones' experts, packed: rmap [E] u32 in VRAM (offset / wide_align | formats << id_shift), rat the same on
    /// the host, rlen the bytes.
    kz: [3]?hal.Func = .{ null, null, null }, // k_xz_mv, k_xz_mv_grp, k_xz_tp_grp
    zt: [2]Trellis = .{ .none, .none }, // which experts of the layer set last k_xz_tp_grp takes, gate_up and down
    wide: []bool = &.{},
    rmap: []Ptr = &.{},
    rat: [][]u32 = &.{},
    rlen: []u64 = &.{},
    on_wide: bool = false, // the layer set last is one
    on_mix: bool = false, // the layer set last has them
    fm: [2]u32 = .{ 0, 0 }, // its gate_up formats by class; down's are the same but for a uniform layer (fd)
    fd: [2]u32 = .{ 0, 0 },
    /// Rotated experts (xrot.zig): h goes in rotated by the layer's rot_seed (set per layer).
    rot: ?*xrot.XRot = null,
    rot_seed: u32 = 0,
    /// The layer's zero points (gate_up, down), set by setLayer only: per-layer format state
    /// goes through it, so no path that runs a layer can leave a field of it stale.
    layer_zp: [2]f32 = .{ 3.5, 7.5 },
    /// Routed decode entries of every layer (note), and those on resident layers: with
    /// s.hits, the hit rate per routed entry as Strata counts it.
    uses: u64 = 0,
    res_uses: u64 = 0,
    /// The layer's formats (gate_up, down), set with layer_zp (setLayer).
    kinds: [2]bpx.Kind = .{ .bp3, .q4 },
    /// Where gate_up's tiles, its scales, down's tiles and its scales sit in a slot.
    off: [4]usize = .{ 0, 0, 0, 0 },
    bits: [2]u8 = .{ 4, 4 }, // the widest formats a slot takes (o.bits)
    /// Run after every step's fills (xadapt.zig resizes here, between steps).
    after_step: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,

    /// A slot id's bits below the expert's formats (cls), and the step of a packed resident layer's offsets.
    pub const id_shift = 26;
    pub const id_mask: u32 = (1 << id_shift) - 1;
    pub const wide_align = 256;

    const Two = struct {
        sh: xsizes.Shape, // (sh.bytes[0..sh.n] ascending: a class is an expert's bytes)
        by_bits: bool, // some layer is wide: a slot may be wider than what a uniform layer's kernels read
        cls: []u8, // [L][E] the expert's size class
        slabs: []u8, // each slab's class
        room: []usize, // [L] the quotas asked for last
    };

    pub const mix_head = 1 + 2 * max_hits;
    /// sumMixed's code for the CPU's row i
    pub const miss_bit: u32 = 1 << 31;

    pub const Trellis = enum { none, some, all };

    /// Up to `budget` bytes of slots, for the layers past o.res_layers; null if that is less
    /// than a slot a layer, or if a token can route to more than max_hits experts (the hit
    /// lists are that long). A budget of 0 gives no slots, for resident layers only.
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, layers: usize, experts: usize, hidden: usize, inter: usize, budget: u64, top_k: usize, o: xslots.Opts) !?*XCache {
        if (top_k > max_hits) return null;
        const ofs = offsets(hidden, inter, o.bits);
        const slot_bytes = ofs[4];
        std.debug.assert((slot_stride orelse slot_bytes) % 16 == 0); // k_xe_mv's 16-byte loads
        const nres = @min(o.res_layers, layers);
        const quota: usize = if (nres == layers) 0 else @intCast(@min(experts, budget / slot_bytes / (layers - nres)));
        if (quota == 0 and budget != 0 and nres < layers) return null; // (all layers resident: no slots wanted, the residency is the cache)
        const q = try gpa.alloc(usize, layers);
        defer gpa.free(q);
        for (q, 0..) |*v, l| v.* = if (l < nres) 0 else quota;
        const x = try gpa.create(XCache);
        const n = quota * (layers - nres);
        // empty first, so deinit can unwind a partial init (it also destroys x)
        x.* = .{ .gpa = gpa, .gpu = gpu, .layers = layers, .experts = experts, .hidden = hidden, .inter = inter, .quota = quota, .slot_bytes = slot_bytes, .pool = 0, .stride = slot_stride orelse slot_bytes, .region = .{ .gpa = gpa, .slab = 0, .fixed = true }, .s = undefined, .lbp = &.{}, .table = 0, .wts = 0, .gu = 0, .aq = 0, .as = 0, .yk = 0, .yg = 0, .xq = 0, .xs = 0, .mix = 0, .rowbuf = &.{}, .k = undefined };
        x.s = xslots.Slots.init(gpa, experts, q, o) catch |e| {
            gpa.destroy(x);
            return e;
        };
        errdefer x.deinit();
        x.off = ofs[0..4].*;
        x.bits = o.bits;
        x.region = try xslab.Region.initFor(.experts, gpa, layers * experts * x.stride, slab_bytes, n * x.stride);
        x.pool = x.region.base;
        x.phys = try gpa.alloc(u32, n);
        for (x.phys, 0..) |*v, i| v.* = @intCast(i);
        x.lbp = try gpa.alloc(bpx.Layer, layers);
        x.table = try gpu.allocFor(.scratch, max_route_rows * (1 + max_hits));
        x.wts = try gpu.allocFor(.scratch, max_route_rows * max_hits);
        x.gu = try gpu.allocFor(.scratch, max_hits * 2 * inter);
        x.aq = try gpu.allocFor(.scratch, max_hits * inter / 4);
        x.as = try gpu.allocFor(.scratch, max_hits * inter / 64);
        x.yk = try gpu.allocFor(.scratch, max_hits * hidden);
        x.yg = try gpu.allocFor(.scratch, hidden);
        x.xq = try gpu.allocFor(.scratch, hidden / 4);
        x.xs = try gpu.allocFor(.scratch, hidden / 64);
        x.mix = try gpu.allocFor(.scratch, mix_head + max_hits * hidden);
        // runEach and sumMixed upload through one mapped ring, so their puts are k_fetch
        // launches inside the segment, not pageable copies that cut it (audit D2). The
        // real model's mixbuf is mix_head + 8*2048 floats, over handoff.max_n, so the
        // ring puts the head and the rows separately, as the CPU's rows are ready.
        // One use a segment: the next layer's get ends it before these are rewritten.
        const putn = mix_head + (1 + max_hits) + max_hits * hidden;
        if (hal.Backend.allocHostRing(putn * 4)) |r| blk: {
            x.putr = r;
            x.mixbuf = @as([*]f32, @ptrCast(@alignCast(r.host_ptr.?)))[0 .. mix_head + max_hits * hidden];
            x.putbuf = @as([*]f32, @ptrCast(@alignCast(r.host_ptr.?)))[mix_head + max_hits * hidden ..][0 .. putn - (mix_head + max_hits * hidden)];
            break :blk;
        } else |_| {
            x.mixbuf = try gpa.alloc(f32, mix_head + max_hits * hidden);
            x.putbuf = try gpa.alloc(f32, putn - (mix_head + max_hits * hidden));
        }
        if (!gpu.hand.mapped(x.mixbuf)) gpu.hand.map(x.putr); // a full maps set: puts stay copies
        const nb = @max(1, @max(x.s.o.fills, x.s.o.empty_fills)) * slot_bytes;
        x.rowbuf = if (hal.Backend.allocHostRing(nb)) |r| blk: {
            x.pin = r;
            break :blk @as([*]u8, @ptrCast(r.host_ptr.?))[0..nb];
        } else |_| try gpa.alloc(u8, nb);
        x.k = .{ try gpu.func("k_xe_mv"), try gpu.func("k_xe_act"), try gpu.func("k_xe_sum"), try gpu.func("k_route"), try gpu.func("k_xe_quant"), try gpu.func("k_xe_sum_rows"), if (hal.metal) null else gpu.func("k_route_rows") catch null };
        if (!hal.metal) {
            x.kb = .{
                gpu.func("k_xe_group_rows") catch null,
                gpu.func("k_xe_mv_grp") catch null,
                gpu.func("k_xe_act_rows") catch null,
                gpu.func("k_xe_sum_routed_rows") catch null,
                gpu.func("k_xe_rot_x_rows") catch null,
                gpu.func("k_xe_act_rot_rows") catch null,
                gpu.func("k_xe_tp4") catch null,
                gpu.func("k_xe_tp6") catch null,
                gpu.func("k_xe_tpt4") catch null,
            };
        }
        return x;
    }

    pub fn deinit(x: *XCache) void {
        if (x.rot) |r| r.deinit(x.gpa);
        hal.Backend.syncStream(x.gpu.stream) catch {};
        if (x.fstream != null) hal.Backend.syncStream(x.fstream) catch {}; // fills write the pool: done before it goes
        x.region.deinit();
        if (x.putr.host_ptr != null) {
            x.gpu.hand.unmap(x.putr);
            hal.Backend.freeHostRing(&x.putr);
        } else {
            x.gpa.free(x.mixbuf);
            x.gpa.free(x.putbuf);
        }
        x.gpa.free(x.phys);
        x.gpa.free(x.share);
        for (x.res) |p| if (p != 0) hal.Backend.free(p);
        x.gpa.free(x.res);
        for (x.rmap) |p| if (p != 0) x.gpu.freeDev(p);
        x.gpa.free(x.rmap);
        for (x.rat) |m| x.gpa.free(m);
        x.gpa.free(x.rat);
        x.gpa.free(x.rlen);
        x.gpa.free(x.wide);
        for (x.rcls) |p| if (p != 0) x.gpu.freeDev(p);
        x.gpa.free(x.rcls);
        x.gpa.free(x.cls);
        if (x.two) |w| {
            x.gpa.free(w.cls);
            x.gpa.free(w.slabs);
            x.gpa.free(w.room);
        }
        for ([_]Ptr{ x.table, x.wts, x.gu, x.aq, x.as, x.yk, x.yg, x.xq, x.xs, x.mix }) |p| x.gpu.freeDev(p);
        x.s.deinit(x.gpa);
        x.gpa.free(x.lbp);
        if (x.sent != null) hal.Backend.destroyEvent(x.sent);
        if (x.fdone != null) hal.Backend.destroyEvent(x.fdone);
        if (x.fmain != null) hal.Backend.destroyEvent(x.fmain);
        if (x.fstream != null) hal.Backend.destroyStream(x.fstream);
        if (x.hreg) |r| xhost.release(r);
        if (x.pin.host_ptr != null) {
            hal.Backend.syncStream(x.gpu.stream) catch {}; // (the main stream may still read the pool; fstream synced above, before its destroy)
            hal.Backend.freeHostRing(&x.pin);
        } else x.gpa.free(x.rowbuf);
        x.gpa.destroy(x);
    }

    pub const Piece = struct { src: []const u8, off: usize };

    /// n routed entries of layer li (decode, verify rows included).
    pub fn note(x: *XCache, li: usize, n: usize) void {
        x.uses += n;
        if (x.resident(li)) x.res_uses += n;
    }

    /// Share of the noted entries served from VRAM (resident layers and slot hits).
    pub fn hitRate(x: *const XCache) f64 {
        return if (x.uses == 0) 0 else @as(f64, @floatFromInt(x.s.hits + x.res_uses)) / @as(f64, @floatFromInt(x.uses));
    }

    pub fn resident(x: *const XCache, li: usize) bool {
        return li < x.res.len and x.res[li] != 0;
    }

    /// The slot of (layer, expert) if cached (and count the use).
    pub fn lookup(x: *XCache, li: usize, e: usize) ?u32 {
        return if (x.s.lookup(li, e)) |sl| x.slotId(li, e, sl) else null;
    }

    /// lookup, the use counted as the router's weight w.
    pub fn lookupW(x: *XCache, li: usize, e: usize, w: f32) ?u32 {
        return if (x.s.lookupW(li, e, w)) |sl| x.slotId(li, e, sl) else null;
    }

    /// The slot of (layer, expert) if it has landed, counting nothing (Slots.peek,
    /// physical slot): prefill may serve experts decode filled, but its uses are not
    /// decode's, so they must not move LFU, hit/miss stats or admission (B4).
    pub fn peek(x: *XCache, li: usize, e: usize) ?u32 {
        return if (x.s.peek(li, e)) |sl| x.slotId(li, e, sl) else null;
    }

    /// Device pointer of (layer, expert) if the VRAM cache already holds it: a resident
    /// layer's expert, else a landed slot (no use counted: a copy is not routing, and it
    /// would skew decode's LFU and hit rate). The expert sits at off[] per span, so a
    /// streamer whose spans match the slot's (bits square with the file's) can copy it
    /// device-to-device instead of re-streaming it from RAM (audit B3). The copy goes on
    /// the main stream after waitFills: fills, resizes and frees are all ordered on it.
    pub fn held(x: *XCache, li: usize, e: usize) ?Ptr {
        if (x.resident(li)) return x.res[li] + if (x.isWideLayer(li)) @as(u64, x.rat[li][e] & id_mask) * wide_align else e * x.slot_bytes;
        if (x.mixedSlots()) return null;
        const sl = x.s.peek(li, e) orelse return null;
        return x.slotAddr(sl);
    }

    /// Whether multi-row grouped verify/serving expert batching is enabled (ZINC_ROUND_BATCH=0 disables).
    pub var batch_cached: ?bool = null;

    // Where each expert's parts lie in a slot, by number format (xcache/formats.zig)
    pub const slotBytes = formats.slotBytes;
    pub const slotBytesBits = formats.slotBytesBits;
    pub const offsets = formats.offsets;
    const trellisOf = formats.trellisOf;
    pub const setLayer = formats.setLayer;
    pub const takeFormats = formats.takeFormats;
    pub const mixKernels = formats.mixKernels;
    pub const takeModel = formats.takeModel;
    pub const multiSizes = formats.multiSizes;
    pub const slotAddr = formats.slotAddr;
    pub const poolStride = formats.poolStride;
    pub const slotOff = formats.slotOff;
    pub const layerOff = formats.layerOff;
    const slotId = formats.slotId;
    pub const idAt = formats.idAt;
    pub const slotsALayer = formats.slotsALayer;
    pub const residentClasses = formats.residentClasses;
    pub const residentReady = formats.residentReady;
    pub const isWideLayer = formats.isWideLayer;
    pub const residentSize = formats.residentSize;
    pub const residentMap = formats.residentMap;
    pub const expertBytes = formats.expertBytes;
    pub const residentBytes = formats.residentBytes;
    pub const planBytes = formats.planBytes;

    // Experts that stay on the card for good (xcache/resident.zig)
    pub const registerExperts = resident_zig.registerExperts;
    pub const unregisterExperts = resident_zig.unregisterExperts;
    pub const pieces = resident_zig.pieces;
    pub const makeResident = resident_zig.makeResident;
    pub const makePacked = resident_zig.makePacked;
    pub const packMap = resident_zig.packMap;
    pub const packExpert = resident_zig.packExpert;

    // How many slots each layer gets (xcache/quotas.zig)
    pub const tight = quotas_zig.tight;
    pub const mixedSlots = quotas_zig.mixedSlots;
    pub const heldShare = quotas_zig.heldShare;
    pub const waitFills = quotas_zig.waitFills;
    pub const heldBytes = quotas_zig.heldBytes;
    pub const setQuota = quotas_zig.setQuota;
    pub const setQuotas = quotas_zig.setQuotas;
    pub const setTwo = quotas_zig.setTwo;
    pub const rebalanceTwo = quotas_zig.rebalanceTwo;
    pub const setResident = quotas_zig.setResident;
    pub const rebalance = quotas_zig.rebalance;

    // Experts on their way into the cache (xcache/filling.zig)
    pub const beginToken = filling.beginToken;
    pub const landDone = filling.landDone;
    pub const finishFills = filling.finishFills;
    pub const missed = filling.missed;
    pub const decide = filling.decide;
    pub const prepFills = filling.prepFills;
    pub const prepFillsPool = filling.prepFillsPool;
    pub const buf = filling.buf;
    pub const flushFills = filling.flushFills;
    pub const fillsReady = filling.fillsReady;
    pub const fillAt = filling.fillAt;
    pub const stage = filling.stage;
    pub const stageAt = filling.stageAt;
    pub const fillSlot = filling.fillSlot;
    pub const put = filling.put;

    // The experts of a step, computed on the card (xcache/running.zig)
    pub const run = running.run;
    pub const quantIn = running.quantIn;
    pub const runHits = running.runHits;
    pub const runEach = running.runEach;
    pub const sumMixed = running.sumMixed;
    pub const runLayer = running.runLayer;
    pub const runRouted = running.runRouted;
    pub const runRoutedRow = running.runRoutedRow;
    pub const route = running.route;
    pub const routeAt = running.routeAt;
    pub const routeRows = running.routeRows;
    pub const reserveRows = running.reserveRows;
    pub const putHits = running.putHits;
    pub const runOn = running.runOn;
    pub const runRowStride = running.runRowStride;

    // The experts of several rows at once, for speculative rounds (xcache/rounds.zig)
    pub const batchOn = rounds.batchOn;
    pub const canBatchRows = rounds.canBatchRows;
    pub const quantRows = rounds.quantRows;
    pub const groupedFor = rounds.groupedFor;
    pub const ensureGrouped = rounds.ensureGrouped;
    pub const routeN = rounds.routeN;
    pub const rotXGrouped = rounds.rotXGrouped;
    pub const hitsGrouped = rounds.hitsGrouped;
    pub const hitsRowsBatch = rounds.hitsRowsBatch;
    pub const runRoutedRowsBatch = rounds.runRoutedRowsBatch;
    pub const hitsRow = rounds.hitsRow;
    pub const sumRows = rounds.sumRows;
    pub const runEntries = rounds.runEntries;
    pub const hitKernels = rounds.hitKernels;
    pub const mixHits = rounds.mixHits;
    pub const mixAt = rounds.mixAt;
    pub const mixMv = rounds.mixMv;
    pub const mixGroups = rounds.mixGroups;

    // Layers whose expert halves have sizes of their own (xcache/wide_layers.zig)
    pub const wideMv = wide_layers.wideMv;
    pub const wideGroups = wide_layers.wideGroups;
    pub const tpFor = wide_layers.tpFor;
    pub const lanes = wide_layers.lanes;
    pub const blocks = wide_layers.blocks;
};

test "no cache when a token can pick more experts than the hit lists hold" {
    // returns before touching the GPU
    const gpu: *Gpu = undefined;
    try std.testing.expect(try XCache.init(std.testing.allocator, gpu, 2, 64, 128, 128, 1 << 30, max_hits + 1, .{}) == null);
}

test "ZINC_XCACHE_STRATA is a preset: the other settings still apply on top" {
    const setenv = @import("../../../operating_systems/pc.zig").setenv;
    const ue = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer _ = ue.unsetenv("ZINC_XCACHE_STRATA");
    defer _ = ue.unsetenv("ZINC_XCACHE_FILLS");
    _ = setenv("ZINC_XCACHE_STRATA", "16", 1);
    _ = setenv("ZINC_XCACHE_FILLS", "5", 1);
    const o = envOpts();
    try std.testing.expectEqual(@as(usize, 5), o.fills);
    try std.testing.expectEqual(xslots.Opts.strata(16).every, o.every);
}
