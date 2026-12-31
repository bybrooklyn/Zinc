//! Tests of hal.zig.
const std = @import("std");
const hal = @import("hal.zig");
const DevPtr = hal.DevPtr;
const Module = hal.Module;
const DevInfo = hal.DevInfo;
const auto_ordinal = hal.auto_ordinal;
const min_cc = hal.min_cc;
const cudaUsable = hal.cudaUsable;
const Cand = hal.Cand;
const pickCuda = hal.pickCuda;
const pickVulkan = hal.pickVulkan;
const zinc_cuda_device_count = hal.zinc_cuda_device_count;
const jit_msg = hal.jit_msg;
const jitKeptWith = hal.jitKeptWith;
const ptxTargetCc = hal.ptxTargetCc;
const isPtx = hal.isPtx;
const sleepNs = hal.sleepNs;
const timedLoad = hal.timedLoad;
const metal = hal.metal;
const Backend = hal.Backend;
const Api = hal.Api;
const displayOn = hal.displayOn;
const vulkan = hal.vulkan;
const choose = hal.choose;
const Cuda = hal.Cuda;
const Header = hal.Header;

test "the driver's cache: off or too small, the kernels are compiled at each start" {
    const t = std.testing;
    try t.expect(jitKeptWith(null, null) and jitKeptWith("0", null) and jitKeptWith(null, "1073741824") and jitKeptWith(null, "?"));
    try t.expect(!jitKeptWith("1", null) and !jitKeptWith(null, "1000000") and !jitKeptWith(null, "0"));
}

// Minimal sm_80+ PTX kernel: vec_add_f32(dst, a, b, n) — proves live zero-nvcc GPU kernel execution
// directly into a zero-copy mapped host ring on RTX 3070 Ti!
const ptx_vec_add: [:0]const u8 =
    \\.version 7.0
    \\.target sm_80
    \\.address_size 64
    \\.visible .entry vec_add_f32(
    \\    .param .u64 p_dst,
    \\    .param .u64 p_a,
    \\    .param .u64 p_b,
    \\    .param .u32 p_n
    \\) {
    \\    .reg .pred %p<2>;
    \\    .reg .b32  %r<5>;
    \\    .reg .f32  %f<4>;
    \\    .reg .b64  %rd<8>;
    \\    ld.param.u64 %rd1, [p_dst];
    \\    ld.param.u64 %rd2, [p_a];
    \\    ld.param.u64 %rd3, [p_b];
    \\    ld.param.u32 %r1,  [p_n];
    \\    mov.u32 %r2, %ctaid.x;
    \\    mov.u32 %r3, %ntid.x;
    \\    mov.u32 %r4, %tid.x;
    \\    mad.lo.s32 %r2, %r2, %r3, %r4;
    \\    setp.ge.u32 %p1, %r2, %r1;
    \\    @%p1 bra DONE;
    \\    mul.wide.u32 %rd4, %r2, 4;
    \\    add.s64 %rd5, %rd2, %rd4;
    \\    add.s64 %rd6, %rd3, %rd4;
    \\    add.s64 %rd7, %rd1, %rd4;
    \\    ld.global.f32 %f1, [%rd5];
    \\    ld.global.f32 %f2, [%rd6];
    \\    add.f32 %f3, %f1, %f2;
    \\    st.global.f32 [%rd7], %f3;
    \\DONE:
    \\    ret;
    \\}
;

test "M5 HAL: live CUDA Driver API, zero-copy host ring, and sm_86 PTX kernel execution" {
    if (metal or !Backend.init(0) or vulkan()) return error.SkipZigTest;
    defer Backend.shutdown();
    if (hal.hip) return @import("../../tests/testkit.zig").skip("PTX only (HIP: hip_test.zig)", .{});

    const info = Backend.info() orelse return error.TestUnexpectedResult;
    try std.testing.expect(info.vram_total > 0);
    try std.testing.expect(info.has_int8_dot);
    try std.testing.expect(info.has_fp16_mma);

    const N: u32 = 2048;
    const bytes = N * @sizeOf(f32);

    var a_host: [N]f32 = undefined;
    var b_host: [N]f32 = undefined;
    for (0..N) |i| {
        a_host[i] = @as(f32, @floatFromInt(i)) * 0.25;
        b_host[i] = @as(f32, @floatFromInt(i)) * 0.75 + 1.0;
    }

    const d_a = try Backend.alloc(bytes);
    defer Backend.free(d_a);
    const d_b = try Backend.alloc(bytes);
    defer Backend.free(d_b);

    // Zero-copy mapped host ring receives GPU kernel output with ZERO cudaMemcpy D2H!
    var ring = try Backend.allocHostRing(bytes);
    defer Backend.freeHostRing(&ring);

    const stream = Backend.createStream();
    defer Backend.destroyStream(stream);

    try Backend.upload(d_a, std.mem.sliceAsBytes(&a_host), stream);
    try Backend.upload(d_b, std.mem.sliceAsBytes(&b_host), stream);

    const mod = try Backend.loadPtx(ptx_vec_add);
    defer Backend.unloadModule(mod);
    const func = try Backend.getFunc(mod, "vec_add_f32");

    var p_dst: u64 = ring.dev_ptr;
    var p_a: u64 = d_a;
    var p_b: u64 = d_b;
    var p_n: u32 = N;
    var params = [_]?*anyopaque{ &p_dst, &p_a, &p_b, &p_n };

    try Backend.launch(func, .{ (N + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, stream, &params);
    try Backend.syncStream(stream);

    const out: [*]const f32 = @ptrCast(@alignCast(ring.host_ptr.?));
    for (0..N) |i| {
        try std.testing.expectEqual(a_host[i] + b_host[i], out[i]);
    }
}

test "another thread can use the GPU (serve answers on connection threads)" {
    if (metal or !Backend.init(0)) return error.SkipZigTest;
    const T = struct {
        fn run(ok: *bool) void {
            const p = Backend.alloc(1 << 20) catch return;
            defer Backend.free(p);
            ok.* = Backend.memInfo() != null;
        }
    };
    var ok = false;
    const th = try std.Thread.spawn(.{}, T.run, .{&ok});
    th.join();
    try std.testing.expect(ok);
}

test "auto --gpu tries CUDA as --gpu 0 does: an NVIDIA card runs on CUDA, so its display is known" {
    const kit = @import("../../tests/testkit.zig");
    if (metal or hal.hip or std.c.getenv("ZINC_GPU") != null or !kit.gpuAllowed()) return error.SkipZigTest;
    // (the probe makes ordinal 0 current: one card, so no other test's device moves)
    if (zinc_cuda_device_count() != 1) return kit.skip("one CUDA card", .{});
    const was_chosen = hal.chosen;
    const was_api = hal.api;
    defer {
        hal.chosen = was_chosen;
        hal.api = was_api;
    }
    hal.chosen = false;
    choose(auto_ordinal);
    try std.testing.expectEqual(Api.cuda, hal.api);
    try std.testing.expect(displayOn() != null);
}

fn fakeCand(ord: c_int, cc: c_int, total_gib: u64) Cand {
    var cand: Cand = .{ .ordinal = ord, .cc = cc, .vram_total = total_gib << 30, .vram_free = total_gib << 30 };
    cand.usable = cc >= min_cc;
    return cand;
}

test "pickCuda: K2200 (5.0) first, GTX 1080 (6.1) second picks the 1080" {
    const cs = [_]Cand{ fakeCand(0, 50, 4), fakeCand(1, 61, 8) };
    const p = pickCuda(&cs);
    try std.testing.expectEqual(@as(?usize, 1), p.idx);
    try std.testing.expectEqual(@as(c_int, 1), cs[p.idx.?].ordinal);
}

test "pickCuda: 1080 first, K2200 second picks the 1080" {
    const cs = [_]Cand{ fakeCand(0, 61, 8), fakeCand(1, 50, 4) };
    try std.testing.expectEqual(@as(?usize, 0), pickCuda(&cs).idx);
}

test "pickCuda: most VRAM among capable cards; equal cards keep the first" {
    const big = [_]Cand{ fakeCand(0, 61, 8), fakeCand(1, 86, 24) };
    try std.testing.expectEqual(@as(?usize, 1), pickCuda(&big).idx);
    const eq = [_]Cand{ fakeCand(0, 86, 8), fakeCand(1, 86, 8) };
    try std.testing.expectEqual(@as(?usize, 0), pickCuda(&eq).idx);
}

test "pickCuda: no capable card (only a K2200) picks nothing" {
    const cs = [_]Cand{fakeCand(0, 50, 4)};
    try std.testing.expectEqual(@as(?usize, null), pickCuda(&cs).idx);
    try std.testing.expectEqual(@as(?usize, null), pickCuda(&.{}).idx);
}

test "cudaUsable: 5.0 out, 6.1 in" {
    var d: DevInfo = std.mem.zeroes(DevInfo);
    d.cc_major = 5;
    d.cc_minor = 0;
    try std.testing.expect(!cudaUsable(&d));
    d.cc_major = 6;
    d.cc_minor = 1;
    try std.testing.expect(cudaUsable(&d));
}

test "pickVulkan: most VRAM within the best type; a bigger integrated loses" {
    var small: Cand = fakeCand(0, 13, 4);
    small.rank = 0;
    small.usable = true;
    var big: Cand = fakeCand(1, 13, 16);
    big.rank = 0;
    big.usable = true;
    var igpu: Cand = fakeCand(2, 13, 32);
    igpu.rank = 1;
    igpu.usable = true;
    const cs = [_]Cand{ small, big, igpu };
    try std.testing.expectEqual(@as(?usize, 1), pickVulkan(&cs).idx);
    const none = [_]Cand{fakeCand(0, 11, 8)}; // usable=false: API < 1.2
    try std.testing.expectEqual(@as(?usize, null), pickVulkan(&none).idx);
}

test "a thread's first GPU call can be a device copy" {
    if (metal or !Backend.init(0)) return error.SkipZigTest;
    const p = try Backend.alloc(4096);
    defer Backend.free(p);
    const T = struct {
        fn run(q: DevPtr, ok: *bool) void {
            Backend.copy(q + 2048, q, 2048, null) catch return;
            ok.* = true;
        }
    };
    var ok = false;
    const th = try std.Thread.spawn(.{}, T.run, .{ p, &ok });
    th.join();
    try std.testing.expect(ok);
}

test "a slow first PTX load warns, a cache hit does not" {
    // The message logic, with an injected slow load (no GPU needed).
    var buf: [256]u8 = undefined;
    var aw: std.Io.Writer = .fixed(&buf);
    const saved = hal.jit_sink;
    const saved_wait = hal.jit_warn_after_ns;
    const saved_announced = hal.jit_announced.swap(false, .acq_rel);
    defer hal.jit_sink = saved;
    defer hal.jit_warn_after_ns = saved_wait;
    defer _ = hal.jit_announced.swap(saved_announced, .acq_rel);
    hal.jit_sink = &aw;
    hal.jit_warn_after_ns = 50 * std.time.ns_per_ms;
    const Ctx = struct { sleep_ns: u64 = 0, ran: bool = false };
    const load = struct {
        fn f(ctx: *Ctx) !Module {
            ctx.ran = true;
            if (ctx.sleep_ns != 0) sleepNs(ctx.sleep_ns);
            return @ptrFromInt(1);
        }
    }.f;
    // Slow load that needs JIT: the line appears (during the load).
    var slow = Ctx{ .sleep_ns = 200 * std.time.ns_per_ms };
    _ = try timedLoad(*Ctx, &slow, load, true);
    try std.testing.expect(slow.ran);
    try std.testing.expectEqualStrings(jit_msg, aw.buffered());
    // Fast load (driver cache hit): silent.
    aw = .fixed(&buf);
    var fast = Ctx{};
    _ = try timedLoad(*Ctx, &fast, load, true);
    try std.testing.expect(fast.ran);
    try std.testing.expectEqual(@as(usize, 0), aw.buffered().len);
    // Slow load, no JIT needed (matching SASS): silent.
    var sass = Ctx{ .sleep_ns = 200 * std.time.ns_per_ms };
    _ = try timedLoad(*Ctx, &sass, load, false);
    try std.testing.expect(sass.ran);
    try std.testing.expectEqual(@as(usize, 0), aw.buffered().len);
}

test "ptxTargetCc and isPtx" {
    try std.testing.expectEqual(@as(?u32, 61), ptxTargetCc(".target sm_61\n"));
    try std.testing.expectEqual(@as(?u32, 75), ptxTargetCc("x.target sm_75 "));
    try std.testing.expectEqual(@as(?u32, null), ptxTargetCc(".target"));
    try std.testing.expectEqual(@as(?u32, null), ptxTargetCc(".target sm_x"));
    // PTX ships no SASS: the driver JIT-compiles it even when .target
    // matches the card (e.g. sm_61 PTX on a cc 6.1 GTX 1080).
    try std.testing.expect(isPtx(".target sm_61"));
    try std.testing.expect(isPtx(".target sm_86"));
    try std.testing.expect(!isPtx("no target here"));
    try std.testing.expect(!isPtx(".target sm_x"));
    // Edges: empty input, digits to the end, and a run too long for u32
    // (saturates instead of overflowing: that overflowed/panicked before).
    try std.testing.expectEqual(@as(?u32, null), ptxTargetCc(""));
    try std.testing.expectEqual(@as(?u32, 120), ptxTargetCc(".target sm_120"));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), ptxTargetCc(".target sm_99999999999999999999999"));
    try std.testing.expect(!isPtx(""));
}

test {
    _ = @import("apple/metal.zig");
    _ = @import("vulkan/vk_facts.zig");
    if (!metal) _ = @import("vulkan/vk_fake_test.zig");
    if (!metal) _ = @import("amd/hip_test.zig");
    if (!metal) _ = @import("vulkan/vulkan.zig");
    _ = @import("vulkan/smem_test.zig");
}

test "Cuda.loadSource refuses more headers than its tables hold" {
    // 9 headers overflowed the [8] name/text tables before the guard.
    const hs: [9]Header = @splat(.{ .name = "h", .text = "t" });
    try std.testing.expectError(error.PtxLoadFailed, Cuda.loadSource("x", &hs));
}
