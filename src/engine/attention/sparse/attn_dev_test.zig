//! The GPU attention mirror over NVFP4 KV and FP8 index keys, and what it does without room.
const debug_env = @import("debug_env");
const std = @import("std");
pub const testing = std.testing;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const hal = @import("../../hardware/hal.zig");
pub const B = hal.Backend;
const offload = @import("../../experts/loading/offload.zig");
const model_zig = @import("../../models/qwen4/model.zig");
const tiny = @import("../../../tests/testdata.zig");
const attn_dev = @import("attn_dev.zig");
pub const attn = @import("attn.zig");
const indexer = @import("indexer.zig");
pub const math = @import("../../hardware/cpu/math.zig");
pub const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
pub const fp8 = @import("../../kv_cache/fp8.zig");
pub const Rows = @import("../../kv_cache/pages.zig").Rows;
pub const Config = @import("../../models/qwen4/config.zig").Config;

pub fn gpuOrSkip() !*Gpu {
    return Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
}

pub const Tiny = struct {
    ckpt: model_zig.Checkpoint,
    model: model_zig.Model,
    gpu: *Gpu,
    dev: *model_zig.devstep.Dev,

    pub fn init(t: *Tiny) !void {
        const gpa = testing.allocator;
        t.gpu = try gpuOrSkip();
        errdefer t.gpu.deinit();
        t.ckpt = model_zig.Checkpoint.init(gpa);
        errdefer t.ckpt.deinit();
        try t.ckpt.addSafetensors(tiny.model);
        t.model = try model_zig.Model.init(gpa, &t.ckpt, tiny.config);
        errdefer t.model.deinit();
        _ = try offload.upload(t.gpu, &t.model, .{ .reserve = 0 });
        t.dev = try model_zig.devstep.Dev.init(gpa, t.gpu, &t.model);
    }

    pub fn deinit(t: *Tiny) void {
        t.dev.deinit();
        t.model.deinit();
        t.ckpt.deinit();
        t.gpu.deinit();
    }

    /// n steps of the golden tokens (repeated) on a fresh state; logits into out.
    pub fn run(t: *Tiny, codec: @import("../../models/qwen4/state.zig").KvCodec, gpu_attn: bool, out: []f32) !model_zig.State {
        var st = try model_zig.State.init(testing.allocator, &t.model);
        errdefer st.deinit();
        st.kv_codec = codec;
        st.gpu = t.gpu;
        model_zig.devstep.gpu_attn = gpu_attn;
        try t.dev.push(&st);
        st.dev = t.dev;
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, tiny.golden, .{});
        defer parsed.deinit();
        const toks = parsed.value.object.get("tokens").?.array.items;
        const V = t.model.cfg.vocab_size;
        for (0..out.len / V) |i| @memcpy(out[i * V ..][0..V], (try t.model.step(&st, @intCast(toks[i % toks.len].integer), true)).?);
        return st;
    }
};

test "decode with int8 KV on the GPU matches the CPU int8 step on the tiny model" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    const V = t.model.cfg.vocab_size;
    const n = 86;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.int8, false, want);
    defer cpu.deinit();
    var gst = try t.run(.int8, true, got);
    defer gst.deinit();
    // CUDA with a GPU: the mirror must be there (missing PTX was hidden as a skip)
    try testing.expect(t.dev.ad != null and t.dev.ad.?.cap > 0 and t.dev.ad.?.i8);
    const worst = worstRel(want, got);
    std.debug.print("tiny decode, int8 KV, GPU attention vs CPU: worst logit error {e:.2}\n", .{worst});
    try testing.expect(worst < 5e-4);
    var first = true;
    var diff: usize = 0;
    var total: usize = 0;
    for (cpu.layers, gst.layers) |*la, *lb| {
        const x = &(la.attn orelse continue);
        const y = &lb.attn.?;
        try testing.expectEqual(@as(usize, n), y.k8.len);
        try testing.expectEqual(@as(usize, 0), y.k.len);
        for ([_]*const Rows{ &x.k8, &x.v8 }, [_]*const Rows{ &y.k8, &y.v8 }) |p, q| for (0..n) |i| {
            if (first) try testing.expectEqualSlices(u8, p.row(i), q.row(i));
            for (p.row(i), q.row(i)) |u, v| diff += @intFromBool(u != v);
            total += p.row_bytes;
        };
        first = false;
    }
    std.debug.print("  int8 bytes that differ (later layers, rounding upstream): {d} of {d}\n", .{ diff, total });
    try testing.expect(diff * 20 < total);
    try testing.expect(!t.gpu.failed);
}

fn worstRel(a: []const f32, b: []const f32) f32 {
    var w: f32 = 0;
    for (a, b) |x, y| w = @max(w, @abs(x - y) / (1 + @abs(x)));
    return w;
}

test "decode with NVFP4 KV on the GPU matches the CPU NVFP4 step on the tiny model" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    defer attn_dev.idx_fp8 = false;
    const V = t.model.cfg.vocab_size;
    const n = 86; // past the budget of 8 groups
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.nvfp4, false, want);
    defer cpu.deinit();
    var gst = try t.run(.nvfp4, true, got);
    defer gst.deinit();
    try testing.expect(t.dev.ad != null and t.dev.ad.?.cap > 0 and t.dev.ad.?.nv4); // it ran on the GPU
    const worst = worstRel(want, got);
    std.debug.print("tiny decode, NVFP4 KV, GPU attention vs CPU: worst logit error {e:.2}\n", .{worst});
    try testing.expect(worst < 1e-4);
    // the codes the GPU wrote are the CPU's: every byte in the first layer, most after
    var first = true;
    var diff: usize = 0;
    var total: usize = 0;
    for (cpu.layers, gst.layers) |*la, *lb| {
        const x = &(la.attn orelse continue);
        const y = &lb.attn.?;
        try testing.expectEqual(@as(usize, n), y.k4.len);
        try testing.expectEqual(@as(usize, 0), y.k.len);
        for ([_]*const Rows{ &x.k4, &x.v4 }, [_]*const Rows{ &y.k4, &y.v4 }) |p, q| for (0..n) |i| {
            if (first) try testing.expectEqualSlices(u8, p.row(i), q.row(i));
            for (p.row(i), q.row(i)) |u, v| diff += @intFromBool(u != v);
            total += p.row_bytes;
        };
        first = false;
    }
    std.debug.print("  NVFP4 bytes that differ (later layers, rounding upstream): {d} of {d}\n", .{ diff, total });
    try testing.expect(diff * 20 < total); // row scales move by an ulp: their bytes most

    // FP8 index keys: the mirror's keys are fp8.encodeRow of the host's, built or written
    attn_dev.idx_fp8 = true;
    t.dev.ad.?.deinit();
    t.dev.ad = null;
    var f8 = try t.run(.nvfp4, true, got);
    defer f8.deinit();
    const a = t.dev.ad.?;
    try testing.expect(a.f8 and a.nv4 and a.cap > 0);
    const D = t.model.cfg.idx_head_dim;
    for (0..2) |pass| { // as prep wrote them, then rebuilt from the host
        if (pass == 1) {
            a.stale = true;
            try testing.expect(a.ready(&f8));
        }
        for (f8.layers, a.layers) |*ls, l| if (l) |x| {
            const g = &ls.attn.?.groups;
            try testing.expect(g.len > 8);
            const dev = try gpa.alloc(u8, g.len * fp8.rowBytes(D));
            defer gpa.free(dev);
            try B.download(dev, x.g, t.gpu.stream);
            try B.syncStream(t.gpu.stream);
            var row: [64]u8 = undefined;
            for (0..g.len) |i| {
                fp8.encodeRow(@alignCast(std.mem.bytesAsSlice(f32, g.row(i))), row[0..fp8.rowBytes(D)]);
                try testing.expectEqualSlices(u8, row[0..fp8.rowBytes(D)], dev[i * fp8.rowBytes(D) ..][0..fp8.rowBytes(D)]);
            }
        };
    }
    std.debug.print("  with FP8 index keys: worst logit error {e:.2} vs the CPU (f32 keys)\n", .{worstRel(want, got)});
    try testing.expect(!t.gpu.failed);
}

test "the mirror is counted in the rows' codec: int8 and NVFP4 fit whole where BF16 does not, and ask for no more" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    defer attn_dev.budget = null;
    defer attn_dev.grant = null;
    const S = struct {
        var asked: u64 = 0;
        fn grant(bytes: u64, _: u64) void {
            asked = bytes;
        }
    };
    const got = try gpa.alloc(f32, 40 * t.model.cfg.vocab_size);
    defer gpa.free(got);
    const m = attn_dev.Dims.of(&t.model.cfg);
    attn_dev.budget = m.shapeI8(false).bytes(2, 1056) + 64; // both layers, in int8
    attn_dev.keys_mode = false;
    defer attn_dev.keys_mode = true;
    attn_dev.grant = S.grant;
    var ask: [3]u64 = undefined;
    for ([_]@import("../../models/qwen4/state.zig").KvCodec{ .int8, .nvfp4, .bf16 }, &ask) |codec, *x| {
        if (t.dev.ad) |ad| ad.dropMirror();
        var st = try t.run(codec, true, got);
        defer st.deinit();
        const n = layerCount(t.dev.ad.?);
        try testing.expectEqual(@as(usize, if (codec == .bf16) 1 else 2), n[0]);
        x.* = S.asked;
    }
    try testing.expect(ask[1] < ask[0] and ask[0] < ask[2]);
    try testing.expect(!t.gpu.failed);
}

test "GPU attention without room: index keys alone, some layers on the CPU, or all, the same logits" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    defer attn_dev.budget = null;
    const V = t.model.cfg.vocab_size;
    const n = 40;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.bf16, false, want);
    defer cpu.deinit();
    // room for one layer of the first mirror (1056 tokens: the 1024 of room, aligned)
    const m = attn_dev.Dims.of(&t.model.cfg);
    attn_dev.budget = m.shape(false, false).bytes(1, 1056) + 64;
    // keys-only layers first: both layers' keys, so no room is left for a whole one
    @import("attn_fit.zig").prefer_keys = true;
    defer @import("attn_fit.zig").prefer_keys = false;
    const p0 = attn_dev.picks;
    var ko = try t.run(.bf16, true, got);
    defer ko.deinit();
    var cnt = layerCount(t.dev.ad.?);
    try testing.expect(cnt[0] + cnt[1] == 2 and cnt[1] >= 1 and attn_dev.picks > p0);
    try testing.expect(worstRel(want, got) < 1e-4);
    // without them (ZINC_IDX_KEYS=0): one whole layer, the other on the CPU
    attn_dev.keys_mode = false;
    defer attn_dev.keys_mode = true;
    t.dev.ad.?.dropMirror();
    var one = try t.run(.bf16, true, got);
    defer one.deinit();
    cnt = layerCount(t.dev.ad.?);
    try testing.expect(cnt[0] == 1 and cnt[1] == 0);
    try testing.expect(worstRel(want, got) < 1e-4);
    // none fits: the CPU core for every layer
    attn_dev.budget = 0;
    t.dev.ad.?.dropMirror();
    var none = try t.run(.bf16, true, got);
    defer none.deinit();
    try testing.expect(t.dev.ad.?.off and t.dev.ad.?.cap == 0);
    try testing.expect(worstRel(want, got) < 1e-4);
    try testing.expect(!t.gpu.failed);
}

test "in shared RAM the mirror keeps to its half of the plan's K/V, whatever the GPU has free" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    const was = .{ attn_dev.plan_grant, attn_dev.max_cap };
    defer {
        attn_dev.plan_grant, attn_dev.max_cap = was;
        attn_dev.ram_shared = false;
    }
    const V = t.model.cfg.vocab_size;
    const n = 40;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.bf16, false, want);
    defer cpu.deinit();
    // half of it holds one layer of the first mirror (1056 tokens), not both
    const m = attn_dev.Dims.of(&t.model.cfg);
    attn_dev.unified(2 * (m.shape(false, false).bytes(1, 1056) + 64));
    var st = try t.run(.bf16, true, got);
    defer st.deinit();
    const a = t.dev.ad.?;
    try testing.expect(!a.full() and a.cap > 0 and a.bytes() <= attn_dev.plan_grant + m.tokBytes());
    try testing.expect(worstRel(want, got) < 1e-4);
    // nothing planned: no mirror, the CPU core
    attn_dev.unified(0);
    a.dropMirror();
    var none = try t.run(.bf16, true, got);
    defer none.deinit();
    try testing.expect(a.cap == 0 and worstRel(want, got) < 1e-4);
    try testing.expect(!t.gpu.failed);
}

test "a mirror's own cap (an MTP head's) holds where max_cap allows none, the same logits" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    defer attn_dev.max_cap = std.math.maxInt(usize);
    const V = t.model.cfg.vocab_size;
    const n = 40;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.bf16, false, want);
    defer cpu.deinit();
    attn_dev.max_cap = 0; // the main mirror's plan: none
    t.dev.ad_cap = 4096;
    var own = try t.run(.bf16, true, got);
    defer own.deinit();
    const a = t.dev.ad.?;
    try testing.expect(!a.off and a.cap >= n and a.full());
    try testing.expect(worstRel(want, got) < 1e-4);
    // without it: the CPU core (max_cap 0 builds nothing)
    a.own_cap = null;
    a.dropMirror();
    var none = try t.run(.bf16, true, got);
    defer none.deinit();
    try testing.expect(a.cap == 0 and worstRel(want, got) < 1e-4);
}

var planner_calls: usize = 0;
fn testPlanner(min: u64, want: u64) u64 {
    _ = min;
    planner_calls += 1;
    return want;
}

test "long context's mirror grant: taken through the planner past long_from, back when short, released" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    const xpf = @import("../../prompt_processing/experts/xpf.zig");
    const saved = .{ attn_dev.long_from, attn_dev.long_keys, attn_dev.long_on, attn_dev.plan_grant, attn_dev.max_cap, attn_dev.min_room, xpf.planner };
    defer {
        attn_dev.long_from = saved[0];
        attn_dev.long_keys = saved[1];
        attn_dev.long_on = saved[2];
        attn_dev.plan_grant = saved[3];
        attn_dev.max_cap = saved[4];
        attn_dev.min_room = saved[5];
        xpf.planner = saved[6];
    }
    attn_dev.long_from = 16;
    attn_dev.long_on = true; // the opt-in the plan sets with ZINC_LONG_KEYS=1
    attn_dev.plan_grant = 0; // the plan itself reserved none
    attn_dev.min_room = 8;
    attn_dev.max_cap = 24; // the short plan: room for 24 tokens
    const m = attn_dev.Dims.of(&t.model.cfg);
    attn_dev.long_keys = m.shape(false, false).bytes(2, 256); // the long grant: whole layers to 256
    xpf.planner = testPlanner;
    const V = t.model.cfg.vocab_size;
    const n = 40;
    const want = try gpa.alloc(f32, n * V);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var cpu = try t.run(.bf16, false, want);
    defer cpu.deinit();
    const takes = attn_dev.AttnDev.long_takes;
    const calls = planner_calls;
    var long = try t.run(.bf16, true, got);
    defer long.deinit();
    const a = t.dev.ad.?;
    try testing.expect(attn_dev.AttnDev.long_takes == takes + 1 and planner_calls > calls);
    try testing.expect(a.long_held == attn_dev.long_keys and a.full());
    try testing.expect(worstRel(want, got) < 1e-4); // the same logits across the transition
    // a short conversation: the grant goes back, a short mirror again
    var short = try t.run(.bf16, true, got[0 .. 8 * V]);
    defer short.deinit();
    try testing.expect(a.long_held == 0 and a.cap <= 64);
    try testing.expect(worstRel(want[0 .. 8 * V], got[0 .. 8 * V]) < 1e-4);
    // a long one retired: released at once
    var again = try t.run(.bf16, true, got);
    defer again.deinit();
    try testing.expect(a.long_held > 0);
    a.releaseLong();
    try testing.expect(a.long_held == 0 and a.bytes() == 0);
    try testing.expect(!t.gpu.failed);
}

/// Whole layers and keys-only layers of a mirror.
fn layerCount(a: *const attn_dev.AttnDev) [2]usize {
    var n: [2]usize = .{ 0, 0 };
    for (0..a.layers.len) |li| {
        n[0] += @intFromBool(a.has(li));
        n[1] += @intFromBool(a.keysOn(li));
    }
    return n;
}

test "the long grant is asked per mirror: not by one without keys-only layers, nor past its limit" {
    const saved = .{ attn_dev.long_from, attn_dev.long_keys, attn_dev.long_on, attn_dev.plan_grant };
    defer {
        attn_dev.long_from = saved[0];
        attn_dev.long_keys = saved[1];
        attn_dev.long_on = saved[2];
        attn_dev.plan_grant = saved[3];
    }
    attn_dev.long_from = 100;
    attn_dev.long_keys = 1000;
    attn_dev.long_on = true;
    attn_dev.plan_grant = 0;
    var a: attn_dev.AttnDev = undefined;
    a.long_held = 0;
    a.keys_ok = true;
    a.limit = 5000;
    try testing.expect(a.needLong(200) and !a.needLong(50));
    attn_dev.long_on = false; // the default (opt-in until measured)
    try testing.expect(!a.needLong(200));
    attn_dev.long_on = true;
    a.keys_ok = false; // batch_dev's and an MTP head's mirrors
    try testing.expect(!a.needLong(200));
    a.keys_ok = true;
    a.limit = 999; // a limit under the grant
    try testing.expect(!a.needLong(200));
}

test "an MTP head's mirror takes no second long grant (keys_ok off, nothing releases it)" {
    const gpa = testing.allocator;
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    defer model_zig.devstep.gpu_attn = false;
    const saved = .{ attn_dev.long_from, attn_dev.long_keys, attn_dev.long_on, attn_dev.plan_grant, attn_dev.max_cap, attn_dev.min_room };
    defer {
        attn_dev.long_from = saved[0];
        attn_dev.long_keys = saved[1];
        attn_dev.long_on = saved[2];
        attn_dev.plan_grant = saved[3];
        attn_dev.max_cap = saved[4];
        attn_dev.min_room = saved[5];
    }
    attn_dev.long_from = 16;
    attn_dev.long_on = true;
    attn_dev.plan_grant = 0;
    attn_dev.min_room = 8;
    attn_dev.max_cap = 4096; // the head's own plan (mtp_cap): a whole mirror, no room to grow
    const m = attn_dev.Dims.of(&t.model.cfg);
    attn_dev.long_keys = m.shape(false, false).bytes(2, 256);
    t.dev.ad_no_keys = true; // as mtp.useGpu sets it
    const V = t.model.cfg.vocab_size;
    const got = try gpa.alloc(f32, 40 * V);
    defer gpa.free(got);
    const takes = attn_dev.AttnDev.long_takes;
    var long = try t.run(.bf16, true, got); // 40 tokens: past long_from
    defer long.deinit();
    const a = t.dev.ad.?;
    try testing.expect(!a.keys_ok and a.long_held == 0);
    try testing.expect(attn_dev.AttnDev.long_takes == takes); // no second grant from the expert cache
    try testing.expect(!t.gpu.failed);
}

test {
    _ = @import("attn_dev_codecs_test.zig");
    _ = @import("attn_dev_rounds_test.zig");
}
