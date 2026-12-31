//! Linear attention steps joined in one launch give what the single steps give.
const debug_env = @import("debug_env");
const std = @import("std");
const Gpu = @import("gpu.zig").Gpu;
const hal = @import("hal.zig");
const model_zig = @import("../models/qwen4/model.zig");
const gpu_linear_attention_test = @import("gpu_linear_attention_test.zig");
const testing = gpu_linear_attention_test.testing;
const gpuOrSkip = gpu_linear_attention_test.gpuOrSkip;
const expectQ8Bias = gpu_linear_attention_test.expectQ8Bias;
const gdnFill = gpu_linear_attention_test.gdnFill;
const GdnRig = gpu_linear_attention_test.GdnRig;
const expectClose = gpu_linear_attention_test.expectClose;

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
    // a round's commit of two layers in one launch: the same states and histories, no outputs
    const both = try gpu.allocF32(2 * (state_len + hist_len));
    defer gpu.freeDev(both);
    const cnt2 = try up(gpu, &@as([2 * nk]f32, @splat(0)));
    defer gpu.freeDev(cnt2);
    var tab: [2][8]hal.DevPtr = undefined;
    for (&tab, 0..) |*g, l| {
        const s = both + l * (state_len + hist_len) * 4;
        try gpu.put(s, s0);
        try gpu.put(s + state_len * 4, h0);
        g.* = .{ s, draw, dconv, s + state_len * 4, da, db, daexp, ddtb };
    }
    var dtab = try up(gpu, @ptrCast(&tab));
    defer gpu.freeDev(dtab);
    var cntp = cnt2;
    var Ku: u32 = K;
    var nn: u32 = n;
    var params = [_]?*anyopaque{ &dtab, &cntp, &Ku, &rep, &nn };
    try gpu.launch(try gpu.func("k_gdn_keep_layers"), .{ nv, 2, 1 }, .{ 512, 1, 1 }, 44 * 1024, &params);
    for (tab) |g| {
        try gpu.get(s_got, g[0]);
        try gpu.get(h_got, g[3]);
        try testing.expectEqualSlices(u32, @as([]const u32, @ptrCast(s_ref)), @as([]const u32, @ptrCast(s_got)));
        try testing.expectEqualSlices(u32, @as([]const u32, @ptrCast(h_ref)), @as([]const u32, @ptrCast(h_got)));
    }
    try testing.expect(!gpu.failed);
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
