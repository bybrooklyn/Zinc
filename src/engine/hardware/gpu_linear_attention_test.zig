//! Linear attention (GDN) on the card against the processor's.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const Gpu = @import("gpu.zig").Gpu;
const hal = @import("hal.zig");
const offload = @import("../experts/loading/offload.zig");
const model_zig = @import("../models/qwen4/model.zig");
const tiny = @import("../../tests/testdata.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
const gpuOrSkip = gpu_test.gpuOrSkip;
const expectQ8Bias = gpu_test.expectQ8Bias;

test "prefill with the GDN recurrence on the GPU matches the CPU prefill" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try model_zig.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tiny.golden, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("tokens").?.array.items;
    const toks = try gpa.alloc(u32, items.len);
    defer gpa.free(toks);
    for (items, toks) |v, *t| t.* = @intCast(v.integer);

    var cpu = try model_zig.State.init(gpa, &model);
    defer cpu.deinit();
    var gst = try model_zig.State.init(gpa, &model);
    defer gst.deinit();
    gst.gpu = gpu;
    gst.trunk = dev;
    gst.prefill_chunk = 5; // several chunks, so the state carries across them
    const a = (try model.prefill(&cpu, toks, true, null)).?;
    const PfAttn = @import("../attention/sparse/pf_attn.zig").PfAttn;
    PfAttn.min_tokens = 0;
    defer PfAttn.min_tokens = 64;
    const calls = PfAttn.calls;
    const b = (try model.prefill(&gst, toks, true, null)).?;
    try testing.expect(PfAttn.calls > calls); // attention on the GPU
    for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    // the GDN state came back to the host at the end (decode and snapshots read it there)
    for (cpu.layers, gst.layers) |cl, gl| if (cl.gdn) |cg| {
        for (cg.s, gl.gdn.?.s) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    };
    try testing.expect(!gpu.failed);
}

test "the register-resident GDN recurrence (dk 128) matches the general kernel" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b4);
    const rnd = prng.random();
    const dk = 128;
    const dv = 128;
    const nk = 1;
    const nv = 2;
    const n = 7;
    const key_dim = nk * dk;
    const cd = 2 * key_dim + nv * dv;
    const R = struct {
        fn fill(r: std.Random, al: std.mem.Allocator, len: usize, scale: f32) ![]f32 {
            const v = try al.alloc(f32, len);
            for (v) |*x| x.* = r.floatNorm(f32) * scale;
            return v;
        }
    };
    const qkv = try R.fill(rnd, a, n * cd, 0.1);
    const z = try R.fill(rnd, a, n * nv * dv, 1);
    const av = try R.fill(rnd, a, n * nv, 1);
    const bv = try R.fill(rnd, a, n * nv, 1);
    const aexp = try R.fill(rnd, a, nv, 0.5);
    for (aexp) |*x| x.* = @abs(x.*);
    const dtb = try R.fill(rnd, a, nv, 0.5);
    const nw = try R.fill(rnd, a, dv, 1);
    const s0 = try R.fill(rnd, a, nv * dk * dv, 0.05);
    var outs: [2][]f32 = undefined;
    var states: [2][]f32 = undefined;
    for ([_][*:0]const u8{ "k_gdn_head_n", "k_gdn_head_n128" }, 0..) |name, which| {
        const P = struct {
            fn up(g: *Gpu, v: []const f32) !hal.DevPtr {
                const p = try g.allocF32(v.len);
                try g.put(p, v);
                return p;
            }
        };
        var ps = try P.up(gpu, s0);
        var pq = try P.up(gpu, qkv);
        var pz = try P.up(gpu, z);
        var pa = try P.up(gpu, av);
        var pb = try P.up(gpu, bv);
        var pe = try P.up(gpu, aexp);
        var pd = try P.up(gpu, dtb);
        var pw = try P.up(gpu, nw);
        var po = try gpu.allocF32(n * nv * dv);
        var cdu: u32 = cd;
        var kd: u32 = key_dim;
        var dku: u32 = dk;
        var dvu: u32 = dv;
        var rep: u32 = nv / nk;
        var eps: f32 = 1e-6;
        var gsl: u32 = 0;
        var nvu: u32 = nv;
        var nn: u32 = n;
        var params = [_]?*anyopaque{ &ps, &pq, &cdu, &kd, &pz, &pa, &pb, &pe, &pd, &pw, &po, &dku, &dvu, &rep, &eps, &gsl, &nvu, &nn };
        try gpu.launch(try gpu.func(name), .{ nv, 1, 1 }, .{ if (which == 1 and hal.vulkan()) 512 else 128, 1, 1 }, if (which == 0) 2 * dk * 4 else 0, &params);
        outs[which] = try a.alloc(f32, n * nv * dv);
        states[which] = try a.alloc(f32, nv * dk * dv);
        try gpu.get(outs[which], po);
        try gpu.get(states[which], ps);
    }
    for (outs[0], outs[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
    for (states[0], states[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
}

fn gdnFill(al: std.mem.Allocator, r: std.Random, len: usize, scale: f32) ![]f32 {
    const v = try al.alloc(f32, len);
    for (v) |*x| x.* = r.floatNorm(f32) * scale;
    return v;
}

/// Random prefill GDN inputs: nv value heads, nv/2 key heads, dk = dv = 128; q and k as
/// k_l2norm_n leaves them (unit length, q times 1/sqrt(dk)).
const GdnIn = struct {
    n: usize,
    nv: usize,
    qkv: []f32,
    z: []f32,
    a: []f32,
    b: []f32,
    aexp: []f32,
    dtb: []f32,
    nw: []f32,
    s0: []f32,
    const dk = 128;

    /// slow: decay near 1, so the state lives through all the tokens; alike: each key head's
    /// keys one direction plus 0.2 noise (a far from diagonal triangular system).
    const Kind = enum { plain, slow, alike };

    pub fn init(al: std.mem.Allocator, r: std.Random, n: usize, nv: usize, kind: Kind) !GdnIn {
        const nk = nv / 2;
        const cd = (2 * nk + nv) * dk;
        const g: GdnIn = .{ .n = n, .nv = nv, .qkv = try gdnFill(al, r, n * cd, 1), .z = try gdnFill(al, r, n * nv * dk, 1), .a = try gdnFill(al, r, n * nv, 1), .b = try gdnFill(al, r, n * nv, 1), .aexp = try gdnFill(al, r, nv, 0.5), .dtb = try gdnFill(al, r, nv, 0.5), .nw = try gdnFill(al, r, dk, 1), .s0 = try gdnFill(al, r, nv * dk * dk, 0.05) };
        for (g.aexp) |*x| x.* = @abs(x.*) * @as(f32, if (kind == .slow) 0.01 else 1);
        if (kind == .alike) {
            const base = try gdnFill(al, r, nk * dk, 1);
            for (0..n) |t| for (g.qkv[t * cd + nk * dk ..][0 .. nk * dk], base) |*x, y| {
                x.* = y + 0.2 * x.*;
            };
        }
        for (0..n * 2 * nk) |i| {
            const v = g.qkv[(i / (2 * nk)) * cd + (i % (2 * nk)) * dk ..][0..dk];
            var ss: f32 = 0;
            for (v) |x| ss += x * x;
            const q: f32 = if (i % (2 * nk) < nk) 1.0 / @sqrt(@as(f32, dk)) else 1.0;
            for (v) |*x| x.* *= q / @sqrt(ss + 1e-6);
        }
        return g;
    }

    /// Token by token (k_gdn_head_n128) or chunkwise (prep, state, out): outputs into o and
    /// the final state into s after one run, or after 1 + reps runs, returning ms a run.
    fn run(g: GdnIn, gpu: *Gpu, chunked: bool, reps: usize, o: []f32, s: []f32) !f64 {
        const nk = g.nv / 2;
        const nch = (g.n + 63) / 64;
        var bufs: [10]hal.DevPtr = @splat(0);
        defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
        for ([_][]const f32{ g.s0, g.qkv, g.z, g.a, g.b, g.aexp, g.dtb, g.nw }, 0..) |v, i| {
            bufs[i] = try gpu.allocF32(v.len);
            try gpu.put(bufs[i], v);
        }
        bufs[8] = try gpu.allocF32(g.n * g.nv * dk);
        bufs[9] = try gpu.allocF32(g.nv * nch * 64 * (2 * dk + 1));
        var ps, var pq, var pz, var pa, var pb, var pe, var pd, var pw, var po, var scr = bufs;
        var cdu: u32 = @intCast((2 * nk + g.nv) * dk);
        var kd: u32 = @intCast(nk * dk);
        var dku: u32 = dk;
        var dvu: u32 = dk;
        var rep: u32 = 2;
        var eps: f32 = 1e-6;
        var gsl: u32 = 1;
        var nvu: u32 = @intCast(g.nv);
        var nn: u32 = @intCast(g.n);
        var p_seq = [_]?*anyopaque{ &ps, &pq, &cdu, &kd, &pz, &pa, &pb, &pe, &pd, &pw, &po, &dku, &dvu, &rep, &eps, &gsl, &nvu, &nn };
        var p_prep = [_]?*anyopaque{ &pq, &cdu, &kd, &pa, &pb, &pe, &pd, &scr, &rep, &nvu, &nn };
        var p_state = [_]?*anyopaque{ &ps, &pq, &cdu, &kd, &scr, &po, &rep, &nvu, &nn };
        var p_out = [_]?*anyopaque{ &pq, &cdu, &kd, &pz, &pw, &scr, &po, &rep, &nvu, &eps, &gsl, &nn };
        const use_tc = !@import("gpu.zig").tc_off and if (libc.getenv("ZINC_GDN_TC")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
        var st_120 = false;
        const kc = if (use_tc) blk: {
            if (hal.vulkan()) {
                const p = gpu.func("k_gdn_prep_tc") catch break :blk null;
                const st_f = gpu.func("k_gdn_state_tc") catch break :blk null;
                const o_f = gpu.func("k_gdn_out_tc") catch break :blk null;
                break :blk [3]hal.Func{ p, st_f, o_f };
            }
            const p = try gpu.func80("k_gdn_prep_tc80") orelse break :blk null;
            const st120 = try gpu.func120("k_gdn_state_tc120");
            const st_f = st120 orelse (try gpu.func80("k_gdn_state_tc80") orelse break :blk null);
            const o_f = try gpu.func80("k_gdn_out_tc80") orelse break :blk null;
            st_120 = st120 != null;
            break :blk [3]hal.Func{ p, st_f, o_f };
        } else null;
        const f = [_]hal.Func{
            try gpu.func("k_gdn_head_n128"),
            if (kc) |k| k[0] else try gpu.func("k_gdn_prep"),
            if (kc) |k| k[1] else try gpu.func("k_gdn_state"),
            if (kc) |k| k[2] else try gpu.func("k_gdn_out"),
        };
        const nvg: u32 = @intCast(g.nv);
        const ncg: u32 = @intCast(nch);
        var t0: u64 = 0;
        for (0..reps + 1) |i| {
            if (i == 1) {
                try gpu.get(o[0..1], po); // waits for the warm-up run
                t0 = Gpu.now();
            }
            if (chunked) {
                try gpu.launch(f[1], .{ nvg, ncg, 1 }, .{ 256, 1, 1 }, 0, &p_prep);
                try gpu.launch(f[2], .{ nvg, 4, 1 }, .{ 256, 1, 1 }, if (st_120) 41472 else 0, &p_state);
                try gpu.launch(f[3], .{ nvg, ncg, 1 }, .{ 256, 1, 1 }, 0, &p_out);
            } else try gpu.launch(f[0], .{ nvg, 1, 1 }, .{ if (hal.vulkan()) 512 else 128, 1, 1 }, 0, &p_seq);
        }
        try gpu.get(o[0..1], po);
        const ms = if (reps == 0) 0 else @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6 / @as(f64, @floatFromInt(reps));
        try gpu.get(o, po);
        try gpu.get(s, ps);
        return ms;
    }
};

test "the chunkwise GDN recurrence matches the token-by-token kernel, ragged lengths too" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6d4);
    const Case = struct { n: usize, nv: usize = 4, kind: GdnIn.Kind = .plain };
    const cases = [_]Case{ .{ .n = 1 }, .{ .n = 7 }, .{ .n = 64 }, .{ .n = 65 }, .{ .n = 200 }, .{ .n = 512 }, .{ .n = 512, .kind = .slow }, .{ .n = 200, .kind = .alike }, .{ .n = 512, .kind = .alike }, .{ .n = 512, .nv = 32 } };
    for (cases) |cs| {
        const n = cs.n;
        const g = try GdnIn.init(a, prng.random(), n, cs.nv, cs.kind);
        var o: [2][]f32 = undefined;
        var s: [2][]f32 = undefined;
        for (0..2) |w| {
            o[w] = try a.alloc(f32, n * g.nv * GdnIn.dk);
            s[w] = try a.alloc(f32, g.s0.len);
            _ = try g.run(gpu, w == 1, 0, o[w], s[w]);
        }
        var eo: f32 = 0;
        var es: f32 = 0;
        for (o[0], o[1]) |x, y| eo = @max(eo, @abs(x - y) / (1 + @abs(x)));
        for (s[0], s[1]) |x, y| es = @max(es, @abs(x - y) / (1 + @abs(x)));
        if (debug_env.gdnBench()) std.debug.print("GDN chunkwise {d} tokens, {d} heads, {s}: out {e:.2} state {e:.2}\n", .{ n, cs.nv, @tagName(cs.kind), eo, es });
        for (o[0], o[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
        for (s[0], s[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
    }
}

test "gdnRun with ZINC_GDN_CONV2D on and off gives identical bits" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6e6);
    const r = prng.random();
    const devstep = model_zig.devstep;
    const c = .{ .num_k_heads = 2, .k_head_dim = 128, .num_v_heads = 4, .v_head_dim = 128, .conv_kernel = 4, .rms_norm_eps = 1e-6, .gate_act = .silu };
    const n = 200;
    const vd = 4 * 128;
    const cd = 2 * 2 * 128 + vd;
    var bufs: [12]hal.DevPtr = @splat(0);
    defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
    const host = [_][]f32{
        try gdnFill(a, r, 4 * 128 * 128, 0.05), try gdnFill(a, r, 3 * cd, 1), try gdnFill(a, r, cd * 4, 0.5),
        try gdnFill(a, r, 4, 0.5),              try gdnFill(a, r, 4, 0.5),    try gdnFill(a, r, 128, 1),
        try gdnFill(a, r, n * cd, 1),           try gdnFill(a, r, n * vd, 1), try gdnFill(a, r, n * 4, 1),
        try gdnFill(a, r, n * 4, 1),
    };
    for (host[3]) |*x| x.* = @abs(x.*);
    for (host, 0..) |v, i| {
        bufs[i] = try gpu.allocF32(v.len);
        try gpu.put(bufs[i], v);
    }
    bufs[10] = try gpu.allocF32(n * vd);
    bufs[11] = try gpu.allocF32(n * cd);
    var gds = [_]std.meta.Child(@FieldType(devstep.Dev, "gdn")){.{ .s = bufs[0], .hist = bufs[1], .conv = bufs[2], .a_exp = bufs[3], .dt_bias = bufs[4], .norm = bufs[5] }};
    const cnt = try gpu.allocF32(64); // the rows kernel's reader counts, zero between launches
    defer gpu.freeDev(cnt);
    try gpu.put(cnt, &@as([64]f32, @splat(0)));
    var d: devstep.Dev = undefined;
    d.cnt = cnt;
    d.gpu = gpu;
    d.gdn = &gds;
    d.gdn_on_dev = false;
    d.kn = null;
    d.krows = null;
    d.k128 = null;
    d.kc = null;
    d.scr = 0;
    d.scr_cap = 0;
    d.gdn_regs = false;
    defer if (d.scr != 0) gpu.freeDev(d.scr);
    var o: [2][]f32 = undefined;
    var s: [2][]f32 = undefined;
    for (0..2) |w| {
        d.gdn_conv2d_on = w == 1;
        d.k_gdn_conv2d = null;
        d.k_gdn_conv2d_off = false;
        const gs = .{ .s = try a.dupe(f32, host[0]), .hist = try a.dupe(f32, host[1]) };
        try d.gdnRun(c, 0, gs, n, bufs[6], bufs[7], bufs[8], bufs[9], bufs[10], bufs[11]);
        o[w] = try a.alloc(f32, n * vd);
        try gpu.get(o[w], bufs[10]);
        s[w] = gs.s;
    }
    try testing.expectEqualSlices(u32, @ptrCast(o[0]), @ptrCast(o[1]));
    try testing.expectEqualSlices(u32, @ptrCast(s[0]), @ptrCast(s[1]));
    try testing.expect(!gpu.failed);
}

test "gdnRun default does not pick the TF32 tc80 kernels (PR75 afd1918d)" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (gpu.func80("k_gdn_prep_tc80") catch null == null) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6e8);
    const r = prng.random();
    const devstep = model_zig.devstep;
    const c = .{ .num_k_heads = 2, .k_head_dim = 128, .num_v_heads = 4, .v_head_dim = 128, .conv_kernel = 4, .rms_norm_eps = 1e-6, .gate_act = .silu };
    const n = 200;
    const vd = 4 * 128;
    const cd = 2 * 2 * 128 + vd;
    var bufs: [12]hal.DevPtr = @splat(0);
    defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
    const host = [_][]f32{
        try gdnFill(a, r, 4 * 128 * 128, 0.05), try gdnFill(a, r, 3 * cd, 1), try gdnFill(a, r, cd * 4, 0.5),
        try gdnFill(a, r, 4, 0.5),              try gdnFill(a, r, 4, 0.5),    try gdnFill(a, r, 128, 1),
        try gdnFill(a, r, n * cd, 1),           try gdnFill(a, r, n * vd, 1), try gdnFill(a, r, n * 4, 1),
        try gdnFill(a, r, n * 4, 1),
    };
    for (host, 0..) |v, i| {
        bufs[i] = try gpu.allocF32(v.len);
        try gpu.put(bufs[i], v);
    }
    bufs[10] = try gpu.allocF32(n * vd);
    bufs[11] = try gpu.allocF32(n * cd);
    var gds = [_]std.meta.Child(@FieldType(devstep.Dev, "gdn")){
        .{ .s = bufs[0], .hist = bufs[1], .conv = bufs[2], .a_exp = bufs[3], .dt_bias = bufs[4], .norm = bufs[5] },
    };
    const cnt = try gpu.allocF32(64); // the rows kernel's reader counts, zero between launches
    defer gpu.freeDev(cnt);
    try gpu.put(cnt, &@as([64]f32, @splat(0)));
    var d: devstep.Dev = undefined;
    d.cnt = cnt;
    d.gpu = gpu;
    d.gdn = &gds;
    d.gdn_on_dev = false;
    d.kn = null;
    d.krows = null;
    d.k128 = null;
    d.kc = null;
    d.scr = 0;
    d.scr_cap = 0;
    d.gdn_regs = false;
    d.gdn_conv2d_on = true;
    d.k_gdn_conv2d = null;
    d.k_gdn_conv2d_off = false;
    d.kc_st_120 = false;
    defer if (d.scr != 0) gpu.freeDev(d.scr);
    defer devstep.gdn_seq = false;
    devstep.gdn_seq = false;
    const gs = .{ .s = try a.dupe(f32, host[0]), .hist = try a.dupe(f32, host[1]) };
    try d.gdnRun(c, 0, gs, n, bufs[6], bufs[7], bufs[8], bufs[9], bufs[10], bufs[11]);
    try testing.expect(d.kc != null);
    const kc = d.kc.?;
    const tc_prep = (try gpu.func80("k_gdn_prep_tc80")).?;
    try testing.expect(kc[0] != tc_prep);
}

test "gdnRun default (no ZINC_GDN_TC) matches the sequential FP32 recurrence (PR75 afd1918d)" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6e7);
    const r = prng.random();
    const devstep = model_zig.devstep;
    const c = .{ .num_k_heads = 2, .k_head_dim = 128, .num_v_heads = 4, .v_head_dim = 128, .conv_kernel = 4, .rms_norm_eps = 1e-6, .gate_act = .silu };
    const n = 512;
    const vd = 4 * 128;
    const cd = 2 * 2 * 128 + vd;
    var bufs: [12]hal.DevPtr = @splat(0);
    defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
    const host = [_][]f32{
        try gdnFill(a, r, 4 * 128 * 128, 0.05), try gdnFill(a, r, 3 * cd, 1), try gdnFill(a, r, cd * 4, 0.5),
        try gdnFill(a, r, 4, 0.5),              try gdnFill(a, r, 4, 0.5),    try gdnFill(a, r, 128, 1),
        try gdnFill(a, r, n * cd, 1),           try gdnFill(a, r, n * vd, 1), try gdnFill(a, r, n * 4, 1),
        try gdnFill(a, r, n * 4, 1),
    };
    for (host[3]) |*x| x.* = @abs(x.*);
    for (host, 0..) |v, i| {
        bufs[i] = try gpu.allocF32(v.len);
        try gpu.put(bufs[i], v);
    }
    bufs[10] = try gpu.allocF32(n * vd);
    bufs[11] = try gpu.allocF32(n * cd);
    var gds = [_]std.meta.Child(@FieldType(devstep.Dev, "gdn")){
        .{ .s = bufs[0], .hist = bufs[1], .conv = bufs[2], .a_exp = bufs[3], .dt_bias = bufs[4], .norm = bufs[5] },
    };
    const cnt = try gpu.allocF32(64); // the rows kernel's reader counts, zero between launches
    defer gpu.freeDev(cnt);
    try gpu.put(cnt, &@as([64]f32, @splat(0)));
    var d: devstep.Dev = undefined;
    d.cnt = cnt;
    d.gpu = gpu;
    d.gdn = &gds;
    d.gdn_on_dev = false;
    d.kn = null;
    d.krows = null;
    d.k128 = null;
    d.kc = null;
    d.scr = 0;
    d.scr_cap = 0;
    d.gdn_regs = false;
    d.gdn_conv2d_on = true;
    d.k_gdn_conv2d = null;
    d.k_gdn_conv2d_off = false;
    d.kc_st_120 = false;
    defer if (d.scr != 0) gpu.freeDev(d.scr);
    defer devstep.gdn_seq = false;
    var o: [2][]f32 = undefined;
    var s: [2][]f32 = undefined;
    for (0..2) |w| {
        devstep.gdn_seq = w == 0;
        const gs = .{ .s = try a.dupe(f32, host[0]), .hist = try a.dupe(f32, host[1]) };
        try d.gdnRun(c, 0, gs, n, bufs[6], bufs[7], bufs[8], bufs[9], bufs[10], bufs[11]);
        o[w] = try a.alloc(f32, n * vd);
        try gpu.get(o[w], bufs[10]);
        s[w] = gs.s;
    }
    try testing.expect(d.scr != 0);
    for (o[0], o[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
    for (s[0], s[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
}

test "k_df_attn over a 2049-key row matches the CPU attention" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hd = 32;
    const nk = 2048;
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const qh = try gdnFill(a, r, hd, 1);
    const kbh = try gdnFill(a, r, hd, 1);
    const vbh = try gdnFill(a, r, hd, 1);
    const krh = try gdnFill(a, r, nk * hd, 1);
    const vrh = try gdnFill(a, r, nk * hd, 1);
    var q = try gpu.allocF32(hd);
    defer gpu.freeDev(q);
    var kb = try gpu.allocF32(hd);
    defer gpu.freeDev(kb);
    var vb = try gpu.allocF32(hd);
    defer gpu.freeDev(vb);
    var kr = try gpu.allocF32(nk * hd);
    defer gpu.freeDev(kr);
    var vr = try gpu.allocF32(nk * hd);
    defer gpu.freeDev(vr);
    var out = try gpu.allocF32(hd);
    defer gpu.freeDev(out);
    try gpu.put(q, qh);
    try gpu.put(kb, kbh);
    try gpu.put(vb, vbh);
    try gpu.put(kr, krh);
    try gpu.put(vr, vrh);
    var nh: u32 = 1;
    var nkv: u32 = 1;
    var hdu: u32 = @intCast(hd);
    var pp: u32 = @intCast(nk);
    var lo: u32 = 0;
    var sl: u32 = @intCast(nk);
    var w: u32 = 0;
    var bb: u32 = 1;
    var causal: u32 = 0;
    var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(hd)));
    var pa = [_]?*anyopaque{ &q, &kb, &vb, &kr, &vr, &out, &nh, &nkv, &hdu, &pp, &lo, &sl, &w, &bb, &causal, &scale };
    try gpu.launch(try gpu.func("k_df_attn"), .{ 1, 1, 1 }, .{ 32, 1, 1 }, if (hal.vulkan()) 0 else @as(u32, @intCast((nk + 1) * 4)), &pa);
    const got = try a.alloc(f32, hd);
    try gpu.get(got, out);
    // CPU oracle over nk context keys plus the one block key (causal=0): 2049 > the 1024 tile
    var mx: f32 = -std.math.inf(f32);
    var sc = try a.alloc(f32, nk + 1);
    for (0..nk + 1) |j| {
        const k = if (j < nk) krh[j * hd ..][0..hd] else kbh;
        var sv: f32 = 0;
        for (qh, k) |x, y| sv += x * y;
        sc[j] = sv * scale;
        mx = @max(mx, sc[j]);
    }
    var sum: f32 = 0;
    for (sc) |*x| {
        x.* = @exp(x.* - mx);
        sum += x.*;
    }
    for (0..hd) |d| {
        var acc: f32 = 0;
        for (0..nk + 1) |j| acc += sc[j] * (if (j < nk) vrh[j * hd + d] else vbh[d]);
        try testing.expectApproxEqAbs(acc / sum, got[d], 1e-4 * (1 + @abs(acc / sum)));
    }
}

test "gdnRun gives the same outputs and state chunkwise as with gdn_seq" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6e5);
    const r = prng.random();
    const devstep = model_zig.devstep;
    const c = .{ .num_k_heads = 2, .k_head_dim = 128, .num_v_heads = 4, .v_head_dim = 128, .conv_kernel = 4, .rms_norm_eps = 1e-6, .gate_act = .silu };
    const n = 200;
    const vd = 4 * 128;
    const cd = 2 * 2 * 128 + vd;
    var bufs: [12]hal.DevPtr = @splat(0);
    defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
    const host = [_][]f32{
        try gdnFill(a, r, 4 * 128 * 128, 0.05), try gdnFill(a, r, 3 * cd, 1), try gdnFill(a, r, cd * 4, 0.5), // s, hist, conv
        try gdnFill(a, r, 4, 0.5), try gdnFill(a, r, 4, 0.5), try gdnFill(a, r, 128, 1), // a_exp, dt_bias, norm
        try gdnFill(a, r, n * cd, 1), try gdnFill(a, r, n * vd, 1), try gdnFill(a, r, n * 4, 1), try gdnFill(a, r, n * 4, 1), // raw, z, a, b
    };
    for (host[3]) |*x| x.* = @abs(x.*);
    for (host, 0..) |v, i| {
        bufs[i] = try gpu.allocF32(v.len);
        try gpu.put(bufs[i], v);
    }
    bufs[10] = try gpu.allocF32(n * vd); // o
    bufs[11] = try gpu.allocF32(n * cd); // qkv
    var gds = [_]std.meta.Child(@FieldType(devstep.Dev, "gdn")){.{ .s = bufs[0], .hist = bufs[1], .conv = bufs[2], .a_exp = bufs[3], .dt_bias = bufs[4], .norm = bufs[5] }};
    const cnt = try gpu.allocF32(64); // the rows kernel's reader counts, zero between launches
    defer gpu.freeDev(cnt);
    try gpu.put(cnt, &@as([64]f32, @splat(0)));
    var d: devstep.Dev = undefined;
    d.cnt = cnt;
    d.gpu = gpu;
    d.gdn = &gds;
    d.gdn_on_dev = false;
    d.kn = null;
    d.k128 = null;
    d.krows = null;
    d.kc = null;
    d.scr = 0;
    d.scr_cap = 0;
    d.gdn_regs = false;
    d.gdn_conv2d_on = true;
    d.k_gdn_conv2d = null;
    d.k_gdn_conv2d_off = false;
    d.kc_st_120 = false;
    defer if (d.scr != 0) gpu.freeDev(d.scr);
    defer devstep.gdn_seq = false;
    var o: [2][]f32 = undefined;
    var s: [2][]f32 = undefined;
    for (0..2) |w| {
        devstep.gdn_seq = w == 0;
        const gs = .{ .s = try a.dupe(f32, host[0]), .hist = try a.dupe(f32, host[1]) };
        try d.gdnRun(c, 0, gs, n, bufs[6], bufs[7], bufs[8], bufs[9], bufs[10], bufs[11]);
        o[w] = try a.alloc(f32, n * vd);
        try gpu.get(o[w], bufs[10]);
        s[w] = gs.s;
    }
    try testing.expect(d.scr != 0); // the chunkwise path ran
    for (o[0], o[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
    for (s[0], s[1]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
}

test "ZINC_GDN_BENCH=1: time the prefill GDN kernels at 512, 2048 and 4096 tokens, 32 heads" {
    if (!debug_env.gdnBench()) return error.SkipZigTest;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xbe4c);
    for ([_]usize{ 512, 2048, 4096 }) |n| {
        const g = try GdnIn.init(a, prng.random(), n, 32, .plain);
        const o = try a.alloc(f32, n * 32 * GdnIn.dk);
        const s = try a.alloc(f32, g.s0.len);
        // the best of several tries, taken in turn (a desktop GPU changes its clocks)
        var seq: f64 = 1e9;
        var chunked: f64 = 1e9;
        for (0..5) |_| {
            seq = @min(seq, try g.run(gpu, false, 50, o, s));
            chunked = @min(chunked, try g.run(gpu, true, 50, o, s));
        }
        std.debug.print("GDN prefill {d} tokens x 32 heads: token by token {d:.3} ms, chunkwise {d:.3} ms\n", .{ n, seq, chunked });
    }
}

test "decode GDN head kernels for dk 128 (one pass, norms folded in) match the general one" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x1e4d);
    const rnd = prng.random();
    const dk = 128;
    const dv = 128;
    const nk = 2;
    const nv = 4;
    const R = struct {
        fn fill(r: std.Random, al: std.mem.Allocator, len: usize, scale: f32) ![]f32 {
            const v = try al.alloc(f32, len);
            for (v) |*x| x.* = r.floatNorm(f32) * scale;
            return v;
        }
        fn up(g: *Gpu, v: []const f32) !hal.DevPtr {
            const p = try g.allocF32(v.len);
            try g.put(p, v);
            return p;
        }
    };
    const q = try R.fill(rnd, a, nk * dk, 1);
    const k = try R.fill(rnd, a, nk * dk, 1);
    const v = try R.fill(rnd, a, nv * dv, 1);
    const z = try R.fill(rnd, a, nv * dv, 1);
    const av = try R.fill(rnd, a, nv, 1);
    const bv = try R.fill(rnd, a, nv, 1);
    const aexp = try R.fill(rnd, a, nv, 0.5);
    for (aexp) |*x| x.* = @abs(x.*);
    const dtb = try R.fill(rnd, a, nv, 0.5);
    const nw = try R.fill(rnd, a, dv, 1);
    const s0 = try R.fill(rnd, a, nv * dk * dv, 0.05);
    var outs: [3][]f32 = undefined;
    var states: [3][]f32 = undefined;
    for (0..3) |which| { // general, one pass, one pass with the norms inside
        var ps = try R.up(gpu, s0);
        var pq = try R.up(gpu, q);
        var pk = try R.up(gpu, k);
        var pv = try R.up(gpu, v);
        var pz = try R.up(gpu, z);
        var pa = try R.up(gpu, av);
        var pb = try R.up(gpu, bv);
        var pe = try R.up(gpu, aexp);
        var pd = try R.up(gpu, dtb);
        var pw = try R.up(gpu, nw);
        var po = try gpu.allocF32(nv * dv);
        var dku: u32 = dk;
        var dvu: u32 = dv;
        var rep: u32 = nv / nk;
        var eps: f32 = 1e-6;
        var gsl: u32 = 1;
        var qs: f32 = 1.0 / @sqrt(@as(f32, dk));
        var one: f32 = 1.0;
        if (which < 2) {
            const l2 = try gpu.func("k_l2norm");
            var p1 = [_]?*anyopaque{ &pq, &dku, &qs };
            try gpu.launch(l2, .{ nk, 1, 1 }, .{ 128, 1, 1 }, 0, &p1);
            var p2 = [_]?*anyopaque{ &pk, &dku, &one };
            try gpu.launch(l2, .{ nk, 1, 1 }, .{ 128, 1, 1 }, 0, &p2);
        }
        var params = [_]?*anyopaque{ &ps, &pq, &pk, &pv, &pz, &pa, &pb, &pe, &pd, &pw, &po, &dku, &dvu, &rep, &eps, &gsl, &qs };
        switch (which) {
            0 => try gpu.launch(try gpu.func("k_gdn_head"), .{ nv, 1, 1 }, .{ dv, 1, 1 }, 2 * dk * 4, params[0..16]),
            1 => try gpu.launch(try gpu.func("k_gdn_head1"), .{ nv, 1, 1 }, .{ 512, 1, 1 }, 0, params[0..16]),
            else => try gpu.launch(try gpu.func("k_gdn_head1n"), .{ nv, 1, 1 }, .{ 512, 1, 1 }, 0, &params),
        }
        outs[which] = try a.alloc(f32, nv * dv);
        states[which] = try a.alloc(f32, nv * dk * dv);
        try gpu.get(outs[which], po);
        try gpu.get(states[which], ps);
    }
    for (1..3) |w| {
        for (outs[0], outs[w]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
        for (states[0], states[w]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4 * (1 + @abs(x)));
    }
}

test "fused multi-row GDN matches sequential 1-row launches: outputs, final state, rollback states" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.api != .cuda or hal.hip) return error.SkipZigTest; // CUDA only (like the kernel)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x9d9);
    const r = prng.random();
    const R = struct {
        fn bits(x: []const f32) []const u32 {
            return @ptrCast(x);
        }
        fn up(g: *Gpu, v: []const f32) !hal.DevPtr {
            const p = try g.allocF32(v.len);
            try g.put(p, v);
            return p;
        }
    };
    // the real model's GDN shape (descr.zig: Qwen4-35B-A3B)
    const nk = 16;
    const dk = 128;
    const nv = 32;
    const dv = 128;
    const K = 4;
    const key_dim = nk * dk;
    const vd = nv * dv;
    const cd = 2 * key_dim + vd;
    var rep: u32 = @intCast(nv / nk);
    const state_len = nv * dk * dv;
    const hist_len = (K - 1) * cd;
    const rowlen = cd + vd + 2 * nv; // k_gdn_conv_head1n's packed row: raw | z | a | b
    const f1 = try gpu.func("k_gdn_conv_head1n");
    const frows = try gpu.func("k_gdn_conv_head_rowsn");
    var eps: f32 = 1e-6;
    var gsl: u32 = 1;
    var qs: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
    var dummy: [1]f32 = undefined;
    for ([_]usize{ 2, 3, 5, 8, 16 }) |n| {
        const s0 = try gdnFill(a, r, state_len, 0.05);
        const h0 = try gdnFill(a, r, hist_len, 1);
        const convw = try gdnFill(a, r, cd * K, 0.5);
        const aexp = try gdnFill(a, r, nv, 0.5);
        for (aexp) |*x| x.* = @abs(x.*);
        const dtb = try gdnFill(a, r, nv, 0.5);
        const nw = try gdnFill(a, r, dk, 1);
        const raw = try gdnFill(a, r, n * cd, 1);
        const zz = try gdnFill(a, r, n * vd, 1);
        const av = try gdnFill(a, r, n * nv, 1);
        const bv = try gdnFill(a, r, n * nv, 1);
        const pkd = try a.alloc(f32, n * rowlen);
        for (0..n) |t| {
            const dst = pkd[t * rowlen ..][0..rowlen];
            @memcpy(dst[0..cd], raw[t * cd ..][0..cd]);
            @memcpy(dst[cd..][0..vd], zz[t * vd ..][0..vd]);
            @memcpy(dst[cd + vd ..][0..nv], av[t * nv ..][0..nv]);
            @memcpy(dst[cd + vd + nv ..][0..nv], bv[t * nv ..][0..nv]);
        }
        const zeros = try a.alloc(f32, nk);
        @memset(zeros, 0);
        var bufs: [14]hal.DevPtr = @splat(0);
        defer for (bufs) |p| if (p != 0) gpu.freeDev(p);
        bufs[0] = try gpu.allocF32(state_len); // s
        bufs[1] = try gpu.allocF32(hist_len); // hist
        bufs[2] = try R.up(gpu, zeros); // cnt (the 1-row kernel resets it per launch)
        bufs[3] = try R.up(gpu, convw);
        bufs[4] = try R.up(gpu, aexp);
        bufs[5] = try R.up(gpu, dtb);
        bufs[6] = try R.up(gpu, nw);
        bufs[7] = try R.up(gpu, pkd);
        bufs[8] = try R.up(gpu, raw);
        bufs[9] = try R.up(gpu, zz);
        bufs[10] = try R.up(gpu, av);
        bufs[11] = try R.up(gpu, bv);
        bufs[12] = try gpu.allocF32(n * vd); // o
        bufs[13] = try gpu.allocF32(n * (state_len + hist_len)); // snap
        const ds, const dh, const dcnt, const dconv, const daexp, const ddtb, const dnw, const dpacked, const draw, const dz, const da, const db, const do_, const dsnap = bufs;
        const roll_s = try a.alloc(f32, n * state_len);
        const roll_h = try a.alloc(f32, n * hist_len);
        // n sequential 1-row launches, the rollback (per-row) states taken after each
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        try gpu.put(dcnt, zeros);
        for (0..n) |t| {
            var s = ds;
            var rawp = dpacked + t * rowlen * 4;
            var conv = dconv;
            var hist = dh;
            var cnt = dcnt;
            var ae = daexp;
            var dt = ddtb;
            var nwp = dnw;
            var oo = do_ + t * vd * 4;
            var xq0: hal.DevPtr = 0;
            var xs0: hal.DevPtr = 0;
            var cdu: u32 = @intCast(cd);
            var kd: u32 = @intCast(key_dim);
            var Ku: u32 = K;
            var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cnt, &ae, &dt, &nwp, &oo, &xq0, &xs0, &cdu, &kd, &Ku, &rep, &eps, &gsl, &qs };
            try gpu.launch(f1, .{ @intCast(nv), 1, 1 }, .{ 256, 1, 1 }, 0, &params);
            try gpu.get(roll_s[t * state_len ..][0..state_len], ds);
            try gpu.get(roll_h[t * hist_len ..][0..hist_len], dh);
        }
        const o_seq = try a.alloc(f32, n * vd);
        try gpu.get(o_seq, do_);
        // one fused launch in place, with the per-row snapshots
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        {
            var s = ds;
            var rawp = draw;
            var conv = dconv;
            var hist = dh;
            var cntp = dcnt;
            var zp = dz;
            var ap = da;
            var bp = db;
            var ae = daexp;
            var dt = ddtb;
            var nwp = dnw;
            var oo = do_;
            var snap = dsnap;
            var Ku: u32 = K;
            var nn: u32 = @intCast(n);
            var inplace: u64 = std.math.maxInt(u64);
            var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cntp, &zp, &ap, &bp, &ae, &dt, &nwp, &oo, &snap, &Ku, &rep, &nn, &eps, &gsl, &qs, &inplace };
            try gpu.launch(frows, .{ @intCast(nv), 1, 1 }, .{ 512, 1, 1 }, 0, &params);
        }
        const o_fused = try a.alloc(f32, n * vd);
        const s_fused = try a.alloc(f32, state_len);
        const h_fused = try a.alloc(f32, hist_len);
        const snap = try a.alloc(f32, n * (state_len + hist_len));
        try gpu.get(o_fused, do_);
        try gpu.get(s_fused, ds);
        try gpu.get(h_fused, dh);
        try gpu.get(snap, dsnap);
        try testing.expectEqualSlices(u32, R.bits(o_seq), R.bits(o_fused));
        try testing.expectEqualSlices(u32, R.bits(roll_s[(n - 1) * state_len ..][0..state_len]), R.bits(s_fused));
        try testing.expectEqualSlices(u32, R.bits(roll_h[(n - 1) * hist_len ..][0..hist_len]), R.bits(h_fused));
        for (0..n) |t| {
            const sn = snap[t * (state_len + hist_len) ..][0 .. state_len + hist_len];
            try testing.expectEqualSlices(u32, R.bits(roll_s[t * state_len ..][0..state_len]), R.bits(sn[0..state_len]));
            try testing.expectEqualSlices(u32, R.bits(roll_h[t * hist_len ..][0..hist_len]), R.bits(sn[state_len..]));
        }
        // read-only (tree word 0: a chain pass): same outputs, base state and history untouched
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        {
            var s = ds;
            var rawp = draw;
            var conv = dconv;
            var hist = dh;
            var cntp = dcnt;
            var zp = dz;
            var ap = da;
            var bp = db;
            var ae = daexp;
            var dt = ddtb;
            var nwp = dnw;
            var oo = do_;
            var snap0: hal.DevPtr = 0;
            var Ku: u32 = K;
            var nn: u32 = @intCast(n);
            var tree0: u64 = 0;
            var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cntp, &zp, &ap, &bp, &ae, &dt, &nwp, &oo, &snap0, &Ku, &rep, &nn, &eps, &gsl, &qs, &tree0 };
            try gpu.launch(frows, .{ @intCast(nv), 1, 1 }, .{ 512, 1, 1 }, 0, &params);
        }
        const o_ro = try a.alloc(f32, n * vd);
        const s_ro = try a.alloc(f32, state_len);
        const h_ro = try a.alloc(f32, hist_len);
        try gpu.get(o_ro, do_);
        try gpu.get(s_ro, ds);
        try gpu.get(h_ro, dh);
        try testing.expectEqualSlices(u32, R.bits(o_seq), R.bits(o_ro));
        try testing.expectEqualSlices(u32, R.bits(s0), R.bits(s_ro));
        try testing.expectEqualSlices(u32, R.bits(h0), R.bits(h_ro));
        // 1000 rounds: n sequential 1-row launches against one fused launch
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        try gpu.put(dcnt, zeros);
        try gpu.get(dummy[0..1], do_); // drain the puts
        var t0 = Gpu.now();
        for (0..1000) |_| {
            for (0..n) |t| {
                var s = ds;
                var rawp = dpacked + t * rowlen * 4;
                var conv = dconv;
                var hist = dh;
                var cnt = dcnt;
                var ae = daexp;
                var dt = ddtb;
                var nwp = dnw;
                var oo = do_ + t * vd * 4;
                var xq0: hal.DevPtr = 0;
                var xs0: hal.DevPtr = 0;
                var cdu: u32 = @intCast(cd);
                var kd: u32 = @intCast(key_dim);
                var Ku: u32 = K;
                var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cnt, &ae, &dt, &nwp, &oo, &xq0, &xs0, &cdu, &kd, &Ku, &rep, &eps, &gsl, &qs };
                try gpu.launch(f1, .{ @intCast(nv), 1, 1 }, .{ 256, 1, 1 }, 0, &params);
            }
        }
        try gpu.get(dummy[0..1], do_);
        const old_us = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3 / 1000;
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        try gpu.get(dummy[0..1], do_);
        t0 = Gpu.now();
        for (0..1000) |_| {
            var s = ds;
            var rawp = draw;
            var conv = dconv;
            var hist = dh;
            var cntp = dcnt;
            var zp = dz;
            var ap = da;
            var bp = db;
            var ae = daexp;
            var dt = ddtb;
            var nwp = dnw;
            var oo = do_;
            var snap0: hal.DevPtr = 0;
            var Ku: u32 = K;
            var nn: u32 = @intCast(n);
            var inplace: u64 = std.math.maxInt(u64);
            var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cntp, &zp, &ap, &bp, &ae, &dt, &nwp, &oo, &snap0, &Ku, &rep, &nn, &eps, &gsl, &qs, &inplace };
            try gpu.launch(frows, .{ @intCast(nv), 1, 1 }, .{ 512, 1, 1 }, 0, &params);
        }
        try gpu.get(dummy[0..1], do_);
        const new_us = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3 / 1000;
        std.debug.print("GDN rows n={d}: {d:.1} us/round sequential 1-row launches, {d:.1} us fused (1000 rounds each)\n", .{ n, old_us, new_us });
    }
    try testing.expect(!gpu.failed);
}

test "fused multi-row GDN: more blocks than the GPU holds at once still read the base history" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.api != .cuda or hal.hip) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x9da);
    const r = prng.random();
    const nv = 512; // 512 blocks of 512 threads: several waves on any card
    const nk = 2; // rep = 256 blocks share a key head's history: more than are resident at once
    const dk = 128;
    const K = 4;
    const n = 4;
    const key_dim = nk * dk;
    const vd = nv * dk;
    const cd = 2 * key_dim + vd;
    const state_len = nv * dk * dk;
    const hist_len = (K - 1) * cd;
    const rowlen = cd + vd + 2 * nv;
    var rep: u32 = nv / nk;
    var eps: f32 = 1e-6;
    var gsl: u32 = 1;
    var qs: f32 = 1.0 / @sqrt(@as(f32, dk));
    const f1 = try gpu.func("k_gdn_conv_head1n");
    const frows = try gpu.func("k_gdn_conv_head_rowsn");
    const s0 = try gdnFill(a, r, state_len, 0.05);
    const h0 = try gdnFill(a, r, hist_len, 1);
    const convw = try gdnFill(a, r, cd * K, 0.5);
    const aexp = try gdnFill(a, r, nv, 0.5);
    for (aexp) |*x| x.* = @abs(x.*);
    const dtb = try gdnFill(a, r, nv, 0.5);
    const nw = try gdnFill(a, r, dk, 1);
    const raw = try gdnFill(a, r, n * cd, 1);
    const zz = try gdnFill(a, r, n * vd, 1);
    const av = try gdnFill(a, r, n * nv, 1);
    const bv = try gdnFill(a, r, n * nv, 1);
    const pkd = try a.alloc(f32, n * rowlen);
    for (0..n) |t| {
        const dst = pkd[t * rowlen ..][0..rowlen];
        @memcpy(dst[0..cd], raw[t * cd ..][0..cd]);
        @memcpy(dst[cd..][0..vd], zz[t * vd ..][0..vd]);
        @memcpy(dst[cd + vd ..][0..nv], av[t * nv ..][0..nv]);
        @memcpy(dst[cd + vd + nv ..][0..nv], bv[t * nv ..][0..nv]);
    }
    const zeros = try a.alloc(f32, nk);
    @memset(zeros, 0);
    const up = struct {
        fn f(g: *Gpu, v: []const f32) !hal.DevPtr {
            const p = try g.allocF32(v.len);
            try g.put(p, v);
            return p;
        }
    }.f;
    const ds = try gpu.allocF32(state_len);
    defer gpu.freeDev(ds);
    const dh = try gpu.allocF32(hist_len);
    defer gpu.freeDev(dh);
    const do_ = try gpu.allocF32(n * vd);
    defer gpu.freeDev(do_);
    const dcnt = try up(gpu, zeros);
    defer gpu.freeDev(dcnt);
    const dconv = try up(gpu, convw);
    defer gpu.freeDev(dconv);
    const daexp = try up(gpu, aexp);
    defer gpu.freeDev(daexp);
    const ddtb = try up(gpu, dtb);
    defer gpu.freeDev(ddtb);
    const dnw = try up(gpu, nw);
    defer gpu.freeDev(dnw);
    const dpacked = try up(gpu, pkd);
    defer gpu.freeDev(dpacked);
    const draw = try up(gpu, raw);
    defer gpu.freeDev(draw);
    const dz = try up(gpu, zz);
    defer gpu.freeDev(dz);
    const da = try up(gpu, av);
    defer gpu.freeDev(da);
    const db = try up(gpu, bv);
    defer gpu.freeDev(db);
    // n sequential 1-row launches: the reference
    try gpu.put(ds, s0);
    try gpu.put(dh, h0);
    for (0..n) |t| {
        var s = ds;
        var rawp = dpacked + t * rowlen * 4;
        var conv = dconv;
        var hist = dh;
        var cnt = dcnt;
        var ae = daexp;
        var dt = ddtb;
        var nwp = dnw;
        var oo = do_ + t * vd * 4;
        var xq0: hal.DevPtr = 0;
        var xs0: hal.DevPtr = 0;
        var cdu: u32 = @intCast(cd);
        var kd: u32 = @intCast(key_dim);
        var Ku: u32 = K;
        var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cnt, &ae, &dt, &nwp, &oo, &xq0, &xs0, &cdu, &kd, &Ku, &rep, &eps, &gsl, &qs };
        try gpu.launch(f1, .{ nv, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    }
    const o_ref = try a.alloc(f32, n * vd);
    const s_ref = try a.alloc(f32, state_len);
    const h_ref = try a.alloc(f32, hist_len);
    try gpu.get(o_ref, do_);
    try gpu.get(s_ref, ds);
    try gpu.get(h_ref, dh);
    const o_got = try a.alloc(f32, n * vd);
    const s_got = try a.alloc(f32, state_len);
    const h_got = try a.alloc(f32, hist_len);
    for (0..6) |_| { // the race is timing: several fused launches, each compared
        try gpu.put(ds, s0);
        try gpu.put(dh, h0);
        var s = ds;
        var rawp = draw;
        var conv = dconv;
        var hist = dh;
        var cntp = dcnt;
        var zp = dz;
        var ap = da;
        var bp = db;
        var ae = daexp;
        var dt = ddtb;
        var nwp = dnw;
        var oo = do_;
        var snap0: hal.DevPtr = 0;
        var Ku: u32 = K;
        var nn: u32 = n;
        var inplace: u64 = std.math.maxInt(u64);
        var params = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cntp, &zp, &ap, &bp, &ae, &dt, &nwp, &oo, &snap0, &Ku, &rep, &nn, &eps, &gsl, &qs, &inplace };
        try gpu.launch(frows, .{ nv, 1, 1 }, .{ 512, 1, 1 }, 44 * 1024, &params); // unused dynamic smem: fewer resident blocks, a key head's blocks span waves
        try gpu.get(o_got, do_);
        try gpu.get(s_got, ds);
        try gpu.get(h_got, dh);
        try testing.expectEqualSlices(u32, @as([]const u32, @ptrCast(o_ref)), @as([]const u32, @ptrCast(o_got)));
        try testing.expectEqualSlices(u32, @as([]const u32, @ptrCast(s_ref)), @as([]const u32, @ptrCast(s_got)));
        try testing.expectEqualSlices(u32, @as([]const u32, @ptrCast(h_ref)), @as([]const u32, @ptrCast(h_got)));
    }
    try testing.expect(!gpu.failed);
}

/// Just what Dev.gdnCore needs, at the real model's shape: 16 key heads and 32 value heads
/// of 128, conv kernel 4; random projections, state and history.
const GdnRig = struct {
    d: model_zig.devstep.Dev,
    gd: model_zig.devstep.GdnDev,
    host: [8][]f32, // s, hist, conv, a_exp, dt_bias, norm, raw for two tokens
    pub const c = .{ .num_k_heads = 16, .k_head_dim = 128, .num_v_heads = 32, .v_head_dim = 128, .conv_kernel = 4, .rms_norm_eps = 1e-6, .gate_act = .silu };
    const nv = 32;
    const vd = nv * 128;
    const cd = 2 * 16 * 128 + vd;

    pub fn init(gpu: *Gpu, a: std.mem.Allocator, r: std.Random) !GdnRig {
        const devstep = model_zig.devstep;
        var g: GdnRig = undefined;
        g.host = .{
            try gdnFill(a, r, nv * 128 * 128, 0.05), try gdnFill(a, r, 3 * cd, 1),           try gdnFill(a, r, cd * 4, 0.5),
            try gdnFill(a, r, nv, 0.5),              try gdnFill(a, r, nv, 0.5),             try gdnFill(a, r, 128, 1),
            try gdnFill(a, r, cd + vd + 2 * nv, 1),  try gdnFill(a, r, cd + vd + 2 * nv, 1),
        };
        for (g.host[3]) |*x| x.* = @abs(x.*);
        var p: [7]hal.DevPtr = undefined;
        for (&p, g.host[0..7]) |*x, v| x.* = try gpu.allocF32(v.len);
        g.gd = .{ .s = p[0], .hist = p[1], .conv = p[2], .a_exp = p[3], .dt_bias = p[4], .norm = p[5] };
        for (p[2..6], g.host[2..6]) |x, v| try gpu.put(x, v);
        g.d = undefined;
        g.d.gpu = gpu;
        g.d.k = try devstep.Dev.kernels(gpu);
        g.d.cnt = try gpu.allocF32(64);
        try gpu.put(g.d.cnt, &@as([64]f32, @splat(0)));
        g.d.raw = p[6];
        g.d.z = devstep.Dev.off(p[6], cd);
        g.d.ga = devstep.Dev.off(p[6], cd + vd);
        g.d.gb = devstep.Dev.off(g.d.ga, nv);
        g.d.qkv = try gpu.allocF32(cd);
        g.d.o = try gpu.allocF32(vd);
        return g;
    }

    /// Fresh state and history, then `toks` tokens (the two raw inputs in turn); launches made.
    fn run(g: *GdnRig, toks: usize) !u64 {
        const gpu = g.d.gpu;
        try gpu.put(g.gd.s, g.host[0]);
        try gpu.put(g.gd.hist, g.host[1]);
        const l0 = gpu.launches;
        for (0..toks) |t| {
            try gpu.put(g.d.raw, g.host[6 + t % 2]);
            try g.d.gdnCore(c, g.gd);
        }
        return gpu.launches - l0;
    }
};

/// b's floats within 1e-5 of a's, relative (absolute below 1).
fn expectClose(a: []const f32, b: []const f32) !void {
    for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 1e-5 * @max(1, @abs(x)));
}

test "decode GDN with conv, head and int8 copy in one launch matches the separate launches" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xc0f5);
    var g = try GdnRig.init(gpu, a, prng.random());
    const devstep = model_zig.devstep;
    defer devstep.no_fuse = false;
    var out: [2][5][]f32 = undefined; // o, s, hist, xq (as bytes), xs
    for (0..2) |w| {
        devstep.no_fuse = w == 0;
        // three tokens: the key heads' history must shift every time (counters reset)
        try testing.expectEqual(@as(u64, if (w == 0) 9 else 3), try g.run(3));
        const sl = gpu.xslot(g.d.o, GdnRig.vd).?;
        for (&out[w], [_]usize{ GdnRig.vd, g.host[0].len, g.host[1].len, GdnRig.vd / 4, GdnRig.vd / 64 }, [_]hal.DevPtr{ g.d.o, g.gd.s, g.gd.hist, sl.xq, sl.xs }) |*o, n, p| {
            o.* = try a.alloc(f32, n);
            try gpu.get(o.*, p);
        }
    }
    for (0..5) |i| if (i != 3) try expectClose(out[0][i], out[1][i]);
    const q0: []const i8 = @ptrCast(out[0][3]);
    const q1: []const i8 = @ptrCast(out[1][3]);
    for (q0, q1) |x, y| try testing.expect(@abs(@as(i32, x) - y) <= 1);
    try expectQ8Bias(q0, q1);
}

/// Just what Dev.addInto and normStreams need at the real model's shape (H 2048, 4 streams).
const AddRig = struct {
    d: model_zig.devstep.Dev,
    host: [6][]f32, // streams, y, shy, scale, inject weights (raw), norm
    norm: hal.DevPtr,
    pub const c = .{ .hidden_size = 2048, .hc_count = 4, .rms_norm_eps = 1e-6 };
    const H = c.hidden_size;
    const hc = c.hc_count;

    pub fn init(gpu: *Gpu, a: std.mem.Allocator, r: std.Random) !AddRig {
        var g: AddRig = undefined;
        g.host = .{ try gdnFill(a, r, H * hc, 1), try gdnFill(a, r, H, 1), try gdnFill(a, r, H, 1), try gdnFill(a, r, 1, 1), try gdnFill(a, r, hc, 1), try gdnFill(a, r, H * hc, 1) };
        var p: [6]hal.DevPtr = undefined;
        for (&p, g.host) |*x, v| {
            x.* = try gpu.allocF32(v.len);
            try gpu.put(x.*, v);
        }
        g.d = undefined;
        g.d.gpu = gpu;
        g.d.k = try model_zig.devstep.Dev.kernels(gpu);
        g.d.streams, g.d.y, g.d.shy, g.d.scale, g.d.inj, g.norm = p;
        g.d.normed = try gpu.allocF32(H * hc);
        return g;
    }

    /// From the starting streams, `n` times: addInto then the next pre's norm; launches made.
    fn run(g: *AddRig, moe_end: bool, n: usize) !u64 {
        const gpu = g.d.gpu;
        try gpu.put(g.d.streams, g.host[0]);
        const l0 = gpu.launches;
        for (0..n) |_| {
            if (!try g.d.addInto(c, moe_end, g.norm)) try g.d.normStreams(c, g.norm);
        }
        return gpu.launches - l0;
    }
};

test "a streams update and the next norm in one launch match the separate launches" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xadd5);
    var g = try AddRig.init(gpu, a, prng.random());
    const devstep = model_zig.devstep;
    defer devstep.no_fuse = false;
    const n = AddRig.H * AddRig.hc;
    for ([_]bool{ false, true }) |moe_end| {
        var out: [2][4][]f32 = undefined; // streams, normed, xq (as bytes), xs
        for (0..2) |w| {
            devstep.no_fuse = w == 0;
            try testing.expectEqual(@as(u64, if (w == 0) 4 else 2), try g.run(moe_end, 2));
            const sl = gpu.xslot(g.d.normed, n).?;
            for (&out[w], [_]usize{ n, n, n / 4, n / 64 }, [_]hal.DevPtr{ g.d.streams, g.d.normed, sl.xq, sl.xs }) |*o, len, p| {
                o.* = try a.alloc(f32, len);
                try gpu.get(o.*, p);
            }
        }
        for (0..4) |i| if (i != 2) try expectClose(out[0][i], out[1][i]);
        const q0: []const i8 = @ptrCast(out[0][2]);
        const q1: []const i8 = @ptrCast(out[1][2]);
        for (q0, q1) |x, y| try testing.expect(@abs(@as(i32, x) - y) <= 1);
        try expectQ8Bias(q0, q1);
    }
}

test "k_group_rms_q at group 2048 keeps the loop path's bits by default" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xadd6);
    const H = 2048;
    const xh = try a.alloc(f32, H);
    const wh = try gdnFill(a, prng.random(), H, 1);
    const xp = try gpu.allocF32(H);
    defer gpu.freeDev(xp);
    const wp = try gpu.allocF32(H);
    defer gpu.freeDev(wp);
    try gpu.put(wp, wh);
    const outq = try gpu.allocF32(H);
    defer gpu.freeDev(outq);
    const outr = try gpu.allocF32(H);
    defer gpu.freeDev(outr);
    const sl = (try gpu.slotFor(outq, H)) orelse return error.SkipZigTest;
    var eps: f32 = 1e-6;
    var group: u32 = H;
    var wmod: u32 = 1;
    var ndiff: usize = 0;
    for (0..64) |trial| {
        _ = trial;
        for (xh) |*v| v.* = prng.random().float(f32) * 2 - 1;
        try gpu.put(xp, xh);
        var px = xp;
        var pw = wp;
        var pq = outq;
        var pxq = sl.xq;
        var pxs = sl.xs;
        var fast: u32 = 0;
        var p1 = [_]?*anyopaque{ &px, &pw, &pq, &pxq, &pxs, &group, &eps, &wmod, &fast };
        try gpu.launch(try gpu.func("k_group_rms_q"), .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &p1);
        var por = outr;
        var p2 = [_]?*anyopaque{ &px, &pw, &por, &group, &eps, &wmod };
        try gpu.launch(try gpu.func("k_group_rms"), .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &p2);
        try gpu.segEnd();
        const got = try a.alloc(f32, 2 * H);
        defer a.free(got);
        try gpu.get(got[0..H], outq);
        try gpu.get(got[H..], outr);
        for (got[0..H], got[H..]) |x, y| {
            if (@as(u32, @bitCast(x)) != @as(u32, @bitCast(y))) ndiff += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), ndiff);
    try testing.expect(!gpu.failed);
}

test "ZINC_FUSE_BENCH=1: time the fused decode GDN and layer-boundary launches" {
    if (!debug_env.fuseBench()) return error.SkipZigTest;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xbe7c);
    var g = try GdnRig.init(gpu, arena.allocator(), prng.random());
    var b = try AddRig.init(gpu, arena.allocator(), prng.random());
    const devstep = model_zig.devstep;
    defer devstep.no_fuse = false;
    const segs = 40;
    const per = 50; // launches of a sequence per graph segment
    // [plain launches, graphs][gdn, boundary][separate, fused]: us a sequence
    var best: [2][2][2]f64 = @splat(@splat(@splat(1e9)));
    var sink: [1]f32 = undefined;
    const graphs_ok = hal.Backend.graphsAvailable();
    for (0..7) |_| for (0..2) |gr| for (0..2) |w| { // the best of several, in turn (clocks change)
        devstep.no_fuse = w == 0;
        defer gpu.graphs_on = false;
        for (0..2) |which| for (0..3) |pass| { // graphs: rerecorded, recorded, replayed
            gpu.graphs_on = false;
            _ = if (which == 0) try g.run(1) else try b.run(true, 1); // fresh state
            try gpu.get(&sink, g.d.o);
            gpu.graphs_on = gr == 1 and graphs_ok;
            gpu.stepBegin();
            const t0 = Gpu.now();
            for (0..segs) |_| {
                for (0..per) |_| {
                    if (which == 0) try g.d.gdnCore(GdnRig.c, g.gd) else if (!try b.d.addInto(AddRig.c, true, b.norm)) try b.d.normStreams(AddRig.c, b.norm);
                }
                try gpu.segEnd();
            }
            try gpu.get(&sink, g.d.o);
            const us = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3 / (segs * per);
            if (pass == 2) best[gr][which][w] = @min(best[gr][which][w], us);
        };
    };
    for (0..2) |gr| {
        const how = if (gr == 0) "launched" else "in graphs";
        std.debug.print("decode GDN core (32 v heads x 128), {s}: separate {d:.2} us, fused {d:.2} us\n", .{ how, best[gr][0][0], best[gr][0][1] });
        std.debug.print("streams update + norm (H 2048 x 4), {s}: separate {d:.2} us, fused {d:.2} us\n", .{ how, best[gr][1][0], best[gr][1][1] });
    }
}
