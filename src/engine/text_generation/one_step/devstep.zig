//! Decode with the trunk resident on the GPU: the residual streams, hyper-connections, GDN
//! (state included) and the shared expert never leave VRAM within a token. Each layer meets
//! the CPU once for its routed experts (x and the router logits down, the routed sum up);
//! attention and the PLE layer still run on the CPU around their own copies (attention on
//! the GPU unless ZINC_GPU_ATTN=0, attn_dev.zig). About 52 waits a token instead of ~330 round
//! trips. GDN state moves to the GPU after prefill (push) and back after decode (pull), so
//! prefill, snapshots and the disk cache are unchanged.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../../hardware/hal.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
pub const Model = @import("../../models/qwen4/model.zig").Model;
pub const State = @import("../../models/qwen4/state.zig").State;
pub const Hyper = @import("../../models/qwen4/hyper.zig").Hyper;
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
pub const moe = @import("../../experts/choosing/moe.zig");
const xcache = @import("../../experts/vram_cache/xcache.zig");
const route_trace = @import("../../experts/choosing/route_trace.zig");
const placement = @import("../../memory_planner/placement.zig");
pub const prefetch = @import("../../experts/loading/prefetch.zig");
const bpx = @import("../../experts/loading/bpx.zig");
pub const Defer = @import("../../experts/choosing/defer.zig").Defer;
const xroute = @import("../../experts/choosing/xroute.zig");
pub const XWrap = @import("../../experts/loading/mac/xwrap.zig").XWrap;
const xgpu = @import("../../experts/loading/mac/xgpu.zig");
const metal_prof = @import("../../hardware/apple/metal_prof.zig");
const xgpu_check = @import("../../experts/loading/mac/xgpu_check.zig");
pub const qch = @import("../../../model_files/quantization/fitting/qch.zig");

/// ZINC_SERIAL_SHARED=1: the shared expert after the routed ones instead of beside them (A/B).
pub var serial_shared = false;
/// Set (tests): prefill GDN token by token (k_gdn_head_n128), not chunkwise.
/// Rounds (at most this many tokens) always go token by token: one launch, the state read once.
pub const gdn_seq_max = 16;
pub var gdn_seq = false;
/// ZINC_NO_FUSE=1: decode's conv, head and int8 copy, and each streams update and the next
/// norm, as separate launches (A/B).
pub var no_fuse = false;
/// The fused rows kernel's shapes here: dk = dv = 128, K <= 8, on CUDA and Metal (not HIP/Vulkan).
pub fn gdnRowsShape(c: anytype) bool {
    return (hal.metal or (hal.api == .cuda and !hal.hip)) and c.k_head_dim == 128 and c.v_head_dim == 128 and c.conv_kernel >= 1 and c.conv_kernel <= 8;
}
/// Its threads a head (Metal's holds two row groups a thread, as its step's).
pub const gdn_rows_threads: u32 = if (hal.metal) 256 else 512;
/// ZINC_RMS2048=1: the group-2048 fast paths in k_group_rms_q/k_add_rms_q/k_inject_rms_q
/// (different reduction order than the loop; off by default so default numerics stay put).
pub var rms2048 = false;
/// Resident layers route on the CPU (ZINC_CPU_ROUTE=1; tests set it).
pub var cpu_route = false;
/// Decode's attention core on the GPU too (attn_dev.zig); ZINC_GPU_ATTN=0 keeps it on the CPU.
pub var gpu_attn = false;
/// Decode's PLE core on the GPU (k_ple_core); ZINC_PLE_GPU=1 turns it on.
pub var ple_gpu = false;
/// zn bench step: the router's logits replaced by these, [layers][experts] in VRAM.
pub var bench_logits: ?hal.DevPtr = null;
pub const attn = @import("../../attention/sparse/attn.zig");
const attn_dev = @import("../../attention/sparse/attn_dev.zig");
pub const ple = @import("../../engram/ple.zig");
const start_and_end = @import("devstep/start_and_end.zig");
const engram = @import("devstep/engram.zig");
const linear_attention_zig = @import("devstep/linear_attention.zig");
const streams_zig = @import("devstep/streams.zig");
const fused_zig = @import("devstep/fused.zig");

pub const Ptr = hal.DevPtr;

pub const GdnDev = struct { s: Ptr, hist: Ptr, conv: Ptr, a_exp: Ptr, dt_bias: Ptr, norm: Ptr };

/// One layer's PLE buffers in VRAM: the token embedding in, key then value out, the norm
/// weights and conv taps uploaded once, and the conv ring (resident while ple_state is set).
pub const PleDev = struct { emb: Ptr, kv: Ptr, key1p: Ptr, query1p: Ptr, conv1p: Ptr, convw: Ptr, scratch: Ptr, ring: Ptr, frames: usize };

pub const Dev = struct {
    gpa: std.mem.Allocator = undefined,
    gpu: *Gpu = undefined,
    // per token (0 until init allocates them; every field has a default, so a
    // default-built Dev is zero, never garbage: see the Dev defaults test)
    streams: Ptr = 0,
    xl: Ptr = 0, // [H + E]: x, then router logits (downloaded together)
    y: Ptr = 0,
    normed: Ptr = 0,
    rank: Ptr = 0,
    gate: Ptr = 0,
    fuse_hc: bool = true, // k_hc_up_mix in pre (off while taps read d.gate)
    inj: Ptr = 0,
    raw: Ptr = 0,
    qkv: Ptr = 0,
    z: Ptr = 0,
    ga: Ptr = 0,
    gb: Ptr = 0,
    o: Ptr = 0,
    sg: Ptr = 0,
    su: Ptr = 0,
    scale: Ptr = 0,
    shy: Ptr = 0,
    logits: Ptr = 0,
    proj: Ptr = 0, // attention: [2 q_dim | kv | kv | idx], downloaded together
    aout: Ptr = 0, // attention core output, uploaded for the o projection
    // weights that are vectors, uploaded once
    attn_norm: []Ptr = &.{}, // per layer, attn_hc then mlp_hc norm1p
    mlp_norm: []Ptr = &.{},
    mixer_norm: Ptr = 0,
    gdn: []?GdnDev = &.{},
    host_xl: []f32 = &.{},
    host_y: []f32 = &.{},
    host_ple: []f32 = &.{}, // per layer, the PLE gather's output: page-locked, put by kernel in the
    // segment (a layer's own slice: nothing the stream still reads is written again)
    pinned: [3]hal.HostRing = .{ .{}, .{}, .{} }, // page-locked memory behind host_xl, host_y, host_ple
    resident_buf: []bool = &.{}, // ZINC_ROUTE_BIAS: one layer's resident set for the CPU route
    bias_swaps: u64 = 0, // its CPU-route swaps (the GPU route's are the XRoute's)
    k: Kernels = undefined,
    cnt: Ptr = 0, // per key head: blocks of k_gdn_conv_head1n done reading (zero between launches)
    owned: std.ArrayList(Ptr) = .empty,
    pf: @import("../../prompt_processing/prefill_dev.zig").Bufs = .{}, // resident-prefill buffers
    /// The state whose next slice pf waits for (prefill_dev.run, endBufs): a long prompt's, between two.
    pf_kept: ?*const anyopaque = null,
    xc: ?*xcache.XCache = null, // routed experts cached in VRAM
    xw: ?*XWrap = null, // on a Mac instead: read by the GPU where the file is mapped (xwrap.zig),
    xh: @import("../../experts/loading/mac/xshared.zig").Host = .{}, // or by the CPU, on the GPU's own buffers
    xs: if (hal.metal) ?*xgpu.XGpu else ?*anyopaque = null, // or part of them on the GPU, wherever they lie (xgpu.zig)
    xs_off: bool = false,
    ahead: prefetch.Slot = .{}, // routed experts read ahead into L3 (prefetch.zig)
    xpf: ?*@import("../../prompt_processing/experts/xpf.zig").XPf = null, // prefill's routed experts streamed to the GPU
    xpf_off: bool = false, // refused once: not asked again
    pfa: ?*@import("../../attention/sparse/pf_attn.zig").PfAttn = null, // prefill attention's K/V, kept while a prompt goes on
    pfs: ?*@import("../../attention/sparse/pf_sel.zig").PfSel = null, // prefill's index keys on the GPU, kept likewise
    gdn_on_dev: bool = false, // GDN state lives in VRAM for a whole prefill (gdnRun skips copies)
    kn: ?[3]hal.Func = null, // chunk GDN kernels, looked up once
    k128: ?hal.Func = null,
    krows: ?hal.Func = null, // k_gdn_conv_head_rowsn, likewise
    k_keep_layers: ?hal.Func = null, // k_gdn_keep_layers, likewise
    kc: ?[3]hal.Func = null, // chunkwise GDN: prep, state, out
    kc_st_120: bool = false, // k_gdn_state_tc120 (64 cols/block, dynamic smem)
    scr: Ptr = 0, // its scratch (W, U, L), grown on demand
    scr_cap: usize = 0,
    // prefill chunk buffers (grown on demand): projections in, head outputs out
    cap: usize = 0,
    c_raw: Ptr = 0,
    c_z: Ptr = 0,
    c_a: Ptr = 0,
    c_b: Ptr = 0,
    c_o: Ptr = 0,
    c_qkv: Ptr = 0,
    ad: ?*attn_dev.AttnDev = null, // made at the first step with gpu_attn
    ad_failed: bool = false,
    ad_cap: ?usize = null, // the mirror's AttnDev.own_cap
    ad_no_keys: bool = false, // an MTP head's mirror: no keys-only layers, no long grant (mtp.zig)
    want_streams: bool = false, // step leaves the final streams in st.streams
    chain_hid: bool = false, // fuse norms d.streams on the device in place of uploading hid
    hid_norm: Ptr = 0, // device copy of the hidden norm (chain_hid)
    k_rms_w: ?hal.Func = null, // k_rms_w, looked up at the first chained draft
    logits_dst: Ptr = 0, // where the next logits step writes its row (0: d.logits)
    bank: usize = 0, // graph banks of its steps (Gpu.stepBeginAt): bank, bank + 1
    vf: ?*@import("../../speculative_decoding/checking/verify_dev.zig").Verify = null, // speculative verify buffers, made on use
    vfw: ?*@import("../../speculative_decoding/checking/verify_dev.zig").Verify = null, // a long round's (verify_dev.runLong)
    long_round: bool = false, // the last round was one
    long_idle: u32 = 0, // short rounds since
    long_most: usize = std.math.maxInt(usize), // rows VRAM was refused past
    dfr: ?*Defer = null, // expert deferral (defer.zig), ZINC_DEFER
    greedy_rounds: bool = false, // rounds bring back each row's argmax, not the rows (session)
    k_argmax: ?[2]hal.Func = null,
    top_k: u32 = 0, // else this many best logits a row (round_dev.top); 0: the rows
    k_top: ?[2]hal.Func = null,
    greedy_step: bool = false, // stepFused argmaxes on the device, id only down (stepArgmax)
    step_id: u32 = 0, // that id
    conf_step: bool = false, // a greedy_step also leaves that id's probability in step_conf (Vulkan)
    step_conf: f32 = 0,
    am_conf: Ptr = 0, // k_topconf's: the id, then argmax_split parts of the softmax's sum
    k_topconf: hal.Func = null,
    am_part: Ptr = 0, // k_argmax stage one for one row: [argmax_split][2]
    am_ids: Ptr = 0, // k_argmax's id for one row (as f32 bits)
    k_mix_qn: ?hal.Func = null, // prefill_dev.pre's k_mix_qn (CUDA only), looked up on use
    k_inj_rms_q: ?hal.Func = null, // prefill_dev fused inject + group_rms_q (CUDA only)
    k_moe_inj_n: ?hal.Func = null, // prefill_dev fused add_sig + inject (CUDA only)
    kt: ?[3]hal.Func = null, // round GDN (gdn_tree.zig): conv, head, head for dk 128
    k_gdn_keep: ?hal.Func = null, // state-only GDN commit for dk 128, dv <= 128
    gdn_regs: bool = false, // gdnRun on the register kernel (a round's commit, as its pass)
    step_rows: bool = false, // gdnRun row by row on the step's kernel (Vulkan's chain rounds)
    qd: ?*@import("../../../model_files/quantization/fitting/qch_dev.zig").Dev = null, // the correction head (model.qch)
    xr: ?*xroute.XRoute = null, // routing and cache lookups on the GPU (xroute.zig)
    xr_off: bool = false, // refused once: not asked again
    xrr: ?*@import("../../experts/choosing/xround.zig").XRound = null, // the same for a round's rows (xround.zig)
    xrr_off: bool = false,
    pledev: []?PleDev = &.{}, // per layer, made at the first GPU PLE step
    ple_state: ?*State = null, // the state whose PLE rings live in pledev (host rings stale)
    ple_steps: u64 = 0, // PLE layers launched on the GPU (tests check the path ran)
    k_ple: ?hal.Func = null,
    k_ple_p: ?hal.Func = null, // device-pointer pos variant so CUDA graphs stay unbroken
    k_ple_pf: ?[3]hal.Func = null, // k_ple_norms_n, k_ple_conv_n, k_ple_ring_n
    k_ple_x: ?[3]hal.Func = null, // k_ple_norms_x, k_ple_conv_x, k_ple_ring_x (CUDA)
    ple_next0: [1]f32 = .{0}, // the ring position a round's k_ple_*_x read, on its way up
    k_gdn_conv2d: ?[2]hal.Func = null, // k_gdn_conv_n2d, k_gdn_hist_n
    k_inj_rms_q4: ?hal.Func = null,
    k_inj_rms_q4_120: ?hal.Func = null,
    k_embed_pf: ?[2]hal.Func = null, // k_embed_bf16_expand, k_embed_f32_expand
    k_ple_pf_off: bool = false,
    k_gdn_conv2d_off: bool = false,
    k_inj_rms_q4_off: bool = false,
    k_inj_rms_q4_120_off: bool = false,
    k_embed_pf_off: bool = false,
    gdn_conv2d_on: bool = true,
    ple_off: bool = false, // refused once: not asked again

    /// The GPU failed (sticky fault or a failed step): leave the device path for good.
    /// Frees the mirrors and round buffers' device memory without touching the dead
    /// context; Device state in VRAM is abandoned (callers rewind from snapshots).
    pub fn retire(d: *Dev) void {
        d.gpu.segAbort();
        d.gpu.graphs_on = false;
        d.ad_failed = true;
        if (d.ad) |a| {
            a.deinit();
            d.ad = null;
        }
        if (d.pfa) |x| {
            x.deinit();
            d.pfa = null;
        }
        if (d.pfs) |x| {
            x.deinit();
            d.pfs = null;
        }
        d.pf.free(d);
        d.dropScratch();
        if (d.xpf) |x| {
            x.release();
            d.xpf = null;
        }
        d.xpf_off = true;
    }

    pub const Kernels = struct { rms: hal.Func, rank: hal.Func, mix: hal.Func, inj_act: hal.Func, inject: hal.Func, inject_raw: hal.Func, conv: hal.Func, l2: hal.Func, head: hal.Func, head1: hal.Func, head1n: hal.Func, conv_head: hal.Func, rms_q: hal.Func, add_rms_q: hal.Func, rank_q: hal.Func, mix_q: hal.Func, silu_q: hal.Func, silu_mul: hal.Func, add_sig: hal.Func, moe_out: hal.Func };

    /// An MTP head's input: its normed embedding [H] and normed hidden streams [hc * H],
    /// fused on the GPU as fc_e(emb) + fc_h(each stream) instead of the token's embedding.
    /// hid_dev: the hidden streams are already in d.streams and are normed there (hid unused).
    pub const Fuse = struct { emb: []const f32, hid: []const f32, fc_e: Mat, fc_h: Mat, hid_dev: bool = false };

    // What a step needs on the card, made at the start and given back at the end (devstep/start_and_end.zig)
    pub const init = start_and_end.init;
    pub const kernels = start_and_end.kernels;
    pub const deinit = start_and_end.deinit;
    pub const gdnScratch = start_and_end.gdnScratch;
    pub const scratchLen = start_and_end.scratchLen;
    pub const dropScratch = start_and_end.dropScratch;
    pub const dropXpf = start_and_end.dropXpf;

    // The engram table's part of a step (devstep/engram.zig)
    pub const push = engram.push;
    pub const pull = engram.pull;
    pub const pleIs = engram.pleIs;
    pub const plePull = engram.plePull;
    pub const plePullLayer = engram.plePullLayer;
    pub const plePushLayer = engram.plePushLayer;
    pub const pleInvalidate = engram.pleInvalidate;
    pub const pleLayer = engram.pleLayer;
    pub const pleClaim = engram.pleClaim;
    const pleHost = engram.pleHost;
    pub const pleStep = engram.pleStep;

    // Linear attention (GDN) in a step (devstep/linear_attention.zig)
    pub const freeChunk = linear_attention_zig.freeChunk;
    pub const gdnChunk = linear_attention_zig.gdnChunk;
    pub const ensureChunk = linear_attention_zig.ensureChunk;
    pub const gdnRun = linear_attention_zig.gdnRun;
    pub const gdnKeep = linear_attention_zig.gdnKeep;
    pub const gdnLayer = linear_attention_zig.gdnLayer;
    pub const gdnCore = linear_attention_zig.gdnCore;

    // The residual streams between the layers (devstep/streams.zig)
    pub const attnFor = streams_zig.attnFor;
    pub const off = streams_zig.off;
    pub const grid = streams_zig.grid;
    pub const warps64 = streams_zig.warps64;
    pub const pre = streams_zig.pre;
    pub const normStreams = streams_zig.normStreams;
    pub const addInto = streams_zig.addInto;
    pub const xrFor = streams_zig.xrFor;
    pub const unified = streams_zig.unified;
    pub const copyIn = streams_zig.copyIn;
    pub const sharedIn = streams_zig.sharedIn;
    pub const sharedOut = streams_zig.sharedOut;
    pub const shared = streams_zig.shared;
    pub const streamsOut = streams_zig.streamsOut;
    pub const fill = streams_zig.fill;

    // A whole step as one piece of work for the card (devstep/fused.zig)
    pub const step = fused_zig.step;
    pub const stepArgmax = fused_zig.stepArgmax;
    pub const stepFused = fused_zig.stepFused;
};

/// x's int8 copy for the cached experts: R x for rotated ones, else rounded as the CPU does.
pub fn expertIn(xc: *xcache.XCache, m: anytype, x: Ptr) ![2]Ptr {
    if (m.bp.?.rot) |r| {
        try xc.rot.?.x(x, r.gu_seed);
        xc.rot_seed = r.dn_seed;
        return .{ xc.rot.?.xq, xc.rot.?.xs };
    }
    return xc.quantIn(x);
}

/// The MoE block's three independent chains overlapped: the shared expert
/// on side 0, the experts' input on side 1, the routing on the base, joined before the
/// routed experts read them. False: no side stream or event, nothing launched (serial).
pub fn forkMoe(d: *Dev, c: anytype, m: anytype, xc: *xcache.XCache, scale_done: bool, rin: *[2]Ptr) !bool {
    const gpu = d.gpu;
    gpu.fork(0) catch return false;
    try d.shared(c, m, scale_done);
    gpu.unfork();
    // no second side stream: the experts' input goes on the base, beside side 0 (still joined below)
    const second = if (gpu.fork(1)) true else |_| false;
    rin.* = try expertIn(xc, m, d.xl);
    if (second) gpu.unfork();
    xc.setLayer(m.bp.?);
    try xc.route(Dev.off(d.xl, @intCast(c.hidden_size)), c.num_experts, c.top_k, c.norm_topk_prob);
    try gpu.join();
    return true;
}

/// n floats of page-locked host memory (ordinary memory if that fails).
pub fn hostBuf(gpa: std.mem.Allocator, ring: *hal.HostRing, n: usize) ![]f32 {
    if (hal.Backend.allocHostRing(n * 4)) |r| {
        ring.* = r;
        const p: [*]f32 = @ptrCast(@alignCast(r.host_ptr.?));
        return p[0..n];
    } else |_| return gpa.alloc(f32, n);
}

/// The VRAM expert cache for bitplane experts: the startup plan's size (placement.zig), else
/// The VRAM expert cache for bitplane experts: the startup plan's size (placement.zig), else
/// what VRAM is left keeping 700 MB, at most 3 GB (ZINC_XCACHE_MB sets it; 0 turns it off).
/// The operator's keep comes off free VRAM, and its cap bounds layers and slots together.
/// Its size decides which experts run on the GPU, not the logits (xexact.cuh replays the
/// CPU's kernels); the default is whole 256 MB steps and min_slots a layer (placement's
/// measurement), and it is printed. The adaptive runtime (xadapt) may later grow 1-7
/// slots; the built cache never does on its own. `zn bench xcache` should price 1-7
/// slots on the real model before any of this becomes a default.
pub fn makeCache(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model) !?*xcache.XCache {
    if (hal.metal) return null; // one memory: nothing to copy (xwrap.zig)
    if (model.layers.len == 0 or model.layers[0].moe.bp == null or !gpu.act8) return null;
    const c = &model.cfg;
    const per = xcache.XCache.planBytes(c.hidden_size, c.moe_inter, model) * c.num_experts;
    const cap = placement.cacheMax() orelse std.math.maxInt(u64);
    var nres = @min(residentLayers(gpu, model), cap / per);
    const room = ((cap - nres * per) / xcache.slab_bytes * xcache.slab_bytes) >> 20; // MB the slots may take, whole slabs
    var mb: u64 = @min(room, if (libc.getenv("ZINC_XCACHE_MB")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch 0 else if (placement.current) |p| planned(p, gpu, model, nres, per) else blk: {
        const free = gpu.freeVram() -| placement.keepBytes();
        const keep: u64 = 700 << 20;
        break :blk if (free > keep) @min((free - keep) >> 20, 3072, room) / 256 * 256 else 0;
    });
    if (mb == 0 and nres == 0 and !xcache.keep_empty) return null;
    const one = @import("../../experts/vram_cache/one_piece.zig");
    var whole: one.Fit = .{ .mb = mb, .nres = nres };
    var refused = false; // (by the driver, for its size: once more with what it states)
    const made = while (true) {
        const f = one.fit(whole.mb, whole.nres, one.most(refused), per, model.layers.len);
        mb = f.mb;
        nres = f.nres;
        var o = xcache.envOpts();
        o.res_layers = nres;
        o.bits = bpx.widest(model);
        break xcache.XCache.init(gpa, gpu, model.layers.len, c.num_experts, c.hidden_size, c.moe_inter, mb << 20, c.top_k, o) catch |e| {
            if (!refused and mb << 20 > one.most(true)) {
                refused = true;
                continue;
            }
            // Vulkan's cache is one piece, and the card may have less than it said
            if (hal.vulkan() and mb > 0) if (one.less(mb) orelse if (nres > 0) @as(u64, 0) else null) |smaller| {
                whole = .{ .mb = smaller, .nres = nres };
                continue;
            };
            std.debug.print("expert cache: {d} MB failed ({s}); none\n", .{ mb, @errorName(e) });
            return null;
        };
    };
    const x = made orelse return null;
    errdefer x.deinit();
    x.background = x.s.o.policy == .lfu and hal.api == .cuda and !hal.metal;
    if (model.layers[0].moe.bp.?.rot != null) {
        x.rot = try @import("../../experts/vram_cache/xrot.zig").XRot.init(gpa, gpu, c.hidden_size, c.moe_inter) orelse {
            x.deinit();
            return null;
        };
    }
    x.takeModel(model.layers) catch |e| {
        std.debug.print("expert cache: no kernels for this file's formats ({s}); none\n", .{@errorName(e)});
        x.deinit();
        return null;
    };
    var left: usize = 0;
    for (model.layers) |*l| left += @intFromBool(l.moe.bp != null and !bpx.cacheable(l.moe.bp.?));
    if (left > 0) std.debug.print("expert cache: {d} of {d} layers mix formats no kernels here run together; their experts run on the CPU\n", .{ left, model.layers.len });
    if (gpa.alloc(?bpx.Layer, model.layers.len)) |bps| {
        defer gpa.free(bps);
        for (bps, model.layers) |*b, *l| b.* = l.moe.bp;
        x.registerExperts(bps);
    } else |_| {}
    for (model.layers[0..nres], 0..) |*l, li| {
        if (!bpx.cacheable(l.moe.bp.?)) continue; // the cache takes up to 4-bit formats
        x.makeResident(li, l.moe.bp.?, .experts) catch |e| {
            std.debug.print("expert cache: layer {d} not resident ({s})\n", .{ li, @errorName(e) });
            break;
        };
    }
    if (!@import("builtin").is_test) std.debug.print("expert cache: {d} MB, {d} slots a layer; {d} layers' experts resident\n", .{ mb, if (x.two != null) x.slotsALayer() else x.quota, nres });
    if (gpa.alloc(?bpx.Layer, model.layers.len)) |bps| {
        defer gpa.free(bps);
        for (bps, model.layers) |*b, *l| b.* = l.moe.bp;
        @import("../../experts/vram_cache/xfreq.zig").load(x, bps);
    } else |_| {}
    return x;
}

/// The plan's cache, shrunk if VRAM is short now of the mirror's and MTP head's room
/// still to come (the desktop may have grown since). Pure arithmetic on (plan, free,
/// nres, per, slot) so tests can check plan-vs-built agreement without a GPU.
pub fn plannedMb(p: placement.Plan, free: u64, nres: usize, per: u64, slot: u64, layers: usize) u64 {
    const keep = placement.headroom + p.keep + p.attn_bytes + placement.mtp_pending + nres * per;
    const mb = @min(p.xcache_mb, (free -| keep) >> 20) / 256 * 256;
    if (nres >= layers) return 0;
    return if ((mb << 20) / slot / (layers - nres) >= placement.min_slots) mb else 0;
}

fn planned(p: placement.Plan, gpu: *Gpu, model: *const Model, nres: usize, per: u64) u64 {
    const slot = xcache.XCache.planBytes(model.cfg.hidden_size, model.cfg.moe_inter, model);
    return plannedMb(p, gpu.freeVram(), nres, per, slot, model.layers.len);
}

/// Layers whose experts all go to VRAM (ZINC_XRES_LAYERS, else the plan's), as many as
/// fit now beside the room still to come; they come before the cache's slots.
fn residentLayers(gpu: *Gpu, model: *const Model) usize {
    const want: usize = if (libc.getenv("ZINC_XRES_LAYERS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0 else if (placement.current) |p| p.xres_layers else 0;
    if (want == 0) return 0;
    const c = &model.cfg;
    const keep = placement.headroom + placement.keepBytes() + placement.mtp_pending + (if (placement.current) |p| p.attn_bytes else 0);
    const room = gpu.freeVram() -| keep;
    const bits = bpx.widest(model);
    var n: usize = 0;
    var sum: u64 = 0;
    for (model.layers[0..@min(want, model.layers.len)]) |*l| {
        sum += if (l.moe.bp) |bp| xcache.XCache.residentBytes(c.hidden_size, c.moe_inter, bits, bp) else 0;
        if (sum > room) break;
        n += 1;
    }
    return n;
}

/// Whether every per-token weight is in VRAM (the device step needs all of them).
pub fn allResident(gpu: *const Gpu, model: *const Model) bool {
    if (gpu.find(model.lm_head) == null) return false;
    // (the MTP head's mixer comes after the trunk in offload.collect: the upload can stop short of it)
    const mx = &model.mixer;
    if (gpu.find(mx.down) == null or gpu.find(mx.up) == null) return false;
    if (mx.inject) |m| if (gpu.find(m) == null) return false;
    for (model.layers) |*l| {
        if (gpu.find(l.moe.router) == null or gpu.find(l.moe.sh_down) == null or gpu.find(l.attn_hc.down) == null) return false;
        if (l.gdn) |g| if (gpu.find(g.qkv) == null or gpu.find(g.out) == null) return false;
    }
    return true;
}

const State_module = @import("../../models/qwen4/state.zig");

test {
    _ = @import("devstep_test.zig");
}
