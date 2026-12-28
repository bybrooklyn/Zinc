//! pf_vkcache.zig on a Vulkan device with the widened tiny model.
const std = @import("std");
const testing = std.testing;
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const Gpu = @import("gpu.zig").Gpu;
const bpx = @import("bpx.zig");
const rot = @import("rot.zig");
const xpf = @import("xpf.zig");
const xcache = @import("xcache.zig");
const pd = @import("prefill_dev.zig");
const vkc = @import("pf_vkcache.zig");

test "Vulkan prefill lends the expert cache: the same floats, its slots the same after, also on a cancel" {
    const gpa = testing.allocator;
    const mz = @import("model.zig");
    const rt = @import("rot_test.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!hal.vulkan()) return error.SkipZigTest; // (known once the backend is up)
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ck = mz.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(try rt.widen(a));
    var model = try mz.Model.init(gpa, &ck, try rt.wideConfig(a));
    defer model.deinit();
    const l = bpx.Layout.forModel(&model);
    const file = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    var sink: bpx.MemSink = .{ .bytes = file };
    _ = try bpx.fillRot(gpa, null, &model, null, rot.default_seed, false, &sink, null);
    try bpx.attach(&model, file);
    _ = try @import("offload.zig").upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const c = &model.cfg;
    const n = model.layers.len;
    const sb = xcache.XCache.slotBytes(c.hidden_size, c.moe_inter);
    if (dev.xc) |old| old.deinit(); // (Dev.init made one by free VRAM)
    dev.xc = (try xcache.XCache.init(gpa, gpu, n, c.num_experts, c.hidden_size, c.moe_inter, 4 * n * sb, c.top_k, .{})).?;
    const x = dev.xc.?;
    // every slot holds an expert, as after some decode
    var held: usize = 0;
    for (model.layers, 0..) |*layer, li| {
        const bp = layer.moe.bp.?;
        try testing.expect(bpx.cacheable(bp));
        for (x.s.base[li]..x.s.base[li + 1], 0..) |sl, e| {
            if (e >= c.num_experts) break;
            x.lbp[li] = bp;
            try x.fillSlot(li, e, sl, bp);
            x.s.owner[sl] = @intCast(e);
            x.s.slot_of[li * c.num_experts + e] = @intCast(sl);
            held += 1;
        }
    }
    try testing.expect(held > 0);
    const before = try a.alloc(u8, x.region.bytes());
    const after = try a.alloc(u8, x.region.bytes());
    try B.download(before, x.pool, gpu.stream);
    try B.syncStream(gpu.stream);

    const toks = [_]u32{ 7, 231, 101, 88, 175, 303, 257, 283, 173, 28, 34, 9, 140, 66 };
    defer xpf.Opts.override = null;
    defer pd.pin = null;
    defer pd.lend_min = 1024;
    defer xpf.XPf.min_ring = null;
    defer vkc.override = null;
    xpf.Opts.override = .{ .min_tokens = 4, .piece = 1, .mb = 64, .cpu = 0 };
    xpf.XPf.min_ring = 1;
    pd.pin = 6;
    pd.lend_min = 0;
    // today, then the plan's switch alone, then the lend: the same floats
    defer vkc.plan_override = null;
    var outs: [3][]f32 = undefined;
    for ([_]bool{ false, false, true }, [_]bool{ false, true, true }, &outs) |lend, plan, *out| {
        vkc.override = lend;
        vkc.plan_override = plan;
        if (dev.xpf) |xp| xp.deinit();
        dev.xpf = null;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 6;
        const l0 = vkc.lends;
        const r0 = vkc.refilled;
        const c0 = xpf.XPf.carves;
        out.* = try a.dupe(f32, (try model.prefill(&g, &toks, true, null)).?);
        try testing.expectEqual(l0 + @intFromBool(lend), vkc.lends);
        try testing.expectEqual(lend, vkc.refilled > r0);
        if (lend) try testing.expect(xpf.XPf.carves > c0);
        try testing.expectEqual(@as(usize, 0), x.away);
        try B.download(after, x.pool, gpu.stream);
        try B.syncStream(gpu.stream);
        try testing.expectEqualSlices(u8, before, after);
    }
    for (outs[1..]) |o| try testing.expectEqualSlices(f32, outs[0], o);

    // a client that leaves after the first chunk: the slots are back all the same
    const Gone = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.ClientDisconnected;
        }
    };
    var g = try mz.State.init(gpa, &model);
    defer g.deinit();
    g.gpu = gpu;
    g.trunk = dev;
    g.prefill_chunk = 6;
    var none: u8 = 0;
    g.chunk_hook = .{ .ctx = &none, .f = Gone.f };
    const l0 = vkc.lends;
    try testing.expectError(error.ClientDisconnected, model.prefill(&g, &toks, true, null));
    try testing.expectEqual(l0 + 1, vkc.lends);
    try testing.expectEqual(@as(usize, 0), x.away);
    try B.download(after, x.pool, gpu.stream);
    try B.syncStream(gpu.stream);
    try testing.expectEqualSlices(u8, before, after);
}

// Why two builds' texts may differ: a prompt's last logits by piece size and by where attention ran.
test "Vulkan prefill: attention on the card or the CPU, and the piece size, move the logits by rounding only" {
    const gpa = testing.allocator;
    const mz = @import("model.zig");
    const rt = @import("rot_test.zig");
    const PfAttn = @import("pf_attn.zig").PfAttn;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!hal.vulkan()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ck = mz.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(try rt.widen(a));
    var model = try mz.Model.init(gpa, &ck, try rt.wideConfig(a));
    defer model.deinit();
    const l = bpx.Layout.forModel(&model);
    const file = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    var sink: bpx.MemSink = .{ .bytes = file };
    _ = try bpx.fillRot(gpa, null, &model, null, rot.default_seed, false, &sink, null);
    try bpx.attach(&model, file);
    _ = try @import("offload.zig").upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    var toks: [96]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 11) % 300);
    const was = PfAttn.min_tokens;
    defer PfAttn.min_tokens = was;
    defer pd.pin = null;
    var outs: [4][]f32 = undefined;
    for (&outs, [_]bool{ true, true, false, false }, [_]usize{ 32, 96, 32, 96 }) |*out, card, piece| {
        PfAttn.min_tokens = if (card) 4 else std.math.maxInt(usize);
        pd.pin = piece;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = piece;
        const c0 = PfAttn.calls;
        out.* = try a.dupe(f32, (try model.prefill(&g, &toks, true, null)).?);
        try testing.expectEqual(card, PfAttn.calls > c0);
    }
    const kld = @import("kld.zig");
    for (outs[1..], [_][]const u8{ "card, one piece", "CPU, three pieces", "CPU, one piece" }) |o, name| {
        const d = kld.kl(outs[0], o);
        var same = true;
        for (outs[0], o) |x, y| same = same and @as(u32, @bitCast(x)) == @as(u32, @bitCast(y));
        std.debug.print("against attention on the card in three pieces, {s}: KL {e:.2}, {s}\n", .{ name, d, if (same) "the same floats" else "other floats" });
        try testing.expect(d < 1e-4);
    }
}
