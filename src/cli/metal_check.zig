//! `zn metal-check`: each MSL kernel on the Apple GPU against a CPU reference, PASS/FAIL a
//! line (docs/32's on-device test). Exit 1 if any fails; on other systems it says so.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;

pub fn up(comptime T: type, v: []const T) !hal.DevPtr {
    const d = try B.alloc(@max(16, v.len * @sizeOf(T)));
    try B.upload(d, std.mem.sliceAsBytes(v), null);
    return d;
}

pub const Ctx = struct {
    out: *std.Io.Writer,
    mod: hal.Module,
    a: std.mem.Allocator,
    rnd: std.Random,
    fails: usize = 0,

    pub fn down(c: *Ctx, comptime T: type, d: hal.DevPtr, n: usize) ![]T {
        const v = try c.a.alloc(T, n);
        try B.download(std.mem.sliceAsBytes(v), d, null);
        return v;
    }
    pub fn run(c: *Ctx, name: [*:0]const u8, grid: [3]u32, block: [3]u32, smem: u32, args: anytype) !void {
        const f = try B.getFunc(c.mod, name);
        var vals: [args.len]u64 = @splat(0); // each value in 8 bytes, read at its own size
        var ptrs: [args.len]?*anyopaque = undefined;
        inline for (0..args.len) |i| {
            const v = args[i];
            @memcpy(std.mem.asBytes(&vals[i])[0..@sizeOf(@TypeOf(v))], std.mem.asBytes(&v));
            ptrs[i] = &vals[i];
        }
        try B.launch(f, grid, block, smem, null, &ptrs);
        try B.syncStream(null);
    }
    /// Fill an output buffer with NaN bytes before a kernel runs: one that writes nothing must not pass on the last result.
    pub fn poison(c: *Ctx, d: hal.DevPtr, bytes: usize) !void {
        const v = try c.a.alloc(u8, bytes);
        @memset(v, 0xFF);
        try B.upload(d, v, null);
    }
    pub fn report(c: *Ctx, name: []const u8, want: []const f32, got: []const f32, tol: f32) !void {
        const worst = worstError(want, got);
        const ok = worst <= tol and !std.math.isNan(worst);
        if (!ok) c.fails += 1;
        try c.out.print("{s} {s: <26} worst relative error {e:.2}\n", .{ if (ok) "PASS" else "FAIL", name, worst });
        try c.out.flush();
    }
    pub fn randf(c: *Ctx, n: usize) ![]f32 {
        const v = try c.a.alloc(f32, n);
        for (v) |*x| x.* = c.rnd.floatNorm(f32);
        return v;
    }
};

/// The largest relative error; NaN when any element is NaN (@max would drop it).
pub fn worstError(want: []const f32, got: []const f32) f32 {
    var worst: f32 = 0;
    for (want, got) |w, g| {
        const e = @abs(w - g) / (1 + @abs(w));
        if (std.math.isNan(e)) return e;
        worst = @max(worst, e);
    }
    return worst;
}

test "a NaN element fails the check" {
    try std.testing.expect(std.math.isNan(worstError(&.{ 1, 2, 3 }, &.{ 1, std.math.nan(f32), 3 })));
    try std.testing.expectEqual(@as(f32, 0), worstError(&.{ 1, 2 }, &.{ 1, 2 }));
}

/// --record FILE (on the simulator), --play FILE (on a Mac): whole steps, launch by launch.
fn tapeSteps(io: std.Io, a: std.mem.Allocator, record: bool, path: []const u8, out: *std.Io.Writer) !u8 {
    const tape = @import("../gpu/metal_tape.zig");
    if (!record) try tape.tape.appendSlice(std.heap.page_allocator, try std.Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .unlimited));
    tape.out = out;
    tape.mode = if (record) .record else .play;
    defer tape.mode = .off;
    try @import("metal_check_step.zig").tapeRun(io, a, out);
    if (record) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = tape.tape.items });
    try tape.summary(out);
    return if (tape.wrong == 0) 0 else 1;
}

/// `zn metal-check [--bench | --trunk]`: --bench times the expert phase on the GPU and the CPU (metal_bench.zig),
/// --trunk a prompt's trunk matrices (metal_bench_trunk.zig), --pfattn its attention kernel.
pub fn run(io: std.Io, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const taped = args.len == 2 and (std.mem.eql(u8, args[0], "--record") or std.mem.eql(u8, args[0], "--play"));
    for (args) |arg| if (!taped and !std.mem.eql(u8, arg, "--bench") and !std.mem.eql(u8, arg, "--trunk") and !std.mem.eql(u8, arg, "--pfattn")) return @import("cli_io.zig").badFlag(out, "metal-check", arg, "usage: zn metal-check [--bench | --trunk | --pfattn]\n");
    const bench = args.len > 0 and std.mem.eql(u8, args[0], "--bench");
    const trunk_bench = args.len > 0 and std.mem.eql(u8, args[0], "--trunk");
    if (!hal.metal) {
        try out.writeAll("zn metal-check: Metal is only on macOS\n");
        try out.flush();
        return 0;
    }
    if (!B.init(0)) {
        try out.writeAll("zn metal-check: no Metal device\n");
        try out.flush();
        return 1;
    }
    const d = B.info().?;
    const lim = @import("../gpu/metal.zig").Backend.limits();
    try out.print("device {s} (Apple GPU family {d}), working set {d:.1} GiB, largest buffer {d:.1} GiB, unified {}\n", .{ d.nameSlice(), d.cc_major, gib(d.vram_total), gib(lim.max_buffer), lim.unified });
    try out.flush();
    if (taped) return tapeSteps(io, a, std.mem.eql(u8, args[0], "--record"), args[1], out);
    const mod = B.loadPtx(@import("../gpu/metal.zig").source) catch {
        try out.writeAll("FAIL the kernels did not compile (the error is above)\n");
        try out.flush();
        return 1;
    };
    if (args.len > 0 and std.mem.eql(u8, args[0], "--pfattn")) {
        try @import("metal_bench_pfattn.zig").run(a, out);
        return 0;
    }
    if (trunk_bench) {
        try @import("metal_bench_trunk.zig").run(io, a, mod, out);
        return 0;
    }
    if (bench) {
        try @import("metal_bench.zig").run(io, a, mod, out);
        try @import("metal_bench_attn.zig").run(a, mod, out);
        try @import("metal_check_step.zig").bench(io, a, out);
        return 0;
    }
    var prng = std.Random.DefaultPrng.init(1);
    var c: Ctx = .{ .out = out, .mod = mod, .a = a, .rnd = prng.random() };
    const trunk = @import("metal_check_trunk.zig");
    const attn = @import("metal_check_attn.zig");
    const r = @import("metal_check_route.zig");
    inline for (.{
        matvecs,       matvecShapes, q8s,
        glue,          trunk.hc,     trunk.gdnToken,
        r.route,       r.fused,      r.gdnFused,
        r.gdnTokens,   r.acts,       r.experts,
        attn.encoders, attn.decode,  @import("metal_check_prompt.zig").prompt,
    }, .{ "matvecs", "matvec shapes", "q8", "glue", "hyper-connections", "gdn", "routing", "fused", "gdn fused", "gdn tokens", "activations", "experts", "k/v rows", "attention", "prompt attention" }) |f, name| f(&c) catch |e| {
        c.fails += 1;
        try out.print("FAIL {s}: {s}\n", .{ name, @errorName(e) });
    };
    @import("metal_check_step.zig").check(io, &c) catch |e| {
        c.fails += 1;
        try out.print("FAIL steps: {s}\n", .{@errorName(e)});
    };
    try out.print("{d} failed\n", .{c.fails});
    try out.flush();
    return if (c.fails == 0) 0 else 1;
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

fn matvecs(c: *Ctx) !void {
    const R = 300;
    const C = 256;
    const N = 10; // two token tiles of 8 for mm_*
    const x = try c.randf(N * C);
    const wf = try c.randf(R * C);
    const wb = try c.a.alloc(u16, R * C);
    const wh = try c.a.alloc(f16, R * C);
    for (wb, wf, wh) |*b, *f, *h| {
        b.* = @truncate(@as(u32, @bitCast(f.*)) >> 16);
        f.* = @bitCast(@as(u32, b.*) << 16); // the reference sees the rounded weights
        h.* = @floatCast(f.*);
    }
    const want = try c.a.alloc(f32, N * R);
    for (0..N) |t| for (0..R) |r| {
        var s: f32 = 0;
        for (0..C) |k| s += wf[r * C + k] * x[t * C + k];
        want[t * R + r] = s;
    };
    const dx = try up(f32, x);
    const dy = try B.alloc(N * R * 4);
    const encs = .{ .{ "bf16", std.mem.sliceAsBytes(wb) }, .{ "f16", std.mem.sliceAsBytes(wh) }, .{ "f32", std.mem.sliceAsBytes(wf) } };
    inline for (encs) |e| {
        const dw = try up(u8, e[1]);
        try c.poison(dy, N * R * 4);
        try c.run("mv_warp_" ++ e[0], .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C) });
        try c.report("mv_warp_" ++ e[0], want[0..R], try c.down(f32, dy, R), 1e-4);
        try c.poison(dy, N * R * 4);
        try c.run("mv_block_" ++ e[0], .{ R, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C) });
        try c.report("mv_block_" ++ e[0], want[0..R], try c.down(f32, dy, R), 1e-4);
        try c.poison(dy, N * R * 4);
        try c.run("mm_" ++ e[0], .{ (R * 32 + 255) / 256, (N + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C), @as(u32, N) });
        try c.report("mm_" ++ e[0], want, try c.down(f32, dy, N * R), 1e-4);
    }
    { // a few long rows, a simdgroup a row and token: the bits of one token at a time
        const few = 4;
        const db = try up(u8, std.mem.sliceAsBytes(wb));
        var one: [few * few]f32 = undefined;
        for (0..few) |t| {
            try c.run("mv_warp_bf16", .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, .{ db, dx + t * C * 4, dy, @as(u32, few), @as(u32, C) });
            @memcpy(one[t * few ..][0..few], try c.down(f32, dy, few));
        }
        try c.poison(dy, N * R * 4);
        try c.run("mm_bf16_few", .{ (few * few + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, .{ db, dx, dy, @as(u32, few), @as(u32, C), @as(u32, few) });
        try c.report("mm_bf16_few, row bits", &one, try c.down(f32, dy, few * few), 0);
        B.free(db);
    }
}

/// The float matvecs at the shapes a trunk of the checkpoint's own weights has: a row over one
/// simdgroup or many, few rows and many, and weights that begin at any even byte.
fn matvecShapes(c: *Ctx) !void {
    const shapes = [_][2]u32{ .{ 4, 1024 }, .{ 64, 1024 }, .{ 1024, 64 }, .{ 13, 256 }, .{ 128, 256 }, .{ 512, 256 }, .{ 4, 2048 }, .{ 8, 8192 }, .{ 5, 40 }, .{ 33, 100 } };
    for (shapes) |s| for ([_]usize{ 0, 1, 3 }) |skip| {
        const rows, const cols = s;
        const wb = try c.a.alloc(u16, skip + rows * cols);
        for (wb) |*b| b.* = @truncate(@as(u32, @bitCast(c.rnd.floatNorm(f32))) >> 16);
        const x = try c.randf(cols);
        const want = try c.a.alloc(f32, rows);
        for (want, 0..) |*y, r| {
            var t: f32 = 0;
            for (0..cols) |k| t += @as(f32, @bitCast(@as(u32, wb[skip + r * cols + k]) << 16)) * x[k];
            y.* = t;
        }
        const dw = try up(u16, wb);
        const dx = try up(f32, x);
        const dy = try B.alloc(rows * 4);
        for ([_]bool{ false, true }) |block| {
            try c.poison(dy, rows * 4);
            try c.run(if (block) "mv_block_bf16" else "mv_warp_bf16", .{ if (block) rows else (rows + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw + 2 * skip, dx, dy, rows, cols });
            var name: [48]u8 = undefined;
            try c.report(try std.fmt.bufPrint(&name, "mv_{s}_bf16 {d}x{d} +{d}", .{ if (block) "block" else "warp", rows, cols, 2 * skip }), want, try c.down(f32, dy, rows), 1e-4);
        }
        for ([_]hal.DevPtr{ dw, dx, dy }) |d| B.free(d);
    };
}

fn q8s(c: *Ctx) !void {
    const R = 100;
    const C = 512;
    const rb = (C + C / 32 + 15) & ~@as(usize, 15);
    const w = try c.a.alloc(u8, R * rb);
    @memset(w, 0);
    const wf = try c.a.alloc(f32, R * C); // what the int8 rows mean
    for (0..R) |r| for (0..C / 64) |g| {
        const s: f16 = @floatCast(0.01 + c.rnd.float(f32) * 0.01);
        std.mem.writeInt(u16, w[r * rb + C + 2 * g ..][0..2], @bitCast(s), .little);
        for (0..64) |i| {
            const q = c.rnd.intRangeAtMost(i8, -127, 127);
            w[r * rb + g * 64 + i] = @bitCast(q);
            wf[r * C + g * 64 + i] = @as(f32, @floatCast(s)) * @as(f32, @floatFromInt(q));
        }
    };
    const x = try c.randf(C);
    const want = try c.a.alloc(f32, R);
    for (0..R) |r| {
        var s: f32 = 0;
        for (0..C) |k| s += wf[r * C + k] * x[k];
        want[r] = s;
    }
    const dw = try up(u8, w);
    const dx = try up(f32, x);
    const dy = try B.alloc(R * 4);
    try c.poison(dy, R * 4);
    try c.run("mv_warp_q8", .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C) });
    try c.report("mv_warp_q8", want, try c.down(f32, dy, R), 1e-4);
    try c.poison(dy, R * 4);
    try c.run("mv_block_q8", .{ R, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C) });
    try c.report("mv_block_q8", want, try c.down(f32, dy, R), 1e-4);
    try c.poison(dy, R * 4);
    try c.run("mv_warp_q8g", .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C), @as(u32, 6) });
    try c.report("mv_warp_q8g", want, try c.down(f32, dy, R), 1e-4);
    try c.poison(dy, R * 4);
    try c.run("mv_block_q8g", .{ R, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dx, dy, @as(u32, R), @as(u32, C), @as(u32, 6) });
    try c.report("mv_block_q8g", want, try c.down(f32, dy, R), 1e-4);
    // 10 tokens, two tiles of 8
    const N = 10;
    const xn = try c.randf(N * C);
    const wn = try c.a.alloc(f32, N * R);
    for (0..N) |t| for (0..R) |r| {
        var s: f32 = 0;
        for (0..C) |k| s += wf[r * C + k] * xn[t * C + k];
        wn[t * R + r] = s;
    };
    const dxn = try up(f32, xn);
    const dyn = try B.alloc(N * R * 4);
    try c.poison(dyn, N * R * 4);
    try c.run("mm_q8", .{ (R * 32 + 255) / 256, (N + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dxn, dyn, @as(u32, R), @as(u32, C), @as(u32, N) });
    try c.report("mm_q8", wn, try c.down(f32, dyn, N * R), 1e-4);
    try c.poison(dyn, N * R * 4);
    try c.run("mm_q8g", .{ (R * 32 + 255) / 256, (N + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dxn, dyn, @as(u32, R), @as(u32, C), @as(u32, N), @as(u32, 6) });
    try c.report("mm_q8g", wn, try c.down(f32, dyn, N * R), 1e-4);
    // the same on simdgroup matrices, rounded to half: a whole tile and one over both edges
    {
        const T = 70;
        const xt = try c.randf(T * C);
        const wt = try c.a.alloc(f32, T * R);
        for (0..T) |t| for (0..R) |r| {
            var s: f32 = 0;
            for (0..C) |k| s += wf[r * C + k] * xt[t * C + k];
            wt[t * R + r] = s;
        };
        const dxt = try up(f32, xt);
        const dyt = try B.alloc(T * R * 4);
        try c.poison(dyt, T * R * 4);
        try c.run("mm_q8h", .{ (T + 63) / 64, (R + 63) / 64, 1 }, .{ 128, 1, 1 }, 0, .{ dw, dxt, dyt, @as(u32, R), @as(u32, C), @as(u32, T) });
        // (against the sum's own size a value near zero may be far off: the largest one is the measure)
        const got = try c.down(f32, dyt, T * R);
        var top: f32 = 0;
        for (wt) |v| top = @max(top, @abs(v));
        for (wt, got) |*v, *g| {
            v.* = 1 + v.* / top;
            g.* = 1 + g.* / top;
        }
        try c.report("mm_q8h", wt, got, 2e-3);
        for ([_]hal.DevPtr{ dxt, dyt }) |d| B.free(d);
    }
    // int8 activations: quantize on the GPU, then int8 x int8
    const dq = try B.alloc(C);
    const ds = try B.alloc(C / 64 * 4);
    try c.run("k_quant_x", .{ (C / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dx, dq, ds, @as(u32, C) });
    const xs = try c.down(f32, ds, C / 64);
    const xq = try c.down(i8, dq, C);
    var qx: [C]f32 = undefined;
    for (&qx, 0..) |*v, i| v.* = @as(f32, @floatFromInt(xq[i])) * xs[i / 64];
    try c.report("k_quant_x", x, &qx, 1.0 / 127.0 * 4);
    // against the same int8 activations: x's rounding is k_quant_x's line, not this one's
    for (0..R) |r| {
        var s: f32 = 0;
        for (0..C) |k| s += wf[r * C + k] * qx[k];
        want[r] = s;
    }
    try c.run("mv_warp_q8q8", .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dq, ds, dy, @as(u32, R), @as(u32, C) });
    try c.report("mv_warp_q8q8", want, try c.down(f32, dy, R), 1e-4);
    try c.run("mv_block_q8q8", .{ R, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dq, ds, dy, @as(u32, R), @as(u32, C) });
    try c.report("mv_block_q8q8", want, try c.down(f32, dy, R), 1e-4);
    // several tokens at once: the bits of one at a time (a prompt and single steps must agree)
    const dqn = try B.alloc(N * C);
    const dsn = try B.alloc(N * C / 64 * 4);
    try c.run("k_quant_x", .{ (N * C / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dxn, dqn, dsn, @as(u32, N * C) });
    try c.poison(dyn, N * R * 4);
    try c.run("mm_q8q8", .{ (R * 32 + 255) / 256, (N + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dqn, dsn, dyn, @as(u32, R), @as(u32, C), @as(u32, N), @as(u32, R) });
    const many = try c.down(f32, dyn, N * R);
    const one = try c.a.alloc(f32, N * R);
    const fone = try c.a.alloc(f32, N * R);
    for (0..N) |t| {
        try c.run("mv_warp_q8q8", .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dqn + t * C, dsn + t * C / 64 * 4, dy, @as(u32, R), @as(u32, C) });
        @memcpy(one[t * R ..][0..R], try c.down(f32, dy, R));
        try c.run("mv_warp_q8", .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dxn + t * C * 4, dy, @as(u32, R), @as(u32, C) });
        @memcpy(fone[t * R ..][0..R], try c.down(f32, dy, R));
    }
    try c.report("mm_q8q8, row bits", one, many, 0);
    try @import("metal_check_pfmm.zig").check(c, dw, C, R);
    inline for (.{ "mm_q8q8_2", "mm_q8q8_3", "mm_q8q8_4" }, 2..) |name, n| if (n <= N) {
        try c.poison(dyn, N * R * 4);
        try c.run(name, .{ (R * 32 + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dqn, dsn, dyn, @as(u32, R), @as(u32, C), @as(u32, R) });
        try c.report(name ++ ", row bits", one[0 .. n * R], try c.down(f32, dyn, n * R), 0);
    };
    try c.run("mm_q8", .{ (R * 32 + 255) / 256, (N + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, .{ dw, dxn, dyn, @as(u32, R), @as(u32, C), @as(u32, N) });
    try c.report("mm_q8, row bits", fone, try c.down(f32, dyn, N * R), 0);
}

fn glue(c: *Ctx) !void {
    const n = 1000;
    const x = try c.randf(n);
    const u = try c.randf(n);
    const dx = try up(f32, x);
    const du = try up(f32, u);
    const want = try c.a.alloc(f32, n);
    for (want, x, u) |*o, g, v| o.* = g / (1 + @exp(-g)) * v;
    try c.run("k_silu_mul", .{ (n + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dx, du, @as(u32, n) });
    try c.report("k_silu_mul", want, try c.down(f32, dx, n), 1e-5);
    try c.run("k_add", .{ (n + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, .{ dx, du, @as(u32, n) });
    for (want, u) |*o, v| o.* += v;
    try c.report("k_add", want, try c.down(f32, dx, n), 1e-5);
    // RMS norm: 4 groups of 250
    const w = try c.randf(250);
    const dw = try up(f32, w);
    const dout = try B.alloc(n * 4);
    try c.run("k_group_rms", .{ 4, 1, 1 }, .{ 256, 1, 1 }, 0, .{ du, dw, dout, @as(u32, 250), @as(f32, 1e-6), @as(u32, 1) });
    for (0..4) |g| {
        var ss: f32 = 0;
        for (u[g * 250 ..][0..250]) |v| ss += v * v;
        const inv = 1 / @sqrt(ss / 250 + 1e-6);
        for (0..250) |i| want[g * 250 + i] = u[g * 250 + i] * inv * w[i];
    }
    try c.report("k_group_rms", want, try c.down(f32, dout, n), 1e-4);
    // argmax over a vocabulary-sized row, two stages
    const V = 100_000;
    const l = try c.randf(V);
    l[77_777] = 50;
    const dl = try up(f32, l);
    const parts = 16;
    const dp = try B.alloc(parts * 2 * 4);
    const di = try B.alloc(4);
    try c.run("k_argmax", .{ parts, 1, 1 }, .{ 1024, 1, 1 }, 0, .{ dl, @as(u32, V), dp });
    try c.run("k_argmax_fin", .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, .{ dp, @as(u32, parts), di });
    const got = (try c.down(u32, di, 1))[0];
    try c.report("k_argmax", &[_]f32{77_777}, &[_]f32{@floatFromInt(got)}, 0);
}

test {
    _ = @import("metal_check_attn.zig"); // (run names it on a Mac only)
}

test "report: pass within tolerance, fail beyond it and on NaN" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var c: Ctx = .{ .out = &out.writer, .mod = undefined, .a = std.testing.allocator, .rnd = undefined };
    try c.report("exact", &.{ 1, 2 }, &.{ 1, 2 }, 0);
    try c.report("empty", &.{}, &.{}, 0);
    // relative error is |w-g|/(1+|w|): 10/101 <= 0.1 passes, 11/101 does not
    try c.report("edge", &.{100}, &.{110}, 0.1);
    try std.testing.expectEqual(@as(usize, 0), c.fails);
    try c.report("over", &.{100}, &.{111}, 0.1);
    try c.report("nan", &.{1}, &.{std.math.nan(f32)}, 1);
    try std.testing.expectEqual(@as(usize, 2), c.fails);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "PASS exact") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "FAIL nan") != null);
}

test "metal-check: an unknown flag names the flag, shows usage, exits nonzero" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const code = try run(std.testing.io, std.testing.allocator, &.{"--bogus"}, &out.writer);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "zn metal-check: unknown flag '--bogus'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn metal-check [--bench | --trunk | --pfattn]\n") != null);
}

test {
    _ = @import("metal_model.zig");
    _ = @import("metal_check_route.zig");
}
