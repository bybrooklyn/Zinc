//! k_pf_attend against the CPU's attention (attn.attend, gated) at the real shape.
const debug_env = @import("debug_env");
const std = @import("std");
const testing = std.testing;
const attn = @import("attn.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Config = @import("../../models/qwen4/config.zig").Config;
const PfAttn = @import("pf_attn.zig").PfAttn;
const sigmoid = @import("../../hardware/cpu/math.zig").sigmoid;
const f32ToBf16 = @import("../../../model_files/packages/safetensors.zig").f32ToBf16;

test "GPU prefill attention matches the CPU's, real shape, groups and open tails" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_heads = 4;
    c.idx_group = 4;
    c.idx_budget = 2048;
    c.idx_head_dim = 128;
    c.rotary_dim = 64;
    c.rms_norm_eps = 1e-6;
    c.layer_kinds = &.{ .linear_attention, .indexed_attention };
    const kb: usize = 512;
    const qd = 16 * 256;
    const p0 = 2995; // past the budget: 512 groups; tails of 0-3 tokens
    const n = 37;
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var tail: [128]f32 = undefined;
    var as = attn.AttnState.init(&c, &tail);
    defer as.deinit(gpa);
    var row: [512]u16 = undefined;
    for (0..p0 + n) |t| for ([_]*@import("../../kv_cache/pages.zig").Rows{ &as.k, &as.v }) |rows| {
        for (&row) |*v| v.* = f32ToBf16(r.floatNorm(f32));
        @memcpy(try rows.put(gpa, t), std.mem.sliceAsBytes(&row));
    };
    const q = try gpa.alloc(f32, 2 * n * qd);
    defer gpa.free(q);
    for (q) |*v| v.* = r.floatNorm(f32) * 0.2;
    const sel = try gpa.alloc(u32, n * kb);
    defer gpa.free(sel);
    for (0..n) |t| for (sel[t * kb ..][0..kb], 0..) |*s, i| {
        s.* = @intCast((i * 7 + t) % ((p0 + t + 1) / 4)); // distinct, closed groups
    };
    const x = (try PfAttn.init(gpa, gpu, &c, p0 + n, n)) orelse return error.SkipZigTest;
    defer x.deinit();
    const out = try gpu.allocF32(n * qd);
    defer gpu.freeDev(out);
    // two calls: the second chunk's rows go up after the first's
    try x.run(1, &as, p0 - 9, 9, q, sel, out);
    const got1 = try gpa.alloc(f32, 9 * qd);
    defer gpa.free(got1);
    try gpu.get(got1, out);
    try x.run(1, &as, p0, n, q, sel, out);
    const got = try gpa.alloc(f32, n * qd);
    defer gpa.free(got);
    try gpu.get(got, out);
    const w = try gpa.alloc(f32, 16 * (kb * 4 + 4));
    defer gpa.free(w);
    var want: [qd]f32 = undefined;
    const kv = attn.Paged(u16, .bf16).of(&as.k, &as.v, 2, 256);
    var worst: f32 = 0;
    for (0..n) |t| {
        const n_tok = p0 + t + 1;
        const ns: usize = @min(n_tok / 4, kb);
        const ts = n_tok / 4 * 4;
        const n_vis = ns * 4 + n_tok - ts;
        attn.attend(attn.Paged(u16, .bf16), kv, &c, null, sel[t * kb ..][0..ns], n_tok, ts, q[t * qd ..][0..qd], w[0 .. 16 * n_vis], n_vis, &want);
        for (want, got[t * qd ..][0..qd], q[(n + t) * qd ..][0..qd]) |a, b, g| worst = @max(worst, @abs(a * sigmoid(g) - b));
    }
    // F16 Q, P, K and V on the tensor cores; F32 dots otherwise
    if (x.ftc != null) std.debug.print("TC prefill attention vs the CPU's: worst {e:.2}\n", .{worst});
    try testing.expect(worst < @as(f32, if (x.ftc != null) 2e-4 else 1e-5));
    // in two parts (prefill_dev.attnParts): the same floats
    const parts = try gpa.alloc(f32, n * qd);
    defer gpa.free(parts);
    @memset(parts, 0);
    try gpu.put(out, parts);
    try x.kvUp(1, &as, p0, n);
    const h = 20;
    try x.attend(1, p0, h, q[0 .. h * qd], q[n * qd ..][0 .. h * qd], sel, out, 0);
    try x.attend(1, p0 + h, n - h, q[h * qd .. n * qd], q[(n + h) * qd ..][0 .. (n - h) * qd], sel[h * kb ..], out, h);
    try gpu.get(parts, out);
    try testing.expectEqualSlices(f32, got, parts);
    try testing.expect(!gpu.failed);
}

test "gathered K/V at the real shape: BF16 as the CPU's attend, NVFP4 within BF16 rounding" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const nvfp4 = @import("../../kv_cache/nvfp4.zig");
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_group = 4;
    c.idx_budget = 2048;
    c.idx_head_dim = 128;
    c.rotary_dim = 64;
    c.rms_norm_eps = 1e-6;
    c.layer_kinds = &.{ .linear_attention, .indexed_attention };
    const kb: usize = 512;
    const qd = 16 * 256;
    const p0 = 6001;
    const n = 37;
    var prng = std.Random.DefaultPrng.init(12);
    const r = prng.random();
    var tail: [128]f32 = undefined;
    var as = attn.AttnState.init(&c, &tail);
    defer as.deinit(gpa);
    const rb = nvfp4.rowBytes(256);
    const int8kv = @import("../../kv_cache/int8kv.zig");
    const rb8 = int8kv.rowBytes(256);
    var f: [512]f32 = undefined;
    for (0..p0 + n) |t| for ([_]*@import("../../kv_cache/pages.zig").Rows{ &as.k, &as.v }, [_]*@import("../../kv_cache/pages.zig").Rows{ &as.k4, &as.v4 }, [_]*@import("../../kv_cache/pages.zig").Rows{ &as.k8, &as.v8 }) |rows, rows4, rows8| {
        for (&f) |*v| v.* = r.floatNorm(f32);
        for (std.mem.bytesAsSlice(u16, try rows.put(gpa, t)), f) |*d, v| d.* = f32ToBf16(v);
        const o = try rows4.put(gpa, t);
        for (0..2) |h| nvfp4.encodeRow(f[h * 256 ..][0..256], o[h * rb ..][0..rb]);
        const o8 = try rows8.put(gpa, t);
        for (0..2) |h| int8kv.encodeRow(f[h * 256 ..][0..256], o8[h * rb8 ..][0..rb8]);
    };
    const q = try gpa.alloc(f32, 2 * n * qd);
    defer gpa.free(q);
    for (q) |*v| v.* = r.floatNorm(f32) * 0.2;
    const sel = try gpa.alloc(u32, n * kb);
    defer gpa.free(sel);
    for (0..n) |t| for (sel[t * kb ..][0..kb], 0..) |*s, i| {
        s.* = @intCast(i * 2 + t); // overlapping, closed, ascending
    };
    const x = (try PfAttn.initGather(gpa, gpu, &c, p0 + n, n)) orelse {
        std.debug.print("gathered K/V: no VRAM ({d} MB free)\n", .{gpu.freeVram() >> 20});
        return error.SkipZigTest;
    };
    var live = true;
    defer if (live) x.deinit();
    const gather = @import("../../memory_planner/mem.zig").ram.getPtr(.gather);
    const g0 = gather.get();
    const out = try gpu.allocF32(n * qd);
    defer gpu.freeDev(out);
    const got = try gpa.alloc(f32, n * qd);
    defer gpa.free(got);
    const w = try gpa.alloc(f32, 16 * (kb * 4 + 4));
    defer gpa.free(w);
    var want: [qd]f32 = undefined;
    for ([_]@import("../../models/qwen4/state.zig").KvCodec{ .bf16, .nvfp4, .int8 }) |codec| {
        const nv4 = codec == .nvfp4;
        try testing.expect(try x.gatherAttend(&as, codec, p0, n, q, sel, out));
        // the ledger: the staged rows are `gather`'s while x holds them
        try testing.expectEqual(g0 + std.mem.sliceAsBytes(x.gk).len + x.gnv4.len, gather.get());
        try gpu.get(got, out);
        var worst: f32 = 0;
        for (0..n) |t| {
            const n_tok = p0 + t + 1;
            const ns: usize = @min(n_tok / 4, kb);
            const ts = n_tok / 4 * 4;
            const n_vis = ns * 4 + n_tok - ts;
            const s = sel[t * kb ..][0..ns];
            if (nv4) {
                attn.attend(attn.Paged(u8, .nvfp4), .of(&as.k4, &as.v4, 2, 256), &c, null, s, n_tok, ts, q[t * qd ..][0..qd], w[0 .. 16 * n_vis], n_vis, &want);
            } else if (codec == .int8) {
                attn.attend(attn.Paged(u8, .int8), .of(&as.k8, &as.v8, 2, 256), &c, null, s, n_tok, ts, q[t * qd ..][0..qd], w[0 .. 16 * n_vis], n_vis, &want);
            } else attn.attend(attn.Paged(u16, .bf16), .of(&as.k, &as.v, 2, 256), &c, null, s, n_tok, ts, q[t * qd ..][0..qd], w[0 .. 16 * n_vis], n_vis, &want);
            for (want, got[t * qd ..][0..qd], q[(n + t) * qd ..][0..qd]) |a, b, g| worst = @max(worst, @abs(a * sigmoid(g) - b));
        }
        std.debug.print("gathered K/V, {s}: worst error {e:.2}\n", .{ @tagName(codec), worst });
        try testing.expect(worst < @as(f32, if (nv4) 2e-2 else if (codec == .int8) 5e-3 else if (x.ftc != null) 2e-4 else 1e-5)); // TC: F16 K/V
    }
    try testing.expect(!gpu.failed);
    live = false;
    x.deinit();
    try testing.expectEqual(g0, gather.get());
}

test "resident prefill in 1024-, 2048- and 4096-token chunks matches the CPU prefill (tiny model)" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 4200);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(3);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    const sel0 = @import("pf_sel.zig").PfSel.calls;
    defer PfAttn.max_slots = null;
    const pd = @import("../../prompt_processing/prefill_dev.zig");
    defer pd.pin = null;
    const refills0 = PfAttn.refills;
    for ([_]usize{ 1024, 2048, 4096, 1024 }, 0..) |chunk, i| {
        PfAttn.max_slots = if (i == 3) 1 else null; // last: one K/V slot, the layers take turns
        pd.pin = chunk;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = chunk;
        const got = (try model.prefill(&g, toks, true, null)).?;
        for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    }
    if (@import("pf_sel.zig").PfSel.on()) try testing.expect(@import("pf_sel.zig").PfSel.calls > sel0); // the GPU picked the groups
    try testing.expect(PfAttn.refills > refills0);
    try testing.expect(!gpu.failed);
}

test "gathered K/V (no room for the context's, or NVFP4 rows) matches the CPU prefill (tiny model)" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 3000);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(5);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    defer PfAttn.force_gather = false;
    for ([_]@import("../../models/qwen4/state.zig").KvCodec{ .bf16, .nvfp4 }) |codec| {
        var cpu = try mz.State.init(gpa, &model);
        defer cpu.deinit();
        cpu.kv_codec = codec;
        const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
        defer gpa.free(want);
        PfAttn.force_gather = true; // test gather path explicitly for both bf16 and nvfp4
        const before = PfAttn.gathered;
        var st = try mz.State.init(gpa, &model);
        defer st.deinit();
        st.kv_codec = codec;
        st.gpu = gpu;
        st.trunk = dev;
        st.prefill_chunk = 1024;
        const got = (try model.prefill(&st, toks, true, null)).?;
        if (debug_env.pfGather() == null) try testing.expect(PfAttn.gathered > before);
        if (codec == .bf16) {
            for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
            continue;
        }
        // NVFP4 rows go to the GPU as BF16 (decoded, rounded): the tiny model's 2-group
        // budget turns that into some other picks, so the logits as a whole
        var d: f64 = 0;
        var m: f64 = 0;
        for (want, got) |x, y| {
            d += @abs(x - y);
            m += @abs(x);
        }
        std.debug.print("gathered NVFP4 prefill vs CPU: mean logit error {d:.4} of mean {d:.3}\n", .{ d / @as(f64, @floatFromInt(want.len)), m / @as(f64, @floatFromInt(want.len)) });
        try testing.expect(d < 0.01 * m);
    }
    try testing.expect(!gpu.failed);
}

fn codedPrefill(codec: @import("../../models/qwen4/state.zig").KvCodec) !void {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 3000);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(6);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    cpu.kv_codec = codec;
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    const before_calls = PfAttn.calls;
    const before_gather = PfAttn.gathered;
    const before_prep = PfAttn.prepped;
    var st = try mz.State.init(gpa, &model);
    defer st.deinit();
    st.kv_codec = codec;
    st.gpu = gpu;
    st.trunk = dev;
    st.prefill_chunk = 1024;
    const got = (try model.prefill(&st, toks, true, null)).?;
    try testing.expect(PfAttn.calls > before_calls);
    try testing.expectEqual(before_gather, PfAttn.gathered);
    if (!@import("../../hardware/hal.zig").metal) try testing.expect(PfAttn.prepped > before_prep); // the card made the rows, in either codec
    var d: f64 = 0;
    var m: f64 = 0;
    for (want, got) |x, y| {
        d += @abs(x - y);
        m += @abs(x);
    }
    try testing.expect(d < 0.01 * m);
    try testing.expect(!gpu.failed);
    // the rows it left on the host: as many, and the CPU goes on from them as from its own
    for (cpu.layers, st.layers) |*x, *y| if (x.attn) |*p| for ([_]usize{ p.k.len, p.k4.len, p.k8.len }, [_]usize{ y.attn.?.k.len, y.attn.?.k4.len, y.attn.?.k8.len }) |n0, n1| try testing.expectEqual(n0, n1);
    st.trunk = null;
    st.gpu = null;
    const next = try gpa.dupe(f32, (try model.step(&cpu, toks[5], true)).?);
    defer gpa.free(next);
    d = 0;
    m = 0;
    for (next, (try model.step(&st, toks[5], true)).?) |x, y| {
        d += @abs(x - y);
        m += @abs(x);
    }
    try testing.expect(d < 0.01 * m);
}

test "whole-context NVFP4 prefill attention on GPU matches CPU prefill (tiny model)" {
    try codedPrefill(.nvfp4);
}

test "int8 K/V: the GPU-resident prefill matches the CPU prefill (tiny model)" {
    try codedPrefill(.int8);
}

test "int8 K/V: a context of more than one staging goes up whole for a later prompt" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 4600);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(6);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var out: [2][]f32 = undefined;
    for (&out, 0..) |*o, i| {
        var st = try mz.State.init(gpa, &model);
        defer st.deinit();
        st.kv_codec = .int8;
        if (i == 1) {
            st.gpu = gpu;
            st.trunk = dev;
            st.prefill_chunk = 1024;
        }
        _ = try model.prefill(&st, toks[0..4300], true, null);
        if (dev.pfa) |x| { // the copy on the card is gone: all rows go up again
            x.deinit();
            dev.pfa = null;
        }
        o.* = try gpa.dupe(f32, (try model.prefill(&st, toks[4300..], true, null)).?);
    }
    defer for (out) |o| gpa.free(o);
    var d: f64 = 0;
    var m: f64 = 0;
    for (out[0], out[1]) |x, y| {
        d += @abs(x - y);
        m += @abs(x);
    }
    try testing.expect(d < 0.01 * m);
    try testing.expect(!gpu.failed);
}

test "VRAM short at setup: the chunk halves, then the host path; logits match the CPU's" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const hal = @import("../../hardware/hal.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 1100);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(9);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    const H4 = model.cfg.hidden_size * model.cfg.hc_count;
    const pd = @import("../../prompt_processing/prefill_dev.zig");
    pd.pin = 1024;
    defer pd.pin = null;
    defer hal.refuse_above = null;
    // the GDN core's scratch (the largest a token here) fits at 256 tokens: 1024 halves
    // twice; then not even the streams (H4 floats a token) at 64
    const gdn = model.cfg.num_v_heads * 256 * (2 * 128 + 1) * 4;
    for ([_]usize{ 256, 32 }) |fit_tok| {
        dev.pf.free(dev);
        hal.refuse_above = if (fit_tok == 256) gdn else fit_tok * H4 * 4;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 1024;
        const got = (try model.prefill(&g, toks, true, null)).?;
        hal.refuse_above = null;
        for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
        try testing.expectEqual(if (fit_tok == 256) @as(usize, 256) else 0, dev.pf.cap);
    }
}

test "a raised chunk's buffers, F16 copy and GDN scratch go back after the prompt" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 2100);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(11);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    const pd = @import("../../prompt_processing/prefill_dev.zig");
    pd.pin = 2048; // raised from the caller's 512
    defer pd.pin = null;
    var g = try mz.State.init(gpa, &model);
    defer g.deinit();
    g.gpu = gpu;
    g.trunk = dev;
    g.prefill_chunk = 512;
    const got = (try model.prefill(&g, toks, true, null)).?;
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expectEqual(@as(usize, 0), dev.pf.cap);
    try testing.expectEqual(@as(usize, 0), gpu.bcap);
    try testing.expectEqual(@as(usize, 0), dev.scr_cap);
}

test "a prompt fed in slices keeps attention's device K/V; rows changed under it go up again" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const V: u32 = @intCast(model.cfg.vocab_size);
    const toks = try gpa.alloc(u32, 400);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(5);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, V);
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    var g = try mz.State.init(gpa, &model);
    defer g.deinit();
    g.gpu = gpu;
    g.trunk = dev;
    g.prefill_chunk = 100;
    for (0..2) |round| {
        // slices: the copy stays between them, given back after the last
        const kept0 = PfAttn.kept;
        var at: usize = 0;
        var got: ?[]const f32 = null;
        while (at < toks.len) : (at += 100) {
            g.pf_ahead = toks.len - at - 100;
            got = try model.prefill(&g, toks[at..][0..100], at + 100 == toks.len, null);
            try testing.expectEqual(g.pf_ahead > 0, dev.pfa != null);
        }
        try testing.expectEqual(kept0 + 3, PfAttn.kept);
        for (want, got.?) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
        if (round == 1) break;
        // a wrong 200 tokens kept, then the right ones stepped in under the copy
        g.reset(&model);
        const bad = try gpa.dupe(u32, toks[0..200]);
        defer gpa.free(bad);
        for (bad[100..]) |*t| t.* = (t.* + 1) % V;
        g.pf_ahead = 200;
        _ = try model.prefill(&g, bad, false, null);
        g.reset(&model);
        for (toks[0..200]) |t| _ = try model.prefill(&g, &.{t}, false, null);
        g.pf_ahead = 0;
        const got2 = (try model.prefill(&g, toks[200..], true, null)).?;
        for (want, got2) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
        g.reset(&model);
    }
    try testing.expect(!gpu.failed);
}

test "prefill with int8 KV on GPU trunk: no device gather, logits match CPU int8" {
    // local guard for the stacked pf gather: int8 prefill must stay CPU-attention
    // (as.k empty) and produce the CPU int8 logits, never read BF16 rows.
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const tiny = @import("../../../tests/testdata.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try gpa.alloc(u32, 400);
    defer gpa.free(toks);
    var prng = std.Random.DefaultPrng.init(11);
    for (toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    cpu.kv_codec = .int8;
    const want = try gpa.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    defer gpa.free(want);
    var g = try mz.State.init(gpa, &model);
    defer g.deinit();
    g.kv_codec = .int8;
    g.gpu = gpu;
    g.trunk = dev;
    g.prefill_chunk = 100;
    const got = (try model.prefill(&g, toks, true, null)).?;
    try testing.expect(dev.pfa == null);
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

test "qprep: q's norm and rope on the GPU equal attn.prep's to the bit, gates copied" {
    const gpa = testing.allocator;
    const math = @import("../../hardware/cpu/math.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_heads = 4;
    c.idx_group = 4;
    c.idx_budget = 2048;
    c.idx_head_dim = 128;
    c.rotary_dim = 64;
    c.rms_norm_eps = 1e-6;
    c.layer_kinds = &.{.indexed_attention};
    const n = 5;
    const qd = 16 * 256;
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const qg = try gpa.alloc(f32, n * 2 * qd);
    defer gpa.free(qg);
    for (qg) |*v| v.* = r.floatNorm(f32);
    var norm: [256]f32 = undefined;
    for (&norm) |*v| v.* = 1 + 0.1 * r.floatNorm(f32);
    var tab: [n * 64]f32 = undefined;
    for (0..n) |t| for (0..32) |i| {
        const a = @as(f32, @floatFromInt(t + 3)) * @exp(-0.3 * @as(f32, @floatFromInt(i)));
        tab[t * 64 + i] = @cos(a);
        tab[t * 64 + 32 + i] = @sin(a);
    };
    const x = (try PfAttn.init(gpa, gpu, &c, 64, n)) orelse return error.SkipZigTest;
    defer x.deinit();
    const dq = try gpu.allocF32(n * 2 * qd);
    defer gpu.freeDev(dq);
    try gpu.put(dq, qg);
    try x.qprep(dq, &norm, &tab, n);
    const got = try gpa.alloc(f32, 2 * n * qd);
    defer gpa.free(got);
    try gpu.get(got, x.qd); // queries [n_cap][q_dim], then gates (n_cap = n)
    for (0..n) |t| for (0..16) |h| {
        var want: [256]f32 = undefined;
        const src = qg[(t * 16 + h) * 512 ..];
        @memcpy(&want, src[0..256]);
        math.rmsNorm(&want, &norm, 1e-6);
        math.rotate(want[0..64], tab[t * 64 ..][0..32], tab[t * 64 + 32 ..][0..32]);
        const o = (t * 16 + h) * 256;
        try testing.expectEqualSlices(f32, &want, got[o..][0..256]);
        try testing.expectEqualSlices(f32, src[256..512], got[n * qd + o ..][0..256]);
    };
    try testing.expect(!gpu.failed);
}

test "kvFetchHost: a failed row put leaves AttnState unchanged (no partial commit, PR75 02eeed17)" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const hal = @import("../../hardware/hal.zig");
    var c: Config = undefined;
    c.num_heads = 4;
    c.num_kv_heads = 1;
    c.head_dim = 64;
    c.idx_heads = 2;
    c.idx_group = 4;
    c.idx_budget = 64;
    c.idx_head_dim = 32;
    c.rotary_dim = 32;
    c.rms_norm_eps = 1e-6;
    c.layer_kinds = &.{.indexed_attention};
    var tail: [32]f32 = undefined;
    var as = attn.AttnState.init(&c, &tail);
    defer as.deinit(gpa);
    // 255 rows: the fetch's first rows fill page 0, later rows must allocate page 1
    for (0..255) |t| {
        _ = try as.k.put(gpa, t);
        _ = try as.v.put(gpa, t);
    }
    const x = (try PfAttn.init(gpa, gpu, &c, 1024, 16)) orelse return error.SkipZigTest;
    defer x.deinit();
    const norm: [64]f32 = @splat(1);
    const dk = try gpu.allocF32(16 * 64);
    defer gpu.freeDev(dk);
    const dv = try gpu.allocF32(16 * 64);
    defer gpu.freeDev(dv);
    var zeros: [16 * 64]f32 = @splat(0);
    try gpu.put(dk, &zeros);
    try gpu.put(dv, &zeros);
    const tab16: [16 * 32]f32 = @splat(0);
    try x.setTab(&tab16, 16);
    if (!try x.kvPrep(0, &as, 255, 6, dk, dv, &norm)) return error.SkipZigTest; // (Metal: the CPU makes these rows)
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    const r = x.kvFetchHost(0, &as, failing.allocator(), null, 255, 6);
    try testing.expectError(error.OutOfMemory, r);
    try testing.expectEqual(@as(usize, 255), as.k.len);
    try testing.expectEqual(@as(usize, 255), as.v.len);
    try testing.expect(x.kv_stage != 0);
    _ = hal.Backend.syncStream(gpu.stream) catch {};
}

test "a prompt's hyper-connections in slices: the same bits as whole" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const pd = @import("../../prompt_processing/prefill_dev.zig");
    const dt = @import("../../text_generation/one_step/determinism_test.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    defer pd.hc_slice_pin = null;
    pd.pin = 1024;
    defer pd.pin = null;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try mz.offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &w.model);
    defer dev.deinit();
    var toks: [1500]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(9);
    for (&toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(w.model.cfg.vocab_size));
    var out: [2][]f32 = undefined;
    for (&out, [_]usize{ 0, 256 }) |*o, slice| {
        pd.hc_slice_pin = slice;
        var st = try mz.State.init(gpa, &w.model);
        defer st.deinit();
        st.gpu = gpu;
        st.trunk = dev;
        st.prefill_chunk = 1024;
        o.* = try gpa.dupe(f32, (try w.model.prefill(&st, &toks, true, null)).?);
    }
    defer for (out) |o| gpa.free(o);
    try testing.expectEqualSlices(f32, out[0], out[1]);
    try testing.expect(!gpu.failed);
}

test "the hyper-connections' int8 multiplies at the real shapes: a slice's floats are the whole chunk's" {
    const Mat = @import("../../hardware/cpu/mat.zig").Mat;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    gpu.act8 = true;
    var prng = std.Random.DefaultPrng.init(0x51);
    const r = prng.random();
    const n = 640; // slices of 256 and 384
    for ([_][2]usize{ .{ 256, 8192 }, .{ 8192, 256 } }) |rc| {
        const raw = try a.alloc(u16, rc[0] * rc[1]);
        for (raw) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(r.floatNorm(f32) * 0.02);
        const m: Mat = .{ .enc = .bf16, .rows = rc[0], .cols = rc[1], .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        const x = try a.alloc(f32, n * rc[1]);
        for (x) |*v| v.* = r.floatNorm(f32);
        const dx = try gpu.allocF32(x.len);
        defer gpu.freeDev(dx);
        const dy = try gpu.allocF32(n * rc[0]);
        defer gpu.freeDev(dy);
        try gpu.put(dx, x);
        var got: [2][]f32 = undefined;
        for (&got, 0..) |*g, i| {
            if (i == 0) try gpu.mmDev(m, n, dx, dy) else for ([_][2]usize{ .{ 0, 256 }, .{ 256, 384 } }) |s| try gpu.mmDev(m, s[1], dx + s[0] * rc[1] * 4, dy + s[0] * rc[0] * 4);
            g.* = try a.alloc(f32, n * rc[0]);
            try gpu.get(g.*, dy);
        }
        try testing.expectEqualSlices(f32, got[0], got[1]);
    }
    try testing.expect(!gpu.failed);
}
