//! The choice of the fastest kernels for a card.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const ktune = @import("nvidia/ktune.zig");
const descr = @import("../models/qwen4/descr.zig");
const gpu_zig = @import("gpu.zig");
const hal = @import("hal.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
pub const Mat = gpu_test.Mat;
const gpuOrSkip = gpu_test.gpuOrSkip;
const setenv = gpu_test.setenv;
const unsetenv = gpu_test.unsetenv;

test "ktune: deinit after tuning with no cache file (cold HOME) is clean" {
    // `zn tune` on a fresh machine: ktLoad finds no file, kt_arena stays
    // uninitialised, and deinit must not tear it down (rc 134 in the field).
    if (hal.vulkan() or hal.metal or hal.hip) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ testing.TmpDir.parent_dir_path, tmp.sub_path });
    var home0: [std.Io.Dir.max_path_bytes]u8 = undefined;
    @memcpy(home0[0..home.len], home);
    home0[home.len] = 0;
    const prev = libc.getenv("HOME");
    const prev_dup: ?[]u8 = if (prev) |p| blk: {
        const src = std.mem.span(p);
        const s = try testing.allocator.alloc(u8, src.len + 1);
        @memcpy(s[0..src.len], src);
        s[src.len] = 0;
        break :blk s;
    } else null;
    defer if (prev_dup) |p| testing.allocator.free(p);
    defer {
        if (prev_dup) |p| _ = setenv("HOME", p.ptr[0 .. p.len - 1 :0], 1) else _ = unsetenv("HOME");
    }
    _ = setenv("HOME", home0[0..home.len :0], 1);
    _ = unsetenv("ZINC_TUNE");
    const gpu = try gpuOrSkip();
    gpu.act8 = true;
    const mem = @import("../memory_planner/mem.zig");
    const un0 = mem.vram.getPtrConst(.untagged).taken.load(.monotonic);
    const sc0 = mem.vram.getPtrConst(.scratch).taken.load(.monotonic);
    _ = try gpu.ktTuneAll(&descr.qwen4_35b_a3b);
    try testing.expect(gpu.kt_file.entries.len > 0);
    // the ledger: the trials' buffers are scratch, none untagged
    try testing.expectEqual(un0, mem.vram.getPtrConst(.untagged).taken.load(.monotonic));
    try testing.expect(mem.vram.getPtrConst(.scratch).taken.load(.monotonic) > sc0);
    gpu.deinit(); // (the crash site: kt_arena was never initialised)
}

test "ktune: the tuner picks among real variants; picks match the reference bit for bit" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.vulkan() or hal.metal or hal.hip) return error.SkipZigTest;
    gpu.act8 = true;
    gpu.spec.model = &descr.qwen4_35b_a3b;
    defer gpu.dropSlots();
    const picked = try gpu.ktTuneAll(&descr.qwen4_35b_a3b);
    try testing.expect(gpu.kt_file.entries.len > 0); // it timed and recorded picks
    _ = picked;
    // every picked shape still computes bit for bit what the generic kernel gives
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x177);
    const rnd = prng.random();
    for (gpu.kt_file.entries) |e| {
        if (!std.mem.eql(u8, e.kind, "mv")) continue;
        const rows: usize = e.rows;
        const cols: usize = e.cols;
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.1);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        defer gpu.drop(m);
        const xh = try a.alloc(f32, cols);
        for (xh) |*v| v.* = rnd.floatNorm(f32);
        const dx = try gpu.allocF32(cols);
        defer gpu.freeDev(dx);
        const dy = try gpu.allocF32(rows);
        defer gpu.freeDev(dy);
        try gpu.put(dx, xh);
        try gpu.quantX(dx, cols);
        const want = try a.alloc(f32, rows);
        const got = try a.alloc(f32, rows);
        gpu.spec.off = true;
        try gpu.mvDev(m, dx, dy);
        try gpu.get(want, dy);
        gpu.spec.off = false;
        gpu.spec.tuned.clearRetainingCapacity();
        gpu.spec.max_rw = 4; // the cached pick must win over the heuristic cap
        try gpu.mvDev(m, dx, dy);
        try gpu.get(got, dy);
        for (want, got) |w, g| try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
    }
    try testing.expect(!gpu.failed);
}

test "mvDev without an int8 slot under a tuned RW pick computes the generic result" {
    // Regression (bench round/step rounds fault): mvHit's tuned-RW branch launched the
    // 5-param mvs_q8q8 kernel with 4 float-x params when no xslot existed. Drop the
    // slots and force a pick: must either take the generic path or a correct launch.
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.vulkan() or hal.metal or hal.hip) return error.SkipZigTest;
    gpu.act8 = true;
    gpu.spec.model = &descr.qwen4_35b_a3b;
    gpu.dropSlots();
    gpu.ktEnable();
    gpu.kt_done.clearRetainingCapacity();
    // Seed the cache with an RW=2 pick for this shape (the tuner may or may not pick
    // it live; the bug is in the branch that consumes it, not the tuner's taste).
    const seeded = try testing.allocator.alloc(ktune.Entry, gpu.kt_file.entries.len + 1);
    defer testing.allocator.free(seeded);
    @memcpy(seeded[0 .. seeded.len - 1], gpu.kt_file.entries);
    seeded[seeded.len - 1] = .{ .kind = "mv", .fmt = "q8q8", .rows = 12352, .cols = 2048, .choice = 2, .ns_per = 1 };
    const keep_entries = gpu.kt_file.entries;
    gpu.kt_file.entries = seeded;
    defer gpu.kt_file.entries = keep_entries;
    const rows: usize = 12352;
    const cols: usize = 2048;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.1);
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.uploadQ8(m);
    defer gpu.drop(m);
    const xh = try a.alloc(f32, cols);
    for (xh) |*v| v.* = rnd.floatNorm(f32);
    const dx = try gpu.allocF32(cols);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(rows);
    defer gpu.freeDev(dy);
    try gpu.put(dx, xh);
    // reference: generic kernels (spec and tune off), no slot
    gpu.spec.off = true;
    gpu.kt_off = true;
    gpu.dropSlots();
    try gpu.mvDev(m, dx, dy);
    const want = try a.alloc(f32, rows);
    try gpu.get(want, dy);
    // tuned pick live, still no slot. With no xslot, mvHit must take the generic
    // float-x kernel; the tune cache above holds an RW=2 pick for this shape.
    gpu.spec.off = false;
    gpu.kt_off = false;
    gpu.spec.max_rw = 4;
    gpu.graphs_on = hal.Backend.graphsAvailable(); // as devstep runs: the mis-launch faults in a capture
    defer gpu.segAbort();
    defer gpu.graphs_on = false;
    gpu.dropSlots();
    gpu.dropSlots();
    gpu.stepBegin();
    try gpu.mvDev(m, dx, dy);
    try gpu.segEnd();
    try gpu.mvDev(m, dx, dy); // a second segment, replayed: the recorded launch runs again
    try gpu.segEnd();
    const got = try a.alloc(f32, rows);
    try gpu.get(got, dy);
    for (want, got) |w, g| try testing.expectEqual(@as(u32, @bitCast(w)), @as(u32, @bitCast(g)));
    try testing.expect(!gpu.failed);
}

test "hal.DevInfo peak bandwidth is memory clock x bus width, double data rate" {
    // 3070 Ti: 9501 MHz effective x 256 bit = 608 GB/s (GDDR6 is double data rate:
    // the reported clock is the effective rate, so peak = clock_khz * bus_bits / 8e6).
    var info: hal.DevInfo = std.mem.zeroes(hal.DevInfo);
    info.mem_clock_khz = 9_501_000;
    info.mem_bus_bits = 256;
    try testing.expectEqual(@as(f64, 608.064), info.peakGbs().?);
    info.mem_clock_khz = 0;
    try testing.expect(info.peakGbs() == null);
    info.mem_clock_khz = 9_501_000;
    info.mem_bus_bits = 0;
    try testing.expect(info.peakGbs() == null);
}

test "autotune inside an open graph segment does not sync the capturing stream" {
    // A first-use shape's tune syncs the stream; inside a capture that invalidates it
    // (900/901) and the whole step fails. Tuning must defer: no sync, no pick.
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.vulkan() or hal.metal or hal.hip) return error.SkipZigTest;
    gpu.act8 = true;
    gpu.spec.model = &descr.qwen4_35b_a3b;
    gpu.ktEnable();
    gpu.kt_done.clearRetainingCapacity();
    if (!hal.Backend.graphsAvailable()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x177);
    const rnd = prng.random();
    // a shape with no cached pick on this machine (any cached pick returns early)
    const rows: usize = 4096;
    const cols: usize = 2048;
    const keep_entries = gpu.kt_file.entries;
    gpu.kt_file.entries = &.{};
    defer gpu.kt_file.entries = keep_entries;
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.1);
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.uploadQ8(m);
    defer gpu.drop(m);
    const hit = gpu_zig.Gpu.Hit{ .dev = gpu.find(m).?, .q8 = true, .gl = 6 };
    gpu.graphs_on = true;
    defer gpu.graphs_on = false;
    defer gpu.segAbort();
    gpu.stepBegin();
    const k = try gpu.func("k_add");
    const y = try gpu.allocF32(4);
    defer gpu.freeDev(y);
    var py = y;
    var px = y;
    var n: u32 = 4;
    var params = [_]?*anyopaque{ &py, &px, &n };
    try gpu.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    try testing.expectEqual(@as(@TypeOf(gpu.mode), .capturing), gpu.mode);
    // inside the capture: the pick must come back empty without touching the stream
    try testing.expect(gpu.ktMvPick(hit, .bf16, rows, cols, y) == null);
    try testing.expectEqual(@as(@TypeOf(gpu.mode), .capturing), gpu.mode);
    try gpu.segEnd();
    try testing.expect(!gpu.failed);
}
