//! The experts' page-lock (xhost.zig) under the VRAM expert cache: fills that copy straight
//! from the locked RAM give the staged fills' logits bit for bit, and the idle unpin
//! (Dev.dropXpf) leaves nothing locked, or the release would free no RAM. The next
//! streamed prefill takes the lock again, also one refused while the experts moved.
const std = @import("std");
const testing = std.testing;
const mz = @import("../../../models/qwen4/model.zig");
const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const hal = @import("../../../hardware/hal.zig");
const offload = @import("../offload.zig");
const xcache = @import("../../vram_cache/xcache.zig");
const xhost = @import("xhost.zig");
const bpx = @import("../bpx.zig");
const xpf = @import("../../../prompt_processing/experts/xpf.zig");
const warm = @import("../warm.zig");
const pfx = @import("../../../prompt_processing/experts/pf_xcache.zig");
const Wide = @import("../../../text_generation/one_step/determinism_test.zig").Wide;

const toks = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79, 17, 250, 99, 4, 61, 7, 42, 8 };

test "page-locked experts: fills are the staged ones bit for bit, and the idle unpin frees the lock" {
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.vulkan() or hal.hip or hal.metal) return error.SkipZigTest; // (registerExperts: CUDA only)
    const m = &w.model;
    const c = &m.cfg;
    const V = c.vocab_size;
    const L = m.layers.len;
    _ = try offload.upload(gpu, m, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, m);
    defer dev.deinit();
    const bps = try gpa.alloc(?bpx.Layer, L);
    defer gpa.free(bps);
    for (bps, m.layers) |*b, *l| b.* = l.moe.bp;
    const sb = xcache.XCache.slotBytes(c.hidden_size, c.moe_inter);
    const want = try gpa.alloc(f32, 3 * toks.len * V);
    defer gpa.free(want);
    for (0..3) |pass| {
        if (dev.xc) |x| x.deinit();
        dev.xc = null;
        try testing.expectEqual(@as(usize, 0), xhost.count());
        const x = (try xcache.XCache.init(gpa, gpu, L, c.num_experts, c.hidden_size, c.moe_inter, 2 * L * sb, c.top_k, .{})).?;
        dev.xc = x;
        if (pass == 1) {
            x.registerExperts(bps);
            try testing.expect(x.hreg != null);
        }
        if (pass == 2) { // zn serve: the experts still go into RAM when the cache is made
            _ = warm.moving.fetchAdd(1, .acq_rel);
            defer _ = warm.moving.fetchSub(1, .acq_rel);
            x.registerExperts(bps);
            try testing.expect(x.hreg == null);
        }
        var st = try mz.State.init(gpa, m);
        defer st.deinit();
        st.gpu = gpu;
        st.trunk = dev;
        _ = try m.prefill(&st, &toks, false, null);
        try dev.push(&st);
        st.dev = dev;
        var at: u64 = 0; // fills before the unpin
        for (toks, 0..) |t, i| {
            if (i == toks.len / 2) {
                at = x.s.fills;
                try testing.expect(at > 0);
                dev.dropXpf(); // what the idle release calls first
                try testing.expectEqual(@as(usize, 0), xhost.count());
            }
            const r = (try dev.step(m, &st, t, true, null)).?;
            @memcpy(want[(pass * toks.len + i) * V ..][0..V], r[0..V]);
        }
        try testing.expect(x.s.fills > at); // and fills went on, staged again
        try dev.pull(&st);
        // a prefill that streams experts: the cache has its lock back, if it had one
        xpf.Opts.override = .{ .min_tokens = 4 };
        defer xpf.Opts.override = null;
        pfx.override = false;
        defer pfx.override = null;
        var s2 = try mz.State.init(gpa, m);
        defer s2.deinit();
        s2.gpu = gpu;
        s2.trunk = dev;
        s2.prefill_chunk = 4096;
        _ = try m.prefill(&s2, &toks, false, null);
        try testing.expectEqual(pass > 0, x.hreg != null);
        dev.dropXpf();
        try testing.expectEqual(@as(usize, 0), xhost.count());
    }
    const bits: []const u32 = @ptrCast(want);
    const n = toks.len * V;
    try testing.expectEqualSlices(u32, bits[0..n], bits[n..][0..n]);
    try testing.expectEqualSlices(u32, bits[0..n], bits[2 * n ..]);
    try testing.expect(!gpu.failed);
}

test "page-locked experts: other memory between two of them, freed and handed out again, still uploads right on the GPU" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // (mmap at a fixed address)
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.vulkan() or hal.hip or hal.metal) return error.SkipZigTest; // (registerExperts: CUDA only)
    const m = &w.model;
    const c = &m.cfg;
    const bp = m.layers[0].moe.bp.?;
    const x = (try xcache.XCache.init(gpa, gpu, 1, c.num_experts, c.hidden_size, c.moe_inter, 2 * xcache.XCache.slotBytes(c.hidden_size, c.moe_inter), c.top_k, .{})).?;
    defer x.deinit();
    // the layer's experts in RAM of their own: [first copy][other memory][second copy], each used by half of them
    const pg = std.heap.pageSize();
    const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const one = struct {
        fn bytes(e: *const bpx.XMat) [2]usize {
            return .{ e.n_row_tiles * e.n_groups * e.kind.tileBytes(), e.rows * e.n_groups * 2 };
        }
    }.bytes;
    var len: usize = 0;
    for ([_]*const bpx.XMat{ &bp.gu[0], &bp.dn[0] }) |e| for (one(e)) |b| {
        len += std.mem.alignForward(usize, b, 64);
    };
    len = std.mem.alignForward(usize, len, pg);
    const hole = 16 * pg;
    const ram = try std.posix.mmap(null, 2 * len + hole, .{ .READ = true, .WRITE = true }, flags, -1, 0);
    defer std.posix.munmap(ram);
    @memset(ram, 0x11);
    const gu = try gpa.dupe(bpx.XMat, bp.gu);
    defer gpa.free(gu);
    const dn = try gpa.dupe(bpx.XMat, bp.dn);
    defer gpa.free(dn);
    for (gu, dn, 0..) |*g, *d, e| {
        var at = if (e % 2 == 0) 0 else len + hole;
        for ([_]*bpx.XMat{ g, d }) |q| {
            const b = one(q);
            q.data = ram[at..].ptr;
            at += std.mem.alignForward(usize, b[0], 64);
            q.scales = @ptrCast(@alignCast(ram[at..].ptr));
            at += std.mem.alignForward(usize, b[1], 64);
        }
    }
    var own = bp;
    own.gu = gu;
    own.dn = dn;
    x.registerExperts(&.{own});
    // the memory between goes back, and the same address holds other pages with other bytes
    const mid = ram[len..][0..hole];
    std.posix.munmap(@alignCast(mid));
    const again = try std.posix.mmap(@alignCast(mid.ptr), hole, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
    @memset(again, 0x22);
    const dev = try gpu.allocF32(hole / 4);
    defer gpu.freeDev(dev);
    try hal.Backend.upload(dev, again, gpu.stream);
    try hal.Backend.syncStream(gpu.stream);
    const back = try gpa.alloc(f32, hole / 4);
    defer gpa.free(back);
    try gpu.get(back, dev);
    try testing.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(back), 0x22));
    try testing.expect(x.hreg == null);
}
