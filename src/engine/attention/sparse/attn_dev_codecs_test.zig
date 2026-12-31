//! The card's int8, FP8 and NVFP4 attention against the processor's.
const std = @import("std");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const attn_dev = @import("attn_dev.zig");
pub const attn = @import("attn.zig");
const indexer = @import("indexer.zig");
pub const math = @import("../../hardware/cpu/math.zig");
pub const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
pub const fp8 = @import("../../kv_cache/fp8.zig");
pub const Rows = @import("../../kv_cache/pages.zig").Rows;
pub const Config = @import("../../models/qwen4/config.zig").Config;
const attn_dev_test = @import("attn_dev_test.zig");
pub const testing = attn_dev_test.testing;
pub const B = attn_dev_test.B;
pub const gpuOrSkip = attn_dev_test.gpuOrSkip;

test "ZINC_IDX_FP8 is opt-in: unset follows idx_fp8, =0 forces f32, =1 forces FP8" {
    const setenv = @import("../../../operating_systems/pc.zig").setenv;
    const ue = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const unsetenv = ue.unsetenv;
    const was = attn_dev.idx_fp8;
    defer attn_dev.idx_fp8 = was;
    defer _ = unsetenv("ZINC_IDX_FP8");
    _ = unsetenv("ZINC_IDX_FP8");
    attn_dev.idx_fp8 = false;
    try testing.expect(!attn_dev.idxFp8AtInit()); // default off (dominic's Vulkan default held back)
    attn_dev.idx_fp8 = true;
    try testing.expect(attn_dev.idxFp8AtInit());
    _ = setenv("ZINC_IDX_FP8", "0", 1);
    try testing.expect(!attn_dev.idxFp8AtInit()); // =0 wins over the plan word
    _ = setenv("ZINC_IDX_FP8", "1", 1);
    attn_dev.idx_fp8 = false;
    try testing.expect(attn_dev.idxFp8AtInit());
}

/// n_rows rows of n floats through kernel name (a block a row) into rb bytes each.
fn encodeOnGpu(gpu: *Gpu, name: [*:0]const u8, x: []const f32, n: usize, rb: usize, out: []u8) !void {
    const f = try gpu.func(name);
    const src = try gpu.allocF32(x.len);
    defer gpu.freeDev(src);
    const dst = try B.alloc(out.len);
    defer B.free(dst);
    try gpu.put(src, x);
    var s = src;
    var d = dst;
    var nn: u32 = @intCast(n);
    var ps = [_]?*anyopaque{ &s, &d, &nn };
    try B.launch(f, .{ @intCast(out.len / rb), 1, 1 }, .{ 128, 1, 1 }, 0, gpu.stream, &ps);
    try B.download(out, dst, gpu.stream);
    try B.syncStream(gpu.stream);
}

test "GPU int8 encoder writes the CPU's bytes" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var prng = std.Random.DefaultPrng.init(0x18);
    const r = prng.random();
    inline for (.{ 256, 32 }) |n| {
        const rows = 48;
        const rb = comptime int8kv.rowBytes(n);
        const x = try gpa.alloc(f32, rows * n);
        defer gpa.free(x);
        for (0..rows) |i| {
            const sc = std.math.pow(f32, 10, r.float(f32) * 6 - 3);
            for (x[i * n ..][0..n]) |*v| v.* = r.floatNorm(f32) * sc;
        }
        @memset(x[0..n], 0);
        x[n] = 127; // scale 2
        x[n + 1] = 1;
        x[n + 2] = 3;
        x[n + 3] = 5;
        x[2 * n + 3] = std.math.inf(f32);
        x[2 * n + 5] = std.math.nan(f32);
        x[3 * n + 7] = -1e30;
        const got = try gpa.alloc(u8, rows * rb);
        defer gpa.free(got);
        try encodeOnGpu(gpu, "k_i8_rows", x, n, rb, got);
        var want: [rb]u8 = undefined;
        for (0..rows) |i| {
            int8kv.encodeRow(x[i * n ..][0..n], &want);
            try testing.expectEqualSlices(u8, &want, got[i * rb ..][0..rb]);
        }
    }
    try testing.expect(!gpu.failed);
}

test "GPU NVFP4 and FP8 encoders write the CPU's bytes: ties, zero rows, underflow, inf, NaN" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var prng = std.Random.DefaultPrng.init(0xe4);
    const r = prng.random();
    inline for (.{ 256, 32, 128 }, .{ false, false, true }) |n, key| {
        const rows = 48;
        const rb = comptime if (key) fp8.rowBytes(n) else nvfp4.rowBytes(n);
        const x = try gpa.alloc(f32, rows * n);
        defer gpa.free(x);
        for (0..rows) |i| {
            const sc = std.math.pow(f32, 10, r.float(f32) * 6 - 3);
            for (x[i * n ..][0..n]) |*v| v.* = r.floatNorm(f32) * sc;
        }
        @memset(x[0..n], 0); // a zero row
        const mids = [_]f32{ 0.25, 0.75, 1.25, 1.75, 2.5, 3.5, 5, 6 }; // ds = 1: E2M1 ties
        x[n] = 2688; // g = 1
        for (0..16) |i| x[n + 16 + i] = if (i % 2 == 0) mids[i / 2] else -mids[i / 2];
        x[2 * n] = 1e4;
        for (16..32) |i| x[2 * n + i] = 1e-6; // its block scale underflows
        x[3 * n + 3] = std.math.inf(f32);
        x[3 * n + 5] = std.math.nan(f32);
        x[3 * n + 7] = -std.math.inf(f32);
        const got = try gpa.alloc(u8, rows * rb);
        defer gpa.free(got);
        try encodeOnGpu(gpu, if (key) "k_attn_key8" else "k_nv4_rows", x, n, rb, got);
        var want: [rb]u8 = undefined;
        for (0..rows) |i| {
            if (key) fp8.encodeRow(x[i * n ..][0..n], &want) else nvfp4.encodeRow(x[i * n ..][0..n], &want);
            try testing.expectEqualSlices(u8, &want, got[i * rb ..][0..rb]);
        }
    }
}

/// Gaussian queries and keys; with ties, a quarter of the keys repeat an earlier one.
pub fn keysAndQueries(r: std.Random, keys: []f32, iq: []f32, D: usize, ties: bool) void {
    for (iq) |*v| v.* = r.floatNorm(f32);
    for (keys) |*v| v.* = r.floatNorm(f32);
    if (ties) for (1..keys.len / D) |g| if (r.uintLessThan(u8, 4) == 0) {
        @memcpy(keys[g * D ..][0..D], keys[r.uintLessThan(usize, g) * D ..][0..D]);
    };
}

test "FP8 index keys: GPU selection is the CPU's over the decoded keys; overlap with f32 keys" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    defer attn_dev.idx_fp8 = false;
    attn_dev.idx_fp8 = true;
    var prng = std.Random.DefaultPrng.init(0xf8);
    const r = prng.random();
    const ih = 4;
    const D = 128;
    const kb = 512;
    const m: attn_dev.Dims = .{ .nh = 2, .nkv = 1, .hd = 32, .rot = 8, .ih = ih, .D = D, .gsz = 4, .kb = kb, .eps = 1e-6 };
    for ([_]usize{ 1531, 6000, 25000 }) |ng| for ([_]bool{ true, false }) |ties| {
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        try testing.expect(a.f8);
        try a.reserve((ng + 7) * 4);
        const keys = try gpa.alloc(f32, ng * D);
        defer gpa.free(keys);
        const dq = try gpa.alloc(f32, ng * D);
        defer gpa.free(dq);
        const codes = try gpa.alloc(u8, ng * fp8.rowBytes(D));
        defer gpa.free(codes);
        var iq: [ih * D]f32 = undefined;
        keysAndQueries(r, keys, &iq, D, ties);
        for (0..ng) |g| {
            const row = codes[g * fp8.rowBytes(D) ..][0..fp8.rowBytes(D)];
            fp8.encodeRow(keys[g * D ..][0..D], row);
            fp8.decodeRow(row, dq[g * D ..][0..D]);
        }
        const dk = try B.alloc(codes.len);
        defer B.free(dk);
        try B.upload(dk, codes, gpu.stream);
        const diq = try gpu.allocF32(iq.len);
        defer gpu.freeDev(diq);
        try gpu.put(diq, &iq);
        a.setMeta(ng * 4 + 1);
        try gpu.put(a.meta, a.host_meta);
        try a.select(dk, diq);
        const gs = try gpa.alloc(f32, ng);
        defer gpa.free(gs);
        try gpu.get(gs, a.scores);
        var gsel: [kb]f32 = undefined;
        try gpu.get(&gsel, a.sel);
        const s8 = try gpa.alloc(f32, ng);
        defer gpa.free(s8);
        const s32 = try gpa.alloc(f32, ng);
        defer gpa.free(s32);
        indexer.scoreGroups(null, &iq, indexer.Keys.flat(&dq.ptr, D, ng), ih, D, s8);
        indexer.scoreGroups(null, &iq, indexer.Keys.flat(&keys.ptr, D, ng), ih, D, s32);
        try testing.expectEqualSlices(u32, @ptrCast(s8), @ptrCast(gs));
        var w8: [kb]u32 = undefined;
        var w32: [kb]u32 = undefined;
        math.selectTopK(s8, &w8);
        math.selectTopK(s32, &w32);
        try testing.expectEqualSlices(u32, &w8, @ptrCast(&gsel));
        // both ascending: count the shared groups
        var i: usize = 0;
        var j: usize = 0;
        var same: usize = 0;
        while (i < kb and j < kb) {
            if (w8[i] == w32[j]) same += 1;
            if (w8[i] <= w32[j]) i += 1 else j += 1;
        }
        std.debug.print("fp8 index keys, top {d} of {d} groups{s}: {d:.1}% the f32 keys' choice\n", .{ kb, ng, if (ties) " (ties)" else "", 100 * @as(f64, @floatFromInt(same)) / kb });
        try testing.expect(same * 100 >= kb * 85);
    };
    try testing.expect(!gpu.failed);
}

test "NVFP4 attend at the real shapes is the CPU's within rounding" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    var c: Config = undefined;
    c.num_heads = m.nh;
    c.num_kv_heads = m.nkv;
    c.head_dim = m.hd;
    c.idx_group = m.gsz;
    var prng = std.Random.DefaultPrng.init(0x4a7);
    const r = prng.random();
    const n_tok = 2103; // the open group has 3
    const ng = n_tok / m.gsz;
    const qd = m.nh * m.hd;
    const rw = m.nkv * m.rb();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const kv = try ar.alloc(u8, 2 * n_tok * rw); // K rows, then V rows
    var x: [256]f32 = undefined;
    for (0..2 * n_tok * m.nkv) |i| {
        for (&x) |*v| v.* = r.floatNorm(f32) * (1 + @as(f32, @floatFromInt(i % 7)));
        nvfp4.encodeRow(&x, kv[i * m.rb() ..][0..m.rb()]);
    }
    const sel = try ar.alloc(u32, m.kb);
    var k: usize = 0;
    for (0..ng) |g| if (k < m.kb and r.uintLessThan(usize, ng - g) < m.kb - k) {
        sel[k] = @intCast(g);
        k += 1;
    };
    try testing.expectEqual(m.kb, k);
    const q = try ar.alloc(f32, qd);
    for (q) |*v| v.* = r.floatNorm(f32);
    const proj = try ar.alloc(f32, 2 * qd);
    for (proj) |*v| v.* = r.floatNorm(f32);

    const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
    defer a.deinit();
    a.nv4 = true;
    const dk = try B.alloc(n_tok * rw);
    defer B.free(dk);
    const dv = try B.alloc(n_tok * rw);
    defer B.free(dv);
    try B.upload(dk, kv[0 .. n_tok * rw], gpu.stream);
    try B.upload(dv, kv[n_tok * rw ..], gpu.stream);
    try gpu.put(a.sel, @ptrCast(sel));
    try gpu.put(a.q, q);
    a.setMeta(n_tok);
    try gpu.put(a.meta, a.host_meta);
    const dp = try gpu.allocF32(proj.len);
    defer gpu.freeDev(dp);
    try gpu.put(dp, proj);
    const dout = try gpu.allocF32(qd);
    defer gpu.freeDev(dout);
    try a.attend(dk, dv, dp, dout);
    const out = try ar.alloc(f32, qd);
    try gpu.get(out, dout);

    var kr: Rows = .init(rw);
    defer kr.deinit(gpa);
    var vr: Rows = .init(rw);
    defer vr.deinit(gpa);
    for (0..n_tok) |i| {
        @memcpy(try kr.put(gpa, i), kv[i * rw ..][0..rw]);
        @memcpy(try vr.put(gpa, i), kv[(n_tok + i) * rw ..][0..rw]);
    }
    const ts = ng * m.gsz;
    const n_vis = m.kb * m.gsz + n_tok - ts;
    const w = try ar.alloc(f32, m.nh * n_vis);
    const want = try ar.alloc(f32, qd);
    attn.attend(attn.Paged(u8, .nvfp4), .of(&kr, &vr, m.nkv, m.hd), &c, null, sel, n_tok, ts, q, w, n_vis, want);
    for (0..m.nh) |h| for (0..m.hd) |i| {
        want[h * m.hd + i] *= math.sigmoid(proj[h * 2 * m.hd + m.hd + i]);
    };
    for (want, out) |p, o| try testing.expectApproxEqAbs(p, o, 1e-4 * (1 + @abs(p)));
    try testing.expect(!gpu.failed);
}

test "int8 attend at the real shapes is the CPU's within rounding" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    var c: Config = undefined;
    c.num_heads = m.nh;
    c.num_kv_heads = m.nkv;
    c.head_dim = m.hd;
    c.idx_group = m.gsz;
    var prng = std.Random.DefaultPrng.init(0x17);
    const r = prng.random();
    const n_tok = 2103;
    const ng = n_tok / m.gsz;
    const qd = m.nh * m.hd;
    const rw = m.nkv * m.rbI8();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const kv = try ar.alloc(u8, 2 * n_tok * rw);
    var x: [256]f32 = undefined;
    for (0..2 * n_tok * m.nkv) |i| {
        for (&x) |*v| v.* = r.floatNorm(f32) * (1 + @as(f32, @floatFromInt(i % 7)));
        int8kv.encodeRow(&x, kv[i * m.rbI8() ..][0..m.rbI8()]);
    }
    const sel = try ar.alloc(u32, m.kb);
    var k: usize = 0;
    for (0..ng) |g| if (k < m.kb and r.uintLessThan(usize, ng - g) < m.kb - k) {
        sel[k] = @intCast(g);
        k += 1;
    };
    try testing.expectEqual(m.kb, k);
    const q = try ar.alloc(f32, qd);
    for (q) |*v| v.* = r.floatNorm(f32);
    const proj = try ar.alloc(f32, 2 * qd);
    for (proj) |*v| v.* = r.floatNorm(f32);
    const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
    defer a.deinit();
    a.i8 = true;
    const dk = try B.alloc(n_tok * rw);
    defer B.free(dk);
    const dv = try B.alloc(n_tok * rw);
    defer B.free(dv);
    try B.upload(dk, kv[0 .. n_tok * rw], gpu.stream);
    try B.upload(dv, kv[n_tok * rw ..], gpu.stream);
    try gpu.put(a.sel, @ptrCast(sel));
    try gpu.put(a.q, q);
    a.setMeta(n_tok);
    try gpu.put(a.meta, a.host_meta);
    const dp = try gpu.allocF32(proj.len);
    defer gpu.freeDev(dp);
    try gpu.put(dp, proj);
    const dout = try gpu.allocF32(qd);
    defer gpu.freeDev(dout);
    try a.attend(dk, dv, dp, dout);
    const out = try ar.alloc(f32, qd);
    try gpu.get(out, dout);
    var kr: Rows = .init(rw);
    defer kr.deinit(gpa);
    var vr: Rows = .init(rw);
    defer vr.deinit(gpa);
    for (0..n_tok) |i| {
        @memcpy(try kr.put(gpa, i), kv[i * rw ..][0..rw]);
        @memcpy(try vr.put(gpa, i), kv[(n_tok + i) * rw ..][0..rw]);
    }
    const ts = ng * m.gsz;
    const n_vis = m.kb * m.gsz + n_tok - ts;
    const w = try ar.alloc(f32, m.nh * n_vis);
    const want = try ar.alloc(f32, qd);
    attn.attend(attn.Paged(u8, .int8), .of(&kr, &vr, m.nkv, m.hd), &c, null, sel, n_tok, ts, q, w, n_vis, want);
    for (0..m.nh) |h| for (0..m.hd) |i| {
        want[h * m.hd + i] *= math.sigmoid(proj[h * 2 * m.hd + m.hd + i]);
    };
    for (want, out) |p, o| try testing.expectApproxEqAbs(p, o, 1e-4 * (1 + @abs(p)));
    try testing.expect(!gpu.failed);
}
