//! DSpine2's row, list and pass kernels against plain loops on the processor (dspine2_test.zig has the others).
const std = @import("std");
const testing = std.testing;
const hal = @import("../gpu/hal.zig");
const sf = @import("../pack/safetensors.zig");
const Gpu = @import("gpu.zig").Gpu;
const t = @import("dspine2_test.zig");
const card = t.card;
const near = t.near;

const H = 2048;
const B = 7;

/// Buffers that live as long as a test, and a launch with the arguments as they stand.
const Bench = struct {
    gpu: *Gpu,
    a: std.heap.ArenaAllocator,
    held: std.ArrayList(hal.DevPtr) = .empty,

    fn init() !Bench {
        return .{ .gpu = try card(), .a = .init(testing.allocator) };
    }

    fn deinit(b: *Bench) void {
        for (b.held.items) |p| b.gpu.freeDev(p);
        b.held.deinit(testing.allocator);
        b.a.deinit();
        b.gpu.deinit();
    }

    fn zeros(b: *Bench, floats: usize) !hal.DevPtr {
        const p = try b.gpu.allocF32(floats);
        try b.held.append(testing.allocator, p);
        return p;
    }

    fn put(b: *Bench, x: anytype) !hal.DevPtr {
        const bytes = std.mem.sliceAsBytes(x);
        const p = try b.zeros((bytes.len + 3) / 4);
        try hal.Backend.upload(p, bytes, b.gpu.stream);
        try hal.Backend.syncStream(b.gpu.stream);
        return p;
    }

    fn run(b: *Bench, name: [*:0]const u8, grid: [3]u32, block: u32, args: anytype) !void {
        var vals: [args.len][8]u8 align(8) = undefined;
        var p: [args.len]?*anyopaque = undefined;
        inline for (args, 0..) |x, i| {
            var v = x;
            const bytes = std.mem.asBytes(&v);
            @memcpy(vals[i][0..bytes.len], bytes);
            p[i] = &vals[i];
        }
        try b.gpu.launch(try b.gpu.func(name), grid, .{ block, 1, 1 }, 0, &p);
    }

    fn get(b: *Bench, comptime T: type, p: hal.DevPtr, n: usize) ![]T {
        const out = try b.a.allocator().alloc(T, n);
        try b.gpu.get(@as([]f32, @ptrCast(out)), p);
        return out;
    }

    /// n normal floats.
    fn normal(b: *Bench, prng: *std.Random.DefaultPrng, n: usize, scale: f32) ![]f32 {
        const x = try b.a.allocator().alloc(f32, n);
        for (x) |*v| v.* = prng.random().floatNorm(f32) * scale;
        return x;
    }

    fn bf16(b: *Bench, prng: *std.Random.DefaultPrng, n: usize, scale: f32) ![]u16 {
        const x = try b.a.allocator().alloc(u16, n);
        for (x) |*v| v.* = sf.f32ToBf16(prng.random().floatNorm(f32) * scale);
        return x;
    }
};

fn bf(v: u16) f32 {
    return @bitCast(@as(u32, v) << 16);
}

fn sig(x: f64) f64 {
    return 1 / (1 + @exp(-x));
}

fn silu(x: f64) f64 {
    return x * sig(x);
}

test "ds2_silu: x = silu(x) up to n, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(1);
    const x = try b.normal(&prng, 1000, 4);
    const p = try b.put(x);
    try b.run("ds2_silu", .{ 4, 1, 1 }, 256, .{ p, @as(u32, 900) });
    for (try b.get(f32, p, 1000), x, 0..) |got, v, i| try near(if (i < 900) @floatCast(silu(v)) else v, got, 1e-6);
}

test "ds2_axpy: out = x + a y, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(2);
    const x = try b.normal(&prng, 700, 1);
    const y = try b.normal(&prng, 700, 1);
    const out = try b.zeros(700);
    try b.run("ds2_axpy", .{ 3, 1, 1 }, 256, .{ try b.put(x), try b.put(y), out, @as(f32, 0.5), @as(u32, 700) });
    for (try b.get(f32, out, 700), x, y) |got, v, w| try near(v + 0.5 * w, got, 1e-6);
}

test "ds2_ctx: five layers' context is the base and the six taps mixed, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const taps = try b.normal(&prng, 6 * H, 1);
    const base = try b.normal(&prng, H, 1);
    const probs = try b.normal(&prng, 30, 0.3);
    const out = try b.zeros(5 * H);
    try b.run("ds2_ctx", .{ 5 * H / 256, 1, 1 }, 256, .{ try b.put(taps), try b.put(base), try b.put(probs), out });
    for (try b.get(f32, out, 5 * H), 0..) |got, i| {
        var w: f64 = base[i % H];
        for (0..6) |j| w += @as(f64, taps[j * H + i % H]) * probs[i / H * 6 + j];
        try near(@floatCast(w), got, 1e-6);
    }
}

test "ds2_slots: the anchor's row and six slot rows, scaled to the anchor's RMS, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const ea = try b.normal(&prng, H, 0.02);
    const md = try b.normal(&prng, H, 0.02);
    const lat = try b.normal(&prng, 6 * 512, 0.1);
    const up = try b.bf16(&prng, 6 * 512 * H, 0.05);
    const slot = try b.normal(&prng, 6 * H, 1);
    const ctx = try b.normal(&prng, H, 0.1);
    const out = try b.zeros(B * H);
    try b.run("ds2_slots", .{ H / 256, B, 1 }, 256, .{ try b.put(ea), try b.put(md), try b.put(lat), try b.put(up), try b.put(slot), try b.put(ctx), out });
    const got = try b.get(f32, out, B * H);
    var e: f64 = 0;
    for (ea) |v| e += @as(f64, v) * v;
    const rms = @sqrt(e / H);
    for (0..H) |d| try near(ea[d] + md[d] + ctx[d], got[d], 1e-6);
    for (1..B) |s| for (0..H) |d| {
        var a: f64 = slot[(s - 1) * H + d];
        for (0..512) |r| a += @as(f64, lat[(s - 1) * 512 + r]) * bf(up[((s - 1) * 512 + r) * H + d]);
        try near(@floatCast(rms * a + ctx[d]), got[s * H + d], 1e-5);
    };
}

test "ds2_qk: queries and block keys normed, roped at their positions and scaled, far ones too, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const qin = try b.normal(&prng, B * 8192, 1);
    const kin = try b.normal(&prng, B * 512, 1);
    const qw = try b.normal(&prng, 256, 1);
    const qs = try b.normal(&prng, 16 * 256, 1);
    const kw = try b.normal(&prng, 256, 1);
    const pqin = try b.put(qin);
    const pkin = try b.put(kin);
    const pqw = try b.put(qw);
    const pqs = try b.put(qs);
    const pkw = try b.put(kw);
    const q = try b.zeros(B * 16 * 256);
    const k = try b.zeros(B * 2 * 256);
    const theta: f32 = @log(@as(f32, 1e7));
    for ([_]u32{ 0, 1000, 300_000 }) |pos| {
        const at = try b.put(&[_]u32{ 0, pos, 0, 0 });
        try b.run("ds2_qk", .{ 18, B, 1 }, 256, .{ pqin, pkin, pqw, pqs, pkw, q, k, at, theta });
        const gq = try b.get(f32, q, B * 16 * 256);
        const gk = try b.get(f32, k, B * 2 * 256);
        for (0..B) |r| for (0..18) |h| {
            const isq = h < 16;
            const x = if (isq) qin[r * 8192 + h * 512 ..][0..256] else kin[r * 512 + (h - 16) * 256 ..][0..256];
            const w = if (isq) qw else kw;
            var ss: f64 = 0;
            for (x) |v| ss += @as(f64, v) * v;
            const inv = 1 / @sqrt(ss / 256 + 1e-6);
            for (0..256) |d| {
                var v: f64 = x[d] * inv * w[d];
                if (d < 64) {
                    const i = d & 31;
                    const e: f32 = -@as(f32, @floatFromInt(2 * i)) / 64 * theta;
                    const freq: f32 = @floatCast(@exp(@as(f64, e)));
                    const ang: f64 = @as(f32, @floatFromInt(pos + r)) * freq;
                    const u: f64 = x[d ^ 32] * inv * w[d ^ 32];
                    v = if (d < 32) v * @cos(ang) - u * @sin(ang) else v * @cos(ang) + u * @sin(ang);
                }
                if (isq) try near(@floatCast(v * qs[h * 256 + d]), gq[(r * 16 + h) * 256 + d], 1e-5) else try near(@floatCast(v), gk[(r * 2 + h - 16) * 256 + d], 1e-5);
            }
        };
    }
}

test "ds2_keep: the picked groups of each row as they are, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var sel: [3 * 512]u32 = undefined;
    for (&sel, 0..) |*v, i| v.* = @intCast(i * 7 + 1);
    const out = try b.zeros(sel.len);
    try b.run("ds2_keep", .{ 3, 1, 1 }, 256, .{ try b.put(sel[0..]), out, @as(u32, 512) });
    try testing.expectEqualSlices(u32, &sel, try b.get(u32, out, sel.len));
}

test "ds2_pick: the whole context, or the picked groups before the last 512 tokens and those, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const rows = 4;
    const kb = 512;
    const list = 2052;
    const kept = try b.a.allocator().alloc(u32, 5 * rows * kb);
    for (kept) |*v| v.* = prng.random().uintLessThan(u32, 3000);
    for (0..kb) |i| kept[(0 * rows + 1) * kb + i] = @intCast(i * 5); // a layer of ascending picks, more than fit
    const pkept = try b.put(kept);
    const lst = try b.zeros(5 * list);
    const cnt = try b.zeros(5);
    for ([_][4]u32{ .{ 0, 700, 1, 1 }, .{ 0, 2048, 1, 1 }, .{ 7000 - 2048, 7000, 1, 0 }, .{ 7000 - 2048, 7000, 1, 1 }, .{ 9999 - 2048, 9999, 3, 1 } }) |at| {
        try b.run("ds2_pick", .{ 5, 1, 1 }, 512, .{ pkept, try b.put(at[0..]), @as(u32, kb), @as(u32, rows), lst, cnt });
        const got = try b.get(u32, lst, 5 * list);
        const n = try b.get(u32, cnt, 5);
        const from, const pos, const row, const picked = .{ at[0], at[1], at[2], at[3] };
        for (0..5) |l| {
            var want: std.ArrayList(u32) = .empty;
            const al = b.a.allocator();
            var start = from;
            if (picked != 0 and pos > 2048) {
                start = (pos - 512) & ~@as(u32, 3);
                var groups: u32 = 0;
                for (kept[(l * rows + row) * kb ..][0..kb]) |g| {
                    if (g >= start / 4 or groups == 384) continue;
                    groups += 1;
                    for (0..4) |i| try want.append(al, g * 4 + @as(u32, @intCast(i)));
                }
            }
            for (start..pos) |p| try want.append(al, @intCast(p));
            try testing.expectEqual(want.items.len, n[l]);
            try testing.expectEqualSlices(u32, want.items, got[l * list ..][0..n[l]]);
        }
    }
}
