//! Experts that stay on the card, used for prompts.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const bpx = @import("../../experts/loading/bpx.zig");
pub const xpf = @import("xpf.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const xcache = @import("../../experts/vram_cache/xcache.zig");
const xpf_test = @import("xpf_test.zig");
pub const testing = xpf_test.testing;
pub const H = xpf_test.H;
pub const I = xpf_test.I;
pub const E = xpf_test.E;
const K = xpf_test.K;
pub const L = xpf_test.L;
const N = xpf_test.N;
const Rig = xpf_test.Rig;
const rig = xpf_test.rig;
const rigOf = xpf_test.rigOf;
const rigMixed = xpf_test.rigMixed;
const Chunk = xpf_test.Chunk;
const chunk = xpf_test.chunk;
const cpuRef = xpf_test.cpuRef;
const relErr = xpf_test.relErr;
const run = xpf_test.run;
const cacheOf = xpf_test.cacheOf;

test "resident VRAM experts match streamed prefill experts bit for bit" {
    const gpa = testing.allocator;
    const tcf_was = @import("../../hardware/gpu.zig").tcf_off;
    defer @import("../../hardware/gpu.zig").tcf_off = tcf_was;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    @import("../../hardware/gpu.zig").tcf_off = true; // (f16 cooperative matrices round their operands: the next test)
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const c = try chunk(a, rnd, N);
    const plain = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 })).?;
    defer plain.deinit();
    const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 0, K, .{ .bits = .{ 3, 4 } })).?;
    defer xc.deinit();
    try xc.makeResident(0, r.layers[0].?, .experts);
    const res: xpf.XPf.Res = .{ .ptrs = xc.res, .stride = xc.slot_bytes, .off = xc.off };
    const xr = (try xpf.XPf.initRes(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 }, res, true)).?;
    defer xr.deinit();
    try testing.expect(xr.hasRes(0) and !xr.has(0) and xr.has(1) and !xr.hasRes(1));
    try testing.expect(try xr.beginMode(N, true));
    const xd = try gpu.allocF32(N * H);
    defer gpu.freeDev(xd);
    const yd = try gpu.allocF32(N * H);
    defer gpu.freeDev(yd);
    try gpu.put(xd, c.x);
    const want0 = try run(gpu, plain, a, r, c, N, 0);
    try xr.launchRes(0, &c.b, N, xd);
    try xr.finish(N, yd, false);
    const got0 = try a.alloc(f32, N * H);
    try gpu.get(got0, yd);
    for (want0, got0) |w, g| try testing.expectEqual(w, g);
    // layer 1 still streams normally beside resident layer 0
    const want1 = try run(gpu, plain, a, r, c, N, 1);
    const got1 = try run(gpu, xr, a, r, c, N, 1);
    for (want1, got1) |w, g| try testing.expectEqual(w, g);
    // evicting resident layer 0 (as xadapt does under VRAM pressure) drops hasRes immediately
    const p0 = xc.res[0];
    try xc.setResident(0, 0);
    @import("../../hardware/hal.zig").Backend.free(p0);
    try testing.expect(!xr.hasRes(0));
    try testing.expect(!xr.matchesRes(.{ .ptrs = xc.res, .stride = xc.slot_bytes, .off = xc.off }));
}

test "Q4/Q6/TCQ4 gate_up and down stream by default as the CPU's, resident bit for bit; q46 = false refuses" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!hal.vulkan() and (!gpu.hasTc() or gpu.mod80 == null)) return error.SkipZigTest; // the sm_80 kernels, or Vulkan's
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(31);
    const rnd = prng.random();
    var worst: f64 = 0;
    defer std.debug.print("q4/q6 streamed experts vs CPU: relative difference at most {d:.4}\n", .{worst});
    const pairs = [_]?[2]bpx.Kind{ .{ .q4, .q6 }, .{ .q4, .q4 }, .{ .q6, .q4 }, .{ .q6, .q6 }, .{ .bp3, .q6 }, .{ .tcq4, .tcq4 }, .{ .tcq4, .q6 }, .{ .tcq3r, .tcq3r }, .{ .tcq3r, .tcq4 }, null }; // null: tcq3r and tcq4 experts in each layer
    for (pairs) |pair| {
        const f: [2]bpx.Kind = pair orelse .{ .tcq4, .tcq4 }; // (null: the larger, a slot's size)
        if (hal.vulkan() and !(f[0].rowTrellis() and f[1].rowTrellis())) continue; // (Vulkan streams the trellises only)
        const r = if (pair == null) try rigMixed(a, rnd) else try rigOf(a, rnd, f[0], f[1]);
        if (!hal.vulkan()) try testing.expect((try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .q46 = false })) == null);
        for ([_]f32{ 0, 0.25 }) |cpu| {
            const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .cpu = cpu, .mb = 64 })).?;
            defer x.deinit();
            try testing.expect(try x.begin(N));
            for (0..L) |li| {
                const c = try chunk(a, rnd, N);
                const want = try cpuRef(a, r.layers[li].?, c, N, null);
                const got = try run(gpu, x, a, r, c, N, li);
                const e = relErr(want, got);
                worst = @max(worst, e);
                if (!(e < 0.03)) std.debug.print("{s}/{s} cpu {d} layer {d}: relative difference {d:.4}\n", .{ @tagName(f[0]), @tagName(f[1]), cpu, li, e });
                try testing.expect(e < 0.03);
            }
        }
        // layer 0 resident in the decode cache: the same floats as streamed
        const o: xpf.Opts = .{ .piece = 3 };
        const plain = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, o)).?;
        defer plain.deinit();
        const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 0, K, .{ .bits = .{ f[0].bits(), f[1].bits() } })).?;
        defer xc.deinit();
        try xc.makeResident(0, r.layers[0].?, .experts);
        const xr = (try xpf.XPf.initRes(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, o, .{ .ptrs = xc.res, .stride = xc.slot_bytes, .off = xc.off }, true)).?;
        defer xr.deinit();
        try testing.expect(xr.hasRes(0) and xr.has(1));
        try testing.expect(try xr.beginMode(N, true));
        const c = try chunk(a, rnd, N);
        const xd = try gpu.allocF32(N * H);
        defer gpu.freeDev(xd);
        const yd = try gpu.allocF32(N * H);
        defer gpu.freeDev(yd);
        try gpu.put(xd, c.x);
        const want0 = try run(gpu, plain, a, r, c, N, 0);
        try xr.launchRes(0, &c.b, N, xd);
        try xr.finish(N, yd, false);
        const got0 = try a.alloc(f32, N * H);
        try gpu.get(got0, yd);
        try testing.expectEqualSlices(f32, want0, got0);
    }
}

test "a streamer of tcq3r and tcq4 experts: held experts copy from the cache, a skipped one's place stays its own" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!hal.vulkan() and (!gpu.hasTc() or gpu.mod80 == null)) return error.SkipZigTest; // the sm_80 kernels, or Vulkan's
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(41);
    const rnd = prng.random();
    const r = try rigMixed(a, rnd);
    const c = try chunk(a, rnd, N);
    const saved_one = xcache.one_size;
    defer xcache.one_size = saved_one;
    for ([_]bool{ true, false }) |one| {
        xcache.one_size = one; // (two sizes: the pool is one slab here, so all of one size)
        try heldCase(gpa, gpu, a, r, c, one);
    }
}

fn heldCase(gpa: std.mem.Allocator, gpu: *Gpu, a: std.mem.Allocator, r: Rig, c: Chunk, one: bool) !void {
    const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, L * E * xcache.XCache.slotBytes(H, I), K, .{ .fills = 3 })).?;
    defer xc.deinit();
    try xc.takeFormats(&r.layers);
    try testing.expect(!one or xc.two == null);
    for (0..L) |li| for ([_]usize{ 1, 2, 4 }) |e| try xc.missed(li, e, r.layers[li].?); // tcq4 and tcq3r ones
    for (0..L) |_| {
        _ = xc.decide();
        try xc.flushFills();
        xc.beginToken();
        for (0..L) |li| for ([_]usize{ 1, 2, 4 }) |e| if (xc.peek(li, e) == null) try xc.missed(li, e, r.layers[li].?);
    }
    for ([_]bool{ false, true }) |skip| for ([_]bool{ true, false }) |pin| {
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = pin, .cpu = 0, .mb = 64, .skip = skip })).?;
        defer x.deinit();
        try testing.expect(x.mix and x.xb < x.per[0] + x.per[1] + x.per[2] + x.per[3]);
        try testing.expect(try x.begin(N));
        var want: [L][]f32 = undefined;
        for (0..L) |li| {
            want[li] = try run(gpu, x, a, r, c, N, li);
            try testing.expect(relErr(try cpuRef(a, r.layers[li].?, c, N, null), want[li]) < 0.03);
        }
        x.attachCache(cacheOf(xc));
        defer x.attachCache(null);
        try x.share(x.eg - 1); // drains the copies in flight
        try x.share(x.eg + 1);
        try testing.expect(try x.begin(N));
        for (0..L) |li| try testing.expectEqualSlices(f32, want[li], try run(gpu, x, a, r, c, N, li));
        try testing.expect(x.reused > 0);
    };
}

test "resident Q4 gate_up experts run on Vulkan's GPU prefill, as the CPU within rounding; never streamed" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    if (!hal.vulkan()) return error.SkipZigTest; // k_xpf_gu4_res is Vulkan's
    const r = try rigOf(a, rnd, .q4, .q4);
    for (r.layers) |l| try testing.expect(!xpf.layerEligible(l, E, H, I) and xpf.resEligible(l, E, H, I));
    // nothing resident: nothing to run, the format does not stream
    try testing.expect(try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 }) == null);
    const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 0, K, .{ .bits = .{ 4, 4 } })).?;
    defer xc.deinit();
    try xc.makeResident(0, r.layers[0].?, .experts);
    try xc.makeResident(1, r.layers[1].?, .experts); // the rotated one
    const res: xpf.XPf.Res = .{ .ptrs = xc.res, .stride = xc.slot_bytes, .off = xc.off };
    const xd = try gpu.allocF32(N * H);
    defer gpu.freeDev(xd);
    const yd = try gpu.allocF32(N * H);
    defer gpu.freeDev(yd);
    const tc_was = @import("../../hardware/gpu.zig").tc_off;
    defer @import("../../hardware/gpu.zig").tc_off = tc_was;
    const tcf_was = @import("../../hardware/gpu.zig").tcf_off;
    defer @import("../../hardware/gpu.zig").tcf_off = tcf_was;
    var first: [2][]f32 = undefined;
    for ([_]bool{ true, tc_was, tc_was }, [_]bool{ true, true, false }) |tc_off, tcf_off| { // the dp4a kernels, int8 cooperative matrices, f16 ones
        @import("../../hardware/gpu.zig").tc_off = tc_off;
        @import("../../hardware/gpu.zig").tcf_off = tcf_off;
        const x = (try xpf.XPf.initRes(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 }, res, true)).?;
        defer x.deinit();
        try testing.expect(x.hasRes(0) and x.hasRes(1) and !x.hasRes(2) and !x.has(2) and x.n_res == 2);
        try testing.expect(try x.beginMode(N, false));
        for ([_]usize{ 1, 31, N }) |n| for (0..2) |li| {
            const c = try chunk(a, rnd, n);
            try gpu.put(xd, c.x);
            try x.launchRes(li, &c.b, n, xd);
            try x.finish(n, yd, false);
            const got = try a.alloc(f32, n * H);
            try gpu.get(got, yd);
            try testing.expect(relErr(try cpuRef(a, r.layers[li].?, c, n, null), got) < 6e-3);
        };
        const c = try fixedChunk(a);
        for (0..2) |li| {
            try gpu.put(xd, c.x);
            try x.launchRes(li, &c.b, N, xd);
            try x.finish(N, yd, false);
            const got = try a.alloc(f32, N * H);
            try gpu.get(got, yd);
            if (tc_off) first[li] = got else if (tcf_off) try testing.expectEqualSlices(f32, first[li], got) // same floats
            else try testing.expect(relErr(first[li], got) < 6e-3); // (f16 operands, and the int8 gate x up codes they move)
        }
    }
}

fn fixedChunk(a: std.mem.Allocator) !Chunk {
    var prng = std.Random.DefaultPrng.init(13);
    return chunk(a, prng.random(), N);
}

test "a streamer on the GPU locks no RAM of others between two layers: freed and handed out again, it uploads right" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // (mmap at a fixed address)
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.vulkan() or hal.hip or hal.metal) return error.SkipZigTest; // (the page-lock's old pages: CUDA)
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(29);
    var r = try rig(a, prng.random());
    // [layers 0 and 1][other memory][layer 2]: two copies of the file apart, the last layer in the second
    const pg = std.heap.pageSize();
    const len = std.mem.alignForward(usize, r.bytes.len, pg);
    const hole = 16 * pg;
    const ram = try std.posix.mmap(null, 2 * len + hole, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(ram);
    @memcpy(ram[0..r.bytes.len], r.bytes);
    @memcpy(ram[len + hole ..][0..r.bytes.len], r.bytes);
    for (&r.layers, 0..) |*ol, li| {
        const l = &ol.*.?;
        const to = ram[if (li == 2) len + hole else 0..].ptr;
        const gu = try a.dupe(bpx.XMat, l.gu);
        const dn = try a.dupe(bpx.XMat, l.dn);
        for ([_][]bpx.XMat{ gu, dn }) |ms| for (ms) |*m| {
            m.data = to + (@intFromPtr(m.data) - @intFromPtr(r.bytes.ptr));
            m.scales = @ptrCast(@alignCast(to + (@intFromPtr(m.scales) - @intFromPtr(r.bytes.ptr))));
        };
        l.gu = gu;
        l.dn = dn;
    }
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = true, .cpu = 0, .mb = 64 })).?;
    defer x.deinit();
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
    try testing.expect(x.reg == null and x.stager != null);
}
