//! Two chains of work side by side on the card.
const std = @import("std");
pub const Gpu = @import("gpu.zig").Gpu;
const hal = @import("hal.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
const gpuOrSkip = gpu_test.gpuOrSkip;

/// y += x on the GPU, n floats (k_add): the chain a fork test splits.
fn addLaunch(gpu: *Gpu, y: hal.DevPtr, x: hal.DevPtr, n: u32) !void {
    var py = y;
    var px = x;
    var nn = n;
    var p = [_]?*anyopaque{ &py, &px, &nn };
    try gpu.launch(try gpu.func("k_add"), .{ (n + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// a += x; b += x; a += b, with b's chain on side stream 0 when forked.
fn forkChain(gpu: *Gpu, a: hal.DevPtr, b: hal.DevPtr, x: hal.DevPtr, n: u32, forked: bool) !void {
    gpu.stepBegin();
    try addLaunch(gpu, a, x, n);
    if (forked) {
        try gpu.fork(0);
        try addLaunch(gpu, b, x, n);
        gpu.unfork();
        try gpu.join();
    } else try addLaunch(gpu, b, x, n);
    try addLaunch(gpu, a, b, n);
    try gpu.segEnd();
}

test "fork: a side chain joins the base bit for bit, then replays" {
    if (hal.api != .cuda or hal.hip) return error.SkipZigTest; // counts CUDA graph replays
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (!hal.Backend.graphsAvailable()) return error.SkipZigTest;
    gpu.graphs_on = true;
    gpu.fork_on = true;
    var prng = std.Random.DefaultPrng.init(0xf04c);
    const rnd = prng.random();
    const n = 4;
    var xh: [n]f32 = undefined;
    for (&xh) |*v| v.* = rnd.floatNorm(f32);
    const x = try gpu.allocF32(n);
    defer gpu.freeDev(x);
    const a = try gpu.allocF32(n);
    defer gpu.freeDev(a);
    const b = try gpu.allocF32(n);
    defer gpu.freeDev(b);
    try gpu.put(x, &xh);
    const nu: u32 = n;
    var got: [n]f32 = undefined;
    const zero: [n]f32 = @splat(0);

    // serial order: a += x; b += x; a += b
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, false);
    try gpu.get(&got, a);
    var want: [n]f32 = undefined;
    for (&want, xh) |*w, v| w.* = v + v;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 0), gpu.replays);
    try testing.expectEqual(@as(u64, 0), gpu.rerecords);
    // the same serial step replays
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, false);
    try gpu.get(&got, a);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 1), gpu.replays);
    try testing.expectEqual(@as(u64, 0), gpu.rerecords);

    // the same chain with b on a side stream: a different fork structure re-records
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, true);
    try gpu.get(&got, a);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 1), gpu.replays);
    try testing.expectEqual(@as(u64, 1), gpu.rerecords);
    // the re-record dropped the graph: one step records it again ...
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, true);
    try gpu.get(&got, a);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 1), gpu.replays);
    try testing.expectEqual(@as(u64, 1), gpu.rerecords);
    // ... and the next replays it
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, true);
    try gpu.get(&got, a);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 2), gpu.replays);
    try testing.expectEqual(@as(u64, 1), gpu.rerecords);

    // the fork switched off: the serial structure differs, so it re-records
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    try forkChain(gpu, a, b, x, nu, false);
    try gpu.get(&got, a);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 2), gpu.replays);
    try testing.expectEqual(@as(u64, 2), gpu.rerecords);
}

test "fork: segEnd and get with an open fork still return complete data" {
    if (hal.api != .cuda or hal.hip) return error.SkipZigTest; // the fork is CUDA's (devstep): Vulkan's side stream races its join
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.fork_on = true;
    var prng = std.Random.DefaultPrng.init(0xf04d);
    const rnd = prng.random();
    const n = 4;
    var xh: [n]f32 = undefined;
    for (&xh) |*v| v.* = rnd.floatNorm(f32);
    const x = try gpu.allocF32(n);
    defer gpu.freeDev(x);
    const y = try gpu.allocF32(n);
    defer gpu.freeDev(y);
    const z = try gpu.allocF32(n);
    defer gpu.freeDev(z);
    try gpu.put(x, &xh);
    const nu: u32 = n;
    var got: [n]f32 = undefined;

    for ([_]bool{ false, true }) |graphs| {
        gpu.graphs_on = graphs and hal.Backend.graphsAvailable();
        const zero: [n]f32 = @splat(0);
        try gpu.put(z, &zero);
        gpu.stepBegin();
        try addLaunch(gpu, y, x, nu);
        try gpu.fork(0);
        try addLaunch(gpu, z, x, nu); // no join yet
        try gpu.segEnd(); // joins the side first
        try gpu.get(&got, z);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&xh), std.mem.asBytes(&got));

        try gpu.put(z, &zero);
        gpu.stepBegin();
        try addLaunch(gpu, y, x, nu);
        try gpu.fork(0);
        try addLaunch(gpu, z, x, nu); // no join yet
        try gpu.get(&got, z); // joins, ends the segment, downloads
        try testing.expectEqualSlices(u8, std.mem.asBytes(&xh), std.mem.asBytes(&got));
    }
}

test "fork: two side streams are independent" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.fork_on = true;
    const n = 4;
    const x = try gpu.allocF32(n);
    defer gpu.freeDev(x);
    const y = try gpu.allocF32(n);
    defer gpu.freeDev(y);
    const z = try gpu.allocF32(n);
    defer gpu.freeDev(z);
    try gpu.put(x, &.{ 1, 2, 3, 4 });
    const nu: u32 = n;
    gpu.stepBegin();
    try addLaunch(gpu, y, x, nu); // a base launch first: fork is inside a segment
    try gpu.fork(0);
    try gpu.spinNs(500 * std.time.ns_per_ms);
    gpu.unfork();
    try gpu.fork(1);
    try addLaunch(gpu, z, x, nu);
    const ev = hal.Backend.createEvent() orelse return error.SkipZigTest;
    defer hal.Backend.destroyEvent(ev);
    try hal.Backend.recordEvent(ev, gpu.side[1].?);
    gpu.unfork();
    const t0 = Gpu.now();
    try hal.Backend.syncEvent(ev);
    const took = Gpu.now() - t0;
    // the base does not wait for side 0's spin either
    try addLaunch(gpu, y, x, nu);
    const bev = hal.Backend.createEvent() orelse return error.SkipZigTest;
    defer hal.Backend.destroyEvent(bev);
    try hal.Backend.recordEvent(bev, gpu.stream);
    const t1 = Gpu.now();
    try hal.Backend.syncEvent(bev);
    const took_base = Gpu.now() - t1;
    try gpu.join(); // waits for the spin too
    try testing.expect(took < 250 * std.time.ns_per_ms);
    try testing.expect(took_base < 250 * std.time.ns_per_ms);
}

test "fork: direct launches with graphs on order the streams" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.fork_on = true;
    gpu.graphs_on = hal.Backend.graphsAvailable();
    var prng = std.Random.DefaultPrng.init(0xf04e);
    const rnd = prng.random();
    const n = 4;
    var xh: [n]f32 = undefined;
    for (&xh) |*v| v.* = rnd.floatNorm(f32);
    const x = try gpu.allocF32(n);
    defer gpu.freeDev(x);
    const a = try gpu.allocF32(n);
    defer gpu.freeDev(a);
    const b = try gpu.allocF32(n);
    defer gpu.freeDev(b);
    try gpu.put(x, &xh);
    const nu: u32 = n;
    var got: [n]f32 = undefined;
    const zero: [n]f32 = @splat(0);

    try testing.expectError(error.ForkStream, gpu.fork(2)); // only two sides exist

    // A fork opened before the segment's first launch: the rest of the segment stays
    // direct, so no graph is recorded from its middle (ZINC_GPU_PROF=1 runs like this).
    try gpu.put(a, &zero);
    try gpu.put(b, &zero);
    gpu.stepBegin();
    try gpu.fork(0);
    try addLaunch(gpu, b, x, nu);
    gpu.unfork();
    try addLaunch(gpu, a, x, nu);
    try gpu.join();
    try addLaunch(gpu, a, b, nu);
    try gpu.segEnd();
    try gpu.get(&got, a);
    var want: [n]f32 = undefined;
    for (&want, xh) |*w, v| w.* = v + v;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
    try testing.expectEqual(@as(u64, 0), gpu.replays); // nothing was recorded
    try testing.expectEqual(@as(u64, 0), gpu.rerecords);
}
