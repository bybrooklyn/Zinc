//! A round's few CPU experts, split over the pool (moe.bpSplit) or each a task of its own, give the
//! same bits: which way they go depends on how many the VRAM cache leaves to the CPU.
const std = @import("std");
const testing = std.testing;
const bpx = @import("../loading/bpx.zig");
const moe = @import("moe.zig");

const lay: bpx.Layout = .{ .layers = 1, .experts = 8, .hidden = 256, .inter = 128 };

test "a round's experts are the same bits split over the pool or one a task" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), lay.fileBytes());
    rnd.bytes(bytes);
    for (0..lay.experts) |e| { // scales as an expert's
        for (std.mem.bytesAsSlice(u16, bytes[lay.guScalesAt(0, e)..][0 .. 2 * lay.guScales()])) |*s| s.* = @bitCast(@as(f16, @floatCast(0.005 + 0.01 * rnd.float(f32))));
        for (std.mem.bytesAsSlice(u16, bytes[lay.dnScalesAt(0, e)..][0 .. 2 * lay.dnScales()])) |*s| s.* = @bitCast(@as(f16, @floatCast(0.005 + 0.01 * rnd.float(f32))));
    }
    const l = try bpx.layerAt(a, bytes, lay, 0, null);
    var cfg: @import("../../models/qwen4/config.zig").Config = undefined;
    cfg.hidden_size = lay.hidden;
    cfg.top_k = 2;
    cfg.moe_inter = lay.inter;
    cfg.num_experts = lay.experts;
    cfg.shared_inter = lay.inter;
    cfg.norm_topk_prob = true;
    const pool = try @import("../../hardware/cpu/pool.zig").Pool.create(testing.allocator, testing.io, 15);
    defer pool.destroy();
    var st: @import("../../models/qwen4/state.zig").State = undefined;
    const n = 2;
    var b = try moe.Batch.init(a, &cfg, n);
    const x = try a.alloc(f32, n * lay.hidden);
    const saved = @import("../loading/small_ram/xtier.zig").current;
    @import("../loading/small_ram/xtier.zig").current = null;
    defer @import("../loading/small_ram/xtier.zig").current = saved;
    const one = try a.alloc(f32, n * lay.hidden);
    const split = try a.alloc(f32, n * lay.hidden);
    for (0..500) |_| {
        for (x) |*v| v.* = 2 * rnd.floatNorm(f32);
        var logits: [n * 8]f32 = undefined;
        for (&logits) |*v| v.* = rnd.floatNorm(f32);
        for (0..n) |t| moe.route(&cfg, logits[t * 8 ..][0..8], b.sel[t * 2 ..][0..2], b.wts[t * 2 ..][0..2]);
        for ([_][]f32{ one, split }, 0..) |y, i| {
            st.pool = if (i == 0) null else pool;
            moe.sortSlots(&b, n * 2, 8);
            @memset(y, 0);
            moe.bpBatch(&cfg, &st, l, &b, n, x, y, 0, 8);
        }
        try testing.expectEqualSlices(u32, @ptrCast(one), @ptrCast(split));
    }
}
