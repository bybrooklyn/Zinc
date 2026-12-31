//! DSpine2's row, list and pass kernels against plain loops on the processor (dspine2_test.zig has the others).
const std = @import("std");
const testing = std.testing;
const hal = @import("hardware/hal.zig");
const sf = @import("../model_files/packages/safetensors.zig");
const Gpu = @import("hardware/gpu.zig").Gpu;
const t = @import("speculative_decoding/drafters/dspine2_test.zig");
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

fn e4m3(c: u8) f32 {
    const e: i32 = (c >> 3) & 15;
    const m: f32 = @floatFromInt(c & 7);
    const v = if (e == 0) m * 0.001953125 else (8 + m) * std.math.pow(f32, 2, @floatFromInt(e - 10));
    return if (c & 0x80 != 0) -v else v;
}

test "ds2_kv: the listed rows of int8 and NVFP4 keys and values as bf16, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    const P = 40;
    const lst = [_]u32{ 3, 0, 39, 17, 18 };
    const e2 = [_]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 };
    for ([_]bool{ true, false }) |eight| {
        const rb: usize = if (eight) 288 else 148;
        var rows: [2][]u8 = undefined;
        for (&rows) |*r| {
            r.* = try b.a.allocator().alloc(u8, P * 2 * rb);
            rnd.bytes(r.*);
            for (0..P * 2) |i| {
                const row = r.*[i * rb ..][0..rb];
                if (eight) {
                    for (0..8) |g| std.mem.writeInt(u32, row[256 + 4 * g ..][0..4], @bitCast(0.001 + rnd.float(f32) * 0.02), .little);
                } else {
                    for (row[128..144]) |*s| s.* = rnd.uintLessThan(u8, 0x77);
                    std.mem.writeInt(u32, row[144..148], @bitCast(0.5 + rnd.float(f32)), .little);
                }
            }
        }
        const ok = try b.zeros(lst.len * 2 * 128);
        const ov = try b.zeros(lst.len * 2 * 128);
        try b.run("ds2_kv", .{ 2052, 2, 1 }, 256, .{ try b.put(rows[0]), try b.put(rows[1]), ok, ov, try b.put(lst[0..]), try b.put(&[_]u32{lst.len}), @as(u32, @intFromBool(eight)) });
        for (rows, [_]hal.DevPtr{ ok, ov }) |r, out| {
            const got: []const u16 = std.mem.bytesAsSlice(u16, std.mem.sliceAsBytes(try b.get(u32, out, lst.len * 256)));
            for (lst, 0..) |p, i| for (0..2) |g| for (0..256) |d| {
                const row = r[(p * 2 + g) * rb ..][0..rb];
                const v: f32 = if (eight)
                    @as(f32, @floatFromInt(@as(i8, @bitCast(row[d])))) * @as(f32, @bitCast(std.mem.readInt(u32, row[256 + 4 * (d / 32) ..][0..4], .little)))
                else v: {
                    const c: u4 = @truncate(row[d / 2] >> @intCast(4 * (d & 1)));
                    const q = if (c & 8 != 0) -e2[c & 7] else e2[c & 7];
                    break :v q * e4m3(row[128 + d / 16]) * @as(f32, @bitCast(std.mem.readInt(u32, row[144..148], .little)));
                };
                try testing.expectEqual(sf.f32ToBf16(v), got[(i * 2 + g) * 256 + d]);
            };
        }
    }
}

fn dot(a: []const f64, c: []const f64) f64 {
    var s: f64 = 0;
    for (a, c) |x, y| s += x * y;
    return s;
}

// ds2_gdn against its own formulas in f64: the 4-tap convs over time, the state read, and (wy) the rows'
// own keys and values updating it.
fn gdnCase(b: *Bench, wy: bool, nb: u32) !void {
    var prng = std.Random.DefaultPrng.init(11 + nb);
    const a = b.a.allocator();
    const zs: usize = if (wy) 10304 else 4096;
    const bs: usize = if (wy) 8192 else 2048;
    const cols: usize = if (wy) 8192 else 2048;
    const S = try b.normal(&prng, 32 * 128 * 128, 0.1);
    const q = try b.normal(&prng, B * 2048, 1);
    const kv = try b.normal(&prng, B * 10304, 1);
    const z = if (wy) kv[6144..] else try b.normal(&prng, B * 4096, 1);
    const bnd = try b.normal(&prng, 3 * bs, 1);
    const cw = try b.bf16(&prng, cols * 4, 0.5);
    const dt = try b.normal(&prng, 32, 1);
    const alog = try b.normal(&prng, 32, 0.5);
    for (alog) |*v| v.* -= 2;
    const nw = try b.normal(&prng, 128, 1);
    const out = try b.zeros(B * 4096);
    const pkv = try b.put(kv);
    const pz = if (wy) pkv + 6144 * 4 else try b.put(z);
    try b.run("ds2_gdn", .{ 32, 1, 1 }, 128, .{ try b.put(S), try b.put(q), pkv, pz, @as(u32, @intCast(zs)), try b.put(bnd), @as(u32, @intCast(bs)), nb, try b.put(cw), try b.put(dt), try b.put(alog), try b.put(nw), out, @as(u32, @intFromBool(wy)) });
    const got = try b.get(f32, out, B * 4096);
    const conv = try a.create([3][B][128]f64);
    for (0..32) |h| {
        const hk = h / 2;
        for (0..if (wy) 3 else 1) |p| {
            for (0..128) |d| {
                const col = (if (p == 2) 4096 + h * 128 else p * 2048 + hk * 128) + d;
                var x: [3 + B]f64 = @splat(0);
                for (0..3) |i| if (i + nb >= 3) {
                    x[i] = bnd[i * bs + col];
                };
                for (0..B) |i| x[3 + i] = if (p == 0) q[i * 2048 + hk * 128 + d] else kv[i * 10304 + (if (p == 1) hk * 128 else 2048 + h * 128) + d];
                for (0..B) |i| {
                    var c: f64 = 0;
                    for (0..4) |j| c += @as(f64, bf(cw[col * 4 + j])) * x[i + j];
                    conv[p][i][d] = silu(c);
                }
            }
            if (p < 2) for (&conv[p]) |*row| {
                const inv = 1 / @sqrt(dot(row, row) + 1e-6);
                for (row) |*v| v.* *= inv;
            };
        }
        const Sh = S[h * 16384 ..][0..16384];
        const scale = 0.08838834764831845;
        var cg: [B]f64 = undefined;
        var dl: [B][128]f64 = undefined;
        var cum: f64 = 0;
        for (0..B) |i| {
            var o: [128]f64 = @splat(0);
            var rk: [128]f64 = @splat(0);
            for (0..128) |k| for (0..128) |d| {
                o[d] += conv[0][i][k] * Sh[k * 128 + d] * scale;
                if (wy) rk[d] += conv[1][i][k] * Sh[k * 128 + d];
            };
            if (wy) {
                const xa: f64 = kv[i * 10304 + 10240 + h] + @as(f64, dt[h]);
                cum -= @exp(@as(f64, alog[h])) * (if (xa > 20) xa else std.math.log1p(@exp(xa)));
                cg[i] = cum;
                const beta = sig(kv[i * 10304 + 10272 + h]);
                var r: [128]f64 = undefined;
                for (&r, &o, conv[2][i], rk) |*rv, *ov, v, x| {
                    ov.* *= @exp(cum);
                    rv.* = v - @exp(cum) * x;
                }
                for (0..i) |j| {
                    const e = @exp(cum - cg[j]);
                    const kk = dot(&conv[1][i], &conv[1][j]) * e;
                    const qk = dot(&conv[0][i], &conv[1][j]) * e;
                    for (&r, &o, dl[j]) |*rv, *ov, x| {
                        rv.* -= kk * x;
                        ov.* += scale * qk * x;
                    }
                }
                const own = dot(&conv[0][i], &conv[1][i]);
                for (&dl[i], &o, r) |*x, *ov, rv| {
                    x.* = beta * rv;
                    ov.* += scale * own * x.*;
                }
            }
            const inv = 1 / @sqrt(dot(&o, &o) / 128 + 1e-6);
            for (0..128) |d| try near(@floatCast(o[d] * inv * nw[d] * sig(z[i * zs + h * 128 + d])), got[i * 4096 + h * 128 + d], 1e-4);
        }
    }
}

test "ds2_gdn: the GDN state read by the block, and updated row by row where the block writes it, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    try gdnCase(&b, false, 3);
    try gdnCase(&b, false, 1);
    try gdnCase(&b, true, 3);
    try gdnCase(&b, true, 2);
}

test "ds2_gather: each listed head row (int8, a scale per 64) dotted with its row, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    const V = 50;
    const rb = Gpu.q8gRowBytes(H, 6);
    const lm = try b.a.allocator().alloc(u8, V * rb);
    rnd.bytes(lm);
    for (0..V) |v| for (0..32) |g| {
        const s: f16 = @floatCast(0.001 + rnd.float(f32) * 0.01);
        std.mem.writeInt(u16, lm[v * rb + H + 2 * g ..][0..2], @bitCast(s), .little);
    };
    const S = 3;
    const n = 24;
    const x = try b.normal(&prng, S * H, 1);
    const x2 = try b.normal(&prng, S * H, 1);
    var ids: [S * n]i32 = undefined;
    for (&ids) |*id| id.* = if (rnd.uintLessThan(u8, 6) == 0) -1 else rnd.uintLessThan(u8, V);
    const plm = try b.put(lm);
    const px = try b.put(x);
    const px2 = try b.put(x2);
    const pids = try b.put(ids[0..]);
    const out = try b.zeros(S * n);
    for ([_]bool{ false, true }) |two| {
        try b.run("ds2_gather", .{ n / 8, S, 1 }, 256, .{ px, if (two) px2 else @as(hal.DevPtr, 0), pids, plm, @as(u32, @intCast(rb)), out, @as(u32, n) });
        for (try b.get(f32, out, S * n), ids, 0..) |got, id, i| {
            if (id < 0) {
                try testing.expectEqual(@as(f32, -1e9), got);
                continue;
            }
            const row = lm[@as(usize, @intCast(id)) * rb ..][0..rb];
            var s: f64 = 0;
            for (0..H) |d| {
                const sc: f16 = @bitCast(std.mem.readInt(u16, row[H + 2 * (d / 64) ..][0..2], .little));
                const v: f64 = @as(f64, x[i / n * H + d]) + if (two) x2[i / n * H + d] else 0;
                s += v * @as(f64, @floatFromInt(@as(i8, @bitCast(row[d])))) * sc;
            }
            try near(@floatCast(s), got, 1e-5);
        }
    }
}

test "ds2_embmix: each row's entries' embeddings summed, core words and others, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(13);
    const rnd = prng.random();
    const S = 6;
    const E = 64; // rows of the whole table
    const ec = try b.bf16(&prng, 8192 * H, 0.02);
    const e = try b.bf16(&prng, E * H, 0.02);
    const idx = try b.a.allocator().alloc(u32, S * 8704);
    const prob = try b.a.allocator().alloc(f32, S * 8704);
    const cnt = [S]u32{ 16, 1, 0, 37, 3, 700 };
    for (idx, prob) |*i, *p| {
        i.* = if (rnd.boolean()) rnd.uintLessThan(u32, 8192) else 8192 + rnd.uintLessThan(u32, E);
        p.* = rnd.float(f32) / 16;
    }
    const out = try b.zeros(S * H);
    try b.run("ds2_embmix", .{ S, 1, 1 }, 1024, .{ try b.put(idx), try b.put(prob), try b.put(cnt[0..]), try b.put(ec), try b.put(e), out });
    for (try b.get(f32, out, S * H), 0..) |got, at| {
        const r = at / H;
        var s: f64 = 0;
        for (idx[r * 8704 ..][0..cnt[r]], prob[r * 8704 ..][0..cnt[r]]) |i, p| {
            s += @as(f64, p) * bf(if (i < 8192) ec[i * H + at % H] else e[(i - 8192) * H + at % H]);
        }
        try near(@floatCast(s), got, 1e-6);
    }
}

test "ds2_writeback: h += rms(h) scale p + ctx, row by row, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(14);
    const h = try b.normal(&prng, B * H, 2);
    const p = try b.normal(&prng, B * H, 1);
    const ctx = try b.normal(&prng, H, 1);
    const ph = try b.put(h);
    try b.run("ds2_writeback", .{ B, 1, 1 }, 512, .{ ph, try b.put(p), try b.put(ctx), @as(f32, 0.3) });
    const got = try b.get(f32, ph, B * H);
    for (0..B) |r| {
        var s: f64 = 0;
        for (h[r * H ..][0..H]) |v| s += @as(f64, v) * v;
        const k = @sqrt(s / H) * 0.3;
        for (0..H) |d| try near(@floatCast(h[r * H + d] + (k * p[r * H + d] + ctx[d])), got[r * H + d], 1e-6);
    }
}

test "ds2_topk: the ids over the cut the histogram finds, and the special ones last, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(15);
    const n = 3;
    const V = 9000;
    const K = 512;
    const x = try b.normal(&prng, n * V, 3);
    for (x[2 * V ..]) |*v| v.* = @round(v.*); // many equal ones
    const px = try b.put(x);
    const ids = try b.zeros(n * K);
    for ([_]i32{ 0, 100_000 }) |extra| {
        try b.run("ds2_topk", .{ n, 1, 1 }, 1024, .{ px, @as(u32, V), @as(u32, K), @as(f32, 32), ids, extra });
        const got: []const i32 = @ptrCast(try b.get(u32, ids, n * K));
        const own: usize = if (extra == 0) K else K - 128;
        for (0..n) |r| {
            const row = x[r * V ..][0..V];
            var m = row[0];
            for (row) |v| m = @max(m, v);
            var bins: [2048]u32 = @splat(0);
            for (row) |v| {
                const at = (m - v) * (2048.0 / 32.0);
                if (at < 2048) bins[@intFromFloat(at)] += 1;
            }
            var total: usize = 0;
            var cut: usize = 0;
            while (cut < 2048 and total + bins[cut] <= own) : (cut += 1) total += bins[cut];
            const list = try b.a.allocator().dupe(i32, got[r * K ..][0..own]);
            std.mem.sort(i32, list, {}, std.sort.asc(i32));
            var i: usize = own - total;
            for (list[0..i]) |v| try testing.expectEqual(@as(i32, -1), v);
            for (row, 0..) |v, j| if ((m - v) * (2048.0 / 32.0) < @as(f32, @floatFromInt(cut))) {
                try testing.expectEqual(@as(i32, @intCast(j)), list[i]);
                i += 1;
            };
            try testing.expectEqual(own, i);
            if (extra != 0) for (got[r * K + own ..][0..128], 0..) |v, j| try testing.expectEqual(extra + @as(i32, @intCast(j)), v);
        }
    }
}

test "ds2_argmax: the best candidate's id (of equal ones the lowest) and its probability, on the GPU" {
    var b = try Bench.init();
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(16);
    const rnd = prng.random();
    const n = 1024;
    const x = try b.a.allocator().alloc(f32, n);
    const ids = try b.a.allocator().alloc(i32, n);
    const tok = try b.zeros(1);
    const conf = try b.zeros(1);
    for (0..8) |_| {
        for (x, ids, 0..) |*v, *id, i| {
            v.* = @round(rnd.floatNorm(f32) * 8) / 4;
            id.* = if (rnd.uintLessThan(u8, 8) == 0) -1 else @intCast(5 + 3 * ((i * 389) % n));
        }
        try b.run("ds2_argmax", .{ 1, 1, 1 }, 256, .{ try b.put(x), try b.put(ids), @as(u32, n), tok, conf });
        var best: ?usize = null;
        for (x, ids, 0..) |v, id, i| if (id >= 0 and (best == null or v > x[best.?] or (v == x[best.?] and id < ids[best.?]))) {
            best = i;
        };
        var s: f64 = 0;
        for (x, ids) |v, id| if (id >= 0) {
            s += @exp(v - x[best.?]);
        };
        try testing.expectEqual(@as(u32, @intCast(ids[best.?])), (try b.get(u32, tok, 1))[0]);
        try near(@floatCast(1 / s), (try b.get(f32, conf, 1))[0], 1e-5);
    }
}
