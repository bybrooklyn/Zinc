//! `zn bench step`: the device decode step (devstep.zig) on random weights of the real
//! shapes, no model needed: one GDN-GDN-GDN-attention period (ZINC_BENCH_LAYERS) and a
//! quarter of the vocabulary (ZINC_BENCH_VOCAB), a 128 MB expert cache: about 0.5 GB of
//! VRAM. Prints ms a token with graphs, the handoff by copies against by kernels (a token,
//! and one handoff alone), the segments' GPU time and the GPU's idle time, then each
//! kernel's time and bandwidth, scaled to 40 layers and the full lm_head. `defer` and
//! `streams`: step_modes.zig instead. ZINC_BENCH_XCOPIES: distinct expert copies (default 1,
//! cache-resident; 64 or more make the CPU experts read memory as the real model's do).
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const engine = @import("../../../engine/models/qwen4/model.zig");
const Mat = @import("../../../engine/hardware/cpu/mat.zig").Mat;
const prof = @import("../../../engine/hardware/gpu_prof.zig");
const handoff = @import("../../../engine/text_generation/one_step/handoff.zig");
const Gpu = engine.Gpu;
const Config = engine.Config;
const bpx = @import("../../../engine/experts/loading/bpx.zig");
const bp3 = @import("../../../model_files/quantization/formats/bp3.zig");
const q4 = @import("../../../model_files/quantization/formats/q4.zig");

const D = @import("../../../engine/models/qwen4/descr.zig").qwen4_35b_a3b; // the shapes benched
const H = D.hidden;
// (peak bandwidth comes from the device in run(); no card constant here)
const full_vocab = 248320;

var seed: u64 = 0x9e3779b97f4a7c15;
fn next() u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

/// rows x cols of bf16 near +-2^-6 (random sign and mantissa).
fn bf16(a: std.mem.Allocator, rows: usize, cols: usize) !Mat {
    const v = try a.alloc(u16, rows * cols);
    for (v) |*x| {
        const r = next();
        x.* = @intCast((r & 0x8000) | ((121 + (r >> 16) % 2) << 7) | ((r >> 24) & 0x7f));
    }
    return .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(v) };
}

/// rows x cols already int8 per 64 (q8r64), as a package stores the lm_head.
fn q8(a: std.mem.Allocator, rows: usize, cols: usize) !Mat {
    const rb = Gpu.q8RowBytes(cols);
    const v = try a.alloc(u8, rows * rb);
    for (0..rows) |r| {
        const row = v[r * rb ..][0..rb];
        for (row[0..cols]) |*x| x.* = @truncate(next());
        const sc: u16 = @bitCast(@as(f16, 0.0005));
        for (0..cols / 64) |g| std.mem.writeInt(u16, row[cols + 2 * g ..][0..2], sc, .little);
        @memset(row[cols + cols / 32 ..], 0);
    }
    return .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = v };
}

fn vec(a: std.mem.Allocator, n: usize, v: f32) ![]f32 {
    const s = try a.alloc(f32, n);
    @memset(s, v);
    return s;
}

fn hyper(a: std.mem.Allocator, c: *const Config, inject: bool) !@import("../../../engine/models/qwen4/hyper.zig").Hyper {
    const h4 = H * c.hc_count;
    return .{ .norm1p = try vec(a, h4, 1), .down = try bf16(a, c.hc_lowrank, h4), .up = try bf16(a, h4, c.hc_lowrank), .inject = if (inject) try bf16(a, c.hc_count, h4) else null };
}

fn config(kinds: []const engine.LayerKind, vocab: usize) Config {
    return .{
        .vocab_size = vocab,
        .hidden_size = H,
        .layer_kinds = kinds,
        .rms_norm_eps = 1e-6,
        .eos_token_id = 0,
        .hc_count = D.hc,
        .hc_lowrank = D.hc_lowrank,
        .conv_kernel = D.conv_kernel,
        .num_k_heads = D.k_heads,
        .k_head_dim = D.k_dim,
        .num_v_heads = D.v_heads,
        .v_head_dim = D.v_dim,
        .gate_act = .sigmoid,
        .num_heads = D.q_heads,
        .num_kv_heads = D.kv_heads,
        .head_dim = D.head_dim,
        .rope_theta = 1e7,
        .rotary_dim = 64,
        .idx_heads = D.idx_heads,
        .idx_head_dim = D.idx_head_dim,
        .idx_budget = 2048,
        .idx_group = D.idx_group,
        .num_experts = D.experts,
        .top_k = D.top_k,
        .moe_inter = D.moe_inter,
        .shared_inter = D.shared_inter,
        .norm_topk_prob = true,
        .ple_layer_ids = &.{},
        .ple_embed_dim = H,
        .ple_conv_kernel = 4,
        .ngram_size = 3,
        .heads_per_ngram = 8,
    };
}

/// Random bitplane experts (bp3 gate_up, q4 down): `ncopy` of them, expert e the e % ncopy
/// th, shared by every layer.
fn experts(a: std.mem.Allocator, n: usize, ncopy: usize) !bpx.Layer {
    const I = D.moe_inter;
    const gu = try a.alloc(bpx.XMat, n);
    const dn = try a.alloc(bpx.XMat, n);
    for (0..@min(ncopy, n)) |k| {
        const gp = try a.alignedAlloc(u8, .@"64", 2 * I / 8 * (H / 128) * bp3.tile_bytes + 4); // kernels read 4 past
        const gs = try a.alignedAlloc(u16, .@"64", 2 * I * (H / 128));
        const dp = try a.alignedAlloc(u8, .@"64", H / 8 * (I / 128) * q4.tile_bytes);
        const ds = try a.alignedAlloc(u16, .@"64", H * (I / 128));
        for (gp) |*x| x.* = @truncate(next());
        for (dp) |*x| x.* = @truncate(next());
        @memset(gs, @bitCast(@as(f16, 0.01)));
        @memset(ds, @bitCast(@as(f16, 0.01)));
        var e = k;
        while (e < n) : (e += ncopy) {
            gu[e] = .init(.bp3, 2 * I, H, gp.ptr, gs.ptr);
            dn[e] = .init(.q4, H, I, dp.ptr, ds.ptr);
        }
    }
    return .{ .gu = gu, .dn = dn };
}

/// The model: real trunk shapes; bitplane experts (one shared copy, or one an expert).
pub fn build(gpa: std.mem.Allocator, n_layers: usize, vocab: usize, ncopy: ?usize) !engine.Model {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const kinds = try a.alloc(engine.LayerKind, n_layers);
    for (kinds, 0..) |*k, i| k.* = if (i % 4 == 3) .indexed_attention else .linear_attention;
    const c = config(kinds, vocab);
    const vd = D.v_heads * D.v_dim;
    const cd = 2 * D.k_heads * D.k_dim + vd;
    const nv = D.v_heads;
    const hd = D.head_dim;
    const none: Mat = .{ .enc = .bf16, .rows = 0, .cols = H, .data = &.{} };
    const bp = try experts(a, c.num_experts, ncopy orelse @max(1, debug_env.benchXcopies()));
    const layers = try a.alloc(engine.Layer, n_layers);
    for (layers, kinds) |*l, k| {
        l.* = .{ .kind = k, .attn_hc = try hyper(a, &c, true), .mlp_hc = try hyper(a, &c, true), .moe = .{
            .router = try bf16(a, c.num_experts, H),
            .gate_up = none,
            .down = none,
            .sh_gate = try bf16(a, c.shared_inter, H),
            .sh_up = try bf16(a, c.shared_inter, H),
            .sh_down = try bf16(a, H, c.shared_inter),
            .sh_scale = try bf16(a, 1, H),
            .bp = bp,
        } };
        if (k == .linear_attention) l.gdn = .{
            .qkv = try bf16(a, cd, H),
            .z = try bf16(a, vd, H),
            .a = try bf16(a, nv, H),
            .b = try bf16(a, nv, H),
            .out = try bf16(a, H, vd),
            .conv = try vec(a, cd * D.conv_kernel, 0.25),
            .a_exp = try vec(a, nv, 0.5),
            .dt_bias = try vec(a, nv, 0),
            .norm = try vec(a, D.v_dim, 1),
        } else l.attn = .{
            .q = try bf16(a, 2 * D.q_heads * hd, H),
            .k = try bf16(a, D.kv_heads * hd, H),
            .v = try bf16(a, D.kv_heads * hd, H),
            .o = try bf16(a, H, D.q_heads * hd),
            .q_norm1p = try vec(a, hd, 1),
            .k_norm1p = try vec(a, hd, 1),
            .idx = try bf16(a, (D.idx_heads + 1) * D.idx_head_dim, H),
            .idx_q1p = try vec(a, D.idx_head_dim, 1),
            .idx_k1p = try vec(a, D.idx_head_dim, 1),
        };
    }
    const head = try q8(a, vocab, H);
    const inv = try a.alloc(f32, c.rotary_dim / 2);
    for (inv, 0..) |*f, i| f.* = 1.0 / std.math.pow(f32, 1e7, @as(f32, @floatFromInt(2 * i)) / 64.0);
    return .{ .arena = arena, .cfg = c, .embed = head, .lm_head = head, .mixer = try hyper(a, &c, false), .layers = layers, .inv_freq = inv };
}

fn ms(ns: u64, n: usize) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6 / @as(f64, @floatFromInt(n));
}

const setenv = @import("../../../operating_systems/pc.zig").setenv;

const Run = struct { wall: u64, moe: u64, wait: u64, fill: u64, launches: u64, waits: u64 };

fn steps(model: *const engine.Model, st: *engine.State, n: usize, salt: usize) !Run {
    const gpu = st.gpu.?;
    const l0 = gpu.launches;
    const t0 = gpu.trips;
    const p0 = st.step_prof;
    const w0 = Gpu.now();
    for (0..n) |i| _ = try model.step(st, @intCast((i * 104729 + salt) % model.cfg.vocab_size), true);
    const p = st.step_prof;
    return .{ .wall = Gpu.now() - w0, .moe = p.moe - p0.moe, .wait = p.wait - p0.wait, .fill = p.fill - p0.fill, .launches = (gpu.launches - l0) / n, .waits = (gpu.trips - t0) / n };
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    defer out.flush() catch {};
    if (libc.getenv("ZINC_XCACHE_MB") == null) _ = setenv("ZINC_XCACHE_MB", "128", 0);
    _ = setenv("ZINC_XCACHE_SEED", "0", 0); // random experts: keep the real model's saved counts
    const gpu = Gpu.init(gpa, 0) catch {
        try out.writeAll("zn bench step: no GPU (CUDA or Vulkan)\n");
        return 1;
    };
    defer gpu.deinit();
    {
        var tb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try out.print("tune file {s}: {d} picks\n", .{ gpu.tunePath(&tb) catch "(none)", gpu.spec.tuned.count() });
    }
    const n_layers = debug_env.benchLayers();
    const vocab = debug_env.benchVocab() orelse full_vocab / 4;
    const rep = args.len > 0 and std.mem.eql(u8, args[0], "repeat");
    var model = try build(gpa, n_layers, vocab, if (rep) 16 else null); // (other experts give other sums)
    defer model.deinit();
    if (rep) gpu.spec.model = engine.descr.match(&model.cfg); // the kernels serve takes
    const bf = debug_env.benchBf16(); // trunk in bf16, not int8
    const s = try engine.offload.upload(gpu, &model, .{ .reserve = 0, .q8 = !bf, .classes = false });
    if (s.skipped_bytes > 0) {
        try out.print("zn bench step: {d} MB did not fit in VRAM\n", .{s.skipped_bytes >> 20});
        return 1;
    }
    if (rep) {
        const pool = try engine.Pool.create(gpa, io, debug_env.benchThreads());
        defer pool.destroy();
        try @import("step_repeat.zig").run(gpa, &model, gpu, pool, out);
        return 0;
    }
    const dev = try engine.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    const pool = try engine.Pool.create(gpa, io, debug_env.benchThreads());
    defer pool.destroy();
    st.pool = pool;
    st.gpu = gpu;
    try dev.push(&st);
    st.dev = dev;
    const ctx = std.fmt.parseInt(usize, debug_env.benchCtx() orelse "", 10) catch 1024;
    for (0..ctx) |i| _ = try model.step(&st, @intCast((i * 7919) % vocab), false);
    const f_l = @as(f64, @floatFromInt(n_layers));
    try out.print("{d} layers, vocab {d}, {d} MB of weights ({s}), context {d}\n", .{ n_layers, vocab, s.bytes >> 20, if (bf) "bf16" else "int8", ctx });
    if (args.len > 0) {
        const modes = @import("step_modes.zig");
        const r = debug_env.benchSteps() orelse 64;
        if (std.mem.eql(u8, args[0], "defer")) try modes.deferSweep(gpa, &model, &st, dev, r, out) else if (std.mem.eql(u8, args[0], "streams")) try modes.streams(gpa, &model, dev, pool, r, out) else if (std.mem.eql(u8, args[0], "rounds")) try @import("step_rounds.zig").run(gpa, &model, &st, dev, out) else {
            try out.writeAll("zn bench step [defer|streams|rounds|repeat]\n");
            return 1;
        }
        return 0;
    }

    const reps = debug_env.benchSteps() orelse 64;
    if (debug_env.benchHits()) |v| return @import("step_hits.zig").run(gpa, &model, &st, v, reps, out);
    _ = try steps(&model, &st, 8, 1);
    const g = try steps(&model, &st, reps, 2);
    try out.print("graphs: {d:.3} ms a token: CPU experts {d:.3}, router waits {d:.3}, cache fills {d:.3}; {d} launches, {d} waits\n", .{ ms(g.wall, reps), ms(g.moe, reps), ms(g.wait, reps), ms(g.fill, reps), g.launches, g.waits });
    try abHandoff(&model, &st, reps, out);
    for ([_]u64{ 0, 300 }) |us| try handoffLoop(gpu, out, us);

    // each segment timed whole: the GPU's part of the wall time, and its idle part (the
    // CPU's experts past the shared expert, token-boundary work, the handoffs, events)
    prof.segs = true;
    prof.reset();
    const sg = try steps(&model, &st, reps, 3);
    prof.segs = false;
    prof.collect();
    const segs = try prof.entries(gpa);
    var busy: f64 = 0;
    for (segs) |r| {
        if (r.t.n == 0) continue;
        busy += r.t.ms / @as(f64, @floatFromInt(reps));
        try out.print("  {s:<30} {d:>4} a token {d:>8.3} ms\n", .{ r.k, r.t.n / reps, r.t.ms / @as(f64, @floatFromInt(reps)) });
    }
    gpa.free(segs);
    const idle = ms(sg.wall, reps) - busy;
    try out.print("  GPU idle: {d:.3} ms a token\n", .{idle});

    try copies(gpa, gpu, out);

    // each kernel timed with events (graphs off, launches queued behind a spin)
    prof.on = true;
    prof.reset();
    const preps = 8;
    _ = try steps(&model, &st, preps, 4);
    prof.on = false;
    prof.collect();
    const rows = try prof.entries(gpa);
    defer gpa.free(rows);
    var kb: [32]u8 = undefined;
    const head_key = try std.fmt.bufPrint(&kb, " {d}x", .{vocab});
    var gpu_ms: f64 = 0;
    var est: f64 = 0;
    var lost: f64 = 0;
    // The card's real DRAM peak (memory clock x bus width from the device); %peak and
    // the floor are meaningless on any other card, and this bench runs on all of them.
    const peak_gbs = peakOf(gpu);
    try out.print("kernel times are un-overlapped sums (events per launch, graphs off): they exceed the graph wall time and must not be read as it. Peak {d:.0} GB/s from the device.\n", .{peak_gbs});
    try out.writeAll("kernel (a token, this rig)                calls     us     MB  %peak  40L:us  over\n");
    for (rows) |r| {
        if (r.t.n == 0 or std.mem.startsWith(u8, r.k, "graph")) continue;
        const t = r.t.ms / preps;
        gpu_ms += t;
        const mb = bytesOf(r.k) / 1e6 * @as(f64, @floatFromInt(r.t.n)) / preps;
        const scale = if (std.mem.indexOf(u8, r.k, head_key) != null) full_vocab / @as(f64, @floatFromInt(vocab)) else 40 / f_l;
        const floor = if (peak_gbs > 0) mb / peak_gbs else 0; // ms at full bandwidth (0: peak unknown)
        est += t * scale;
        lost += @max(0, t - floor) * scale;
        try out.print("  {s:<40} {d:>5} {d:>6.1} {d:>6.1} {d:>6.0} {d:>7.0} {d:>5.0}\n", .{ r.k, r.t.n / preps, t * 1e3, mb, if (floor > 0) 100 * floor / t else 0, t * scale * 1e3, @max(0, t - floor) * scale * 1e3 });
    }
    try out.print("kernels (un-overlapped sum) {d:.3} ms a token here; 40 layers and the full lm_head ~{d:.2} ms un-overlapped, {d:.2} of it above the bandwidth floor\n", .{ gpu_ms, est, lost });
    try out.print("graph wall time (segments above) is the token time; the kernel sum is not\n", .{});
    return 0;
}

/// ms a token with the handoff by copies and stream waits, then by kernels and a flag:
/// 25 rounds of each, interleaved (the GPU is shared); medians and the paired difference.
fn abHandoff(model: *const engine.Model, st: *engine.State, reps: usize, out: *std.Io.Writer) !void {
    const keep = handoff.sync;
    defer handoff.sync = keep;
    const n = 25;
    var t: [3][n]f64 = undefined;
    var wins: usize = 0;
    for (0..n) |r| {
        for (0..2) |k| {
            handoff.sync = k == 0;
            _ = try steps(model, st, 4, 1); // the other mode's graphs are recorded again
            const g = try steps(model, st, reps, 5 + r);
            t[k][r] = ms(g.wall, reps);
        }
        t[2][r] = t[0][r] - t[1][r];
        wins += @intFromBool(t[2][r] > 0);
    }
    for (&t) |*x| std.mem.sort(f64, x, {}, std.sort.asc(f64));
    try out.print("handoff A/B (medians of {d}): sync {d:.3} ms a token, kernels {d:.3}; kernels faster by {d:.3} (in {d} of {d})\n", .{ n, t[0][n / 2], t[1][n / 2], t[2][n / 2], wins, n });
}

/// One handoff alone (put y, a kernel of `spin` us, get x and the router logits): us over
/// the kernel, by copies and by kernels; blocks interleaved, the median handoff.
fn handoffLoop(gpu: *Gpu, out: *std.Io.Writer, spin: u64) !void {
    const hal = @import("../../../engine/hardware/hal.zig");
    const keep = handoff.sync;
    defer handoff.sync = keep;
    var ring = try hal.Backend.allocHostRing((2 * H + 256) * 4);
    defer hal.Backend.freeHostRing(&ring);
    gpu.hand.map(ring);
    defer gpu.hand.unmap(ring);
    const h = @as([*]f32, @ptrCast(@alignCast(ring.host_ptr.?)))[0 .. 2 * H + 256];
    const dx = try gpu.allocF32(H + 256);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(H);
    defer gpu.freeDev(dy);
    const k = try gpu.func("k_add");
    const ks = try gpu.func("k_spin");
    const iters = 600;
    var t: [2][iters]f64 = undefined;
    for (0..iters / 40) |r| for (0..2) |m| {
        handoff.sync = m == 0;
        for (0..56) |i| {
            const t0 = Gpu.now();
            gpu.stepBeginAt(20);
            try gpu.put(dy, h[H + 256 ..]);
            var ns = spin * 1000;
            var ps = [_]?*anyopaque{&ns};
            if (spin > 0) try gpu.launch(ks, .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &ps);
            var py = dx;
            var px = dy;
            var n: u32 = H;
            var p = [_]?*anyopaque{ &py, &px, &n };
            try gpu.launch(k, .{ H / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
            try gpu.get(h[0 .. H + 256], dx);
            // the first 16: the other mode's graph is recorded again
            if (i >= 16) t[m][r * 40 + i - 16] = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3 - @as(f64, @floatFromInt(spin));
        }
    };
    for (&t) |*x| std.mem.sort(f64, x, {}, std.sort.asc(f64));
    try out.print("one handoff behind a {d} us kernel (median of {d}): copies {d:.1} us, kernels {d:.1} us over it\n", .{ spin, iters, t[0][iters / 2], t[1][iters / 2] });
}

/// Device -> host copies on an idle GPU (best of 50): the handoff's x and router logits,
/// the attention mirror's new KV rows, a full logits row and a speculative round's nine.
fn copies(gpa: std.mem.Allocator, gpu: *Gpu, out: *std.Io.Writer) !void {
    const hal = @import("../../../engine/hardware/hal.zig");
    const n = 9 * full_vocab;
    const dev = try gpu.allocF32(n);
    defer gpu.freeDev(dev);
    const page = try gpa.alloc(f32, n);
    defer gpa.free(page);
    var pin = try hal.Backend.allocHostRing(n * 4);
    defer hal.Backend.freeHostRing(&pin);
    const pinned = @as([*]f32, @ptrCast(@alignCast(pin.host_ptr.?)))[0..n];
    try out.writeAll("copies to the host (idle GPU, best of 50):");
    for ([_]struct { []const u8, usize }{ .{ "x+router", H + 256 }, .{ "KV rows", 5 * 1024 }, .{ "logits", full_vocab }, .{ "9 logits", n } }) |e| {
        for ([_][]f32{ pinned, page }, 0..) |buf, k| {
            var best: u64 = std.math.maxInt(u64);
            for (0..50) |_| {
                const t0 = Gpu.now();
                try gpu.get(buf[0..e[1]], dev);
                best = @min(best, Gpu.now() - t0);
            }
            try out.print(" {s} {s} {d:.0} us,", .{ e[0], if (k == 0) "pinned" else "pageable", @as(f64, @floatFromInt(best)) / 1e3 });
        }
    }
    // a greedy round instead: each row's argmax, its ids down, then one row
    var d: engine.devstep.Dev = undefined;
    d.gpu = gpu;
    d.k_argmax = null;
    const part = try gpu.allocF32(9 * 64 + 9);
    defer gpu.freeDev(part);
    for ([_]u32{ 2, 9 }) |rows| {
        var best: u64 = std.math.maxInt(u64);
        for (0..50) |_| {
            const t0 = Gpu.now();
            try @import("../../../engine/speculative_decoding/checking/round_dev.zig").argmax(&d, dev, full_vocab, rows, part, part + 9 * 64 * 4);
            try gpu.get(page[0..rows], dev);
            try gpu.get(page[0..full_vocab], dev);
            best = @min(best, Gpu.now() - t0);
        }
        try out.print(" argmax of {d} rows + ids + one row {d:.0} us,", .{ rows, @as(f64, @floatFromInt(best)) / 1e3 });
    }
    try out.writeAll("\n");
}

test "the bench model matches its descriptor, a wrong layer pattern does not" {
    const descr = @import("../../../engine/models/qwen4/descr.zig");
    const kinds = [_]engine.LayerKind{ .linear_attention, .linear_attention, .linear_attention, .indexed_attention };
    try std.testing.expect(descr.match(&config(&kinds, 1000)) == &descr.all[0]);
    const bad = [_]engine.LayerKind{ .indexed_attention, .linear_attention };
    try std.testing.expect(descr.match(&config(&bad, 1000)) == null);
}

/// The device's DRAM peak in GB/s: memory clock x bus width (hal.DevInfo). 0 only when
/// the backend does not report it (never on CUDA); the %peak column then reads 0.
fn peakOf(gpu: *Gpu) f64 {
    _ = gpu;
    const hal = @import("../../../engine/hardware/hal.zig");
    const info = hal.Backend.info() orelse return 0;
    return info.peakGbs() orelse 0;
}

test "bytesOf prices q8 and bf16 launches by their shapes, 0 for unknown and headless keys" {
    const expect = std.testing.expectEqual;
    const rb = @import("../../../engine/hardware/cpu/mat.zig").q8RowBytes(2048);
    try expect(@as(f64, @floatFromInt(512 * rb)), bytesOf("k_q8 512 x 2048"));
    try expect(@as(f64, 512 * 2048 * 2), bytesOf("k_bf16 512 x 2048"));
    try expect(@as(f64, 2 * 32 * 128 * 128 * 4), bytesOf("k_gdn_conv_head1n"));
    try expect(@as(f64, 0), bytesOf("k_add"));
    try expect(@as(f64, 0), bytesOf(""));
    try expect(@as(f64, 0), bytesOf("k_q8")); // no shape to price
    try expect(@as(f64, 0), bytesOf("k_q8 x 2048")); // rows do not parse: 0
    try expect(@as(f64, 0), bytesOf("k_q8 512 x 0")); // zero cols: unpriced, not a free launch
    try expect(@as(f64, 0), bytesOf("k_bf16 0 x 2048"));
}

test "bf16 and q8 builders fill their layout, zero rows in and out" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rb = Gpu.q8RowBytes(128);
    try testing.expectEqual(@as(usize, 144), rb); // 128 data + 4 of scales, padded to 16
    const b = try bf16(a, 3, 5);
    try testing.expectEqual(@as(usize, 30), b.data.len); // data is bytes: 2 per bf16
    try testing.expectEqual(@as(usize, 3), b.rows);
    try testing.expectEqual(@as(usize, 5), b.cols);
    try testing.expectEqual(@as(usize, 0), (try bf16(a, 0, 5)).data.len);
    const q = try q8(a, 2, 128);
    try testing.expectEqual(@as(usize, 2), q.rows);
    try testing.expectEqual(@as(usize, 128), q.cols);
    try testing.expectEqual(@as(usize, 2 * Gpu.q8RowBytes(128)), q.data.len);
    const sc: u16 = @bitCast(@as(f16, 0.0005));
    for (0..2) |r| {
        const row = q.data[r * Gpu.q8RowBytes(128) ..][0..Gpu.q8RowBytes(128)];
        try testing.expectEqual(sc, std.mem.readInt(u16, row[128..][0..2], .little));
        try testing.expectEqual(sc, std.mem.readInt(u16, row[130..][0..2], .little));
        try testing.expectEqual(@as(u8, 0), row[Gpu.q8RowBytes(128) - 1]);
    }
    try testing.expectEqual(@as(usize, 0), (try q8(a, 0, 128)).data.len);
}

test "build makes the descriptor's per-layer shapes for any layer pattern" {
    const testing = std.testing;
    var m = try build(testing.allocator, 2, 1000, 5);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1000), m.cfg.vocab_size);
    try testing.expectEqual(@as(usize, 2), m.layers.len);
    const bp = m.layers[0].moe.bp orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, D.experts), bp.gu.len);
    try testing.expectEqual(@as(usize, D.experts), bp.dn.len);
    // ncopy=5: experts share the copy e % 5
    try testing.expectEqual(bp.gu[0].data, bp.gu[5].data);
    try testing.expect(bp.gu[0].data != bp.gu[1].data);
    try testing.expectEqual(@as(usize, 2 * D.moe_inter), bp.gu[1].rows);
    try testing.expectEqual(@as(usize, D.hidden), bp.gu[1].cols);
    try testing.expectEqual(@as(usize, D.hidden), bp.dn[1].rows);
    try testing.expectEqual(@as(usize, D.moe_inter), bp.dn[1].cols);
    // layer 0 is linear, layer 3 of 4 would be indexed: here layer 1 is also linear (i % 4 == 3)
    try testing.expect(m.layers[0].kind == .linear_attention);
    try testing.expect(m.layers[0].gdn != null and m.layers[0].attn == null);
    try testing.expectEqual(@as(usize, D.hc * D.hidden), m.layers[0].mlp_hc.up.rows);
    try testing.expectEqual(@as(usize, D.hc_lowrank), m.layers[0].mlp_hc.up.cols);
    try testing.expectEqual(@as(usize, D.hc_lowrank), m.layers[0].mlp_hc.down.rows);
    try testing.expectEqual(@as(usize, D.experts), m.layers[0].moe.router.rows);
    try testing.expectEqual(@as(usize, 2 * D.k_heads * D.k_dim + D.v_heads * D.v_dim), m.layers[0].gdn.?.qkv.rows);
}

test "build with four layers puts indexed attention at index 3, mixer has no inject" {
    const testing = std.testing;
    var m = try build(testing.allocator, 4, 1000, 1);
    defer m.deinit();
    try testing.expect(m.layers[3].kind == .indexed_attention);
    try testing.expect(m.layers[3].attn != null and m.layers[3].gdn == null);
    try testing.expect(m.layers[2].kind == .linear_attention);
    try testing.expect(m.mixer.inject == null);
    try testing.expect(m.layers[0].attn_hc.inject != null);
    try testing.expectEqual(@as(usize, 2 * D.q_heads * D.head_dim), m.layers[3].attn.?.q.rows); // q and its gate
    try testing.expectEqual(@as(usize, 1000), m.lm_head.rows);
    try testing.expectEqual(@as(usize, D.hidden), m.lm_head.cols);
    try testing.expectEqual(@as(usize, 32), m.inv_freq.len);
}

/// Weight (and GDN state) bytes a launch reads, from its profile key; 0 if unknown.
fn bytesOf(k: []const u8) f64 {
    var it = std.mem.tokenizeAny(u8, k, " x");
    const name = it.next() orelse return 0;
    const r = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0;
    const c = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0;
    if (std.mem.indexOf(u8, name, "q8") != null and c > 0) return @floatFromInt(r * Gpu.q8RowBytes(c));
    if (std.mem.indexOf(u8, name, "bf16") != null and c > 0) return @floatFromInt(r * c * 2);
    if (std.mem.eql(u8, name, "k_gdn_conv_head1n")) return 2 * 32 * 128 * 128 * 4; // state in and out
    return 0;
}
