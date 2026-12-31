//! Several rows at once give what one row after the other gives.
const debug_env = @import("debug_env");
const std = @import("std");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const hal = @import("../../hardware/hal.zig");
const model_zig = @import("../../models/qwen4/model.zig");
const attn_dev = @import("attn_dev.zig");
pub const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
pub const fp8 = @import("../../kv_cache/fp8.zig");
pub const Rows = @import("../../kv_cache/pages.zig").Rows;
const attn_dev_test = @import("attn_dev_test.zig");
const attn_dev_codecs_test = @import("attn_dev_codecs_test.zig");
pub const testing = attn_dev_test.testing;
const B = attn_dev_test.B;
const gpuOrSkip = attn_dev_test.gpuOrSkip;
const Tiny = attn_dev_test.Tiny;
const keysAndQueries = attn_dev_codecs_test.keysAndQueries;

test "batched round rows (layerRows) are bit-identical to per-row layerAt, short and past the sparse threshold" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.metal or hal.vulkan() or hal.hip) return error.SkipZigTest; // CUDA only
    const f32ToBf16 = @import("../../../model_files/packages/safetensors.zig").f32ToBf16;
    const m: attn_dev.Dims = .{ .nh = 8, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 64, .eps = 1e-6 };
    const qd = m.nh * m.hd;
    const kvd = m.nkv * m.hd;
    const D = m.D;
    const r2 = m.rot / 2;
    const mw = 4 + 2 * m.rot;
    const pw = 2 * qd + 2 * kvd + (m.ih + 1) * D;
    const sw = kvd + 2 * D; // Dims.stageWords, one layer
    var prng = std.Random.DefaultPrng.init(0xbe17);
    const r = prng.random();
    // under budget; crossing the budget mid-round (255: ng passes kb at the last row);
    // past it (sparse top-k every row), aligned and with an open group; then every
    // NVFP4/FP8 combination (the prep_rows flags paths), past the threshold
    const cases = [_]struct { p0: usize, n: usize, nv4: bool, f8: bool }{
        .{ .p0 = 3, .n = 2, .nv4 = false, .f8 = false },
        .{ .p0 = 6, .n = 3, .nv4 = false, .f8 = false },
        .{ .p0 = 255, .n = 5, .nv4 = false, .f8 = false },
        .{ .p0 = 400, .n = 8, .nv4 = false, .f8 = false },
        .{ .p0 = 401, .n = 8, .nv4 = true, .f8 = true },
        .{ .p0 = 401, .n = 8, .nv4 = true, .f8 = false },
        .{ .p0 = 400, .n = 8, .nv4 = false, .f8 = true },
    };
    for (cases) |cs| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const p0 = cs.p0;
        const n = cs.n;
        const cap = p0 + n + 8 * m.gsz;
        const ng0 = p0 / m.gsz;
        const ngf = (p0 + n) / m.gsz;
        const norms = try ar.alloc(f32, 2 * m.hd + 2 * D);
        for (norms) |*v| v.* = 1 + 0.2 * r.floatNorm(f32);
        var kv0: []u16 = &.{};
        var kv4: []u8 = &.{}; // encoded K rows, then V rows (nv4 cases)
        if (cs.nv4) {
            kv4 = try ar.alloc(u8, 2 * p0 * m.nkv * m.rb());
            var xf: [256]f32 = undefined;
            for (0..2 * p0 * m.nkv) |i| {
                for (&xf) |*v| v.* = r.floatNorm(f32);
                nvfp4.encodeRow(&xf, kv4[i * m.rb() ..][0..m.rb()]);
            }
        } else {
            kv0 = try ar.alloc(u16, 2 * p0 * kvd); // K rows, then V rows
            for (kv0) |*v| v.* = f32ToBf16(r.floatNorm(f32));
        }
        const kvrow = if (cs.nv4) m.nkv * m.rb() else kvd * 2; // bytes a token's K (or V) row
        const keys0 = try ar.alloc(f32, @max(1, ng0) * D);
        for (keys0) |*v| v.* = r.floatNorm(f32);
        const codes8 = blk: {
            if (!cs.f8) break :blk @as([]u8, &.{});
            const codes = try ar.alloc(u8, ng0 * fp8.rowBytes(D));
            for (0..ng0) |g| fp8.encodeRow(keys0[g * D ..][0..D], codes[g * fp8.rowBytes(D) ..][0..fp8.rowBytes(D)]);
            break :blk codes;
        };
        const tail0 = try ar.alloc(f32, D);
        for (tail0) |*v| v.* = r.floatNorm(f32);
        const proj = try ar.alloc(f32, n * pw);
        for (proj) |*v| v.* = r.floatNorm(f32);

        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        a.nv4 = cs.nv4;
        a.f8 = cs.f8;
        try a.reserve(cap);
        const x: attn_dev.Layer = .{
            .k = try B.alloc(cap * kvd * 2),
            .v = try B.alloc(cap * kvd * 2),
            .g = try gpu.allocF32(cap / m.gsz * D),
            .tail = try gpu.allocF32(D),
            .norms = try gpu.allocF32(norms.len),
        };
        a.layers[0] = x; // freed with a
        try a.roundBufs(n);
        try testing.expect(try a.ensureRows(n));
        for (0..n) |t| {
            const rm = a.host_metas[t * mw ..][0..mw];
            @memset(rm, 0);
            @as([*]u32, @ptrCast(rm.ptr))[0] = @intCast(p0 + t + 1);
            for (rm[4..]) |*v| v.* = @cos(r.float(f32) * 6);
            _ = r2;
        }
        try gpu.put(a.metas, a.host_metas[0 .. n * mw]);
        try gpu.put(x.norms, norms);

        const dproj = try gpu.allocF32(proj.len);
        defer gpu.freeDev(dproj);
        const dout = try gpu.allocF32(n * qd);
        defer gpu.freeDev(dout);
        // every pass captured: out, the in-place proj, staged rows, new KV, groups, tail, sel
        const out_p = [3][]f32{ try ar.alloc(f32, n * qd), try ar.alloc(f32, n * qd), try ar.alloc(f32, n * qd) };
        const proj_p = [3][]f32{ try ar.alloc(f32, n * pw), try ar.alloc(f32, n * pw), try ar.alloc(f32, n * pw) };
        const stage_p = [3][]f32{ try ar.alloc(f32, n * sw), try ar.alloc(f32, n * sw), try ar.alloc(f32, n * sw) };
        const kv_p = [3][]u8{ try ar.alloc(u8, 2 * n * kvrow), try ar.alloc(u8, 2 * n * kvrow), try ar.alloc(u8, 2 * n * kvrow) };
        const grow = if (cs.f8) fp8.rowBytes(D) else D * 4;
        const grp_p = [3][]u8{ try ar.alloc(u8, ngf * grow), try ar.alloc(u8, ngf * grow), try ar.alloc(u8, ngf * grow) };
        const tail_p = [3][]f32{ try ar.alloc(f32, D), try ar.alloc(f32, D), try ar.alloc(f32, D) };
        const sel_p = [3][]f32{ try ar.alloc(f32, n * m.kb), try ar.alloc(f32, n * m.kb), try ar.alloc(f32, n * m.kb) };
        const sel_one = try ar.alloc(f32, m.kb);

        // layerRows; the per-row loop every round takes; and layerRows with no room for its buffers (a failed allocation): the
        // per-row loop inside it
        const Mode = enum { batched, per_row, no_room };
        for ([_]Mode{ .batched, .per_row, .no_room }, 0..) |mode, pass| {
            // the round's starting mirror state, as before the round
            if (p0 > 0) {
                if (cs.nv4) {
                    try B.upload(x.k, kv4[0 .. p0 * kvrow], gpu.stream);
                    try B.upload(x.v, kv4[p0 * kvrow ..], gpu.stream);
                } else {
                    try B.upload(x.k, std.mem.sliceAsBytes(kv0[0 .. p0 * kvd]), gpu.stream);
                    try B.upload(x.v, std.mem.sliceAsBytes(kv0[p0 * kvd ..]), gpu.stream);
                }
            }
            if (ng0 > 0) {
                if (cs.f8) try B.upload(x.g, codes8, gpu.stream) else try gpu.put(x.g, keys0[0 .. ng0 * D]);
            }
            try gpu.put(x.tail, tail0);
            try gpu.put(dproj, proj);
            switch (mode) {
                .batched => {
                    try a.layerRows(0, n, dproj, dout);
                    try gpu.get(sel_p[pass], a.rsel);
                },
                .per_row => for (0..n) |t| {
                    try a.layerAt(0, t, dproj + t * pw * 4, dout + t * qd * 4);
                    try gpu.get(sel_one, a.sel);
                    @memcpy(sel_p[pass][t * m.kb ..][0..m.kb], sel_one);
                },
                .no_room => { // layerRows' own fallback: no batched-row buffers
                    const bc = a.bcap;
                    a.bcap = 0;
                    errdefer a.bcap = bc;
                    try a.layerRows(0, n, dproj, dout);
                    a.bcap = bc;
                    // layerAt ran inside layerRows: only the last row's selection is still there
                    try gpu.get(sel_one, a.sel);
                    @memcpy(sel_p[pass][(n - 1) * m.kb ..][0..m.kb], sel_one);
                },
            }
            try gpu.get(out_p[pass], dout);
            try gpu.get(proj_p[pass], dproj);
            try gpu.get(stage_p[pass], a.stages);
            try B.download(kv_p[pass][0 .. n * kvrow], x.k + p0 * kvrow, gpu.stream);
            try B.download(kv_p[pass][n * kvrow ..], x.v + p0 * kvrow, gpu.stream);
            if (ngf > 0) try B.download(grp_p[pass], x.g, gpu.stream);
            try gpu.get(tail_p[pass], x.tail);
        }
        std.debug.print("layerRows vs layerAt from {d} tokens, {d} rows (nv4: {}, f8: {}): batched, per-row and the no-room fallback bit-identical (out, proj, stages, KV, groups, tail, sel)\n", .{ p0, n, cs.nv4, cs.f8 });
        try testing.expectEqualSlices(u32, @ptrCast(out_p[0]), @ptrCast(out_p[1]));
        try testing.expectEqualSlices(u32, @ptrCast(out_p[0]), @ptrCast(out_p[2]));
        try testing.expectEqualSlices(u32, @ptrCast(proj_p[0]), @ptrCast(proj_p[1]));
        try testing.expectEqualSlices(u32, @ptrCast(proj_p[0]), @ptrCast(proj_p[2]));
        try testing.expectEqualSlices(u32, @ptrCast(stage_p[0]), @ptrCast(stage_p[1]));
        try testing.expectEqualSlices(u32, @ptrCast(stage_p[0]), @ptrCast(stage_p[2]));
        try testing.expectEqualSlices(u8, kv_p[0], kv_p[1]);
        try testing.expectEqualSlices(u8, kv_p[0], kv_p[2]);
        try testing.expectEqualSlices(u8, grp_p[0], grp_p[1]);
        try testing.expectEqualSlices(u8, grp_p[0], grp_p[2]);
        try testing.expectEqualSlices(u32, @ptrCast(tail_p[0]), @ptrCast(tail_p[1]));
        try testing.expectEqualSlices(u32, @ptrCast(tail_p[0]), @ptrCast(tail_p[2]));
        try testing.expectEqualSlices(u32, @ptrCast(sel_p[0]), @ptrCast(sel_p[1]));
        // the fallback's last row is the per-row pass's last row
        try testing.expectEqualSlices(u32, @ptrCast(sel_p[0][(n - 1) * m.kb ..]), @ptrCast(sel_p[2][(n - 1) * m.kb ..]));
    }
    try testing.expect(!gpu.failed);
}

test "ZINC_ATTN_BENCH=1: GPU attention a layer at 100K tokens, BF16, NVFP4 and int8 KV, f32 vs FP8 keys" {
    if (!debug_env.attnBench()) return error.SkipZigTest;
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    defer attn_dev.idx_fp8 = false;
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    const n = 100_000;
    const ng = n / m.gsz;
    var prng = std.Random.DefaultPrng.init(0xb4);
    const r = prng.random();
    const keys = try gpa.alloc(f32, ng * m.D);
    defer gpa.free(keys);
    const kvd = m.nkv * m.hd;
    const proj = try gpa.alloc(f32, 2 * m.nh * m.hd + 2 * kvd + (m.ih + 1) * m.D);
    defer gpa.free(proj);
    keysAndQueries(r, keys, proj, m.D, false);
    const codes = try gpa.alloc(u8, ng * fp8.rowBytes(m.D));
    defer gpa.free(codes);
    for (0..ng) |g| fp8.encodeRow(keys[g * m.D ..][0..m.D], codes[g * fp8.rowBytes(m.D) ..][0..fp8.rowBytes(m.D)]);
    // K stands in for V
    const bb = try gpa.alloc(u8, n * kvd * 2);
    defer gpa.free(bb);
    for (std.mem.bytesAsSlice(u16, bb)) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(r.floatNorm(f32));
    const nb = try gpa.alloc(u8, n * m.nkv * m.rb());
    defer gpa.free(nb);
    const ib = try gpa.alloc(u8, n * m.nkv * m.rbI8());
    defer gpa.free(ib);
    var x: [256]f32 = undefined;
    for (0..n * m.nkv) |i| {
        for (&x) |*v| v.* = r.floatNorm(f32);
        nvfp4.encodeRow(&x, nb[i * m.rb() ..][0..m.rb()]);
        int8kv.encodeRow(&x, ib[i * m.rbI8() ..][0..m.rbI8()]);
    }
    const dkv = B.alloc(bb.len) catch return error.SkipZigTest;
    defer B.free(dkv);
    const dnv = try B.alloc(nb.len);
    defer B.free(dnv);
    const div = try B.alloc(ib.len);
    defer B.free(div);
    const dg = try B.alloc(keys.len * 4);
    defer B.free(dg);
    const dg8 = try B.alloc(codes.len);
    defer B.free(dg8);
    for ([_]hal.DevPtr{ dkv, dnv, div, dg, dg8 }, [_][]const u8{ bb, nb, ib, std.mem.sliceAsBytes(keys), codes }) |d, h| try B.upload(d, h, gpu.stream);
    const dp = try gpu.allocF32(proj.len);
    defer gpu.freeDev(dp);
    try gpu.put(dp, proj);
    const out = try gpu.allocF32(m.nh * m.hd);
    defer gpu.freeDev(out);
    const iq = dp + 4 * (2 * m.nh * m.hd + 2 * kvd);
    var sel: [2]f64 = @splat(1e9); // f32, fp8 keys (f32 twice: the clocks ramp up)
    var att: [3]f64 = @splat(1e9); // BF16, NVFP4, int8 KV
    for ([_]usize{ 0, 1, 0 }) |f8| {
        attn_dev.idx_fp8 = f8 == 1;
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        try a.reserve(n + 8 * m.gsz);
        try gpu.put(a.q, proj[0 .. m.nh * m.hd]);
        a.setMeta(n);
        try gpu.put(a.meta, a.host_meta);
        const reps = 200;
        var one: [1]f32 = undefined;
        for (0..4) |part| {
            const dv = ([_]hal.DevPtr{ 0, dkv, dnv, div })[part];
            var best: f64 = 1e9;
            for (0..3) |_| {
                a.nv4 = part == 2;
                a.i8 = part == 3;
                const t0 = Gpu.now();
                for (0..reps) |_| {
                    if (part == 0) try a.select(if (f8 == 1) dg8 else dg, iq) else try a.attend(dv, dv, dp, out);
                }
                try gpu.get(&one, out);
                best = @min(best, @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6 / reps);
            }
            if (part == 0) sel[f8] = @min(sel[f8], best) else att[part - 1] = @min(att[part - 1], best);
        }
    }
    std.debug.print("attention a layer, {d}K tokens: select {d:.3} ms (f32 keys, {d:.1} MB) / {d:.3} ms (fp8 keys, {d:.1} MB); attend {d:.3} ms (BF16 KV, {d} MB) / {d:.3} ms (NVFP4 KV, {d} MB) / {d:.3} ms (int8 KV, {d} MB)\n", .{ n / 1000, sel[0], @as(f64, @floatFromInt(keys.len * 4)) / 1e6, sel[1], @as(f64, @floatFromInt(codes.len)) / 1e6, att[0], 2 * bb.len / 1000000, att[1], 2 * nb.len / 1000000, att[2], 2 * ib.len / 1000000 });
}

// The GQA FlashDecoding attend (4f577cae) must equal the old per-head attend:
// same per-head max/sum/acc reductions, bit for bit. a.attend picks GQA when
// rep/hd allow it; a.gqa = @splat(null) forces the old path for the reference.
// layerRange's batched kernels (8c5aca4f) vs the per-token layerAt loop: identical
// outputs bit for bit. The batched prep fans blocks over tokens on the shared tail;
// a round crossing a group boundary races the tail accumulation unless the tail
// block (b == nh+nkv+ih) is the only one that touches it and returns early otherwise.
test "layerRange equals layerAt token by token across a group boundary (bf16, nvfp4, int8)" {
    for ([_]@import("../../models/qwen4/state.zig").KvCodec{ .bf16, .nvfp4, .int8 }) |codec| try rangeIsRows(codec);
}

fn rangeIsRows(codec: @import("../../models/qwen4/state.zig").KvCodec) !void {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    var prng = std.Random.DefaultPrng.init(0x1a7e);
    const r = prng.random();
    const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
    defer a.deinit();
    try testing.expect(a.batch_k[0] != null);
    a.nv4 = codec == .nvfp4;
    a.i8 = codec == .int8;
    // one layer mirror by hand (norms = 1, empty KV rows, zero tail)
    const cap: usize = 4096; // >= pos+n below: the mirror invariant (cap >= n_tok)
    a.cap = cap;
    const nsc: usize = cap / @as(usize, m.gsz);
    const nsc_bytes: usize = nsc * 4;
    a.scores = try B.allocFor(.scratch, nsc_bytes); // bytes: hal allocFor
    defer B.free(a.scores);
    a.layers[0] = .{ .on = true };
    const x = &a.layers[0].?;
    x.k = try B.allocFor(.mirror, cap * m.nkv * m.hd * 2);
    x.v = try B.allocFor(.mirror, cap * m.nkv * m.hd * 2);
    x.g = try B.allocFor(.mirror, (cap / m.gsz) * m.D * 4);
    x.tail = try B.allocFor(.mirror, m.D * 4);
    x.norms = try B.allocFor(.mirror, (2 * m.hd + 2 * m.D) * 4);
    defer {
        B.free(x.k);
        B.free(x.v);
        B.free(x.g);
        B.free(x.tail);
        B.free(x.norms);
    }
    const none = try gpa.alloc(f32, cap * m.nkv * m.hd / 2);
    defer gpa.free(none);
    @memset(none, 0);
    for ([_]hal.DevPtr{ x.k, x.v, x.g }, [_]usize{ none.len, none.len, (cap / m.gsz) * m.D }) |d, len| try gpu.put(d, none[0..len]);
    const ones = try gpa.alloc(f32, 2 * m.hd + 2 * m.D);
    defer gpa.free(ones);
    @memset(ones, 1);
    try gpu.put(x.norms, ones);
    const zeros = try gpa.alloc(f32, m.D);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    try gpu.put(x.tail, zeros);
    // host state for rope (beginRound reads st.pos/ropeAt only)
    const cs = @import("../../models/qwen4/config.zig");
    _ = cs;
    const inv_freq = try gpa.alloc(f32, m.rot / 2);
    defer gpa.free(inv_freq);
    for (inv_freq, 0..) |*v, i| v.* = @floatFromInt(i + 1);
    const State = @import("../../models/qwen4/state.zig").State;
    var st: State = undefined;
    @memset(std.mem.asBytes(&st), 0);
    st.inv_freq = inv_freq;
    const p0: usize = 2097; // tail_n = 1 (2097 % 4); round of 4 crosses the group at 2100
    st.pos = p0;
    try a.beginRound(&st, &.{4});
    const pw = 2 * m.nh * m.hd + 2 * m.nkv * m.hd + (m.ih + 1) * m.D;
    const proj = try gpa.alloc(f32, 4 * pw);
    defer gpa.free(proj);
    for (proj) |*v| v.* = r.floatNorm(f32);
    const dproj = try gpu.allocF32(proj.len);
    defer gpu.freeDev(dproj);
    try gpu.put(dproj, proj);
    const out = try gpa.alloc(f32, 4 * m.nh * m.hd);
    defer gpa.free(out);
    const dout = try gpu.allocF32(out.len);
    defer gpu.freeDev(dout);
    // reference: layerAt per token
    for (0..4) |i| try a.layerAt(0, i, dproj + i * pw * 4, dout + i * m.nh * m.hd * 4);
    try gpu.get(out, dout);
    const tail_ref = try gpa.alloc(f32, m.D);
    defer gpa.free(tail_ref);
    try gpu.get(tail_ref, x.tail);
    // reset the tail and the (in-place-normed) proj, then the batched path
    try gpu.put(x.tail, zeros);
    try gpu.put(dproj, proj);
    try a.layerRange(0, 0, 4, dproj, dout);
    const got = try gpa.alloc(f32, out.len);
    defer gpa.free(got);
    try gpu.get(got, dout);
    for (out, got) |w, g| try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
    const tail_got = try gpa.alloc(f32, m.D);
    defer gpa.free(tail_got);
    try gpu.get(tail_got, x.tail);
    for (tail_ref, tail_got) |w, g| try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
    try testing.expect(!gpu.failed);
}

test "GQA attend equals the per-head attend bit for bit (bf16, nvfp4, int8)" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    // real-model shape: rep 8, hd 256 (nv4/i8 take QH=4, bf16 QH=2)
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    var prng = std.Random.DefaultPrng.init(0x6a7a);
    const r = prng.random();
    const n_tok = 2103;
    const ng = n_tok / m.gsz;
    const qd = m.nh * m.hd;
    const proj = try gpa.alloc(f32, 2 * qd);
    defer gpa.free(proj);
    for (proj) |*v| v.* = r.floatNorm(f32);
    const q = try gpa.alloc(f32, qd);
    defer gpa.free(q);
    for (q) |*v| v.* = r.floatNorm(f32);
    const sel = try gpa.alloc(u32, m.kb);
    defer gpa.free(sel);
    var kk: usize = 0;
    for (0..ng) |g| if (kk < m.kb and r.uintLessThan(usize, ng - g) < m.kb - kk) {
        sel[kk] = @intCast(g);
        kk += 1;
    };
    try testing.expectEqual(m.kb, kk);
    inline for ([_]@import("../../models/qwen4/state.zig").KvCodec{ .bf16, .nvfp4, .int8 }) |fmt| {
        const rb = switch (fmt) {
            .bf16 => m.hd * 2,
            .nvfp4 => nvfp4.rowBytes(m.hd),
            .int8 => int8kv.rowBytes(m.hd),
        };
        const rw = m.nkv * rb;
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        switch (fmt) {
            .bf16 => {},
            .nvfp4 => a.nv4 = true,
            .int8 => a.i8 = true,
        }
        try testing.expect(a.gqa[
            switch (fmt) {
                .bf16 => 0,
                .nvfp4 => 1,
                .int8 => 2,
            }
        ] != null);
        const kv = try gpa.alloc(u8, 2 * n_tok * rw);
        defer gpa.free(kv);
        switch (fmt) {
            .bf16 => {
                const w = @as([*]u16, @ptrCast(@alignCast(kv.ptr)))[0 .. 2 * n_tok * rw / 2];
                for (w) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(r.floatNorm(f32));
            },
            .nvfp4 => {
                var x: [256]f32 = undefined;
                for (0..2 * n_tok * m.nkv) |i| {
                    for (&x) |*v| v.* = r.floatNorm(f32) * (1 + @as(f32, @floatFromInt(i % 7)));
                    nvfp4.encodeRow(&x, kv[i * rb ..][0..rb]);
                }
            },
            .int8 => {
                var x: [256]f32 = undefined;
                for (0..2 * n_tok * m.nkv) |i| {
                    for (&x) |*v| v.* = r.floatNorm(f32) * (1 + @as(f32, @floatFromInt(i % 7)));
                    int8kv.encodeRow(&x, kv[i * rb ..][0..rb]);
                }
            },
        }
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
        const out = try gpa.alloc(f32, qd);
        defer gpa.free(out);
        const got = try gpa.alloc(f32, qd);
        defer gpa.free(got);
        // reference: the per-head attend (no GQA kernels)
        const save_gqa = a.gqa;
        a.gqa = @splat(null);
        try a.attend(dk, dv, dp, dout);
        try gpu.get(out, dout);
        // GQA attend
        a.gqa = save_gqa;
        try a.attend(dk, dv, dp, dout);
        try gpu.get(got, dout);
        for (out, got) |w, g| try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
    }
    try testing.expect(!gpu.failed);
}

/// Every row the mirror holds for st is the host's, byte for byte (FP8 keys: the host's, encoded).
fn expectMirror(t: *Tiny, a: *attn_dev.AttnDev, st: *model_zig.State) !void {
    const gpa = testing.allocator;
    try testing.expectEqual(st.pos, a.pos);
    for (st.layers, a.layers) |*ls, l| if (l) |x| {
        const as = &ls.attn.?;
        try testing.expect(x.on);
        const kv = if (a.nv4) [2]*Rows{ &as.k4, &as.v4 } else [2]*Rows{ &as.k, &as.v };
        for (kv, [_]hal.DevPtr{ x.k, x.v }) |r, p| {
            try testing.expectEqual(st.pos, r.len);
            const dev = try gpa.alloc(u8, r.len * r.row_bytes);
            defer gpa.free(dev);
            try B.download(dev, p, t.gpu.stream);
            try B.syncStream(t.gpu.stream);
            for (0..r.len) |i| try testing.expectEqualSlices(u8, r.row(i), dev[i * r.row_bytes ..][0..r.row_bytes]);
        }
        const g = &as.groups;
        const D = t.model.cfg.idx_head_dim;
        const rb = if (a.f8) fp8.rowBytes(D) else g.row_bytes;
        const dev = try gpa.alloc(u8, g.len * rb);
        defer gpa.free(dev);
        if (g.len > 0) try B.download(dev, x.g, t.gpu.stream);
        const tail = try gpa.alloc(f32, as.tail.len);
        defer gpa.free(tail);
        try B.download(std.mem.sliceAsBytes(tail), x.tail, t.gpu.stream);
        try B.syncStream(t.gpu.stream);
        var row: [64]u8 = undefined;
        for (0..g.len) |i| {
            if (a.f8) fp8.encodeRow(@alignCast(std.mem.bytesAsSlice(f32, g.row(i))), row[0..rb]);
            try testing.expectEqualSlices(u8, if (a.f8) row[0..rb] else g.row(i), dev[i * rb ..][0..rb]);
        }
        try testing.expectEqualSlices(f32, as.tail, tail);
    };
}

test "a kept mirror sends only the rows the host changed since, and holds the host's bytes" {
    const gpa = testing.allocator;
    defer model_zig.devstep.gpu_attn = false;
    defer attn_dev.idx_fp8 = false;
    for ([_]struct { @import("../../models/qwen4/state.zig").KvCodec, bool }{ .{ .bf16, false }, .{ .nvfp4, true } }) |k| {
        var t: Tiny = undefined;
        try t.init();
        defer t.deinit();
        attn_dev.idx_fp8 = k[1];
        const V = t.model.cfg.vocab_size;
        const out = try gpa.alloc(f32, 40 * V);
        defer gpa.free(out);
        var st = try t.run(k[0], true, out);
        defer st.deinit();
        const a = t.dev.ad.?;
        const gsz = t.model.cfg.idx_group;
        // a new request on the same conversation: the first build was at token 0, so every row goes up
        a.hostMoved();
        try testing.expect(a.ready(&st));
        try testing.expectEqual(@as(usize, 40), a.sent);
        try expectMirror(&t, a, &st);
        a.hostMoved(); // nothing changed: at most the open group's tokens
        try testing.expect(a.ready(&st) and a.sent < gsz);

        // the host goes on alone (a follow-up's prompt): its rows only
        try t.dev.pull(&st);
        st.dev = null;
        model_zig.devstep.gpu_attn = false;
        var snap = try @import("../../chats/snapshot.zig").Snapshot.init(gpa, &st);
        defer snap.deinit();
        try snap.save(&st);
        for (0..15) |i| _ = try t.model.step(&st, @intCast(3 + i), true);
        a.hostMoved();
        try testing.expect(a.ready(&st) and a.sent >= 15 and a.sent < 15 + gsz);
        try expectMirror(&t, a, &st);
        // cut back to the snapshot, then other tokens
        try snap.restore(&st);
        for (0..3) |i| _ = try t.model.step(&st, @intCast(90 - i), true);
        a.hostMoved();
        try testing.expect(a.ready(&st) and a.sent >= 3 and a.sent < 3 + gsz);
        try expectMirror(&t, a, &st);

        // after an error nothing the mirror holds is trusted, however many requests start since
        a.stale = true;
        a.hostMoved();
        a.hostMoved();
        try testing.expect(a.ready(&st));
        try testing.expectEqual(st.pos, a.sent);
        // another conversation, and back: whole each time
        var other = try model_zig.State.init(gpa, &t.model);
        defer other.deinit();
        other.kv_codec = k[0];
        for (0..20) |i| _ = try t.model.step(&other, @intCast(7 + i), true);
        a.hostMoved();
        try testing.expect(a.ready(&other));
        try testing.expectEqual(@as(usize, 20), a.sent);
        try expectMirror(&t, a, &other);
        a.hostMoved();
        try testing.expect(a.ready(&st));
        try testing.expectEqual(st.pos, a.sent);
        // given up for its VRAM
        attn_dev.idle = a;
        try testing.expect(attn_dev.dropIdle() and attn_dev.idle == null and a.cap == 0 and !attn_dev.dropIdle());
        a.hostMoved();
        try testing.expect(a.ready(&st));
        try testing.expectEqual(st.pos, a.sent);
        try expectMirror(&t, a, &st);
        try testing.expect(!t.gpu.failed);
    }
}
