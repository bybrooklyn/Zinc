//! What a step needs on the card, made at the start and given back at the end.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
const hal = @import("../../../hardware/hal.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
pub const Model = @import("../../../models/qwen4/model.zig").Model;
pub const moe = @import("../../../experts/choosing/moe.zig");
pub const Defer = @import("../../../experts/choosing/defer.zig").Defer;
const xroute = @import("../../../experts/choosing/xroute.zig");
pub const XWrap = @import("../../../experts/loading/mac/xwrap.zig").XWrap;
const attn_dev = @import("../../../attention/sparse/attn_dev.zig");
const devstep = @import("../devstep.zig");
const Ptr = devstep.Ptr;
const GdnDev = devstep.GdnDev;
const PleDev = devstep.PleDev;
pub const Dev = devstep.Dev;
const hostBuf = devstep.hostBuf;
const makeCache = devstep.makeCache;
const Kernels = Dev.Kernels;
pub const off = Dev.off;

/// Needs every per-token weight resident (offload.upload with nothing skipped).
pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model) !*Dev {
    const c = &model.cfg;
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const vd = c.num_v_heads * c.v_head_dim;
    const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
    if (gpu.find(model.lm_head) == null) return error.NotResident;
    const d = try gpa.create(Dev);
    d.* = .{}; // every field's default: nothing holds garbage from here on
    d.gpa = gpa;
    d.gpu = gpu;
    d.owned = .empty;
    d.cap = 0; // (d.* = undefined above drops the field defaults)
    d.qd = null;
    for ([_]*Ptr{ &d.c_raw, &d.c_z, &d.c_a, &d.c_b, &d.c_o, &d.c_qkv }) |p| p.* = 0;
    d.pf = .{};
    d.xc = null;
    d.ahead = .{};
    d.xpf = null;
    d.xpf_off = false;
    d.pfa = null;
    d.gdn_on_dev = false;
    d.kn = null;
    d.k128 = null;
    d.krows = null;
    d.kc = null;
    d.kt = null;
    d.gdn_regs = false;
    d.scr = 0;
    d.scr_cap = 0;
    d.ad = null;
    d.ad_failed = false;
    d.want_streams = false;
    d.bank = 0;
    d.vf = null;
    d.vfw = null;
    d.long_round = false;
    d.long_idle = 0;
    d.long_most = std.math.maxInt(usize);
    d.dfr = null;
    d.greedy_rounds = false;
    d.k_argmax = null;
    d.top_k = 0;
    d.k_top = null;
    d.xr = null;
    d.xr_off = false;
    d.xrr = null;
    d.xrr_off = false;
    // everything deinit reads, empty until made (deinit also destroys d)
    d.attn_norm = &.{};
    d.mlp_norm = &.{};
    d.gdn = &.{};
    d.host_xl = &.{};
    d.host_y = &.{};
    d.pinned = .{ .{}, .{}, .{} };
    d.gdn_conv2d_on = debug_env.gdnConv2d();
    errdefer d.deinit();
    const A = struct {
        fn f(dv: *Dev, n: usize) !Ptr {
            const p = try dv.gpu.allocFor(.step, n);
            errdefer dv.gpu.freeDev(p);
            try dv.owned.append(dv.gpa, p);
            return p;
        }
        fn up(dv: *Dev, v: []const f32) !Ptr {
            const p = try f(dv, v.len);
            try dv.gpu.put(p, v);
            return p;
        }
    };
    d.streams = try A.f(d, H4);
    d.xl = try A.f(d, H + c.num_experts + 1);
    d.y = try A.f(d, H);
    d.normed = try A.f(d, H4);
    // outputs of matrices uploaded together sit back to back (Gpu.mvDevMany)
    d.rank = try A.f(d, c.hc_lowrank + c.hc_count);
    d.inj = off(d.rank, c.hc_lowrank);
    d.gate = try A.f(d, H4);
    d.raw = try A.f(d, cd + vd + 2 * c.num_v_heads);
    d.z = off(d.raw, cd);
    d.ga = off(d.raw, cd + vd);
    d.gb = off(d.ga, c.num_v_heads);
    d.qkv = try A.f(d, cd);
    d.o = try A.f(d, vd);
    d.sg = try A.f(d, 2 * c.shared_inter);
    d.su = off(d.sg, c.shared_inter);
    d.scale = off(d.xl, H + c.num_experts);
    d.shy = try A.f(d, H);
    d.logits = try A.f(d, c.vocab_size);
    d.am_part = try A.f(d, 2 * @import("../../../speculative_decoding/checking/round_dev.zig").argmax_split); // k_argmax stage one, one row
    d.am_ids = try A.f(d, 1); // its chosen id (f32 bits)
    d.am_conf = try A.f(d, 1 + @import("../../../speculative_decoding/checking/round_dev.zig").argmax_split);
    const q_dim = c.num_heads * c.head_dim;
    const kv_dim = c.num_kv_heads * c.head_dim;
    const idn = (c.idx_heads + 1) * c.idx_head_dim;
    d.proj = try A.f(d, 2 * q_dim + 2 * kv_dim + idn);
    d.aout = try A.f(d, q_dim);
    const L = model.layers.len;
    d.attn_norm = try gpa.alloc(Ptr, L);
    d.mlp_norm = try gpa.alloc(Ptr, L);
    d.gdn = try gpa.alloc(?GdnDev, L);
    d.pledev = try gpa.alloc(?PleDev, L);
    for (d.pledev) |*x| x.* = null;
    for (model.layers, 0..) |*l, li| {
        d.attn_norm[li] = try A.up(d, l.attn_hc.norm1p);
        d.mlp_norm[li] = try A.up(d, l.mlp_hc.norm1p);
        d.gdn[li] = null;
        if (l.gdn) |g| d.gdn[li] = .{
            .s = try A.f(d, c.num_v_heads * c.k_head_dim * c.v_head_dim),
            .hist = try A.f(d, (c.conv_kernel - 1) * cd),
            .conv = try A.up(d, g.conv),
            .a_exp = try A.up(d, g.a_exp),
            .dt_bias = try A.up(d, g.dt_bias),
            .norm = try A.up(d, g.norm),
        };
    }
    d.mixer_norm = try A.up(d, model.mixer.norm1p);
    // page-locked, so the copies each token are direct, not staged through the driver
    d.host_xl = try hostBuf(gpa, &d.pinned[0], @max(H + c.num_experts, 2 * q_dim + 2 * kv_dim + idn));
    d.host_y = try hostBuf(gpa, &d.pinned[1], H);
    d.resident_buf = try gpa.alloc(bool, c.num_experts); // freed with pinned in deinit
    // host_ple (pinned[2]) is made at the first GPU PLE step: with the PLE core on the
    // CPU it would only take a handoff slot from batch_pp's rings (handoff.zig has 6).
    for (d.pinned[0..2]) |r| gpu.hand.map(r);
    // one graph per run of launches between copies (ZINC_NO_GRAPHS=1: plain launches)
    devstep.old_head = debug_env.oldGdnHead();
    devstep.serial_shared = debug_env.serialShared();
    // on by default (ZINC_GPU_ATTN=0: the CPU core); tests set gpu_attn themselves
    if (libc.getenv("ZINC_GPU_ATTN")) |v| {
        devstep.gpu_attn = !std.mem.eql(u8, std.mem.span(v), "0");
    } else if (!@import("builtin").is_test) devstep.gpu_attn = true;
    // ZINC_KV_VRAM_ONLY=1: refuse or stop instead of the CPU attention core
    if (!@import("builtin").is_test) {
        attn_dev.vramOnlyFromEnv();
        attn_dev.farFromEnv();
    }
    if (attn_dev.vram_only and !devstep.gpu_attn) std.debug.print("zn: ZINC_KV_VRAM_ONLY is set but ZINC_GPU_ATTN=0 keeps attention on the CPU: every request will be refused\n", .{});
    // the PLE core on the GPU (ZINC_PLE_GPU=1)
    if (libc.getenv("ZINC_PLE_GPU")) |v| devstep.ple_gpu = !std.mem.eql(u8, std.mem.span(v), "0");
    gpu.graphs_on = hal.Backend.graphsAvailable() and !debug_env.noGraphs();
    // int8 activations into the int8 matvecs (ZINC_GPU_ACT8=0: float activations)
    gpu.act8 = if (libc.getenv("ZINC_GPU_ACT8")) |v| !std.mem.eql(u8, std.mem.span(v), "0") else true;
    devstep.no_fuse = debug_env.noFuse();
    // the MoE block's independent chains on side streams (CUDA's streams and graphs)
    gpu.fork_on = !hal.metal and !hal.vulkan() and !hal.hip;
    devstep.rms2048 = blk: {
        const v = libc.getenv("ZINC_RMS2048") orelse break :blk false;
        break :blk !std.mem.eql(u8, std.mem.span(v), "0");
    };
    // its shape-specialized kernels; a q6 trunk keeps the descriptor gpu_opt.setup picked
    // (this decoder, e.g. MTP's one layer, need not match one, but q6 always needs its widths)
    if (@import("../../../models/qwen4/descr.zig").match(c)) |m| {
        gpu.spec.model = m;
    } else if (!@import("../../../hardware/gpu_prec.zig").trunk_q6 and !@import("../../../hardware/gpu_prec.zig").trunk_q4 and c.numLayers() != 1) {
        // a second device step on this GPU (the MTP head: one layer, no descriptor's pattern)
        // keeps the main model's, or its rounds and steps would fall back to the generic matvecs
        gpu.spec.model = null;
    }
    if (!@import("builtin").is_test) std.debug.print("kernels: {s}\n", .{if (gpu.spec.model) |m| m.name else "generic"});
    if (debug_env.cpuRoute()) devstep.cpu_route = true;
    if (libc.getenv("ZINC_XROUTE")) |v| {
        xroute.on = v[0] != '0';
        xroute.pipe = v[0] != '1';
    }
    // the cached layers' misses on the GPU too, nothing of them back to the host
    if (std.c.getenv("ZINC_GPU_LOOP")) |v| xroute.loop = v[0] != '0';
    d.xc = try makeCache(gpa, gpu, model);
    if (hal.metal) d.xw = XWrap.make(gpa, gpu, model);
    @import("../../../hardware/gpu.zig").noteVram(.cache);
    d.dfr = try Defer.fromEnv(gpa);
    d.k = try kernels(gpu);
    d.cnt = try A.up(d, &@as([64]f32, @splat(0))); // zero bits: zero counts (64 key heads at most)
    if (!hal.metal and c.hidden_size >= 64) try gpu.ensureHcumCnt(c.hidden_size / 64);
    if (model.qch) |*q| {
        const qd = try gpa.create(@import("../../../../model_files/quantization/fitting/qch_dev.zig").Dev);
        errdefer gpa.destroy(qd);
        qd.* = try .init(gpu, q, 256);
        d.qd = qd;
    }
    return d;
}

pub fn kernels(gpu: *Gpu) !Kernels {
    var k: Kernels = undefined;
    inline for (.{
        .{ "rms", "k_group_rms" },      .{ "rank", "k_rank_act" },          .{ "mix", "k_mix" },
        .{ "inj_act", "k_inject_act" }, .{ "inject_raw", "k_inject_raw" },  .{ "inject", "k_inject" },
        .{ "conv", "k_gdn_conv" },      .{ "l2", "k_l2norm" },              .{ "head", "k_gdn_head" },
        .{ "head1", "k_gdn_head1" },    .{ "head1n", "k_gdn_head1n" },      .{ "conv_head", "k_gdn_conv_head1n" },
        .{ "rms_q", "k_group_rms_q" },  .{ "add_rms_q", "k_add_rms_q" },    .{ "moe_out", "k_moe_out" },
        .{ "rank_q", "k_rank_act_q" },  .{ "mix_q", "k_mix_q" },            .{ "silu_q", "k_silu_mul_q" },
        .{ "silu_mul", "k_silu_mul" },  .{ "add_sig", "k_add_scaled_sig" },
    }) |e| @field(k, e[0]) = try gpu.func(e[1]);
    return k;
}

pub fn deinit(d: *Dev) void {
    d.ahead.deinit(); // its threads stop before the expert cache (slot_of) and anything else is freed
    if (d.qd) |q| {
        q.deinit(d.gpu);
        d.gpa.destroy(q);
    }
    if (d.dfr) |f| f.deinit(d); // its threads stop before anything is freed
    if (d.xpf) |x| x.deinit();
    if (d.xc) |x| {
        if (x.uses > 0) std.debug.print("expert cache: {d} slots a layer, {d:.1}% of routed experts served from VRAM ({d:.1}% of cached layers' lookups), {d} fills\n", .{ if (x.two != null) x.slotsALayer() else x.quota, 100 * x.hitRate(), 100 * @as(f64, @floatFromInt(x.s.hits)) / @as(f64, @floatFromInt(@max(1, x.s.lookups))), x.s.fills });
        if (moe.routeBiasEps() > 0) std.debug.print("route bias eps {d}: {d} swaps (CPU route {d}, GPU route {d})\n", .{ moe.routeBiasEps(), d.bias_swaps + (if (d.xr) |r| r.swaps else 0), d.bias_swaps, if (d.xr) |r| r.swaps else 0 });
        @import("../../../experts/vram_cache/xfreq.zig").save(x);
        x.deinit();
    }
    if (d.xw) |x| x.deinit();
    if (hal.metal) if (d.xs) |x| x.deinit();
    d.xh.deinit();
    if (d.pfa) |x| x.deinit();
    if (d.pfs) |x| x.deinit();
    if (d.ad) |a| a.deinit();
    if (d.vf) |v| v.deinit(d);
    if (d.vfw) |v| v.deinit(d);
    if (d.xr) |r| r.deinit(d.gpu);
    if (d.xrr) |r| r.deinit(d.gpu);
    // int8 slots are found by buffer address: none may outlive the buffers freed here
    d.gpu.dropSlots();
    d.pf.free(d);
    d.freeChunk();
    if (d.scr != 0) d.gpu.freeDev(d.scr);
    for (d.owned.items) |p| d.gpu.freeDev(p);
    d.owned.deinit(d.gpa);
    d.gpa.free(d.attn_norm);
    d.gpa.free(d.mlp_norm);
    d.gpa.free(d.gdn);
    d.gpa.free(d.pledev); // (its buffers are in owned, freed above)
    if (d.resident_buf.len != 0) d.gpa.free(d.resident_buf);
    for ([_][]f32{ d.host_xl, d.host_y, d.host_ple }, &d.pinned) |b, *r| {
        d.gpu.hand.unmap(r.*);
        if (r.host_ptr != null) hal.Backend.freeHostRing(r) else d.gpa.free(b);
    }
    d.gpa.destroy(d);
}

/// The chunkwise GDN core's scratch for n tokens of nv heads (prefill makes it before its
/// first chunk, so it never fails halfway through one).
pub fn gdnScratch(d: *Dev, nv: usize, n: usize) !void {
    const need = scratchLen(nv, n);
    if (need <= d.scr_cap) return;
    try d.gpu.segEnd(); // allocF32 syncs the stream: not inside a graph capture
    const p = d.gpu.allocFor(.scratch, need) catch |e| {
        hal.noteGrowFail("devstep.gdnScratch", need * 4, e);
        // alloc-before-free, as in Gpu.reserve: a refused grow keeps the old
        // scratch usable at the old cap - the caller halves the chunk or
        // falls back, and a later smaller request still runs on the GPU.
        return e;
    };
    d.dropScratch();
    d.scr = p;
    d.scr_cap = need;
}

/// Floats of that scratch.
pub fn scratchLen(nv: usize, n: usize) usize {
    return nv * ((n + 63) / 64) * 64 * (2 * 128 + 1);
}

/// Free that scratch (a raised prefill's: the next long chunk makes it again).
pub fn dropScratch(d: *Dev) void {
    if (d.scr != 0) d.gpu.freeDev(d.scr);
    d.scr = 0;
    d.scr_cap = 0;
}

/// GDN state host -> GPU (after a prefill on the CPU). The attention mirror is rebuilt
/// from the host at the next step; the host KV is kept current, so pull leaves it be.
/// Between requests: the prefill streamer goes (its VRAM ring and its page-lock of the
/// experts), and the cache's lock of them; the next long prefill makes both again
/// (Idle.release, before the experts move).
pub fn dropXpf(d: *Dev) void {
    if (d.xpf) |x| x.deinit();
    d.xpf = null;
    if (d.xc) |x| x.unregisterExperts();
    if (d.xw) |x| x.release();
    if (hal.metal) if (d.xs) |x| x.release();
}
