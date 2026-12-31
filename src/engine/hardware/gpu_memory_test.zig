//! Memory on the card: what is freed, refused, forgotten, and what a fault retires.
const std = @import("std");
const mat = @import("cpu/mat.zig");
pub const Gpu = @import("gpu.zig").Gpu;
const hal = @import("hal.zig");
const offload = @import("../experts/loading/offload.zig");
const xcache = @import("../experts/vram_cache/xcache.zig");
const model_zig = @import("../models/qwen4/model.zig");
const tiny = @import("../../tests/testdata.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
pub const Mat = gpu_test.Mat;
const gpuOrSkip = gpu_test.gpuOrSkip;

test "a start with little free VRAM: trunk stays on CPU, retry moves it, tokens identical" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const Session = @import("../chats/session.zig").Session;
    const samplers = @import("../text_generation/choosing_words/sampler.zig");
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var cpu = try Session.init(gpa, &model, null);
    defer cpu.deinit();
    const want = try cpu.generate(gpa, &prompt, 16, null, .{});
    defer gpa.free(want);
    // no free VRAM at start: fake it (a constant fake never drops as the
    // upload allocates, so any positive figure would still 'fit' tiny groups)
    hal.fake_free = 0;
    defer hal.fake_free = null;
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const s1 = try offload.upload(gpu, &model, .{ .reserve = 0 });
    try offload.formatShortfall(&w, 0, s1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "WARNING") != null);
    try std.testing.expect(s1.skipped_bytes > 0);
    try std.testing.expect(gpu.find(model.lm_head) == null);
    // VRAM frees: the retry (as serve's governor tick does) moves the whole trunk
    hal.fake_free = 1 << 34;
    const pend = offload.Pending.of(s1, .{ .reserve = 0 });
    try std.testing.expect(pend.fits(gpu.freeVram()));
    const s2 = try offload.upload(gpu, &model, pend.opts);
    try std.testing.expectEqual(@as(u64, 0), s2.skipped_bytes);
    try std.testing.expect(model_zig.devstep.allResident(gpu, &model));
    // greedy tokens with the trunk resident are identical
    var st = try model_zig.State.init(gpa, &model);
    defer st.deinit();
    st.gpu = gpu;
    var got: [16]u32 = undefined;
    var tok = samplers.argmax((try model.prefill(&st, &prompt, true, null)).?);
    got[0] = tok;
    for (got[1..]) |*nx| {
        tok = samplers.argmax((try model.step(&st, tok, true)).?);
        nx.* = tok;
    }
    try testing.expectEqualSlices(u32, want, &got);
}

test "the device step's init frees exactly what it made when an allocation fails" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try offload.upload(gpu, &model, .{ .reserve = 0 });
    try testing.checkAllAllocationFailures(gpa, struct {
        fn f(a: std.mem.Allocator, g: *Gpu, m: *const model_zig.Model) !void {
            const d = try model_zig.devstep.Dev.init(a, g, m);
            d.deinit();
        }
    }.f, .{ gpu, &model });
}

test "the expert cache's init frees exactly what it made when an allocation fails" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(a: std.mem.Allocator, g: *Gpu) !void {
            const x = (try xcache.XCache.init(a, g, 2, 4, 128, 128, 4 << 20, 2, .{})).?;
            x.deinit();
        }
    }.f, .{gpu});
}

test "an admitted expert is found only after its fill lands, after the step" {
    const bp3 = @import("../../model_files/quantization/formats/bp3.zig");
    const q4 = @import("../../model_files/quantization/formats/q4.zig");
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const H = 128;
    const I = 128;
    // one slot (an expert is ~25 KB here), two experts
    const x = (try xcache.XCache.init(testing.allocator, gpu, 1, 2, H, I, 30000, 2, .{ .policy = .lru2 })).?;
    defer x.deinit();
    try testing.expectEqual(@as(usize, 1), x.quota);
    var planes: [2 * I / 8 * bp3.tile_bytes]u8 = @splat(0);
    var nib: [H / 8 * q4.tile_bytes]u8 = @splat(0);
    var sc: [2 * I]u16 = @splat(0);
    const gu: bp3.Bp3Matrix = .{ .rows = 2 * I, .cols = H, .n_groups = 1, .n_row_tiles = 2 * I / 8, .planes = &planes, .scales_f16 = &sc, .zeros_f16 = null };
    const dn: q4.Q4Matrix = .{ .rows = H, .cols = I, .n_groups = 1, .n_row_tiles = H / 8, .nibbles = &nib, .scales_f16 = &sc, .zeros_f16 = null };
    const X = @import("../experts/loading/bpx.zig").XMat;
    const bp: @import("../experts/loading/bpx.zig").Layer = .{ .gu = &.{ X.ofBp3(gu), X.ofBp3(gu) }, .dn = &.{ X.ofQ4(dn), X.ofQ4(dn) } };
    // expert 0 is admitted on its second miss: the slot is taken, nothing is found yet
    try x.missed(0, 0, bp);
    try x.missed(0, 0, bp);
    try testing.expect(x.lookup(0, 0) == null);
    try testing.expectEqual(@as(i32, -2), x.s.owner[0]); // being filled
    try testing.expectEqual(@as(u64, 0), x.s.fills);
    // after the step the fill lands and lookups find it
    try x.flushFills();
    try testing.expectEqual(@as(?u32, 0), x.lookup(0, 0));
    try testing.expectEqual(@as(u64, 1), x.s.fills);
    // expert 1 takes the only slot: expert 0 is gone at once, 1 appears after the flush
    x.beginToken();
    try x.missed(0, 1, bp);
    try x.missed(0, 1, bp);
    try testing.expect(x.lookup(0, 0) == null and x.lookup(0, 1) == null);
    try x.flushFills();
    try testing.expectEqual(@as(?u32, 0), x.lookup(0, 1));
    try testing.expectEqual(@as(u64, 2), x.s.fills);
}

test "a grouped upload that runs out of memory leaves no region behind" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const cols = 64;
    var raw: [2][4 * cols]u16 = @splat(@splat(0x3f80));
    const ms = [2]Mat{
        .{ .enc = .bf16, .rows = 4, .cols = cols, .data = std.mem.sliceAsBytes(&raw[0]) },
        .{ .enc = .bf16, .rows = 4, .cols = cols, .data = std.mem.sliceAsBytes(&raw[1]) },
    };
    // room for one record: the second insert has to grow the list, and that fails
    try gpu.regions.ensureTotalCapacityPrecise(testing.allocator, 1);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2, .resize_fail_index = 0 });
    const gpa = gpu.gpa;
    gpu.gpa = failing.allocator();
    const r = gpu.uploadQ8Many(&ms);
    gpu.gpa = gpa;
    try testing.expectError(error.OutOfMemory, r);
    try testing.expect(gpu.find(ms[0]) == null and gpu.regions.items.len == 0);
    try gpu.uploadQ8Many(&ms);
    try testing.expect(gpu.find(ms[1]) != null);
}

test "a graph segment cut short by an error leaves the next step working" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (!hal.Backend.graphsAvailable()) return error.SkipZigTest;
    gpu.graphs_on = true;
    const k = try gpu.func("k_add");
    const y = try gpu.allocF32(4);
    defer gpu.freeDev(y);
    const x = try gpu.allocF32(4);
    defer gpu.freeDev(x);
    try gpu.put(x, &.{ 1, 2, 3, 4 });
    var py = y;
    var px = x;
    var n: u32 = 4;
    var params = [_]?*anyopaque{ &py, &px, &n };
    // a step that fails mid-capture: the next step starts clean
    gpu.stepBegin();
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    try testing.expect(gpu.mode == .capturing);
    gpu.stepBegin();
    try testing.expect(gpu.mode == .direct);
    // record segment 0 (y = x), then fail while buffering its replay
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    try gpu.segEnd();
    gpu.stepBegin();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const gpa = gpu.gpa;
    gpu.gpa = failing.allocator();
    const r = gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    gpu.gpa = gpa;
    try testing.expectError(error.OutOfMemory, r);
    try testing.expect(gpu.mode == .direct and gpu.pend.items.len == 0);
    // and the next step replays it (y = 2x)
    gpu.stepBegin();
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    var got: [4]f32 = undefined;
    try gpu.get(&got, y);
    try testing.expectEqual(@as(u64, 1), gpu.replays);
    try testing.expectEqualSlices(f32, &.{ 2, 4, 6, 8 }, &got);
}

test "a dropped matrix is forgotten: a new one at its address goes up afresh" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const a = testing.allocator;
    const raw = try a.alloc(u16, 64 * 64);
    defer a.free(raw);
    @memset(raw, 0x3f80); // 1.0
    const m: Mat = .{ .enc = .bf16, .rows = 64, .cols = 64, .data = std.mem.sliceAsBytes(raw) };
    try gpu.upload(m);
    try testing.expect(gpu.find(m) != null);
    gpu.drop(m);
    try testing.expect(gpu.find(m) == null);
    // the same bytes with other values, as a later allocation at that address would be
    @memset(raw, 0x4000); // 2.0
    try gpu.upload(m);
    var x: [64]f32 = @splat(1);
    var y: [64]f32 = undefined;
    try testing.expect(gpu.matvec(m, &x, &y));
    try testing.expectEqual(@as(f32, 128), y[0]);
}

test "Vulkan graph replay after its buffer is freed does not run" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (!hal.vulkan() or !hal.Backend.graphsAvailable()) return error.SkipZigTest;
    gpu.graphs_on = true;
    defer gpu.graphs_on = false;
    const k = try gpu.func("k_add");
    const x = try gpu.allocF32(4);
    defer gpu.freeDev(x);
    try gpu.put(x, &.{ 1, 2, 3, 4 });
    const y = try gpu.allocF32(4);
    var py = y;
    var px = x;
    var n: u32 = 4;
    var params = [_]?*anyopaque{ &py, &px, &n };
    gpu.stepBegin();
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    try gpu.segEnd(); // segment 0 captured: y += x
    var got: [4]f32 = undefined;
    try gpu.get(&got, y);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4 }, &got);
    // A buffer free drops every recorded graph (its address may be recycled), so
    // the next step re-records instead of replaying. Never relaunch with a freed
    // pointer: even the fresh capture would fault the device (observed: the
    // wait after it timed out x3 and the device was lost for the next test).
    const z = try gpu.allocF32(4);
    gpu.freeDev(z); // unrelated free: still drops the graph that baked y's address
    gpu.stepBegin();
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    try gpu.segEnd();
    try std.testing.expect(gpu.replays == 0);
    try gpu.get(&got, y);
    try std.testing.expectEqualSlices(f32, &.{ 2, 4, 6, 8 }, &got); // re-recorded, ran on y
    gpu.freeDev(y); // the segment referencing a freed buffer is gone, not replayable
    try std.testing.expect(gpu.segs.items.len == 0);
}

test "an injected fault retires only its own Gpu: a fresh Gpu still grows" {
    // Regression: gpuRecover's fail(GpuSyncFailed) on an injected fault
    // latched the process-wide ctx_dead; a late worker re-latched it after
    // the fault test's resetForTest, and every later test's grows failed
    // GpuDead while memInfo reported gigabytes free (the five attention
    // tests). An injected fault must not kill the context for anyone else.
    defer hal.resetForTest();
    {
        const gpu1 = try gpuOrSkip();
        defer gpu1.deinit();
        hal.fail_ops = 1;
        hal.Backend.syncStream(gpu1.stream) catch |e| try testing.expectEqual(error.GpuSyncFailed, e);
        gpu1.fail(error.GpuSyncFailed);
        gpu1.fail(error.GpuSyncFailed); // a second report must not latch either
        try testing.expect(gpu1.failed);
        try testing.expect(!hal.ctxDead());
    }
    const gpu2 = try gpuOrSkip();
    defer gpu2.deinit();
    const p = try gpu2.allocF32(1024); // a grow on the fresh Gpu
    defer gpu2.freeDev(p);
    try testing.expect(!gpu2.failed);
}

test "a refused scratch grow is logged once and keeps the old scratch working" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    // one resident matrix; matvecs drive reserve() through runMany
    const rows: usize = 64;
    const cols: usize = 64;
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.upload(m);
    defer gpu.drop(m);
    const x = try a.alloc(f32, cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const want = try a.alloc(f32, rows);
    const got = try a.alloc(f32, rows);
    mat.matvec(m, x, want);
    try testing.expect(gpu.matvec(m, x, got));
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
    try testing.expect(gpu.cap > 0);
    // Refuse the next grow: a bigger x (cols 128) needs reserve beyond cap. The
    // old cap-sized scratch must survive (alloc-before-free) and the failure be
    // logged once per site; the CPU path then still serves via matvecs=false.
    const m2raw = try a.alloc(u16, rows * 128);
    for (m2raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const m2: Mat = .{ .enc = .bf16, .rows = rows, .cols = 128, .data = std.mem.sliceAsBytes(m2raw) };
    try gpu.upload(m2);
    defer gpu.drop(m2);
    const x2 = try a.alloc(f32, 128);
    for (x2) |*v| v.* = rnd.floatNorm(f32);
    const got2 = try a.alloc(f32, rows);
    const before = hal.growFails("gpu.reserve").n;
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = 256; // refuse the 512-byte grow (the old 256-byte scratch fits)
    const ok = gpu.matvec(m2, x2, got2);
    hal.refuse_above = saved;
    try testing.expect(!ok); // fell back for this matrix
    try testing.expect(hal.growFails("gpu.reserve").n > before); // logged
    try testing.expectEqual(@as(usize, 128), hal.growFails("gpu.reserve").last_bytes / 4);
    // old scratch intact: a refused grow kept dx/dy/cap (alloc-before-free);
    // the host path serves this call only: no room is not a broken GPU (the tests below).
    try testing.expect(gpu.dx != 0 and gpu.dy != 0 and gpu.cap >= 64);
    @memset(got, 0);
    mat.matvec(m, x, got);
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
}

test "a transient VRAM refusal ends no GPU use: the next matvec runs on the GPU" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    const rows: usize = 64;
    const cols: usize = 64;
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.upload(m);
    defer gpu.drop(m);
    const x = try a.alloc(f32, cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const want = try a.alloc(f32, rows);
    const got = try a.alloc(f32, rows);
    try testing.expect(gpu.matvec(m, x, got));
    // refuse a bigger scratch once (cols 128: reserve needs 512 B > 256 B cap)
    const m2raw = try a.alloc(u16, rows * 128);
    for (m2raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const m2: Mat = .{ .enc = .bf16, .rows = rows, .cols = 128, .data = std.mem.sliceAsBytes(m2raw) };
    try gpu.upload(m2);
    defer gpu.drop(m2);
    const x2 = try a.alloc(f32, 128);
    for (x2) |*v| v.* = rnd.floatNorm(f32);
    const got2 = try a.alloc(f32, rows);
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = 256;
    try testing.expect(!gpu.matvec(m2, x2, got2)); // this call falls back to the CPU
    hal.refuse_above = saved;
    // the refusal was transient (a 512 B ask, GB free): GPU use must continue
    try testing.expect(!gpu.failed);
    try testing.expect(!hal.ctxDead());
    try testing.expect(gpu.matvec(m, x, got));
    mat.matvec(m, x, want);
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
}

test "a card that stays full: asked for more now and then, small multiplies go on, and all of it once there is room" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    const rows: usize = 64;
    var ms: [2]Mat = undefined; // 64 columns fit the scratch that is there, 128 need more
    for (&ms, [_]usize{ 64, 128 }) |*m, cols| {
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
        m.* = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.upload(m.*);
    }
    defer for (ms) |m| gpu.drop(m);
    const x = try a.alloc(f32, 128);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const got = try a.alloc(f32, rows);
    const want = try a.alloc(f32, rows);
    try testing.expect(gpu.matvec(ms[0], x[0..64], got));
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = 256;
    const before = hal.growFails("gpu.reserve").n;
    for (0..64) |_| {
        gpu.scr_until = if (gpu.scr_wait > 0) std.math.maxInt(u64) else 0; // (no time passes)
        try testing.expect(!gpu.matvec(ms[1], x, got)); // the CPU's
        try testing.expect(gpu.matvec(ms[0], x[0..64], got)); // still ours
    }
    try testing.expectEqual(before + 1, hal.growFails("gpu.reserve").n);
    // each refusal waits twice as long as the one before, up to a limit
    var last: u64 = gpu.scr_wait;
    for (0..12) |_| {
        gpu.scr_until = 0;
        try testing.expect(!gpu.matvec(ms[1], x, got));
        try testing.expect(gpu.scr_wait >= last and gpu.scr_wait <= 5 * std.time.ns_per_s);
        last = gpu.scr_wait;
    }
    try testing.expect(last == 5 * std.time.ns_per_s and !gpu.failed and !hal.ctxDead());
    // the game ends
    hal.refuse_above = saved;
    gpu.scr_until = 0;
    try testing.expect(gpu.matvec(ms[1], x, got) and gpu.scr_wait == 0);
    mat.matvec(ms[1], x, want);
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
}
