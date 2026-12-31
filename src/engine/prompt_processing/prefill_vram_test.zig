//! Prefill asks the expert cache (hal.oom_hook) only for VRAM it will take, as decode's
//! rounds do (D5): not again for the chunk buffers, F16 copy, GDN scratch or a kept
//! slice's K/V it holds. GPU tier, tiny model; free VRAM mocked at 0 so every ask shows.
const std = @import("std");
const testing = std.testing;
const hal = @import("../hardware/hal.zig");
const Gpu = @import("../hardware/gpu.zig").Gpu;
const mz = @import("../models/qwen4/model.zig");
const pd = @import("prefill_dev.zig");

const Asks = struct {
    var n: usize = 0;
    var bytes: usize = 0;
    fn f(b: usize) bool {
        n += 1;
        bytes += b;
        return false;
    }
    fn reset() void {
        n = 0;
        bytes = 0;
    }
};

const Tiny = struct {
    ckpt: mz.Checkpoint,
    model: mz.Model,
    toks: []u32,

    fn init(t: *Tiny, gpu: *Gpu, n: usize) !void {
        const gpa = testing.allocator;
        t.ckpt = mz.Checkpoint.init(gpa);
        errdefer t.ckpt.deinit();
        try t.ckpt.addSafetensors(@import("../../tests/testdata.zig").model);
        t.model = try mz.Model.init(gpa, &t.ckpt, @import("../../tests/testdata.zig").config);
        errdefer t.model.deinit();
        _ = try mz.offload.upload(gpu, &t.model, .{ .reserve = 0 });
        t.toks = try gpa.alloc(u32, n);
        var prng = std.Random.DefaultPrng.init(21);
        for (t.toks) |*x| x.* = prng.random().uintLessThan(u32, @intCast(t.model.cfg.vocab_size));
    }

    fn deinit(t: *Tiny) void {
        testing.allocator.free(t.toks);
        t.model.deinit();
        t.ckpt.deinit();
    }

    fn state(t: *Tiny, gpu: *Gpu, dev: *mz.devstep.Dev, chunk: usize) !mz.State {
        var g = try mz.State.init(testing.allocator, &t.model);
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = chunk;
        return g;
    }
};

test "prefill VRAM: the cache is asked for new chunk buffers once, not again for those held" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 300);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true; // (the streamer asks for itself, through xpf.planner)
    hal.oom_hook = Asks.f;
    defer hal.oom_hook = null;
    hal.fake_free = 0;
    defer hal.fake_free = null;
    dev.pf.free(dev);
    gpu.dropBq();
    dev.dropScratch();
    var asked: [3]usize = undefined;
    // 128-token chunks with nothing held, again, then 192-token chunks
    for ([_]usize{ 128, 128, 192 }, &asked) |chunk, *a| {
        Asks.reset();
        var g = try t.state(gpu, dev, chunk);
        defer g.deinit();
        _ = try t.model.prefill(&g, t.toks, true, null);
        a.* = Asks.bytes;
        try testing.expect(Asks.n <= 1);
    }
    std.debug.print("prefill VRAM asks: {d} KiB, then {d} KiB, then {d} KiB\n", .{ asked[0] >> 10, asked[1] >> 10, asked[2] >> 10 });
    try testing.expect(asked[0] > 0);
    try testing.expectEqual(@as(usize, 0), asked[1]); // all held: nothing asked
    // a new set 1.5x as long, no more (a GEMM may have grown the F16 copy past it already)
    try testing.expect(asked[2] > asked[0] and asked[2] <= asked[0] / 2 * 3);
    try testing.expect(!gpu.failed);
}

test "prefill VRAM: a long prompt's next slice keeps its K/V and asks the cache for nothing" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 2048);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024;
    defer pd.pin = null;
    var cpu = try mz.State.init(testing.allocator, &t.model);
    defer cpu.deinit();
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks, true, null)).?);
    defer testing.allocator.free(want);
    var g = try t.state(gpu, dev, 1024);
    defer g.deinit();
    g.pf_ahead = 1024;
    _ = try t.model.prefill(&g, t.toks[0..1024], false, null);
    if (dev.pfa == null) return @import("../../tests/testkit.zig").skip("no VRAM for the prompt's K/V", .{});
    // the second slice: everything it needs is held
    hal.oom_hook = Asks.f;
    defer hal.oom_hook = null;
    hal.fake_free = 0;
    defer hal.fake_free = null;
    Asks.reset();
    g.pf_ahead = 0;
    const got = (try t.model.prefill(&g, t.toks[1024..], true, null)).?;
    std.debug.print("prefill VRAM, kept slice: {d} asks, {d} MiB\n", .{ Asks.n, Asks.bytes >> 20 });
    try testing.expectEqual(@as(usize, 0), Asks.n);
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

/// A card the ledger fills (hal.FakeCard): `free` past what zn holds now, and the expert
/// cache's VRAM behind the hook, which gives back exactly what it is asked for. Whatever
/// prefill did not ask for is refused at once (counted), or sizes itself down.
const Card = struct {
    var k: hal.FakeCard = .{ .total = 0, .outside = 0 };
    var asks: usize = 0;
    var asked: u64 = 0;
    const cache: u64 = 8 << 30;
    fn give(b: usize) bool {
        asks += 1;
        asked += b;
        const g = @min(b, k.outside);
        k.outside -= g;
        return g > 0;
    }
    fn on(free: u64) void {
        k = .{ .total = @import("../memory_planner/mem.zig").vramHeld() + cache + free, .outside = cache };
        asks = 0;
        asked = 0;
        hal.fake_card = &k;
        hal.oom_hook = give;
    }
    fn off() void {
        hal.fake_card = null;
        hal.oom_hook = null;
    }
};

const PfAttn = @import("../attention/sparse/pf_attn.zig").PfAttn;
const PfSel = @import("../attention/sparse/pf_sel.zig").PfSel;

/// The same shapes once on the real card (kernels, GEMM tuning, the head's buffers: none of
/// them prefill's to ask for), on a state of its own.
fn warm(t: *Tiny, gpu: *Gpu, dev: *mz.devstep.Dev, toks: []const u32, chunk: usize) !void {
    var w = try t.state(gpu, dev, chunk);
    defer w.deinit();
    _ = try t.model.prefill(&w, toks, true, null);
}

fn nAttn(m: *const mz.Model) usize {
    var n: usize = 0;
    for (m.cfg.layer_kinds) |k| n += @intFromBool(k == .indexed_attention);
    return n;
}

test "prefill VRAM, card the ledger fills: a long prompt's asks cover its buffers, every K/V slot and the keys" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!PfSel.on()) return error.SkipZigTest;
    var t: Tiny = undefined;
    try t.init(gpu, 3072);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024;
    defer pd.pin = null;
    var cpu = try mz.State.init(testing.allocator, &t.model);
    defer cpu.deinit();
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks, true, null)).?);
    defer testing.allocator.free(want);
    try warm(&t, gpu, dev, t.toks[0..2048], 1024);
    dev.pf.free(dev);
    gpu.dropBq();
    dev.dropScratch();
    defer Card.off();
    Card.on(0); // nothing free: every byte comes through an ask
    var g = try t.state(gpu, dev, 1024);
    defer g.deinit();
    g.pf_ahead = 1024;
    _ = try t.model.prefill(&g, t.toks[0..2048], false, null);
    std.debug.print("card: first slice {d} asks, {d} KiB, {d} refused\n", .{ Card.asks, Card.asked >> 10, Card.k.refused });
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    try testing.expect(dev.pfa != null and dev.pfa.?.slots == nAttn(&t.model));
    try testing.expect(dev.pfs != null);
    // the next slice: all held, nothing asked, nothing refused
    Card.on(0);
    g.pf_ahead = 0;
    const got = (try t.model.prefill(&g, t.toks[2048..], true, null)).?;
    try testing.expectEqual(@as(usize, 0), Card.asks);
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

test "prefill VRAM, card the ledger fills: a larger copy another prompt kept is replaced, its reserve still asked" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!PfSel.on()) return error.SkipZigTest;
    var t: Tiny = undefined;
    try t.init(gpu, 1024);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024;
    defer pd.pin = null;
    try warm(&t, gpu, dev, t.toks, 1024);
    // A: the first 1024 of a 4096-token prompt, its K/V and keys kept for the rest
    var a = try t.state(gpu, dev, 1024);
    defer a.deinit();
    a.pf_ahead = 3072;
    _ = try t.model.prefill(&a, t.toks, false, null);
    try testing.expect(dev.pfa != null and dev.pfs != null);
    // B: the first 1024 of a 2048-token prompt: A's copies cannot serve it (another
    // owner) and are larger than B's, so B's new less A's old is nothing, yet B's take
    // still makes new ones, its slots sized by the 300 MB reserve
    defer Card.off();
    Card.on(0);
    var b = try t.state(gpu, dev, 1024);
    defer b.deinit();
    b.pf_ahead = 1024;
    _ = try t.model.prefill(&b, t.toks, false, null);
    std.debug.print("card: replaced copy {d} asks, {d} KiB, {d} refused\n", .{ Card.asks, Card.asked >> 10, Card.k.refused });
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    try testing.expect(dev.pfs != null and dev.pfs.?.owner.? == @as(*const anyopaque, &b));
    try testing.expect(dev.pfa != null and dev.pfa.?.owner.? == @as(*const anyopaque, &b) and dev.pfa.?.slots == nAttn(&t.model));
    try testing.expect(!gpu.failed);
}

test "prefill VRAM, card the ledger fills: longer chunks get the room of the K/V they outgrew" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!PfSel.on()) return error.SkipZigTest;
    var t: Tiny = undefined;
    try t.init(gpu, 1280);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    defer pd.pin = null;
    pd.pin = 1024;
    try warm(&t, gpu, dev, t.toks[0..1024], 1024);
    var cpu = try mz.State.init(testing.allocator, &t.model);
    defer cpu.deinit();
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks, true, null)).?);
    defer testing.allocator.free(want);
    dev.pf.free(dev);
    gpu.dropBq();
    dev.dropScratch();
    // a slice of 256-token chunks keeps K/V for a long prompt, then one of 1024-token chunks
    // on a card with nothing else free and no cache to ask
    pd.pin = 256;
    var g = try t.state(gpu, dev, 256);
    defer g.deinit();
    g.pf_ahead = 1 << 18;
    _ = try t.model.prefill(&g, t.toks[0..256], false, null);
    try testing.expect(dev.pfa != null and dev.pfs != null);
    pd.pin = 1024;
    defer Card.off();
    Card.on(0);
    Card.k.total -= Card.cache;
    Card.k.outside = 0;
    hal.oom_hook = null;
    const got = (try t.model.prefill(&g, t.toks[256..], true, null)).?;
    std.debug.print("card: longer chunks after a kept slice: {d} refused\n", .{Card.k.refused});
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

test "prefill VRAM, card the ledger fills: K/V refused beside the ring takes one slot where a gather would hold it all" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 64);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    var g = try t.state(gpu, dev, 64);
    defer g.deinit();
    const c = &t.model.cfg;
    const cap = 1 << 18;
    const n = 1024;
    const keep = @import("../memory_planner/placement.zig").keepBytes();
    const one = keep + (300 << 20) + PfAttn.slotBytes(c, 1, nAttn(&t.model), cap, n);
    defer Card.off();
    for ([_]u64{ one + (1 << 20), one - (1 << 20) }, [_]bool{ true, false }) |free, fits| {
        Card.on(free);
        Card.k.total -= Card.cache;
        Card.k.outside = 0;
        hal.oom_hook = null;
        var slot: ?*PfAttn = null;
        defer if (slot) |x| x.deinit();
        try testing.expect(try PfAttn.take(&slot, testing.allocator, gpu, c, &g, g.layers, 0, cap, n, 64 << 20, false) == null);
        const x = try PfAttn.takeOne(&slot, testing.allocator, gpu, c, &g, cap, n);
        try testing.expectEqual(fits, x != null);
        if (x) |a| try testing.expect(a.slots == 1 and !a.gather and a.cap == cap);
        try testing.expectEqual(@as(usize, 0), Card.k.refused);
    }
}

test "prefill VRAM, card the ledger fills: f32 KV asks for no K/V or keys, int8 KV for both" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 1024);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024;
    defer pd.pin = null;
    { // buffers, F16 copy and scratch held, as after any prompt
        var w = try t.state(gpu, dev, 1024);
        defer w.deinit();
        w.kv_f32 = true;
        _ = try t.model.prefill(&w, t.toks, true, null);
    }
    defer Card.off();
    for ([_]bool{ true, false }) |f32kv| {
        var cpu = try mz.State.init(testing.allocator, &t.model);
        defer cpu.deinit();
        cpu.kv_f32 = f32kv;
        if (!f32kv) cpu.kv_codec = .int8;
        const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks, true, null)).?);
        defer testing.allocator.free(want);
        var g = try t.state(gpu, dev, 1024);
        defer g.deinit();
        g.kv_f32 = f32kv;
        if (!f32kv) g.kv_codec = .int8;
        const s0 = PfSel.calls;
        Card.on(0);
        const got = (try t.model.prefill(&g, t.toks, true, null)).?;
        Card.off();
        std.debug.print("card: {s} KV {d} asks, {d} KiB, {d} refused\n", .{ if (f32kv) "f32" else "int8", Card.asks, Card.asked >> 10, Card.k.refused });
        try testing.expectEqual(@as(usize, 0), Card.k.refused);
        if (f32kv) {
            try testing.expectEqual(@as(usize, 0), Card.asks); // nothing on the device to make
        } else if (PfSel.on()) {
            // unpacked on the way up: the GPU picks the groups and attends
            try testing.expectEqual(@as(usize, 1), Card.asks);
            try testing.expect(Card.asked >= PfAttn.bytes(&t.model.cfg, nAttn(&t.model), 1024, 1024) + PfSel.bytes(&t.model.cfg, nAttn(&t.model), 1024, 1024));
            try testing.expect(PfSel.calls > s0);
        }
        for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    }
    try testing.expect(!gpu.failed);
}

test "prefill VRAM, card the ledger fills: a held attention mirror is not asked for and stays when nothing is" {
    if (hal.vulkan() or hal.metal) return error.SkipZigTest; // CUDA-only mirror
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 700);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    defer mz.devstep.gpu_attn = false;
    mz.devstep.gpu_attn = true;
    try warm(&t, gpu, dev, t.toks[403..], 512);
    var cpu = try mz.State.init(testing.allocator, &t.model);
    defer cpu.deinit();
    var g = try t.state(gpu, dev, 512);
    defer g.deinit();
    g.dev = dev;
    // 400 tokens (buffers for 400), three device steps (the mirror), 300 more
    _ = try t.model.prefill(&cpu, t.toks[0..400], false, null);
    _ = try t.model.prefill(&g, t.toks[0..400], false, null);
    for (t.toks[400..403]) |tok| {
        _ = try t.model.step(&cpu, tok, false);
        _ = try t.model.step(&g, tok, false);
    }
    try dev.pull(&g); // the steps' GDN state back to the host, as serve does before a prefill
    const held = if (dev.ad) |ad| ad.bytes() else 0;
    if (held == 0) return @import("../../tests/testkit.zig").skip("no attention mirror was built", .{});
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks[403..], true, null)).?);
    defer testing.allocator.free(want);
    defer Card.off();
    Card.on(0);
    const got = (try t.model.prefill(&g, t.toks[403..], true, null)).?;
    std.debug.print("card: held mirror {d} KiB, {d} asks, {d} refused\n", .{ held >> 10, Card.asks, Card.k.refused });
    try testing.expectEqual(@as(usize, 0), Card.asks);
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    try testing.expectEqual(held, dev.ad.?.bytes()); // kept: decode rebuilds it in place
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

/// xpf.planner as xadapt.xpfGrant answers on the fake card (no keep: the card has none).
fn ringGrant(min: u64, want: u64) u64 {
    const avail = Card.k.free();
    if (avail >= min) return @min(want, avail);
    _ = Card.give(min - avail);
    return Card.k.free();
}

test "prefill VRAM, card the ledger fills: streamed experts get their ring beside every K/V slot" {
    const gpa = testing.allocator;
    const xpf = @import("experts/xpf.zig");
    const bpx = @import("../experts/loading/bpx.zig");
    const rt = @import("../experts/loading/rot_test.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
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
    _ = try bpx.fillRot(gpa, null, &model, null, @import("../experts/loading/rot.zig").default_seed, false, &sink, null);
    try bpx.attach(&model, file);
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = try a.alloc(u32, 1024); // one chunk (no lend: the lm_head stays)
    var prng = std.Random.DefaultPrng.init(31);
    for (toks) |*x| x.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    defer xpf.Opts.override = null;
    xpf.Opts.override = .{ .min_tokens = 4, .piece = 5, .cpu = 0 };
    pd.pin = 1024;
    defer pd.pin = null;
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try a.dupe(f32, (try model.prefill(&cpu, toks, true, null)).?);
    // the same shapes once on the real card (the ring made, then released): its logits are
    // what the card's run must give, its path unchanged
    const real = blk: {
        var w = try mz.State.init(gpa, &model);
        defer w.deinit();
        w.gpu = gpu;
        w.trunk = dev;
        w.prefill_chunk = 1024;
        break :blk try a.dupe(f32, (try model.prefill(&w, toks, true, null)).?);
    };
    if (dev.xpf == null) return @import("../../tests/testkit.zig").skip("no expert streamer here", .{});
    defer xpf.planner = null;
    defer Card.off();
    Card.on(0);
    xpf.planner = ringGrant;
    var g = try mz.State.init(gpa, &model);
    defer g.deinit();
    g.gpu = gpu;
    g.trunk = dev;
    g.prefill_chunk = 1024;
    const l0 = xpf.XPf.launches;
    const c0 = PfAttn.calls;
    const got = (try model.prefill(&g, toks, true, null)).?;
    const kld = @import("../../model_files/quantization/measuring/kld.zig");
    std.debug.print("card: ring {d} asks, {d} KiB, {d} refused; KL {e:.2} vs the real card's run, {e:.2} vs the CPU\n", .{ Card.asks, Card.asked >> 10, Card.k.refused, kld.kl(real, got), kld.kl(want, got) });
    try testing.expectEqual(@as(usize, 0), Card.k.refused);
    try testing.expectEqual(@as(usize, 1), Card.asks); // the K/V ask left the ring its room
    try testing.expect(xpf.XPf.launches > l0 and PfAttn.calls > c0); // streamed, GPU attention
    try testing.expect(kld.kl(real, got) < 1e-6);
    try testing.expect(!gpu.failed);
    // a copy rate read low is measured again only where the card has the room (12-22: its 32 MiB
    // were one more refusal here whenever the first reading was low)
    const x = dev.xpf.?;
    defer xpf.measured_copy_gbs = null;
    for ([_]u64{ 0, 1 << 30 }, [_]usize{ 1, 2 }) |free, tries| {
        xpf.measured_copy_gbs = 6.8;
        x.cost.copy_gbs = 6.8;
        xpf.copy_tries = 1;
        Card.on(free);
        x.recheckCopy();
        try testing.expectEqual(@as(usize, 0), Card.k.refused);
        try testing.expectEqual(@as(usize, 0), Card.asks);
        try testing.expectEqual(tries, xpf.copy_tries);
    }
}

test "prefill VRAM: a long slice's chunk buffers stay for the prompt's next slice, and go back at its end" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 2100);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024; // over the state's 256: buffers raised for the prompt
    defer pd.pin = null;
    var cpu = try mz.State.init(testing.allocator, &t.model);
    defer cpu.deinit();
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&cpu, t.toks, true, null)).?);
    defer testing.allocator.free(want);
    for (0..2) |round| {
        var g = try t.state(gpu, dev, 256);
        defer g.deinit();
        g.pf_ahead = 1076;
        _ = try t.model.prefill(&g, t.toks[0..1024], false, null);
        try testing.expectEqual(@as(usize, 1024), dev.pf.cap);
        const held = dev.pf.streams;
        g.pf_ahead = 52;
        _ = try t.model.prefill(&g, t.toks[1024..2048], false, null);
        try testing.expectEqual(held, dev.pf.streams);
        if (round == 1) { // the prompt was cut short
            pd.endBufs(&g);
        } else {
            g.pf_ahead = 0;
            const got = (try t.model.prefill(&g, t.toks[2048..], true, null)).?;
            for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
        }
        try testing.expectEqual(@as(usize, 0), dev.pf.cap);
        try testing.expectEqual(@as(usize, 0), gpu.bcap);
    }
    try testing.expect(!gpu.failed);
}

test "gdnScratch: a refused grow keeps the old scratch usable at the old cap" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init(gpu, 4);
    defer t.deinit();
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    const nv = t.model.cfg.num_v_heads;
    try dev.gdnScratch(nv, 64);
    const old_ptr = dev.scr;
    const old_cap = dev.scr_cap;
    try testing.expect(old_ptr != 0 and old_cap > 0);
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = old_cap * 4; // any larger scratch is refused
    try testing.expectError(error.GpuOom, dev.gdnScratch(nv, 128));
    // the old scratch survives the refusal (alloc-before-free, like Gpu.reserve)
    try testing.expectEqual(old_ptr, dev.scr);
    try testing.expectEqual(old_cap, dev.scr_cap);
    hal.refuse_above = saved;
    try dev.gdnScratch(nv, 64); // no-op at the old cap
    try testing.expect(!gpu.failed);
}
