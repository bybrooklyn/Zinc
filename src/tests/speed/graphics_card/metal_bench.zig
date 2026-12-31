//! `zn metal-check --bench`: the decode expert phase on random experts in the real shapes
//! (gate_up BP3 1024x2048, down Q4 2048x512, 8 of 64 a layer, 4 layers: past the caches),
//! on the Apple GPU (over the host block wrapped in place: the matrices alone, and all of
//! xwrap.zig's launches) and on the CPU (bpx.experts on the same bytes). Then what a wait for the
//! GPU costs, which the CPU's experts pay once a layer (xshared.zig).
const std = @import("std");
const hal = @import("../../../engine/hardware/hal.zig");
const B = hal.Backend;
const bpx = @import("../../../engine/experts/loading/bpx.zig");
const Pool = @import("../../../engine/hardware/cpu/pool.zig").Pool;
const os = @import("../../../operating_systems/os.zig");
const groups = @import("../../../engine/experts/loading/mac/xwrap.zig").groups;

const H = 2048;
const I = 512;
const E = 64;
const L = 4;
const K = 8;
const steps = 200; // layers a timing
const gu_b = 2 * I / 8 * (H / 128) * 384; // one expert's gate_up tiles
const dn_b = H / 8 * (I / 128) * 512;
const gu_s = 2 * I * (H / 128); // its scales (u16)
const dn_s = H * (I / 128);

fn up(comptime T: type, v: []const T) !hal.DevPtr {
    const d = try B.alloc(@max(16, v.len * @sizeOf(T)));
    try B.upload(d, std.mem.sliceAsBytes(v), null);
    return d;
}

fn launch(f: hal.Func, grid: [3]u32, block: u32, args: anytype) !void {
    var vals: [args.len]u64 = @splat(0);
    var ptrs: [args.len]?*anyopaque = undefined;
    inline for (0..args.len) |i| {
        const v = args[i];
        @memcpy(std.mem.asBytes(&vals[i])[0..@sizeOf(@TypeOf(v))], std.mem.asBytes(&v));
        ptrs[i] = &vals[i];
    }
    try B.launch(f, grid, .{ block, 1, 1 }, 0, null, &ptrs);
}

const Run = struct {
    mx: hal.Func,
    route: hal.Func,
    quant: hal.Func,
    act: hal.Func,
    sum: hal.Func,
    host: []u8,
    sc: hal.DevPtr,
    aq: hal.DevPtr, // activations made before (the matrices alone)
    as: hal.DevPtr,
    sel: hal.DevPtr, // [steps][1 + K]
    gu: hal.DevPtr,
    yk: hal.DevPtr,
    x: hal.DevPtr,
    logits: hal.DevPtr,
    table: hal.DevPtr,
    w: hal.DevPtr,
    y: hal.DevPtr,
    aq2: hal.DevPtr,
    as2: hal.DevPtr,

    /// Step s's layer: gate_up (one input) and down (each its own); all: the launches between too.
    fn layer(r: *const Run, s: usize, all: bool) !void {
        const l = s % L;
        const base: hal.DevPtr = @intFromPtr(r.host.ptr + l * (E * (gu_b + dn_b)));
        const sbase = r.sc + l * E * (gu_s + dn_s) * 2;
        const t = r.sel + s * (1 + K) * 4;
        const Hu: u32 = H;
        const Iu: u32 = I;
        if (all) {
            try launch(r.route, .{ 1, 1, 1 }, 32, .{ r.logits, @as(u32, E), @as(u32, K), @as(u32, 1), r.table, r.w });
            try launch(r.quant, .{ (H / 64 + 7) / 8, 1, 1 }, 256, .{ r.x, r.aq, r.as, Hu });
        }
        try launch(r.mx, .{ groups(2 * I, H), K, 1 }, 256, .{ base, sbase, @as(u64, gu_b), @as(u64, gu_s * 2), t + 4, t, r.aq, r.as, @as(u64, 0), r.gu, 2 * Iu, Hu, @as(u32, 3) });
        if (all) try launch(r.act, .{ (I / 64 + 7) / 8, K, 1 }, 256, .{ r.gu, t, r.aq2, r.as2, Iu });
        try launch(r.mx, .{ groups(H, I), K, 1 }, 256, .{ base + E * gu_b, sbase + E * gu_s * 2, @as(u64, dn_b), @as(u64, dn_s * 2), t + 4, t, if (all) r.aq2 else r.aq, if (all) r.as2 else r.as, @as(u64, I), r.yk, Hu, Iu, @as(u32, 4) });
        const none: hal.DevPtr = 0;
        if (all) try launch(r.sum, .{ (H + 255) / 256, 1, 1 }, 256, .{ r.yk, none, none, r.w, t, r.y, Hu });
    }
};

/// What a small launch costs in a queue (a step makes about 900), and one sent and waited for, both
/// ways the HAL can wait.
fn waits(r: *const Run, out: *std.Io.Writer) !void {
    const n = 200;
    const e = B.createEvent() orelse return error.NoEvent;
    defer B.destroyEvent(e);
    var us: [2]f64 = undefined;
    for (&us, 0..) |*u, how| {
        const t0 = os.monoNs();
        for (0..n) |_| {
            try launch(r.quant, .{ (H / 64 + 7) / 8, 1, 1 }, 256, .{ r.x, r.aq, r.as, @as(u32, H) });
            if (how == 0) try B.syncStream(null) else {
                try B.recordEvent(e, null);
                try B.syncEvent(e);
            }
        }
        u.* = @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e3 / n;
        try B.syncStream(null);
    }
    const t1 = os.monoNs();
    for (0..10 * n) |_| try launch(r.quant, .{ (H / 64 + 7) / 8, 1, 1 }, 256, .{ r.x, r.aq, r.as, @as(u32, H) });
    const sent = os.monoNs();
    try B.syncStream(null);
    const each = 10 * n * 1e3;
    try out.print("  a small launch in a queue: {d:.1} us, of them {d:.1} us to encode it on the CPU\n", .{ @as(f64, @floatFromInt(os.monoNs() - t1)) / each, @as(f64, @floatFromInt(sent - t1)) / each });
    try out.print("  a launch and the wait for it: {d:.0} us asleep, {d:.0} us polled (a token of CPU experts waits 40 times)\n", .{ us[0], us[1] });
}

pub fn run(io: std.Io, a: std.mem.Allocator, mod: hal.Module, out: *std.Io.Writer) !void {
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    // a layer: E gate_up experts back to back, then E down experts
    const lb = E * (gu_b + dn_b);
    const host = try a.alignedAlloc(u8, .fromByteUnits(16384), std.mem.alignForward(usize, L * lb + 64, 16384));
    rnd.bytes(host);
    const sc = try a.alloc(u16, L * E * (gu_s + dn_s));
    @memset(sc, @bitCast(@as(f16, 0.01)));
    if (!B.hostRegister(host)) return error.HostRegisterFailed;
    defer B.hostUnregister(host);
    const dsc = try up(u16, sc);

    const x = try a.alloc(f32, K * H);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const aq = try a.alloc(i8, K * H);
    const sum = try a.alloc(i32, K * H / 64);
    const as = try a.alloc(f32, K * H / 64);
    for (0..K) |k| bpx.quantAct(x[k * H ..][0..H], aq[k * H ..][0..H], sum[k * H / 64 ..][0 .. H / 64], as[k * H / 64 ..][0 .. H / 64]);
    const daq = try up(i8, aq);
    const das = try up(f32, as);
    const dgu = try B.alloc(K * 2 * I * 4);
    const dy = try B.alloc(K * H * 4);

    // each layer's 8 experts, distinct, for every step: [8 | experts]
    const sel = try a.alloc(u32, steps * (1 + K));
    for (0..steps) |s| {
        var used: [E]bool = @splat(false);
        sel[s * (1 + K)] = K;
        for (sel[s * (1 + K) + 1 ..][0..K]) |*e| {
            var v = rnd.uintLessThan(u32, E);
            while (used[v]) v = rnd.uintLessThan(u32, E);
            used[v] = true;
            e.* = v;
        }
    }
    const logits = try a.alloc(f32, E);
    for (logits) |*v| v.* = rnd.floatNorm(f32);
    const r: Run = .{
        .mx = try B.getFunc(mod, "k_mx_sel"),
        .route = try B.getFunc(mod, "k_route"),
        .quant = try B.getFunc(mod, "k_xe_quant"),
        .act = try B.getFunc(mod, "k_xe_act"),
        .sum = try B.getFunc(mod, "k_xe_sum"),
        .host = host,
        .sc = dsc,
        .aq = daq,
        .as = das,
        .sel = try up(u32, sel),
        .gu = dgu,
        .yk = dy,
        .x = try up(f32, x),
        .logits = try up(f32, logits),
        .table = try B.alloc((1 + K) * 4),
        .w = try up(f32, &@as([K]f32, @splat(1.0 / @as(f32, K)))),
        .y = try B.alloc(H * 4),
        .aq2 = try B.alloc(K * I),
        .as2 = try B.alloc(K * I / 16),
    };
    const layer_mb = @as(f64, @floatFromInt(K * (gu_b + dn_b + 2 * (gu_s + dn_s)))) / 1e6;
    try out.print("decode expert phase, {d} random experts a layer ({d:.1} MB), {d} MB of experts; best of 5\n", .{ K, layer_mb, L * lb >> 20 });

    for (0..4) |s| try r.layer(s, true); // warm: pipelines and page tables
    try B.syncStream(null);
    for ([_][]const u8{ "matrices only, queued", "matrices only, a sync each layer", "route to sum, queued" }, 0..) |what, mode| {
        var us: f64 = 1e30;
        for (0..5) |_| {
            const t0 = os.monoNs();
            for (0..steps) |s| {
                try r.layer(s, mode == 2);
                if (mode == 1) try B.syncStream(null);
            }
            try B.syncStream(null);
            us = @min(us, @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e3 / steps);
        }
        try out.print("  GPU, {s: <33}: {d:>7.1} us a layer ({d:>5.1} GB/s; x40 = {d:.1} ms a token)\n", .{ what, us, layer_mb * 1e3 / us, us * 40 / 1e3 });
    }
    try waits(&r, out);
    try out.flush();

    // the CPU on the same bytes
    const gus = try a.alloc(bpx.XMat, L * E);
    const dns = try a.alloc(bpx.XMat, L * E);
    for (0..L) |l| for (0..E) |e| {
        const base = host.ptr + l * lb;
        const s = sc.ptr + l * E * (gu_s + dn_s);
        gus[l * E + e] = .init(.bp3, 2 * I, H, base + e * gu_b, s + e * gu_s);
        dns[l * E + e] = .init(.q4, H, I, base + E * gu_b + e * dn_b, s + E * gu_s + e * dn_s);
    };
    const gu = try a.alloc(f32, K * 2 * I);
    const y = try a.alloc(f32, K * H);
    for ([_]usize{ os.defaultThreads(), std.Thread.getCpuCount() catch 4 }) |threads| {
        const pool = try Pool.create(a, io, threads);
        defer pool.destroy();
        var cbest: f64 = 1e30;
        for (0..5) |_| {
            const t0 = os.monoNs();
            for (0..steps) |s| {
                const l = s % L;
                const layer: bpx.Layer = .{ .gu = gus[l * E ..][0..E], .dn = dns[l * E ..][0..E] };
                bpx.experts(pool, layer, sel[s * (1 + K) + 1 ..][0..K], aq[0..H], sum[0 .. H / 64], as[0 .. H / 64], I, H, 2, gu, y);
            }
            cbest = @min(cbest, @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e3 / steps);
        }
        try out.print("  CPU {s} {d: >2} threads   : {d:>7.1} us a layer ({d:>5.1} GB/s; x40 = {d:.1} ms a token)\n", .{ @tagName(@import("../../../engine/hardware/cpu/kern.zig").active().isa), threads, cbest, layer_mb * 1e3 / cbest, cbest * 40 / 1e3 });
        try out.flush();
    }
}
