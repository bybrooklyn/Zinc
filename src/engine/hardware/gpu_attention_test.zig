//! The attention core on the card against the processor's.
const debug_env = @import("debug_env");
const std = @import("std");
pub const Gpu = @import("gpu.zig").Gpu;
const hal = @import("hal.zig");
const offload = @import("../experts/loading/offload.zig");
const model_zig = @import("../models/qwen4/model.zig");
const tiny = @import("../../tests/testdata.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");
const attn_dev = @import("../attention/sparse/attn_dev.zig");
pub const Snapshot = @import("../chats/snapshot.zig").Snapshot;
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
const gpuOrSkip = gpu_test.gpuOrSkip;

/// The attention layers' KV rows, index keys and open groups agree: to the bit in the first
/// (its inputs are the same either way), within rounding after it.
fn expectSameKv(a: *model_zig.State, b: *model_zig.State) !void {
    try testing.expectEqual(a.pos, b.pos);
    var first = true;
    for (a.layers, b.layers) |*la, *lb| {
        const x = &(la.attn orelse continue);
        const y = &lb.attn.?;
        for ([_]*const @TypeOf(x.k){ &x.k, &x.v, &x.groups }, [_]*const @TypeOf(x.k){ &y.k, &y.v, &y.groups }, 0..) |r, s, i| {
            try testing.expectEqual(r.len, s.len);
            for (0..r.len) |t| {
                if (first) {
                    try testing.expectEqualSlices(u8, r.row(t), s.row(t));
                } else if (i < 2) {
                    for (std.mem.bytesAsSlice(u16, r.row(t)), std.mem.bytesAsSlice(u16, s.row(t))) |p, q|
                        try testing.expectApproxEqAbs(safetensors.bf16ToF32(p), safetensors.bf16ToF32(q), 2e-2);
                } else for (std.mem.bytesAsSlice(f32, r.row(t)), std.mem.bytesAsSlice(f32, s.row(t))) |p, q|
                    try testing.expectApproxEqAbs(p, q, 1e-3);
            }
        }
        try testing.expectEqual(x.tail_n, y.tail_n);
        try testing.expectEqualSlices(i64, &x.tail_pos3, &y.tail_pos3);
        if (first) try testing.expectEqualSlices(u32, @ptrCast(x.tail), @ptrCast(y.tail));
        first = false;
    }
}

test "decode with the attention core on the GPU matches the CPU core, past the indexer budget" {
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
    defer model_zig.devstep.gpu_attn = false;
    const room = attn_dev.min_room;
    defer attn_dev.min_room = room;
    attn_dev.min_room = 8; // the mirror grows a few times

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tiny.golden, .{});
    defer parsed.deinit();
    const toks = parsed.value.object.get("tokens").?.array.items;
    const n = 2 * toks.len; // 86 tokens, the budget is 8
    const V = model.cfg.vocab_size;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    var cpu = try model_zig.State.init(gpa, &model); // the CPU core on the device trunk
    defer cpu.deinit();
    cpu.gpu = gpu;
    try dev.push(&cpu);
    cpu.dev = dev;
    for (0..n) |i| @memcpy(want[i * V ..][0..V], (try model.step(&cpu, @intCast(toks[i % toks.len].integer), true)).?);

    model_zig.devstep.gpu_attn = true;
    var gst = try model_zig.State.init(gpa, &model);
    defer gst.deinit();
    gst.gpu = gpu;
    try dev.push(&gst);
    gst.dev = dev;
    var worst: f32 = 0;
    for (0..n) |i| {
        const b = (try model.step(&gst, @intCast(toks[i % toks.len].integer), true)).?;
        for (want[i * V ..][0..V], b) |x, y| worst = @max(worst, @abs(x - y) / (1 + @abs(x)));
    }
    try testing.expect(dev.ad != null and dev.ad.?.cap > 0); // it ran on the GPU
    std.debug.print("tiny decode, GPU attention core vs CPU core: worst logit error {e:.2}\n", .{worst});
    try testing.expect(worst < 1e-4);
    // norms, rope, BF16 rounding and the index keys are the CPU's to the bit
    try expectSameKv(&cpu, &gst);

    // two steps after the mirror last moved (it grows here once), every segment replays
    attn_dev.min_room = 1024;
    try dev.push(&gst);
    var cap: usize = 0;
    var same: usize = 0;
    var checked: usize = 0;
    var rr = gpu.rerecords;
    for (0..24) |_| {
        _ = try model.step(&gst, 9, false);
        same = if (dev.ad.?.cap == cap) same + 1 else 0;
        cap = dev.ad.?.cap;
        if (same >= 2 and gpu.graphs_on) {
            try testing.expectEqual(rr, gpu.rerecords);
            checked += 1;
        }
        rr = gpu.rerecords;
    }
    if (gpu.graphs_on) try testing.expect(checked >= 8);
    try testing.expect(!gpu.failed);
}

test "GPU attention: snapshots and CPU steps between pushes stay right" {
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
    defer model_zig.devstep.gpu_attn = false;
    model_zig.devstep.gpu_attn = true;

    var cpu = try model_zig.State.init(gpa, &model);
    defer cpu.deinit();
    var gst = try model_zig.State.init(gpa, &model);
    defer gst.deinit();
    gst.gpu = gpu;
    const V = model.cfg.vocab_size;
    const Run = struct {
        fn gpuSteps(m: *const model_zig.Model, d: anytype, st: *model_zig.State, t0: u32, k: usize, out: ?[]f32) !void {
            try d.push(st);
            st.dev = d;
            for (0..k) |i| {
                const l = (try m.step(st, t0 + @as(u32, @intCast(i)), true)).?;
                if (out) |o| @memcpy(o[i * l.len ..][0..l.len], l);
            }
            st.dev = null;
            try d.pull(st);
        }
    };
    // the CPU prefills, the GPU decodes, the CPU again, then the GPU
    for (0..13) |i| _ = try model.step(&gst, @intCast(20 + i), false);
    try Run.gpuSteps(&model, dev, &gst, 40, 11, null);
    for (0..6) |i| _ = try model.step(&gst, @intCast(60 + i), false);
    try Run.gpuSteps(&model, dev, &gst, 70, 9, null);
    for (0..13) |i| _ = try model.step(&cpu, @intCast(20 + i), false);
    for (0..11) |i| _ = try model.step(&cpu, @intCast(40 + i), false);
    for (0..6) |i| _ = try model.step(&cpu, @intCast(60 + i), false);
    for (0..9) |i| _ = try model.step(&cpu, @intCast(70 + i), false);
    const a = (try model.step(&cpu, 5, true)).?;
    const b = (try model.step(&gst, 5, true)).?;
    for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));

    // a snapshot, decode, restore, the same decode again: the same logits
    var snap = try Snapshot.init(gpa, &gst);
    defer snap.deinit();
    try snap.save(&gst);
    const first = try gpa.alloc(f32, 10 * V);
    defer gpa.free(first);
    const again = try gpa.alloc(f32, 10 * V);
    defer gpa.free(again);
    try Run.gpuSteps(&model, dev, &gst, 90, 10, first);
    try snap.restore(&gst);
    try Run.gpuSteps(&model, dev, &gst, 90, 10, again);
    for (first, again) |x, y| try testing.expectApproxEqAbs(x, y, 1e-5 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

/// Random index keys (a quarter repeat an earlier one, some coarse: ties) and queries.
fn indexerData(r: std.Random, keys: []f32, iq: []f32, D: usize) void {
    for (iq) |*v| v.* = r.floatNorm(f32);
    for (keys) |*v| v.* = r.floatNorm(f32);
    const ng = keys.len / D;
    for (1..ng) |g| switch (r.uintLessThan(u8, 8)) {
        0, 1 => @memcpy(keys[g * D ..][0..D], keys[r.uintLessThan(usize, g) * D ..][0..D]),
        2 => for (keys[g * D ..][0..D]) |*v| {
            v.* = @round(v.*);
        },
        else => {},
    };
}

test "GPU indexer scores and top groups are the CPU's, bit for bit, ties included" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const indexer = @import("../attention/sparse/indexer.zig");
    const math = @import("cpu/math.zig");
    var prng = std.Random.DefaultPrng.init(0xa77);
    const r = prng.random();
    const Case = struct { ih: usize, D: usize, kb: usize, ng: usize };
    for ([_]Case{
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 300 }, // under budget: all of them
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 513 },
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 1531 },
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 6000 },
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 16384 }, // two top-k levels from here
        .{ .ih = 4, .D = 128, .kb = 512, .ng = 70001 }, // a ragged last block
        .{ .ih = 3, .D = 16, .kb = 2, .ng = 41 }, // the tiny model's shape
        .{ .ih = 3, .D = 16, .kb = 2, .ng = 20000 },
    }) |cs| {
        const m: attn_dev.Dims = .{ .nh = 2, .nkv = 1, .hd = 32, .rot = 8, .ih = cs.ih, .D = cs.D, .gsz = 4, .kb = cs.kb, .eps = 1e-6 };
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        try a.reserve((cs.ng + 7) * 4);
        const keys = try gpa.alloc(f32, cs.ng * cs.D);
        defer gpa.free(keys);
        const iq = try gpa.alloc(f32, cs.ih * cs.D);
        defer gpa.free(iq);
        indexerData(r, keys, iq, cs.D);
        const dk = try gpu.allocF32(keys.len);
        defer gpu.freeDev(dk);
        const dq = try gpu.allocF32(iq.len);
        defer gpu.freeDev(dq);
        try gpu.put(dk, keys);
        try gpu.put(dq, iq);
        a.setMeta(cs.ng * 4 + 3); // an open group of 3
        try gpu.put(a.meta, a.host_meta);
        try a.select(dk, dq);
        const k = @min(cs.ng, cs.kb);
        const got = try gpa.alloc(f32, k);
        defer gpa.free(got);
        try gpu.get(got, a.sel);
        const want = try gpa.alloc(u32, k);
        defer gpa.free(want);
        const scores = try gpa.alloc(f32, cs.ng);
        defer gpa.free(scores);
        indexer.scoreGroups(null, iq, indexer.Keys.flat(&keys.ptr, cs.D, cs.ng), cs.ih, cs.D, scores);
        if (cs.ng > cs.kb) {
            const gs = try gpa.alloc(f32, cs.ng);
            defer gpa.free(gs);
            try gpu.get(gs, a.scores);
            try testing.expectEqualSlices(u32, @ptrCast(scores), @ptrCast(gs));
            math.selectTopK(scores, want);
        } else for (want, 0..) |*w, i| {
            w.* = @intCast(i);
        }
        try testing.expectEqualSlices(u32, want, @ptrCast(got));
    }
    try testing.expect(!gpu.failed);
}

test "the GPU attention core at the real shapes: prep to the bit, output within rounding" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    const attn = @import("../attention/sparse/attn.zig");
    const indexer = @import("../attention/sparse/indexer.zig");
    const math = @import("cpu/math.zig");
    const Rows = @import("../kv_cache/pages.zig").Rows;
    const Config = @import("../models/qwen4/config.zig").Config;
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    const qd = m.nh * m.hd;
    const kvd = m.nkv * m.hd;
    const D = m.D;
    const r2 = m.rot / 2;
    var c: Config = undefined;
    c.num_heads = m.nh;
    c.num_kv_heads = m.nkv;
    c.head_dim = m.hd;
    c.idx_group = m.gsz;
    var prng = std.Random.DefaultPrng.init(0x5ea1);
    const r = prng.random();
    // past the budget with an open group of 3, then one that closes a group
    for ([_]usize{ 2103, 2104 }) |n_tok| {
        const pos = n_tok - 1;
        const ng0 = pos / m.gsz; // groups closed before this token
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        try a.reserve(n_tok + 8 * m.gsz);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const norms = try ar.alloc(f32, 2 * m.hd + 2 * D);
        for (norms) |*v| v.* = 1 + 0.2 * r.floatNorm(f32);
        const proj = try ar.alloc(f32, 2 * qd + 2 * kvd + (m.ih + 1) * D);
        for (proj) |*v| v.* = r.floatNorm(f32);
        const keys = try ar.alloc(f32, (ng0 + 1) * D);
        const iq0 = try ar.alloc(f32, m.ih * D);
        indexerData(r, keys[0 .. ng0 * D], iq0, D);
        const tail = try ar.alloc(f32, D);
        for (tail) |*v| v.* = r.floatNorm(f32);
        const kv = try ar.alloc(u16, 2 * n_tok * kvd); // K rows, then V rows
        for (kv) |*v| v.* = safetensors.f32ToBf16(r.floatNorm(f32));
        for (a.host_meta[4..]) |*v| v.* = @cos(r.float(f32) * 6); // stands in for cos and sin
        a.setMeta(n_tok);
        // the device layer: K, V, keys and open group as the host has them
        const x: attn_dev.Layer = .{
            .k = try hal.Backend.alloc(a.cap * kvd * 2),
            .v = try hal.Backend.alloc(a.cap * kvd * 2),
            .g = try gpu.allocF32(a.cap / m.gsz * D),
            .tail = try gpu.allocF32(D),
            .norms = try gpu.allocF32(norms.len),
        };
        a.layers[0] = x; // freed with a
        try hal.Backend.upload(x.k, std.mem.sliceAsBytes(kv[0 .. pos * kvd]), gpu.stream);
        try hal.Backend.upload(x.v, std.mem.sliceAsBytes(kv[n_tok * kvd ..][0 .. pos * kvd]), gpu.stream);
        try gpu.put(x.g, keys[0 .. ng0 * D]);
        try gpu.put(x.tail, tail);
        try gpu.put(x.norms, norms);
        try gpu.put(a.meta, a.host_meta);
        const dp = try gpu.allocF32(proj.len);
        defer gpu.freeDev(dp);
        try gpu.put(dp, proj);
        const dout = try gpu.allocF32(qd);
        defer gpu.freeDev(dout);
        try a.layer(0, dp, dout);

        // attn.prep on the host
        const cs = a.host_meta[4..][0..r2];
        const sn = a.host_meta[4 + r2 ..][0..r2];
        const q = try ar.alloc(f32, qd);
        for (0..m.nh) |h| {
            const qh = q[h * m.hd ..][0..m.hd];
            @memcpy(qh, proj[h * 2 * m.hd ..][0..m.hd]);
            math.rmsNorm(qh, norms[0..m.hd], m.eps);
            math.rotate(qh[0..m.rot], cs, sn);
        }
        for (0..m.nkv) |h| {
            const kh = proj[2 * qd + h * m.hd ..][0..m.hd];
            math.rmsNorm(kh, norms[m.hd..][0..m.hd], m.eps);
            math.rotate(kh[0..m.rot], cs, sn);
            for (0..m.hd) |i| {
                kv[pos * kvd + h * m.hd + i] = safetensors.f32ToBf16(kh[i]);
                kv[(n_tok + pos) * kvd + h * m.hd + i] = safetensors.f32ToBf16(proj[2 * qd + kvd + h * m.hd + i]);
            }
        }
        const iq = proj[2 * qd + 2 * kvd ..][0 .. m.ih * D];
        for (0..m.ih) |h| {
            math.rmsNorm(iq[h * D ..][0..D], norms[2 * m.hd ..][0..D], m.eps);
            math.rotate(iq[h * D ..][0..m.rot], cs, sn);
        }
        for (tail, proj[2 * qd + 2 * kvd + m.ih * D ..][0..D]) |*t, v| t.* += v;
        const ng = n_tok / m.gsz;
        if (ng > ng0) {
            for (tail) |*t| t.* *= 1.0 / @as(f32, @floatFromInt(m.gsz));
            math.rmsNorm(tail, norms[2 * m.hd + D ..][0..D], m.eps);
            math.rotate(tail[0..m.rot], a.host_meta[4 + 2 * r2 ..][0..r2], a.host_meta[4 + 3 * r2 ..][0..r2]);
            @memcpy(keys[ng0 * D ..][0..D], tail);
            @memset(tail, 0);
        }
        // the device's rows, index queries, keys and open group are the same bits
        const got = try ar.alloc(f32, @max(kvd, ng * D));
        for ([_]hal.DevPtr{ x.k, x.v }, [_]usize{ pos, n_tok + pos }) |d, row| {
            try gpu.get(got[0 .. kvd / 2], d + pos * kvd * 2);
            try testing.expectEqualSlices(u16, kv[row * kvd ..][0..kvd], std.mem.bytesAsSlice(u16, std.mem.sliceAsBytes(got[0 .. kvd / 2])));
        }
        try gpu.get(got[0 .. m.ih * D], dp + 4 * (2 * qd + 2 * kvd));
        try testing.expectEqualSlices(u32, @ptrCast(iq), @ptrCast(got[0 .. m.ih * D]));
        try gpu.get(got[0 .. ng * D], x.g);
        try testing.expectEqualSlices(u32, @ptrCast(keys[0 .. ng * D]), @ptrCast(got[0 .. ng * D]));
        try gpu.get(got[0..D], x.tail);
        try testing.expectEqualSlices(u32, @ptrCast(tail), @ptrCast(got[0..D]));

        // the selection and the gated attention
        const scores = try ar.alloc(f32, ng);
        indexer.scoreGroups(null, iq, indexer.Keys.flat(&keys.ptr, D, ng), m.ih, D, scores);
        const sel = try ar.alloc(u32, m.kb);
        math.selectTopK(scores, sel);
        const gsel = try ar.alloc(f32, m.kb);
        try gpu.get(gsel, a.sel);
        try testing.expectEqualSlices(u32, sel, @ptrCast(gsel));
        var kr: Rows = .init(kvd * 2);
        defer kr.deinit(gpa);
        var vr: Rows = .init(kvd * 2);
        defer vr.deinit(gpa);
        for (0..n_tok) |t| {
            @memcpy(try kr.put(gpa, t), std.mem.sliceAsBytes(kv[t * kvd ..][0..kvd]));
            @memcpy(try vr.put(gpa, t), std.mem.sliceAsBytes(kv[(n_tok + t) * kvd ..][0..kvd]));
        }
        const ts = ng * m.gsz;
        const n_vis = m.kb * m.gsz + n_tok - ts;
        const w = try ar.alloc(f32, m.nh * n_vis);
        const want = try ar.alloc(f32, qd);
        attn.attend(attn.Paged(u16, .bf16), .of(&kr, &vr, m.nkv, m.hd), &c, null, sel, n_tok, ts, q, w, n_vis, want);
        for (0..m.nh) |h| for (0..m.hd) |i| {
            want[h * m.hd + i] *= math.sigmoid(proj[h * 2 * m.hd + m.hd + i]);
        };
        const out = try ar.alloc(f32, qd);
        try gpu.get(out, dout);
        for (want, out) |p, o| try testing.expectApproxEqAbs(p, o, 1e-4 * (1 + @abs(p)));

        defer gpu.dropSlots();
        try gpu.quantX(dout, qd);
        const sl = gpu.xslot(dout, qd).?;
        const codes = try ar.alloc(f32, qd / 4);
        const scales = try ar.alloc(f32, qd / 64);
        try gpu.get(codes, sl.xq);
        try gpu.get(scales, sl.xs);
        const launches = gpu.launches;
        try a.attendWithQuant(x.k, x.v, dp, dout, true);
        try testing.expectEqual(@as(u64, 2), gpu.launches - launches);
        try gpu.get(got[0..qd], dout);
        try testing.expectEqualSlices(u32, @ptrCast(out), @ptrCast(got[0..qd]));
        try gpu.get(got[0..codes.len], sl.xq);
        try testing.expectEqualSlices(u32, @ptrCast(codes), @ptrCast(got[0..codes.len]));
        try gpu.get(got[0..scales.len], sl.xs);
        try testing.expectEqualSlices(u32, @ptrCast(scales), @ptrCast(got[0..scales.len]));
    }
    try testing.expect(!gpu.failed);
}

test "ZINC_ATTN_BENCH=1: time a decode attention core at 4K and 32K tokens, GPU and CPU" {
    if (!debug_env.attnBench()) return error.SkipZigTest;
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const attn = @import("../attention/sparse/attn.zig");
    const indexer = @import("../attention/sparse/indexer.zig");
    const math = @import("cpu/math.zig");
    const Rows = @import("../kv_cache/pages.zig").Rows;
    const Config = @import("../models/qwen4/config.zig").Config;
    const pool = try @import("cpu/pool.zig").Pool.create(gpa, std.testing.io, 8);
    defer pool.destroy();
    // the real model's shape (16 query heads assumed)
    const m: attn_dev.Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    var c: Config = undefined;
    c.num_heads = m.nh;
    c.num_kv_heads = m.nkv;
    c.head_dim = m.hd;
    c.idx_group = m.gsz;
    var prng = std.Random.DefaultPrng.init(0xbe);
    const r = prng.random();
    for ([_]usize{ 4096, 32768 }) |n| {
        const ng = n / m.gsz;
        const kvd = m.nkv * m.hd;
        const a = try attn_dev.AttnDev.init(gpa, gpu, m, 1);
        defer a.deinit();
        try a.reserve(n + 8 * m.gsz);
        const keys = try gpa.alloc(f32, ng * m.D);
        defer gpa.free(keys);
        const proj = try gpa.alloc(f32, 2 * m.nh * m.hd + 2 * kvd + (m.ih + 1) * m.D);
        defer gpa.free(proj);
        indexerData(r, keys, proj, m.D);
        var kr: Rows = .init(kvd * 2);
        defer kr.deinit(gpa);
        var gr: Rows = .init(m.D * 4);
        defer gr.deinit(gpa);
        const kb16 = try gpa.alloc(u16, n * kvd);
        defer gpa.free(kb16);
        for (kb16) |*b| b.* = safetensors.f32ToBf16(r.floatNorm(f32));
        for (0..n) |t| @memcpy(try kr.put(gpa, t), std.mem.sliceAsBytes(kb16[t * kvd ..][0..kvd]));
        for (0..ng) |g| @memcpy(try gr.put(gpa, g), std.mem.sliceAsBytes(keys[g * m.D ..][0..m.D]));
        // device copies (K stands in for V too)
        const dkv = try hal.Backend.alloc(n * kvd * 2);
        defer hal.Backend.free(dkv);
        try hal.Backend.upload(dkv, std.mem.sliceAsBytes(kb16), gpu.stream);
        const dg = try gpu.allocF32(keys.len);
        defer gpu.freeDev(dg);
        try gpu.put(dg, keys);
        const dp = try gpu.allocF32(proj.len);
        defer gpu.freeDev(dp);
        try gpu.put(dp, proj);
        const out = try gpu.allocF32(m.nh * m.hd);
        defer gpu.freeDev(out);
        try gpu.put(a.q, proj[0 .. m.nh * m.hd]);
        a.setMeta(n);
        try gpu.put(a.meta, a.host_meta);
        const iq = dp + 4 * (2 * m.nh * m.hd + 2 * kvd);
        const reps = 200;
        var one: [1]f32 = undefined;
        var g_ms: [3]f64 = @splat(1e9); // both, select, attend
        for (0..3) |_| for (0..3) |part| {
            const t0 = Gpu.now();
            for (0..reps) |_| {
                if (part != 2) try a.select(dg, iq);
                if (part != 1) try a.attend(dkv, dkv, dp, out);
            }
            try gpu.get(&one, out);
            g_ms[part] = @min(g_ms[part], @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6 / reps);
        };
        const scores = try gpa.alloc(f32, ng);
        defer gpa.free(scores);
        const sel = try gpa.alloc(u32, m.kb);
        defer gpa.free(sel);
        const n_vis = m.kb * m.gsz;
        const w = try gpa.alloc(f32, m.nh * n_vis);
        defer gpa.free(w);
        var ao: [16 * 256]f32 = undefined;
        var c_ms: f64 = 1e9;
        for (0..3) |_| {
            const t0 = Gpu.now();
            for (0..20) |_| {
                indexer.scoreGroups(pool, proj[2 * m.nh * m.hd + 2 * kvd ..][0 .. m.ih * m.D], .of(&gr, m.D), m.ih, m.D, scores);
                math.selectTopK(scores, sel);
                attn.attend(attn.Paged(u16, .bf16), .of(&kr, &kr, m.nkv, m.hd), &c, pool, sel, n, n, proj[0 .. m.nh * m.hd], w, n_vis, &ao);
            }
            c_ms = @min(c_ms, @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6 / 20);
        }
        std.debug.print("attention core, {d} tokens: GPU {d:.3} ms (select {d:.3}, attend {d:.3}), CPU (8 threads) {d:.3} ms a layer\n", .{ n, g_ms[0], g_ms[1], g_ms[2], c_ms });
    }
}
