//! The GPU trunk's kernel layer: loads the kernels, keeps matrices in device memory, and
//! launches the matvec and GEMM work. The device calls go through engine/hardware/hal.zig.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const hal = @import("hal.zig");
pub const B = hal.Backend;
pub const mem = @import("../memory_planner/mem.zig");
pub const Mat = @import("cpu/mat.zig").Mat;
const diag = @import("diag.zig");
const tcache = @import("trunk_cache.zig");
const trunk_wrap = @import("apple/trunk_wrap.zig");
pub const spec = @import("nvidia/mv_spec.zig");
const ktune = @import("nvidia/ktune.zig");
pub const pin = @import("nvidia/ptx_pin.zig");

/// The kernels: PTX, or MSL on Apple GPUs (the same names and parameters).
pub const ptx: [:0]const u8 = if (hal.metal) @import("apple/metal.zig").source else @embedFile("nvidia/kernels/matvec.ptx");
/// The same kernels for compute 6.x and older drivers (PTX ISA 6.4), without tensor cores.
pub const ptx61: [:0]const u8 = @embedFile("nvidia/kernels/matvec_sm61.ptx");
/// Compute 8.0+ kernels (int8 mma m16n8k32), loaded beside ptx on such cards.
pub const ptx80: [:0]const u8 = if (hal.metal) "" else @embedFile("nvidia/kernels/matvec_sm80.ptx");
/// Compute 12.0+ kernels (Blackwell 256-bit streaming, wider dynamic-smem TC/GDN/expert tiles).
pub const ptx120: [:0]const u8 = if (hal.metal) "" else @embedFile("nvidia/kernels/matvec_sm120.ptx");
/// ZINC_HIP=1: the same kernels as CUDA-dialect source for hipRTC (docs/37), no PTX.
pub const hip_src: [:0]const u8 = @embedFile("nvidia/kernels/matvec.cu");
pub const hip_headers = [_]hal.Header{
    .{ .name = "zinc_hip_compat.h", .text = @embedFile("amd/compat.h") },
    .{ .name = "mv_spec.cuh", .text = @embedFile("nvidia/kernels/mv_spec.cuh") },
    .{ .name = "mv_spec_instances.inc", .text = @embedFile("nvidia/kernels/mv_spec_instances.inc") },
    .{ .name = "mm_skinny.cuh", .text = @embedFile("nvidia/kernels/mm_skinny.cuh") },
    .{ .name = "gdn_tree.cuh", .text = @embedFile("nvidia/kernels/gdn_tree.cuh") },
    .{ .name = "xexact.cuh", .text = @embedFile("nvidia/kernels/xexact.cuh") },
    .{ .name = "tcq4.cuh", .text = tcq4_hip },
    .{ .name = "dspine2.cuh", .text = "// DSpine2 drafts on CUDA only (dspine2.zig)\n" },
};
/// tcq4.cuh for AMD: prmt.b32 is NVIDIA's, so its byte picks are written out (a selector's bit 3: the byte's sign).
const tcq4_hip = blk: {
    @setEvalBranchQuota(1_000_000);
    const text = @embedFile("nvidia/kernels/tcq4.cuh");
    const nv = "    asm(\"prmt.b32 %0, %1, %2, %3;\" : \"=r\"(r) : \"r\"(a), \"r\"(b), \"r\"(sel));\n";
    const at = std.mem.indexOf(u8, text, nv) orelse @compileError("tcq4.cuh: its prmt has changed, and so must AMD's");
    break :blk text[0..at] ++
        "    unsigned long long v = ((unsigned long long)b << 32) | a;\n    r = 0;\n" ++
        "    for (int i = 0; i < 4; i++) {\n" ++
        "        unsigned n = (sel >> (4 * i)) & 15u, c = (unsigned)(v >> (8 * (n & 7u))) & 255u;\n" ++
        "        r |= ((n & 8u) ? ((c & 128u) ? 255u : 0u) : c) << (8 * i);\n    }\n" ++
        text[at + nv.len ..];
};
/// Below this many rows, a block per row keeps the card busy; above, a warp per row.
pub const warp_rows_min = if (hal.metal) 0 else 1024; // (on Metal always: a prompt adds a row up in this order)
pub fn envIs(name: [*:0]const u8, val: []const u8) bool {
    return if (std.c.getenv(name)) |v| std.mem.eql(u8, std.mem.span(v), val) else false;
}
/// ZINC_NO_GROUP=1: matrices uploaded together still run one launch each (A/B).
pub var group_off = false;
/// ZINC_NO_GEMM=1: the old batched int8 kernel (float activations) for prefill (A/B).
pub var gemm_off = false;
/// ZINC_NO_TC=1: prefill GEMMs of 64+ tokens on dp4a (mm_q8q8), not the tensor cores.
pub var tc_off = false;
pub var tc_calls: usize = 0; // tests check the path ran
pub var tc80_calls: usize = 0;
pub var bf80_calls: usize = 0; // bf16 weights on the tensor cores (mm_bf16_tc80)
/// ZINC_BF16_TC=0: bf16 GEMMs on mm_bf16 (F32 activations, CUDA cores), not the tensor cores.
pub var bf_tc_off = false;
/// Prefill's GEMMs on Vulkan's f16 cooperative matrices (gemmf.comp), f32 sums over the row: ZINC_VK_F16_GEMM=1.
/// Off by default: each operand rounds once to f16, so they are not mm_q8q8's floats.
pub var tcf_off = true;
pub var tcf_calls: usize = 0;
/// A Mac's int8 multiplies of 32 tokens or more on simdgroup matrices (gemm.metal): ZINC_METAL_GEMM=1. Off by
/// default: both sides round to half, so they are not mm_q8's floats, and what that costs is not measured.
pub var mtl_gemm = false;
pub var mtl_gemm_calls: usize = 0;
/// ZINC_MM_Q6TC=0: disable direct q6g x q8 TC GEMM (A/B).
pub var q6tc_off = false;
/// ZINC_MM_Q6TC=1: the direct q6 GEMM of sm_80..sm_90 too. Off there: 2.4x the time of k_q6_unpack
/// and the int8 GEMM (RTX 3070 Ti, 2048 tokens, GDN layer: 8.2 ms against 3.7; its warps each
/// unpack the weights they read). The unpack path is as fast as q4's.
pub var q6tc_80 = false;
/// The smallest row chunk the q6/q4 unpack path shrinks to when its scratch does not fit.
pub const q6_min_chunk: usize = 64;
/// Tests: the scratch (q6w + q6y) fits only up to this many bytes.
pub var test_q6_room: usize = std.math.maxInt(usize);
/// Fused prefill hyper-up mix TC kernel: opt-in ZINC_HC_PF=1 (default off, same reason:
/// its reduction order differs from mmDev+k_mix_qn, so default prefill logits stay put).
pub var hcpf_off = true;
/// Up to this many rows of X run the skinny kernels (rounds); ZINC_NO_SKINNY=1: the
/// batched ones (A/B).
pub const skinny_max = 16;
pub var skinny_off = false;
/// Most bytes of int8 rows a q6 weight is unpacked into at a time (mmQ6): larger matrices
/// (the lm_head) are unpacked and multiplied in row chunks. Tests lower it.
pub var q6_chunk_cap: usize = 64 << 20;

/// ZINC_VRAM_LOG=1: sample free VRAM at the phases that can peak and print each phase's
/// least at shutdown with the plan's free figure (what the headroom is measured against).
pub var vram_log = false;
pub const VramAt = enum { trunk, cache, mirror, prefill, finish, decode };
var vram_low = std.EnumArray(VramAt, u64).initFill(std.math.maxInt(u64));
var vram_total: u64 = 0;

/// Record free VRAM now if logging (a no-op otherwise).
pub fn noteVram(at: VramAt) void {
    if (!vram_log) return;
    const m = B.memInfo() orelse return;
    vram_total = m.total;
    vram_low.set(at, @min(vram_low.get(at), m.free));
}

fn printVram() void {
    if (!vram_log) return;
    var low: u64 = std.math.maxInt(u64);
    std.debug.print("zn: VRAM least free (MiB of {d}):", .{vram_total >> 20});
    var it = vram_low.iterator();
    while (it.next()) |e| if (e.value.* != std.math.maxInt(u64)) {
        std.debug.print(" {t} {d}", .{ e.key, e.value.* >> 20 });
        low = @min(low, e.value.*);
    };
    const pl = @import("../memory_planner/placement.zig");
    const planned: u64 = if (pl.current) |p| (p.vram orelse 0) else 0;
    std.debug.print("; planned on {d} free, headroom {d}; low {d}\n", .{ planned >> 20, pl.headroom >> 20, low >> 20 });
}

/// Weights copied to VRAM, and one-token matvecs over them.
pub const prof = @import("gpu_prof.zig");
pub const handoff = @import("../text_generation/one_step/handoff.zig");
const kernel_files = @import("gpu/kernel_files.zig");
const autotune = @import("gpu/autotune.zig");
const weights_zig = @import("gpu/weights.zig");
const multiply = @import("gpu/multiply.zig");
const memory = @import("gpu/memory.zig");
const steps = @import("gpu/steps.zig");
const batch_multiply = @import("gpu/batch_multiply.zig");
const trunk_kernels = @import("gpu/trunk_kernels.zig");

/// Byte sizes of a PTX entry's parameters (what the driver copies for a launch).
pub const Params = struct { n: u8 = 0, size: [Gpu.max_params]u8 = @splat(0) };

/// The parameters of entry `name` in `src`; null if missing or not all 4/8-byte scalars.
pub fn ptxParams(src: []const u8, name: []const u8) ?Params {
    var at: usize = 0;
    const start = while (std.mem.indexOfPos(u8, src, at, ".entry ")) |i| {
        at = i + 7;
        const rest = src[at..];
        if (std.mem.startsWith(u8, rest, name) and rest.len > name.len and rest[name.len] == '(') break at + name.len + 1;
    } else return null;
    const end = std.mem.indexOfScalarPos(u8, src, start, ')') orelse return null;
    var ps: Params = .{};
    var lines = std.mem.tokenizeScalar(u8, src[start..end], '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t,\r");
        if (t.len == 0) continue;
        if (!std.mem.startsWith(u8, t, ".param .") or t.len < 11 or ps.n == Gpu.max_params) return null;
        ps.size[ps.n] = switch (t[9]) { // .param .u32 / .f32 / .u64 ...
            '6' => 8,
            '3' => 4,
            else => return null,
        };
        ps.n += 1;
    }
    return ps;
}

/// ptxParams, or on Metal and Vulkan what the HAL read from the kernel.
pub fn kernelParams(f: hal.Func, src: []const u8, name: []const u8) ?Params {
    if (!hal.metal and !hal.vulkan()) return ptxParams(if (hal.hip) ptx else src, name);
    var sz: [24]u8 = undefined;
    const n = B.paramSizes(f, &sz) orelse return null;
    if (n > Gpu.max_params) return null;
    var ps: Params = .{ .n = @intCast(n) };
    @memcpy(ps.size[0..n], sz[0..n]);
    return ps;
}

/// Tests: `Gpu.fork(i)` fails for this side (an injected fault).
pub var test_fork_fail: ?u2 = null;

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    mod: hal.Module,
    mod80: hal.Module = null, // ptx80, on cc >= 8.0 beside the sm_75 kernels
    mod120: hal.Module = null, // ptx120, on cc >= 12.0 beside the sm_80 kernels
    mod_mix: hal.Module = null, // gpu_mix.zig's, on first use
    mod_wide: hal.Module = null,
    wide_tried: bool = false,
    src_wide: [:0]const u8 = "",
    mod_wide80: hal.Module = null,
    wide80_tried: bool = false,
    mod_mix80: hal.Module = null,
    mix_tried: bool = false,
    mix80_tried: bool = false,
    src_mix: [:0]const u8 = "",
    src: [:0]const u8 = ptx, // the module's PTX (ptxParams)
    src80: [:0]const u8 = ptx80,
    src120: [:0]const u8 = ptx120,
    src_owned: bool = false,
    src80_owned: bool = false,
    src120_owned: bool = false,
    mma_ok: bool = false,
    tc_slow: bool = false, // the card's int8 GEMMs run faster on dp4a (tensor_cores.zig)
    warp: [3]hal.Func, // indexed by Mat.Enc
    block: [3]hal.Func,
    batch: [3]hal.Func, // n tokens at once
    q8: [3]hal.Func, // int8 weights: warp, block, batch
    q8g: [3]hal.Func, // int8 with a scale per 2^gl, float activations
    stream: hal.Stream, // the base stream
    cur: hal.Stream, // where launches, copies and waits go: stream, or a fork's side stream
    fork_on: bool = false, // independent chains of a block on side streams (devstep sets it; off on Metal, Vulkan and HIP)
    side: [2]hal.Stream = .{ null, null }, // lazily made side streams (fork)
    ev: [2]hal.Event = .{ null, null },
    open: u2 = 0, // side streams opened since the base was last current
    regions: std.ArrayList(Region) = .empty, // sorted by host address
    resident_bytes: u64 = 0,
    /// The ledger account weight uploads count in (offload.Options.acct sets it; uploads,
    /// like `regions`, run on one thread at a time).
    weights: mem.Vram = .trunk,
    dx: hal.DevPtr = 0,
    dy: hal.DevPtr = 0,
    hx: hal.HostRing = .{},
    hy: hal.HostRing = .{},
    cap: usize = 0, // floats in each of dx, dy, hx, hy
    launches: u64 = 0,
    misses: u64 = 0, // matvecs on matrices not in VRAM
    busy_ns: u64 = 0, // wall time inside GPU calls, copies and waits included
    trips: u64 = 0, // upload-launch-download-wait round trips
    failed: bool = false,
    failed_injected: bool = false, // retired by an injected fault only (tests)
    // a bigger scratch was refused (another program has the VRAM): not asked for again before
    // `scr_until`; what fits in the one we have goes on running here
    scr_wait: u64 = 0, // ns; twice as long each time, 0: the last one was given
    scr_until: u64 = 0,
    short_said: u64 = 0, // when no room was last said: once a minute is enough
    kind: enum { auto, warp, block } = .auto, // tests force one kernel
    // CUDA graphs for the device step: each run of launches between copies is a segment,
    // recorded once and replayed with one call while its launches stay the same.
    graphs_on: bool = false,
    next_no_barrier: bool = false,
    seg: usize = 0,
    segs: std.ArrayList(Seg) = .empty,
    mode: enum { direct, capturing, buffering } = .direct,
    seg_direct: bool = false, // a fork opened outside a segment: the rest of it stays direct
    sig: u64 = 0,
    pend: std.ArrayList(Pending) = .empty,
    replays: u64 = 0,
    rerecords: u64 = 0,
    k_gemm: ?hal.Func = null, // mm_q8q8
    k_few: [3]?hal.Func = @splat(null), // Metal: mm_q8q8_2, _3 and _4
    k_few_bf: ?hal.Func = null, // Metal: mm_bf16_few
    k_few_rows: [3]?hal.Func = @splat(null), // Metal: mm_bf16_2, _3 and _4
    few: ?bool = null, // (ZINC_DEV_MM_ANY=1: mm_q8q8 for these too, to compare)
    k_gemm_tc: ?hal.Func = null, // mm_q8q8_tc
    k_gemm_tc64: ?hal.Func = null, // mm_q8q8_tc64 (Vulkan 64x64 small-row tile)
    k_q4_tc: ?[2]hal.Func = null, // Vulkan direct q4 coop: mm_q4q8_tc, mm_q4q8_tc64
    k_q6_tc: ?[2]hal.Func = null, // Vulkan direct q6 coop: mm_q6q8_tc, mm_q6q8_tc64
    k_tck: ?[2]hal.Func = null, // Vulkan: mm_q8q8_tck, k_ksum
    k_tcf: ?[4]hal.Func = null, // Vulkan: mm_q8q8_tcf, mm_q4q8_tcf, mm_bf16_tcf, k_f16_rows (null: none here)
    coop: bool = false, // Vulkan: int8 cooperative matrices (mm_q8q8_tc)
    k_gemm80: ?[2]hal.Func = null, // mm_q8q8_tc80/tc120, mm_q8q8_tc80s/tc120s
    k_gemm80_smem: [2]u32 = .{ 0, 0 },
    k_bf80: ?[3]hal.Func = null, // k_f16_rows, mm_bf16_tc80, mm_bf16_tc80s
    bq: hal.DevPtr = 0, // int8 (or F16) copy of a token chunk for the GEMMs, and its scales
    bs: hal.DevPtr = 0,
    bcap: usize = 0, // bytes of bq (bs: a sixteenth)
    bq_of: [4]usize = @splat(0), // x, cols, n and kind (0 int8, 1 F16) bq holds; mmDevEach reuses it
    bq_keep: bool = false,
    step_bits: bool = false, // a long round runs (round_dev): its rows must come out as steps' do
    bq_pre: bool = false, // rowsQ: a kernel wrote bq for the next multiply (one only)
    // int8 activations for int8 weights (dp4a): set by the device step
    act8: bool = false,
    /// bf16 GEMMs of 17+ tokens on the tensor cores (F16 activations): prefill_dev sets it;
    /// rounds and batches keep mm_bf16's floats (plain steps' sums).
    bf_tc: bool = false,
    xslots: [8]XSlot = undefined,
    n_xslots: usize = 0,
    hcum: ?hal.Func = null, // k_hc_up_mix4 (CUDA's mv_spec only); hcum_off: not in this module
    hcum_120: ?hal.Func = null, // k_hc_up_mix2_120 (Blackwell single-wave)
    hcum_q6: ?hal.Func = null, // k_hc_up_mix4_q6
    hcum_cnt: hal.DevPtr = 0, // zeroed atomic counters [hcum_cnt_n] for k_hc_up_mix4
    hcum_cnt_n: usize = 0,
    hcum_120_off: bool = false,
    kt_file: ktune.File = undefined, // autotune cache (ktune.zig); kt_loaded/kt_off gate it
    kt_loaded: bool = false,
    kt_off: bool = false, // ZINC_TUNE=0, or no cache home: today's choices, no timing
    kt_deadline: u64 = 0, // ktune budget for this process (mono ns)
    kt_arena: ?std.heap.ArenaAllocator = null, // parse storage for the cache file (ktLoad); null cold
    lent_copy: ?Lent = null, // a lent matrix's bytes, kept between a prompt's slices (restore)
    kt_done: std.HashMapUnmanaged(ktune.Key, void, ktune.KeyCtx, 80) = .empty, // keys already decided (cached, tuned this run, or skipped)
    kt_dirty: bool = false,
    gemm80s: std.HashMapUnmanaged(ktune.Key, u1, ktune.KeyCtx, 80) = .empty, // mm_q8q8_tc80/80s choice per (rows, cols, n); 1 = the 64-row tile
    hcum_off: bool = false,
    hcum_q6_off: bool = false,
    siluq: ?hal.Func = null, // k_mv_silu_q8_512, likewise
    siluq_q4: ?hal.Func = null, // k_mv_silu_q4_512_r2
    siluq_q6: ?hal.Func = null, // k_mv_silu_q6_512_r2
    siluq_off: bool = false,
    siluq_q4_off: bool = false,
    siluq_q6_off: bool = false,
    k8: ?[3]hal.Func = null, // k_quant_x, mv_warp_q8q8, mv_block_q8q8 (looked up once)
    k8_r2: ?[2]hal.Func = null, // Vulkan 2-row twins: mv_warp_q8q8_r2, mv_block_q8q8_r2
    k_q4_mv: ?[2]hal.Func = null, // Vulkan 2-row q4 decode: mv_warp_q4q8_r2, mv_block_q4q8_r2
    k_q6_mv: ?[2]hal.Func = null, // Vulkan 2-row q6 decode: mv_warp_q6q8_r2, mv_block_q6q8_r2
    k_skinny: [7][2]?hal.Func = @splat(@splat(null)), // [SkinnyFmt][warp]
    params: std.AutoHashMapUnmanaged(hal.Func, Params) = .empty, // sizes for graph records
    cache: ?*tcache.Cache = null, // the converted trunk on disk, during gpu_opt.setup
    waiting: bool = false, // segEnd called by get (profiles tell such segments apart)
    k_spin: hal.Func = null,
    hand: handoff.Handoff = .{}, // gets and puts by kernel (handoff.zig)
    spec: spec.Table = .{}, // matvecs built for the model's widths (mv_spec.zig)
    q6w: hal.DevPtr = 0, // scratch: q6 rows unpacked to int8 rows for the GEMMs (mmQ6), bytes in q6w_cap
    q6w_cap: usize = 0,
    q6_direct_forced: bool = false, // the unpack scratch did not fit: the direct q6/q4 GEMMs, whatever the defaults
    q6y: hal.DevPtr = 0, // scratch: a row chunk's outputs, [n][chunk], before k_rows_scatter
    q6y_cap: usize = 0,
    k_q6: ?[2]hal.Func = null, // k_q6_unpack, k_rows_scatter
    k_q4_unpack: ?hal.Func = null,
    k_q4_80: ?[2]hal.Func = null, // mm_q4q8_tc80/tc120, mm_q4q8_tc80s/tc120s (direct q4x8 TC GEMM)
    k_q4_80_smem: [2]u32 = .{ 0, 0 },
    k_q4_80_off: bool = false,
    k_q6_80: ?[2]hal.Func = null, // mm_q6q8_tc80/tc120, mm_q6q8_tc80s/tc120s (direct q6x8 TC GEMM)
    k_q6_80_smem: [2]u32 = .{ 0, 0 },
    k_q6_80_off: bool = false,
    k_hcpf: ?hal.Func = null, // mm_hc_up_mix_tc80 (fused prefill hyper-up+mix)
    k_hcpf_off: bool = false,
    dropping_graphs: bool = false, // re-entry guard for dropGraphs (a free inside it)

    /// A resident matrix. Int8 ones have narrower rows on the device than on the host, so a
    /// row view maps by row index.
    pub const Region = struct { host: usize, len: usize, dev: hal.DevPtr, q8: bool = false, gl: u8 = 6, fact: bool = false, host_row: usize = 0, dev_row: usize = 0, owned: bool = true, group_rows: u32 = 0, q6: bool = false, q4: bool = false, wrapped: bool = false };
    /// fact: int8 weights read with float activations (never the dp4a kernels).
    /// q6/q4: q6g/q4g rows, only the q6/q4 kernels and unpack read them; q8 and gl 6 are
    /// set too, so nothing treats them as float rows. begins: the first of its buffer.
    pub const Hit = struct { dev: hal.DevPtr, q8: bool, gl: u8 = 6, fact: bool = false, group_rows: u32 = 0, q6: bool = false, q4: bool = false, wrapped: bool = false, begins: bool = false };
    pub const Seg = struct { exec: ?*anyopaque = null, sig: u64 = 0 };
    pub const XSlot = struct { src: hal.DevPtr, cols: usize, xq: hal.DevPtr, xs: hal.DevPtr };
    /// Most kernel params a graph segment records (k_xloop_route has 22 with the route bias).
    pub const max_params = 24;
    pub const bank_segs = 1024;
    /// A buffered launch, or the stream ordering (fork/join) around it, re-issued when a
    /// segment's signature changed.
    pub const Op = enum { launch, fork, unfork, join };
    pub const Pending = struct {
        op: Op = .launch,
        f: hal.Func = null,
        grid: [3]u32 = .{ 0, 0, 0 },
        block: [3]u32 = .{ 0, 0, 0 },
        smem: u32 = 0,
        n: usize = 0,
        vals: [max_params]u64 = @splat(0),
        stream: hal.Stream = null, // the launch's stream, or the side a fork/join opens
        slot: u2 = 0, // fork: the side; join: the mask of sides
        no_barrier: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator, ordinal: c_int) !*Gpu {
        prof.init();
        handoff.Handoff.init();
        vram_log = debug_env.vramLog();
        vram_low = .initFill(std.math.maxInt(u64));
        vram_total = 0;
        group_off = debug_env.noGroup();
        gemm_off = debug_env.noGemm();
        skinny_off = debug_env.noSkinny();
        if (hal.metal and !hal.metalWanted()) {
            diag.set("this Mac's processor was chosen: --gpu 0 or ZINC_GPU=metal takes the GPU (docs/32)", .{});
            return error.NoGpu;
        }
        tc_off = debug_env.noTc();
        bf_tc_off = !debug_env.bf16Tc();
        tcf_off = !debug_env.vkF16Gemm();
        mtl_gemm = hal.metal and debug_env.metalGemm();
        q6tc_off = if (libc.getenv("ZINC_MM_Q6TC")) |v| std.mem.eql(u8, std.mem.span(v), "0") else false;
        q6tc_80 = if (libc.getenv("ZINC_MM_Q6TC")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
        hcpf_off = if (libc.getenv("ZINC_HC_PF")) |v| !std.mem.eql(u8, std.mem.span(v), "1") else true;
        if (!B.init(ordinal)) {
            if (hal.hip) diag.set("HIP: {s}", .{B.hipStatus()}) else if (ordinal == hal.auto_ordinal) diag.set("no capable GPU (need compute 6.1+; see zn doctor)", .{}) else diag.set("no GPU {d} (no NVIDIA driver or Vulkan device, or ZINC_GPU=cpu)", .{ordinal});
            return error.NoGpu;
        }
        errdefer B.shutdown();
        const free0 = if (B.memInfo()) |m| m.free else 0;
        var src = ptx;
        var src_owned = false;
        var mma_ok = false;
        const mod = loadMod(gpa, &src, &src_owned, &mma_ok) orelse {
            if (src_owned) gpa.free(src);
            diag.set("the driver rejected the kernels (needs compute 6.1+ and a CUDA 10.1+ driver)", .{});
            return error.NoGpu;
        };
        errdefer if (src_owned) gpa.free(src);
        const self = try gpa.create(Gpu);
        errdefer gpa.destroy(self);
        const stream = B.createStream() orelse return error.NoGpu;
        self.* = .{ .gpa = gpa, .mod = mod, .src = src, .src_owned = src_owned, .mma_ok = mma_ok, .warp = undefined, .block = undefined, .batch = undefined, .q8 = undefined, .q8g = undefined, .stream = stream, .cur = stream };
        errdefer self.params.deinit(gpa);
        if (mma_ok) if (B.info()) |d| switch (@import("nvidia/tensor_cores.zig").gemm(d.nameSlice(), d.cc_major * 10 + d.cc_minor)) {
            .tensor => {},
            .dp4a => self.tc_slow = true,
            .timed => self.tc_slow = !(self.tcFaster() catch true),
        };
        self.mod80 = load80(self);
        self.mod120 = load120(self);
        if (B.memInfo()) |m| mem.kernels.store(free0 -| m.free, .monotonic); // (the ledger's row)
        const has_mma = if (B.info()) |d| d.has_fp16_mma else false;
        self.coop = if (hal.vulkan()) has_mma else if (hal.hip) has_mma and (B.getFunc(self.mod, "mm_q8q8_tc") catch null) != null else false;
        errdefer if (self.mod80 != null) B.unloadModule(self.mod80);
        errdefer if (self.mod120 != null) B.unloadModule(self.mod120);
        errdefer if (self.src80_owned) gpa.free(self.src80);
        errdefer if (self.src120_owned) gpa.free(self.src120);
        // float encodings only: q8r64 matrices always go up as int8 (uploadQ8)
        inline for ([_]Mat.Enc{ .bf16, .f16, .f32 }, 0..) |enc, i| {
            comptime std.debug.assert(@backingInt(enc) == i);
            self.warp[i] = try self.func("mv_warp_" ++ @tagName(enc));
            self.block[i] = try self.func("mv_block_" ++ @tagName(enc));
            self.batch[i] = try self.func("mm_" ++ @tagName(enc));
        }
        self.q8 = .{ try self.func("mv_warp_q8"), try self.func("mv_block_q8"), try self.func("mm_q8") };
        self.q8g = .{ try self.func("mv_warp_q8g"), try self.func("mv_block_q8g"), try self.func("mm_q8g") };
        self.spec.off = debug_env.specOff() orelse (hal.vulkan() or hal.metal); // (CUDA's; none on Vulkan or Metal yet)
        // ZINC_MVS_RW: most weight rows a matvec group takes (default 1: the plain kernels)
        self.spec.max_rw = if (libc.getenv("ZINC_MVS_RW")) |v| std.fmt.parseInt(u16, std.mem.span(v), 10) catch 2 else 2;
        self.ktInit();
        self.loadTune();
        if (hal.vulkan()) {
            if (!graph_hook_done) {
                graph_hook_done = true;
                hal.Backend.onGraphInvalidate(&dropLiveGraphs);
            }
            liveAdd(self);
        }
        return self;
    }

    // ---- per-GPU autotune (ktune.zig): one line per pick, the file is the cache ----

    pub const KtMv = struct {
        gpu: *Gpu,
        fmt: spec.Fmt,
        w_dev: hal.DevPtr,
        x: hal.DevPtr,
        rows: u32,
        cols: u32,
        y: hal.DevPtr,
        xq: hal.DevPtr,
        xs: hal.DevPtr,
        ref: []f32,
        fn impl(ctx: *anyopaque, choice: i64) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const g = s.gpu;
            const rw: u16 = @intCast(choice);
            const t = spec.default(s.fmt, s.rows, s.cols);
            var b: [64]u8 = undefined;
            const nm = if (rw > 1)
                try std.fmt.bufPrint(&b, "mvs_{s}_{d}_{d}_r{d}", .{ @tagName(s.fmt), s.cols, t, rw })
            else
                try std.fmt.bufPrint(&b, "mvs_{s}_{d}_{d}", .{ @tagName(s.fmt), s.cols, t });
            const f = try g.funcOwned(nm);
            const sh = spec.shape(s.rows, t, rw);
            var pw = s.w_dev;
            var py = s.y;
            var rows: u32 = s.rows;
            switch (s.fmt) {
                .q8q8 => {
                    var pq = s.xq;
                    var ps = s.xs;
                    var p = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows };
                    g.launches += 1;
                    try B.launch(f, sh.grid, sh.block, 0, g.stream, p[0..5]);
                },
                .q8g, .bf16 => {
                    var px = s.x;
                    var p = [_]?*anyopaque{ &pw, &px, &py, &rows };
                    g.launches += 1;
                    try B.launch(f, sh.grid, sh.block, 0, g.stream, p[0..4]);
                },
                .q6q8, .q4q8 => unreachable,
            }
        }
        pub fn run(ctx: *anyopaque, choice: i64) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try impl(ctx, choice);
            try B.syncStream(s.gpu.stream);
        }
        pub fn vfy(ctx: *anyopaque, choice: i64) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const g = s.gpu;
            impl(ctx, choice) catch return false;
            B.syncStream(g.stream) catch return false;
            const got = g.gpa.alloc(f32, s.rows) catch return false;
            defer g.gpa.free(got);
            g.get(got, s.y) catch return false;
            for (got, s.ref) |a, b| if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) return false;
            return true;
        }
    };

    pub const KtGemm = struct {
        gpu: *Gpu,
        k: [2]hal.Func,
        smem: [2]u32,
        pw: hal.DevPtr,
        pq: hal.DevPtr,
        ps: hal.DevPtr,
        py: hal.DevPtr,
        rows: u32,
        cols: u32,
        nn: u32,
        ref: []f32,
        ylen: usize,
        fn grid(s: *@This(), choice: i64) [3]u32 {
            const bm: u32 = if (choice == 0) 128 else 64;
            return .{ (s.rows + bm - 1) / bm * ((s.nn + 127) / 128), 1, 1 };
        }
        pub fn impl(ctx: *anyopaque, choice: i64) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            var pg = [_]?*anyopaque{ &s.pw, &s.pq, &s.ps, &s.py, &s.rows, &s.cols, &s.nn };
            s.gpu.launches += 1;
            const c: usize = @intCast(choice);
            try B.launch(s.k[c], s.grid(choice), .{ 256, 1, 1 }, s.smem[c], s.gpu.stream, &pg);
        }
        pub fn run(ctx: *anyopaque, choice: i64) anyerror!void {
            try impl(ctx, choice);
            try B.syncStream(@as(*@This(), @ptrCast(@alignCast(ctx))).gpu.stream);
        }
        pub fn vfy(ctx: *anyopaque, choice: i64) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            impl(ctx, choice) catch return false;
            B.syncStream(s.gpu.stream) catch return false;
            const got = s.gpu.gpa.alloc(f32, s.ylen) catch return false;
            defer s.gpu.gpa.free(got);
            s.gpu.get(got, s.py) catch return false;
            for (got, s.ref) |a, b| if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) return false;
            return true;
        }
    };

    pub fn deinit(self: *Gpu) void {
        if (hal.vulkan()) liveRemove(self); // (frees below must not re-enter dropping this Gpu)
        self.ktSave();
        self.dropLentCopy();
        if (self.kt_loaded) {
            if (self.kt_file.entries.len > 0) self.gpa.free(self.kt_file.entries);
            if (self.kt_arena) |*a| a.deinit();
            self.gpa.free(self.kt_file.gpu);
            self.gpa.free(self.kt_file.cc);
            self.gpa.free(self.kt_file.driver);
        }
        self.kt_done.deinit(self.gpa);
        self.gemm80s.deinit(self.gpa);
        prof.report();
        self.hand.deinit();
        self.spec.deinit(self.gpa);
        B.free(self.bq); // (0 is a no-op)
        B.free(self.bs);
        if (prof.on) for (self.xslots[0..self.n_xslots]) |x| std.debug.print("xslot cols {d}\n", .{x.cols});
        for (self.xslots[0..self.n_xslots]) |x| {
            B.free(x.xq);
            B.free(x.xs);
        }
        self.segAbort();
        for (self.segs.items) |sg| B.graphDestroy(sg.exec);
        self.segs.deinit(self.gpa);
        self.pend.deinit(self.gpa);
        self.params.deinit(self.gpa);
        for (self.regions.items) |r| freeRegion(r);
        self.regions.deinit(self.gpa);
        self.freeScratch();
        B.free(self.q6w); // (0 is a no-op)
        B.free(self.q6y);
        B.free(self.hcum_cnt);
        B.destroyStream(self.stream);
        for (self.side) |s| B.destroyStream(s);
        for (self.ev) |e| B.destroyEvent(e);
        B.unloadModule(self.mod);
        if (self.mod_mix != null) B.unloadModule(self.mod_mix);
        if (self.mod_wide != null) B.unloadModule(self.mod_wide);
        if (self.mod_wide80 != null) B.unloadModule(self.mod_wide80);
        if (self.mod_mix80 != null) B.unloadModule(self.mod_mix80);
        if (self.mod120 != null) B.unloadModule(self.mod120);
        if (self.mod80 != null) B.unloadModule(self.mod80);
        printVram();
        if (self.src_owned) self.gpa.free(self.src);
        if (self.src80_owned) self.gpa.free(self.src80);
        if (self.src120_owned) self.gpa.free(self.src120);
        B.shutdown();
        self.gpa.destroy(self);
    }

    /// A matrix's VRAM lent out (lend): its device bytes wait on the host meanwhile.
    pub const Lent = struct { dev: hal.DevPtr, host: []u8 };

    /// Device bytes of an int8 row (cols int8, cols/64 f16 scales, padded to 16).
    pub const q8RowBytes = @import("cpu/mat.zig").q8RowBytes;

    pub const max_group = 8;

    // ---- device-resident work (devstep.zig): inputs and outputs stay in VRAM ----

    // Every live Vulkan Gpu (fixed table, mutex-guarded): a free on any thread drops
    // every graph that baked the freed address. Registered at the end of a successful
    // init, so a failed init leaves no dangling entry (and needs none: it has no graphs).
    var graph_hook_done = false;
    pub var live_mu: std.atomic.Mutex = .unlocked;
    pub var live_items: [8]?*Gpu = @splat(null);

    /// Where an mms_ launch writes: up to 4 members of an upload group, rows [0, e[0]) to
    /// y[0], [e[0], e[1]) to y[1] and so on (a matrix alone: e all its rows).
    pub const Out = struct { y: [4]hal.DevPtr, e: [3]u32 };

    pub const SkinnyFmt = enum { bf16, f16, f32, q8, q8q8, q4q8, q6q8 };

    pub fn now() u64 {
        return @import("../../operating_systems/os.zig").monoNs();
    }

    pub const scr_wait_min = 100 * std.time.ns_per_ms;
    pub const scr_wait_max = 5 * std.time.ns_per_s;

    // The card's kernels: which files fit this card, loaded once, and each kernel by its name (gpu/kernel_files.zig)
    const readPtxOverride = kernel_files.readPtxOverride;
    const modUsable = kernel_files.modUsable;
    const loadMod = kernel_files.loadMod;
    const load80 = kernel_files.load80;
    pub const func80 = kernel_files.func80;
    pub const funcOf = kernel_files.funcOf;
    const load120 = kernel_files.load120;
    pub const func120 = kernel_files.func120;
    pub const hasMma = kernel_files.hasMma;
    pub const hasTc = kernel_files.hasTc;
    pub const funcOwned = kernel_files.funcOwned;
    pub const func = kernel_files.func;
    pub const funcs = kernel_files.funcs;

    // The fastest variant of each kernel on this card, timed once and kept (gpu/autotune.zig)
    pub const tcFaster = autotune.tcFaster;
    const loadTune = autotune.loadTune;
    pub const ktHeader = autotune.ktHeader;
    pub const ktunePath = autotune.ktunePath;
    const ktInit = autotune.ktInit;
    pub const ktLoad = autotune.ktLoad;
    pub const ktSave = autotune.ktSave;
    pub const ktNote = autotune.ktNote;
    pub const ktEnable = autotune.ktEnable;
    pub const ktMvPick = autotune.ktMvPick;
    pub const ktTuneMv = autotune.ktTuneMv;
    pub const ktRunGeneric = autotune.ktRunGeneric;
    pub const ktGemm80 = autotune.ktGemm80;
    pub const ensureGemm80 = autotune.ensureGemm80;
    pub const ktTuneGemm80 = autotune.ktTuneGemm80;
    pub const ktTuneAll = autotune.ktTuneAll;
    pub const tunePath = autotune.tunePath;
    pub const specFor = autotune.specFor;
    pub const specMulti = autotune.specMulti;

    // The model's matrices on their way to the card, in each number format (gpu/weights.zig)
    pub const freeVram = weights_zig.freeVram;
    pub const upload = weights_zig.upload;
    pub const uploadRaw = weights_zig.uploadRaw;
    pub const drop = weights_zig.drop;
    pub const lend = weights_zig.lend;
    pub const lendable = weights_zig.lendable;
    pub const regionOf = weights_zig.regionOf;
    pub const restore = weights_zig.restore;
    pub const dropLentCopy = weights_zig.dropLentCopy;
    const freeRegion = weights_zig.freeRegion;
    pub const wrapQ8 = weights_zig.wrapQ8;
    pub const insertRegion = weights_zig.insertRegion;
    pub const q8gRowBytes = weights_zig.q8gRowBytes;
    pub const q8Ok = weights_zig.q8Ok;
    pub const uploadQ8 = weights_zig.uploadQ8;
    pub const uploadQ8G = weights_zig.uploadQ8G;
    pub const uploadQ8Many = weights_zig.uploadQ8Many;
    pub const uploadQ8ManyG = weights_zig.uploadQ8ManyG;
    pub const uploadQ6 = weights_zig.uploadQ6;
    pub const uploadQ6Many = weights_zig.uploadQ6Many;
    pub const trunkQ6Usable = weights_zig.trunkQ6Usable;
    pub const trunkQ6Asked = weights_zig.trunkQ6Asked;
    pub const uploadQ4 = weights_zig.uploadQ4;
    pub const uploadQ4Many = weights_zig.uploadQ4Many;
    pub const trunkQ4Usable = weights_zig.trunkQ4Usable;
    pub const trunkMixUsable = weights_zig.trunkMixUsable;
    pub const trunkQ4Asked = weights_zig.trunkQ4Asked;
    pub const uploadMany = weights_zig.uploadMany;

    // Matrix times vector or a few vectors, for matrices that lie on the card (gpu/multiply.zig)
    pub const run0 = multiply.run0;
    pub const mvDevSmallPair = multiply.mvDevSmallPair;
    pub const mvDevMany = multiply.mvDevMany;
    pub const find = multiply.find;
    pub const residentQ8 = multiply.residentQ8;
    pub const residentQ6 = multiply.residentQ6;
    pub const residentQ4 = multiply.residentQ4;
    pub const findHit = multiply.findHit;
    pub const matvec = multiply.matvec;
    pub const matmat = multiply.matmat;
    pub const missed = multiply.missed;
    pub const fail = multiply.fail;
    pub const dead = multiply.dead;
    const softHostError = multiply.softHostError;
    pub const run = multiply.run;
    pub const runMany = multiply.runMany;
    pub const matvecs = multiply.matvecs;
    pub const matmats = multiply.matmats;

    // Memory on the card that is no weight, and the recorded steps that point into it (gpu/memory.zig)
    pub const allocF32 = memory.allocF32;
    pub const allocFor = memory.allocFor;
    pub const freeDev = memory.freeDev;
    pub const dropGraphs = memory.dropGraphs;
    const liveLock = memory.liveLock;
    const liveAdd = memory.liveAdd;
    const liveRemove = memory.liveRemove;
    const dropLiveGraphs = memory.dropLiveGraphs;
    pub const put = memory.put;
    pub const copy = memory.copy;
    pub const reserve = memory.reserve;
    pub const freeScratch = memory.freeScratch;

    // Work put together into one step for the card: begun, sent, forked and joined (gpu/steps.zig)
    pub const stepBegin = steps.stepBegin;
    pub const stepBeginAt = steps.stepBeginAt;
    pub const segAbort = steps.segAbort;
    pub const noBarrier = steps.noBarrier;
    pub const segEnd = steps.segEnd;
    pub const segRun = steps.segRun;
    pub const get = steps.get;
    pub const getWithPinned = steps.getWithPinned;
    pub const launch = steps.launch;
    pub const ensureFork = steps.ensureFork;
    pub const tag = steps.tag;
    pub const fork = steps.fork;
    pub const unfork = steps.unfork;
    pub const join = steps.join;
    pub const spin = steps.spin;
    pub const spinNs = steps.spinNs;
    pub const record = steps.record;

    // Matrix times many vectors: prompts and speculative rounds (gpu/batch_multiply.zig)
    pub const pieces = batch_multiply.pieces;
    pub const piece = batch_multiply.piece;
    pub const mmDevMany = batch_multiply.mmDevMany;
    pub const mmMetal = batch_multiply.mmMetal;
    pub const mmManyMetal = batch_multiply.mmManyMetal;
    pub const mmDevEach = batch_multiply.mmDevEach;
    pub const mmGroup = batch_multiply.mmGroup;
    pub const sameRows = batch_multiply.sameRows;
    pub const takeKeep = batch_multiply.takeKeep;
    pub const mmDev = batch_multiply.mmDev;
    pub const mmHit = batch_multiply.mmHit;
    pub const mmPacked = batch_multiply.mmPacked;
    pub const ensureQ6 = batch_multiply.ensureQ6;
    pub const mmI8 = batch_multiply.mmI8;
    pub const tcf = batch_multiply.tcf;
    pub const launchTcf = batch_multiply.launchTcf;
    pub const quantRows = batch_multiply.quantRows;
    pub const rowsQ = batch_multiply.rowsQ;
    pub const ensureBq = batch_multiply.ensureBq;
    pub const skinnySpec = batch_multiply.skinnySpec;
    pub const skinny = batch_multiply.skinny;
    pub const skinnyFunc = batch_multiply.skinnyFunc;
    pub const act8Funcs = batch_multiply.act8Funcs;
    pub const slotFor = batch_multiply.slotFor;
    pub const dropBq = batch_multiply.dropBq;
    pub const dropSlots = batch_multiply.dropSlots;
    pub const quantX = batch_multiply.quantX;
    pub const launchQ8 = batch_multiply.launchQ8;

    // The trunk's own kernels: hyper-connections, activations, packed matrices (gpu/trunk_kernels.zig)
    pub const xslot = trunk_kernels.xslot;
    pub const mvDev = trunk_kernels.mvDev;
    pub const ensureHcumCnt = trunk_kernels.ensureHcumCnt;
    pub const hcUpMix = trunk_kernels.hcUpMix;
    pub const hcUpMixPrefill = trunk_kernels.hcUpMixPrefill;
    pub const mvSiluDown = trunk_kernels.mvSiluDown;
    pub const mvPacked = trunk_kernels.mvPacked;
    const vec16 = trunk_kernels.vec16;
    pub const mvHit = trunk_kernels.mvHit;
};

/// One row as int8 with an f16 scale per 64 weights (scale = max |w| / 127).
pub fn quantRowQ8(w: []const f32, out: []u8) void {
    quantRowQ8G(w, out, 64);
}

/// quantRowQ8 with a scale per `gs` weights (Gpu.q8gRowBytes).
pub fn quantRowQ8G(w: []const f32, out: []u8, gs: usize) void {
    const cols = w.len;
    var g: usize = 0;
    while (g * gs < cols) : (g += 1) {
        const ws = w[g * gs ..][0..gs];
        var amax: f32 = 0;
        for (ws) |v| amax = @max(amax, @abs(v));
        const sc: f16 = @floatCast(amax / 127.0);
        const scf: f32 = sc;
        const inv: f32 = if (scf > 0) 1.0 / scf else 0;
        for (ws, 0..) |v, i| {
            const q = std.math.clamp(@round(v * inv), -127.0, 127.0);
            out[g * gs + i] = @bitCast(@as(i8, @intFromFloat(q)));
        }
        std.mem.writeInt(u16, out[cols + 2 * g ..][0..2], @bitCast(sc), .little);
    }
}

/// Q4G row layout: 4-bit codes in -8..7 stored biased by +8 (u = c + 8 in 1..15).
/// Eight codes pack into 4 bytes (low nibbles = c0..c3, high nibbles = c4..c7) for zero-shuffle
/// SWAR sign-extension on GPU. Followed by cols/gs f16 scales and zero padding to 16 bytes.
pub fn q4gRowBytes(cols: usize, gs: usize) usize {
    return std.mem.alignForward(usize, cols / 2 + 2 * (cols / gs), 16);
}

/// quantRowQ6G for 4-bit weights: codes -8..7, a signed f16 scale per group searched for least
/// squared error (q4_quant.zig), q4gRowBytes layout.
pub fn quantRowQ4G(w: []const f32, out: []u8, gs: usize) void {
    @import("../../model_files/quantization/formats/q4_quant.zig").quantRow(w, out, gs, q4gRowBytes(w.len, gs));
}

/// Q6G row layout.
/// Codes are 6-bit two's complement in -32..31. Four codes c0..c3 pack into 3 bytes,
/// little-endian: v = (c0 & 63) | (c1 & 63) << 6 | (c2 & 63) << 12 | (c3 & 63) << 18, stored
/// as v, v >> 8, v >> 16. A row is cols * 3 / 4 packed code bytes, then cols / gs f16 scales
/// (little-endian u16 bit patterns), then zero padding up to a multiple of 16 bytes.
/// Requires cols % gs == 0 and gs % 4 == 0.
pub fn q6gRowBytes(cols: usize, gs: usize) usize {
    return std.mem.alignForward(usize, cols / 4 * 3 + 2 * (cols / gs), 16);
}

/// q6gRowBytes layout, codes -32..31 and a signed f16 scale per group searched for least squared
/// error (q4_quant.zig; never worse than max |w| / 31 rounding). Needs gs % 8 == 0.
pub fn quantRowQ6G(w: []const f32, out: []u8, gs: usize) void {
    @import("../../model_files/quantization/formats/q4_quant.zig").quantRow6(w, out, gs, q6gRowBytes(w.len, gs));
}

/// Code i of a q6g row (see q6gRowBytes).
fn q6Code(row: []const u8, i: usize) i8 {
    const b = i / 4 * 3;
    const v: u32 = @as(u32, row[b]) | (@as(u32, row[b + 1]) << 8) | (@as(u32, row[b + 2]) << 16);
    const c: u6 = @truncate(v >> @intCast(6 * (i % 4)));
    return @as(i6, @bitCast(c));
}

/// Scale of group g of a q6g row with `cols` weights (f16 bits, widened to f32).
fn q6Scale(row: []const u8, cols: usize, g: usize) f32 {
    const bits = std.mem.readInt(u16, row[cols / 4 * 3 + 2 * g ..][0..2], .little);
    const sc: f16 = @bitCast(bits);
    return sc;
}

/// Unpack codes.len codes (a multiple of 4) from the packed prefix of a q6g row.
pub fn unpackQ6(row: []const u8, codes: []i8) void {
    std.debug.assert(codes.len % 4 == 0);
    for (codes, 0..) |*c, i| c.* = q6Code(row, i);
}

/// Dequantize a q6g row of out.len weights: out[i] = code_i * scale of group i / gs.
pub fn dequantRowQ6G(row: []const u8, gs: usize, out: []f32) void {
    const cols = out.len;
    std.debug.assert(cols % gs == 0 and gs % 4 == 0);
    for (out, 0..) |*o, i| {
        o.* = @as(f32, @floatFromInt(q6Code(row, i))) * q6Scale(row, cols, i / gs);
    }
}

/// CPU reference matvec on q6g rows: y[r] = sum_i dequant(w_ri) * x[i], accumulated in f64.
pub fn matvecQ6G(rows: []const u8, n_rows: usize, cols: usize, gs: usize, x: []const f32, y: []f32) void {
    std.debug.assert(cols % gs == 0 and gs % 4 == 0);
    const rb = q6gRowBytes(cols, gs);
    std.debug.assert(rows.len >= n_rows * rb and x.len >= cols and y.len >= n_rows);
    for (0..n_rows) |r| {
        const row = rows[r * rb ..][0..rb];
        var acc: f64 = 0;
        for (0..cols) |i| {
            const w = @as(f64, q6Code(row, i)) * @as(f64, q6Scale(row, cols, i / gs));
            acc += w * @as(f64, x[i]);
        }
        y[r] = @floatCast(acc);
    }
}

test "matrices that follow on in memory are one launch, on Metal only inside one buffer" {
    var g: Gpu = undefined; // (run0 looks at the regions only)
    g.regions = .empty;
    defer g.regions.deinit(std.testing.allocator);
    var bytes: [2 * 4 * 64 * 2]u8 align(2) = @splat(0);
    const half = bytes.len / 2;
    const a: Mat = .{ .enc = .bf16, .rows = 4, .cols = 64, .data = bytes[0..half] };
    const b: Mat = .{ .enc = .bf16, .rows = 4, .cols = 64, .data = bytes[half..] };
    try g.regions.ensureUnusedCapacity(std.testing.allocator, 2);
    for ([_]bool{ false, true }) |own| {
        g.regions.clearRetainingCapacity();
        g.insertRegion(.{ .host = @intFromPtr(a.data.ptr), .len = half, .dev = 0x10000 });
        g.insertRegion(.{ .host = @intFromPtr(b.data.ptr), .len = half, .dev = 0x10000 + half, .owned = own });
        const r = g.run0(&.{ a, b }).?;
        try std.testing.expectEqual(@as(usize, if (hal.metal and own) 1 else if (group_off) 1 else 2), r.n);
    }
}

test "q6: pack and unpack round trip" {
    // Every code -31..31 (then 0 padding), scale exactly 1 because the group holds +-31.
    var w: [64]f32 = @splat(0);
    var c: i32 = -31;
    var i: usize = 0;
    while (c <= 31) : (c += 1) {
        w[i] = @floatFromInt(c);
        i += 1;
    }
    var row: [q6gRowBytes(64, 64)]u8 = undefined;
    quantRowQ6G(&w, &row, 64);
    var codes: [64]i8 = undefined;
    unpackQ6(&row, &codes);
    for (w, codes) |wv, cv| try std.testing.expectEqual(@as(i8, @intFromFloat(wv)), cv);

    // Random codes; +-31 in each group keeps the scale at exactly 1.
    var prng = std.Random.DefaultPrng.init(0x6a7);
    const rnd = prng.random();
    var rw: [128]f32 = undefined;
    for (&rw) |*v| v.* = @floatFromInt(rnd.intRangeAtMost(i32, -31, 31));
    rw[0] = 31;
    rw[1] = -31;
    rw[64] = 31;
    rw[65] = -31;
    var rrow: [q6gRowBytes(128, 64)]u8 = undefined;
    quantRowQ6G(&rw, &rrow, 64);
    var rcodes: [128]i8 = undefined;
    unpackQ6(&rrow, &rcodes);
    for (rw, rcodes) |wv, cv| try std.testing.expectEqual(@as(i8, @intFromFloat(wv)), cv);
}

test "q6: known bytes for codes 1 -1 31 -31" {
    // 6-bit fields: 1 = 000001, -1 = 111111, 31 = 011111, -31 = 100001 (33).
    // v = 1 | 63 << 6 | 31 << 12 | 33 << 18 = 0x85FFC1, so the bytes are C1 FF 85.
    const expected = [_]u8{ 0xC1, 0xFF, 0x85 };
    var w = [_]f32{ 1, -1, 31, -31, 0, 0, 0, 0 };
    var row: [q6gRowBytes(8, 8)]u8 = undefined;
    quantRowQ6G(&w, &row, 8);
    try std.testing.expectEqualSlices(u8, &expected, row[0..3]);
    var codes: [4]i8 = undefined;
    unpackQ6(&expected, &codes);
    try std.testing.expectEqualSlices(i8, &.{ 1, -1, 31, -31 }, &codes);
}

test "q6: matvec stays within the dequantization error of the float product" {
    var prng = std.Random.DefaultPrng.init(0x3a7);
    const rnd = prng.random();
    const n_rows = 37;
    const cols = 256;
    for ([_]usize{ 64, 32 }) |gs| {
        const w = try std.testing.allocator.alloc(f32, n_rows * cols);
        defer std.testing.allocator.free(w);
        for (w) |*v| v.* = rnd.floatNorm(f32);
        const x = try std.testing.allocator.alloc(f32, cols);
        defer std.testing.allocator.free(x);
        for (x) |*v| v.* = rnd.floatNorm(f32);

        const rb = q6gRowBytes(cols, gs);
        const mat = try std.testing.allocator.alloc(u8, n_rows * rb);
        defer std.testing.allocator.free(mat);
        for (0..n_rows) |r| quantRowQ6G(w[r * cols ..][0..cols], mat[r * rb ..][0..rb], gs);

        const y = try std.testing.allocator.alloc(f32, n_rows);
        defer std.testing.allocator.free(y);
        matvecQ6G(mat, n_rows, cols, gs, x, y);

        const dq = try std.testing.allocator.alloc(f32, cols);
        defer std.testing.allocator.free(dq);
        for (0..n_rows) |r| {
            const row = mat[r * rb ..][0..rb];
            dequantRowQ6G(row, gs, dq);
            var yf: f64 = 0;
            var bound: f64 = 0; // each weight's own error (the search may clip the largest)
            for (0..cols) |i| {
                yf += @as(f64, w[r * cols + i]) * @as(f64, x[i]);
                bound += @abs(@as(f64, x[i])) * @abs(@as(f64, w[r * cols + i]) - @as(f64, dq[i]));
            }
            try std.testing.expect(@abs(@as(f64, y[r]) - yf) <= bound + 1e-4 * (1 + @abs(yf)));
            var ed: f64 = 0;
            for (dq, x) |d, xv| ed += @as(f64, d) * @as(f64, xv);
            try std.testing.expect(@abs(@as(f64, y[r]) - ed) <= 1e-4 * (1 + @abs(ed)));
        }
    }
}

test "q6: row sizes" {
    // 64/64: 48 + 2 = 50 -> 64. 4096/64: 3072 + 128 = 3200. 256/32: 192 + 16 = 208 -> 208.
    try std.testing.expectEqual(@as(usize, 64), q6gRowBytes(64, 64));
    try std.testing.expectEqual(@as(usize, 3200), q6gRowBytes(4096, 64));
    try std.testing.expectEqual(@as(usize, 208), q6gRowBytes(256, 32));
    // Gpu.q8gRowBytes(4096, 6) = 4096 + 2 * 64 = 4224.
    try std.testing.expect(q6gRowBytes(4096, 64) < Gpu.q8gRowBytes(4096, 6));
}

test "kernel parameter sizes come from the PTX" {
    if (hal.metal) return error.SkipZigTest;
    const ps = ptxParams(ptx, "mv_warp_bf16").?;
    try std.testing.expectEqualSlices(u8, &.{ 8, 8, 8, 4, 4 }, ps.size[0..ps.n]);
    try std.testing.expect(ptxParams(ptx, "mv_warp_bf") == null);
    try std.testing.expect(ptxParams(".entry k(\n.param .b8 a[16]\n)", "k") == null);
}

test "the sm_61 PTX has every kernel but the tensor-core ones, with the same parameters" {
    if (hal.metal) return error.SkipZigTest;
    var it = std.mem.tokenizeSequence(u8, ptx, ".entry ");
    _ = it.next();
    var n: usize = 0;
    while (it.next()) |rest| {
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '(') orelse continue];
        const a = ptxParams(ptx, name) orelse continue;
        const mma = std.mem.startsWith(u8, name, "vg_mma_") or std.mem.startsWith(u8, name, "vg_flash_") or std.mem.endsWith(u8, name, "_tc");
        const b = ptxParams(ptx61, name) orelse {
            try std.testing.expect(mma);
            continue;
        };
        try std.testing.expect(!mma);
        try std.testing.expectEqualSlices(u8, a.size[0..a.n], b.size[0..b.n]);
        n += 1;
    }
    try std.testing.expect(n > 50);
}

test "ZINC_PTX=61 loads the sm_61 kernels" {
    const g = Gpu.init(std.testing.allocator, 0) catch return error.SkipZigTest;
    defer g.deinit();
    const forced = std.mem.eql(u8, debug_env.ptx() orelse "", "61");
    if (!forced) return @import("../../tests/testkit.zig").skip("set ZINC_PTX=61 to run it", .{});
    try std.testing.expect(!g.hasMma());
    try std.testing.expectError(error.PtxFuncNotFound, B.getFunc(g.mod, "vg_mma_bf16"));
}

test "every Vulkan kernel has its PTX twin's parameter sizes" {
    if (hal.metal) return error.SkipZigTest;
    const V = @import("vulkan/vulkan.zig");
    if (!@import("../../tests/testkit.zig").gpuAllowed() or !V.Backend.init(0)) return error.SkipZigTest;
    const m = try V.Backend.loadModule();
    defer V.Backend.unloadModule(m);
    for (V.table) |e| {
        const name = std.mem.span(e.name);
        if (std.mem.endsWith(u8, name, ".dot")) continue;
        const twin_name: []const u8 = if (std.mem.eql(u8, name, "mv_warp_q4q8_r2") or std.mem.eql(u8, name, "mv_warp_q6q8_r2"))
            "mv_warp_q8q8"
        else if (std.mem.eql(u8, name, "mv_block_q4q8_r2") or std.mem.eql(u8, name, "mv_block_q6q8_r2"))
            "mv_block_q8q8"
        else if (std.mem.eql(u8, name, "mmw_q4q8") or std.mem.eql(u8, name, "mmw_q6q8"))
            "mmw_q8q8"
        else if (std.mem.eql(u8, name, "mmb_q4q8") or std.mem.eql(u8, name, "mmb_q6q8"))
            "mmb_q8q8"
        else if (std.mem.eql(u8, name, "mm_q4q8_tc") or std.mem.eql(u8, name, "mm_q4q8_tc64") or std.mem.eql(u8, name, "mm_q6q8_tc") or std.mem.eql(u8, name, "mm_q6q8_tc64"))
            "mm_q8q8"
        else if (std.mem.startsWith(u8, name, "k_xpf_gu4_res"))
            "k_xpf_gu_res"
        else if (std.mem.startsWith(u8, name, "k_xpf_gu_mix"))
            "k_xpf_gu_mix80"
        else if (std.mem.startsWith(u8, name, "k_xpf_dn_mix"))
            "k_xpf_dn_mix80"
        else if (std.mem.eql(u8, name, "k_xpf_dn_res_tcf"))
            "k_xpf_dn_res"
        else if (std.mem.eql(u8, name, "mm_bf16_tcf"))
            "mm_bf16_tc80"
        else if (std.mem.eql(u8, name, "mm_q8q8_tcf") or std.mem.eql(u8, name, "mm_q4q8_tcf"))
            "mm_q8q8"
        else
            name;
        const want = ptxParams(ptx, twin_name) orelse ptxParams(ptx80, twin_name) orelse ptxParams(@import("nvidia/gpu_mix.zig").ptx, twin_name) orelse ptxParams(@import("nvidia/gpu_mix.zig").ptx80, twin_name) orelse
            (if (std.mem.endsWith(u8, twin_name, "_tc")) ptxParams(ptx, twin_name[0 .. twin_name.len - 3]) else null) orelse
            (if (std.mem.endsWith(u8, twin_name, "_tc64")) ptxParams(ptx, twin_name[0 .. twin_name.len - 5]) else null) orelse
            (if (std.mem.eql(u8, name, "k_topconf") or std.mem.eql(u8, name, "mm_q8q8_tck") or std.mem.eql(u8, name, "k_ksum")) continue else null) orelse // (Vulkan only)
            (if (std.mem.endsWith(u8, twin_name, "_r2")) ptxParams(ptx, twin_name[0 .. twin_name.len - 3]) else null) orelse
            return error.NoPtxTwin;
        var sz: [24]u8 = undefined;
        const f = V.Backend.getFunc(m, e.name) catch |err| {
            // (cooperative-matrix kernels load only where the device has them)
            if (std.mem.indexOf(u8, name, "_tc") != null and !V.Backend.info().?.has_fp16_mma) continue;
            return err;
        };
        const n = V.Backend.paramSizes(f, &sz).?;
        std.testing.expectEqualSlices(u8, want.size[0..want.n], sz[0..n]) catch |err| {
            std.debug.print("kernel {s}\n", .{name});
            return err;
        };
    }
}

test "every CUDA kernel but the listed CUDA-only ones is in the Vulkan manifest" {
    if (hal.metal) return error.SkipZigTest;
    const V = @import("vulkan/vulkan.zig");
    // shape-specialized matvecs (off on Vulkan), the vision tower (CPU on Vulkan), GPU routing (off by default),
    // the fused mv_spec kernels and k_route_t (their unfused twins run on Vulkan)
    const cuda_only = [_][]const u8{ "mvs_", "mms_", "vg_", "k_xroute", "k_xland", "k_xloop_", "k_hc_up_mix", "k_hc_up_mix_ref", "k_mv_silu_q8_512", "k_mv_silu_q4_512", "k_mv_silu_q6_512", "k_top", "k_i8_to_bf16", "k_route_ref", "k_route_t", "k_gdn_conv_head_rowsn", "k_attn_topl", "k_attn_topf", "k_attn_score2", "k_tl_gu", "k_xe_g_", "k_xe_tp", "k_attn_prep_rows", "k_attn_score_rows", "k_attn_score8_rows", "k_attn_topk_rows", "k_attn_attend_rows", "k_attn_attend4_rows", "k_attn_combine_rows", "ds2_" };
    var it = std.mem.splitSequence(u8, ptx, ".entry ");
    _ = it.next();
    next: while (it.next()) |rest| {
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '(') orelse continue];
        for (cuda_only) |p| if (std.mem.startsWith(u8, name, p)) continue :next;
        for (V.table) |e| if (std.mem.eql(u8, std.mem.span(e.name), name)) continue :next;
        std.debug.print("{s}: no Vulkan kernel (src/engine/hardware/vulkan/kernels.zig)\n", .{name});
        return error.NoVulkanTwin;
    }
}

test "every local header included by matvec.cu under ZINC_HIP is in hip_headers" {
    const Sources = struct {
        fn hasHeader(name: []const u8) bool {
            for (hip_headers) |h| if (std.mem.eql(u8, std.mem.span(h.name), name)) return true;
            return false;
        }
        fn checkText(text: []const u8) !void {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const t = std.mem.trim(u8, line, " \t\r");
                if (!std.mem.startsWith(u8, t, "#include \"")) continue;
                const rest = t["#include \"".len..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
                const inc = rest[0..end];
                if (std.mem.eql(u8, inc, "vision.cu")) continue; // guarded by #ifndef ZINC_HIP
                if (!hasHeader(inc)) {
                    std.debug.print("HIP header missing from gpu.zig hip_headers: {s}\n", .{inc});
                    return error.MissingHipHeader;
                }
            }
        }
    };
    try Sources.checkText(hip_src);
    for (hip_headers) |h| try Sources.checkText(std.mem.span(h.text));
}

test "PTX override without the core kernels falls back to the builtin PTX" {
    // A stale ZINC_PTX_DIR/matvec.ptx loads fine as a module but lacks kernels Gpu.init
    // needs; it must be rejected (probe) instead of failing init with PtxFuncNotFound.
    if (hal.metal or hal.vulkan() or hal.hip) return error.SkipZigTest;
    if (!B.init(0)) return error.SkipZigTest;
    defer B.shutdown();
    const d = B.info() orelse return error.SkipZigTest;
    if (d.cc_major * 10 + d.cc_minor < 75) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bogus: [:0]const u8 = ".version 7.0\n.target sm_80\n.address_size 64\n.visible .entry vec_add_f32(.param .u64 p) { ret; }\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "matvec.ptx", .data = bogus });
    var dirbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dirpath = try std.fmt.bufPrint(&dirbuf, "{s}/{s}", .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path });
    const envx = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var dirz: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    @memcpy(dirz[0..dirpath.len], dirpath);
    dirz[dirpath.len] = 0;
    _ = envx.setenv("ZINC_PTX_DIR", &dirz, 1);
    debug_env.resetForTest();
    defer {
        _ = envx.unsetenv("ZINC_PTX_DIR");
        debug_env.resetForTest();
    }
    var src: [:0]const u8 = ptx;
    var owned = false;
    var mma_ok = false;
    const m = Gpu.loadMod(std.testing.allocator, &src, &owned, &mma_ok) orelse return error.SkipZigTest;
    defer B.unloadModule(m);
    try std.testing.expect(!owned); // bogus override rejected: builtin PTX in use
    try std.testing.expectEqual(@as([:0]const u8, ptx).ptr, src.ptr);
    if (owned) std.testing.allocator.free(src);
}

test "graph records read a u32 as 4 bytes and hash pointers in full" {
    var ps: Params = .{ .n = 2 };
    ps.size[0] = 8;
    ps.size[1] = 4;
    const sig = struct {
        fn f(p: Params, ptr: u64, n: *[2]u32) [2]u64 {
            var pl: Gpu.Pending = undefined;
            var h = std.hash.Wyhash.init(0);
            var pp = ptr;
            var params = [_]?*anyopaque{ &pp, &n[0] };
            Gpu.record(&pl, &h, p, &params);
            return .{ h.final(), pl.vals[1] };
        }
    }.f;
    var n = [2]u32{ 7, 0xdeadbeef }; // the word after the u32 must not be read
    const a = sig(ps, 0x1_0000_1000, &n);
    try std.testing.expectEqual(@as(u64, 7), a[1]);
    // same low 32 bits, another pointer: another graph
    try std.testing.expect(a[0] != sig(ps, 0x2_0000_1000, &n)[0]);
    n[1] = 0;
    try std.testing.expectEqual(a[0], sig(ps, 0x1_0000_1000, &n)[0]);
}

test "every kernel gpu.zig asks for by name is in the Metal library, or listed as not ported" {
    const metal = @import("apple/metal.zig").source;
    // not in MSL yet (docs/32 §3): each is behind a !hal.metal / hasTc / CUDA-only gate
    const unported = [_][]const u8{
        "k_hc_up_mix4",     "k_hc_up_mix4_q6", "k_mv_silu_q4_512_r2", "k_mv_silu_q6_512_r2", "k_mv_silu_q8_512_r2", "k_q4_unpack",
        "k_q6_unpack",      "k_rows_scatter",  "mm_hc_up_mix",        "mm_hc_up_mix_tc",     "mm_q4q8_tc",          "mm_q4q8_tc64",
        "mm_q6q8_tc",       "mm_q6q8_tc64",    "mm_q8q8_tc",          "mm_q8q8_tc64",        "mv_block_q4q8_r2",    "mv_block_q6q8_r2",
        "mv_block_q8q8_r2", "mv_warp_q4q8_r2", "mv_warp_q6q8_r2",     "mv_warp_q8q8_r2",     "mm_q8q8_tck",         "k_ksum",
    };
    const src = @embedFile("gpu.zig");
    const pre = "self.func(\"";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, pre)) |at| {
        const a = at + pre.len;
        const e = std.mem.indexOfScalarPos(u8, src, a, '"') orelse break;
        i = e;
        const name = src[a..e];
        if (name.len > 60 or std.mem.indexOfScalar(u8, name, '\\') != null) continue;
        if (src[e + 1] != ')') continue; // the first part of a name put together with ++
        var key: [96]u8 = undefined;
        const k = std.fmt.bufPrint(&key, "kernel void {s}(", .{name}) catch continue;
        if (std.mem.indexOf(u8, metal, k) != null) continue;
        const listed = for (unported) |u| {
            if (std.mem.eql(u8, u, name)) break true;
        } else false;
        if (!listed) {
            std.debug.print("gpu.zig asks for {s}, which the Metal library does not define\n", .{name});
            return error.NotInMetal;
        }
    }
}
