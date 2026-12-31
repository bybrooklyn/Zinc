//! Layers with tcq3r experts, alone or beside tcq4 ones (bpx.Layer.mix_): the file, the CPU's kernels, and the VRAM
//! cache's (matvec_mix.cu) against them bit for bit. Any bits are valid tiles of either trellis, and any start state a
//! valid scale, so the matrices are random.
const std = @import("std");
const t = std.testing;
const testkit = @import("../../../tests/testkit.zig");
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const bpx = @import("../loading/bpx.zig");
const xl = @import("../loading/file/xlayout.zig");
const xcache = @import("xcache.zig");
const det = @import("../../text_generation/one_step/determinism_test.zig");
const placement = @import("../../memory_planner/placement.zig");
const Kind = bpx.Kind;
const mh = xcache.max_hits;
const none: u32 = 0xffffffff;

/// Random tiles; scales as weights of about 0.05 (tcq3r's with any start state).
fn randomMat(rnd: std.Random, k: Kind, data: []u8, scales: []u16) void {
    rnd.bytes(data);
    for (scales) |*v| {
        v.* = @bitCast(@as(f16, @floatCast(0.0008 + 0.0008 * rnd.float(f32))));
        if (k == .tcq3r) v.* = (v.* & 0x7FE0) | (rnd.int(u16) & 0x801F); // (& and | bind alike)
    }
}

/// A wide layer's half formats. Expert i of the wide layers takes pair i % 25 of them (gate_up, down), so four layers
/// of 8 experts have every pair.
pub const wide_kinds = [_]Kind{ .bp2, .tcq3r, .tcq4, .q6, .q8s };
fn widePair(i: usize) [2]Kind {
    const p = i * 7 % 25; // (7: each layer gets both narrow and wide halves)
    return .{ wide_kinds[p / 5], wide_kinds[p % 5] };
}
/// The kinds entry that stands for a wide layer.
const wide_mark: [2]Kind = .{ .q8, .q8 };

/// A file of one layer a kinds entry (two halves alike), or per expert one of 3 at tcq4 (null) or wide (wide_mark), its layers.
const Rig = struct { l: bpx.Layout, bytes: []align(4096) u8, layers: []?bpx.Layer };
fn rig(a: std.mem.Allocator, rnd: std.Random, H: usize, I: usize, E: usize, kinds: []const ?[2]Kind) !Rig {
    var l: bpx.Layout = .{ .layers = kinds.len, .experts = E, .hidden = H, .inter = I };
    const ge = try a.alloc(Kind, kinds.len * E);
    const de = try a.alloc(Kind, kinds.len * E);
    var nw: usize = 0; // wide experts so far
    for (kinds, 0..) |k, li| for (0..E) |e| {
        const one: Kind = if (e % 3 == 1) .tcq4 else .tcq3r;
        const w = widePair(nw);
        if (k) |x| if (x[0] == .q8) {
            nw += 1;
        };
        ge[li * E + e] = if (k) |x| (if (x[0] == .q8) w[0] else x[0]) else one;
        de[li * E + e] = if (k) |x| (if (x[0] == .q8) w[1] else x[1]) else one;
        if (e == 0) l.plan.gu[li] = ge[li * E];
        if (e == 0) l.plan.dn[li] = de[li * E];
    };
    l.plan.gu_e = ge;
    l.plan.dn_e = de;
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    @memset(bytes, 0);
    const h = xl.Header.make(7, l, null);
    @memcpy(bytes[0..@sizeOf(xl.Header)], std.mem.asBytes(&h));
    xl.Header.writeKindTable(l, bytes[@sizeOf(xl.Header)..][0 .. kinds.len * E * 2]);
    const layers = try a.alloc(?bpx.Layer, kinds.len);
    for (0..kinds.len) |li| {
        for (0..E) |e| {
            const gs: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.guScalesAt(li, e)));
            const ds: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.dnScalesAt(li, e)));
            randomMat(rnd, l.guKind(li, e), bytes[l.guPlanesAt(li, e)..][0..l.guExp(li, e)], gs[0..l.guScales()]);
            randomMat(rnd, l.dnKind(li, e), bytes[l.dnDataAt(li, e)..][0..l.dnExp(li, e)], ds[0..l.dnScales()]);
        }
        layers[li] = try bpx.layerAt(a, bytes, l, li, null);
    }
    return .{ .l = l, .bytes = bytes, .layers = layers };
}

test "a layer of tcq3r and tcq4 experts: a version 4 file, 3 bits a tcq3r tile, cacheable with a class an expert" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(1);
    const r = try rig(a, prng.random(), 256, 128, 6, &.{ null, .{ .tcq3r, .tcq3r }, .{ .tcq4, .tcq4 }, .{ .tcq3r, .tcq4 }, .{ .tcq3r, .q4 } });
    const h = std.mem.bytesToValue(xl.Header, r.bytes[0..@sizeOf(xl.Header)]);
    try t.expectEqual(@as(u32, 4), h.version);
    try t.expect(std.mem.allEqual(u8, &h.tcq_table, 0)); // the old tcq3's only
    const p = xl.Header.planFromTable(&h, a, r.bytes[@sizeOf(xl.Header)..][0 .. 5 * 6 * 2], 5, 6).?;
    try t.expectEqual(Kind.tcq3r, p.guKindE(0, 0, 6));
    try t.expectEqual(Kind.tcq4, p.dnKindE(0, 1, 6));
    try t.expectEqual(@as(usize, 32 * 2 * 384), r.l.guExp(0, 0));
    try t.expectEqual(@as(usize, 32 * 2 * 512), r.l.guExp(0, 1));
    const m = r.layers;
    try t.expect(m[0].?.cacheable_.? and m[0].?.mix_ and bpx.slotClass(m[0].?, 1) == 1 and bpx.slotClass(m[0].?, 0) == 0);
    try t.expect(m[1].?.cacheable_.? and m[1].?.mix_ and bpx.slotClass(m[1].?, 1) == 0);
    try t.expect(m[2].?.cacheable_.? and !m[2].?.mix_); // the plain kernels' on CUDA; Vulkan has the mixed ones for all trellises
    try t.expect(bpx.onMix(m[2].?) == hal.vulkan() and bpx.slotClass(m[2].?, 1) == @intFromBool(hal.vulkan()));
    try t.expect(m[3].?.cacheable_.? and m[3].?.mix_);
    try t.expect(!m[4].?.cacheable_.?); // no kernel pairs tcq3r with q4
    // a version 2 file for a whole model of tcq3r
    const u: bpx.Layout = .{ .layers = 2, .experts = 2, .hidden = 256, .inter = 128, .plan = .uniform(.tcq3r, .tcq3r) };
    const h2 = xl.Header.make(7, u, null);
    try t.expectEqual(@as(u32, 2), h2.version);
    try t.expectEqual(Kind.tcq3r, h2.plan().?.gu[1]);
    try t.expectEqual(@as(u8, 0x93), h2.kinds[0][0]);
}

test "tcq3r: gemv equals a scalar dot of the weights rowCodes gives" {
    var prng = std.Random.DefaultPrng.init(2);
    const rnd = prng.random();
    const rows, const cols = .{ 24, 384 };
    var data: [rows / 8 * 3 * 384]u8 align(64) = undefined;
    var sc: [rows * 3]u16 = undefined;
    randomMat(rnd, .tcq3r, &data, &sc);
    const m = bpx.XMat.init(.tcq3r, rows, cols, &data, &sc);
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    var aq: [cols]i8 align(64) = undefined;
    var sum: [cols / 64]i32 = undefined;
    var as: [cols / 64]f32 = undefined;
    bpx.quantAct(&x, &aq, &sum, &as);
    var y: [rows]f32 = undefined;
    bpx.xmat.gemv(&m, &aq, &sum, &as, &y);
    try t.expect(@abs(y[0]) > 1e-6);
    for (0..rows) |r| {
        var codes: [cols]u8 = undefined;
        m.rowCodes(r, &codes);
        var ref: f64 = 0;
        for (codes, aq, 0..) |c, q, j| {
            const s: f64 = @as(f16, @bitCast(m.scaleAt(r, j / 128) & 0x7FE0));
            ref += s * (@as(f64, @floatFromInt(c)) - Kind.tcq3r.zp()) * @as(f64, @floatFromInt(q)) * as[j / 64];
        }
        try t.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-4 * (1 + @abs(y[r])));
    }
}

/// n tokens of x: in VRAM as int8 (k_xe_quant) and as the CPU makes them.
const Toks = struct { dx: hal.DevPtr, xq: hal.DevPtr, xs: hal.DevPtr, aq: []const [*]const i8, sum: []const [*]const i32, sc: []const [*]const f32 };
fn tokens(a: std.mem.Allocator, rnd: std.Random, x: *xcache.XCache, n: usize) !Toks {
    const H = x.hidden;
    const gpu = x.gpu;
    const v = try a.alloc(f32, n * H);
    for (v) |*q| q.* = rnd.floatNorm(f32);
    const r: Toks = .{ .dx = try gpu.allocF32(n * H), .xq = try gpu.allocF32(n * H / 4), .xs = try gpu.allocF32(n * H / 64), .aq = try a.alloc([*]const i8, n), .sum = try a.alloc([*]const i32, n), .sc = try a.alloc([*]const f32, n) };
    try gpu.put(r.dx, v);
    try x.quantRows(r.dx, r.xq, r.xs, n, null);
    for (0..n) |i| {
        const aq = try a.alignedAlloc(i8, .@"64", H);
        const sum = try a.alloc(i32, H / 64);
        const sc = try a.alloc(f32, H / 64);
        bpx.quantAct(v[i * H ..][0..H], aq, sum, sc);
        @constCast(r.aq)[i] = aq.ptr;
        @constCast(r.sum)[i] = sum.ptr;
        @constCast(r.sc)[i] = sc.ptr;
    }
    return r;
}
fn freeToks(gpu: *Gpu, k: Toks) void {
    for ([_]hal.DevPtr{ k.dx, k.xq, k.xs }) |p| gpu.freeDev(p);
}

const Batch = struct {
    gu: hal.DevPtr,
    aq: hal.DevPtr,
    as: hal.DevPtr,
    grp: hal.DevPtr,
    fn init(gpu: *Gpu, n: usize, I: usize) !Batch {
        return .{ .gu = try gpu.allocF32(n * mh * 2 * I), .aq = try gpu.allocF32(n * mh * I / 4), .as = try gpu.allocF32(n * mh * I / 64), .grp = try gpu.allocF32(1 + n * mh * 18) };
    }
    fn deinit(b: Batch, gpu: *Gpu) void {
        for ([_]hal.DevPtr{ b.gu, b.aq, b.as, b.grp }) |p| gpu.freeDev(p);
    }
};

/// The rows' tables, the kernels' buffers and the CPU's outputs for one shape.
const Bed = struct {
    const E = 8;
    const nmax = 16;
    gpu: *Gpu,
    x: *xcache.XCache,
    b: Batch,
    tk: Toks,
    tbl: hal.DevPtr,
    yk: hal.DevPtr,
    got: []f32,
    want: []f32,
    poison: []u32,

    fn init(a: std.mem.Allocator, rnd: std.Random, x: *xcache.XCache) !Bed {
        const H = x.hidden;
        const gpu = x.gpu;
        const poison = try a.alloc(u32, nmax * mh * H);
        @memset(poison, none);
        return .{ .gpu = gpu, .x = x, .b = try .init(gpu, nmax, x.inter), .tk = try tokens(a, rnd, x, nmax), .tbl = try gpu.allocF32(nmax * (1 + mh)), .yk = try gpu.allocF32(nmax * mh * H), .got = try a.alloc(f32, nmax * mh * H), .want = try a.alloc(f32, E * nmax * H), .poison = poison };
    }
    fn deinit(d: *Bed) void {
        d.b.deinit(d.gpu);
        freeToks(d.gpu, d.tk);
        d.gpu.freeDev(d.tbl);
        d.gpu.freeDev(d.yk);
    }

    /// Every expert on every token on the CPU.
    fn cpu(d: *Bed, bp: bpx.Layer) void {
        for (0..E) |e| {
            var yp: [nmax][*]f32 = undefined;
            for (&yp, 0..) |*p, i| p.* = d.want[(e * nmax + i) * d.x.hidden ..].ptr;
            bpx.expertTokens(bp, e, d.tk.aq, d.tk.sum, d.tk.sc, d.x.inter, &yp, .decode);
            for (yp) |p| if (std.mem.allEqual(f32, p[0..8], 0)) @panic("zero outputs would agree with anything");
        }
    }

    /// Fill what the cache takes of the layer.
    fn fill(d: *Bed, li: usize, bp: bpx.Layer) !void {
        for (0..3) |_| {
            d.x.beginToken();
            for (0..E) |e| if (d.x.lookup(li, e) == null) try d.x.missed(li, e, bp);
            try d.x.flushFills();
        }
    }

    /// The held experts of layer li (all of them, resident) row by row and grouped, against `want`: how many.
    fn check(d: *Bed, li: usize, bp: bpx.Layer, resident: bool) !usize {
        const x = d.x;
        const H = x.hidden;
        const gpu = d.gpu;
        var held: [E]usize = undefined;
        var nh: usize = 0;
        for (0..E) |e| if (resident or x.peek(li, e) != null) {
            held[nh] = e;
            nh += 1;
        };
        if (nh == 0) return 0;
        x.setLayer(bp);
        const pool = if (resident) x.res[li] else x.pool;
        for ([_]usize{ 1, 2, 5, nmax }) |n| {
            var tbl: [nmax * (1 + mh)]u32 = @splat(0);
            var who: [nmax * mh]usize = undefined;
            for (0..n) |i| {
                const cnt = if (n > 2 and i == 1) 0 else @min(nh, 1 + (3 * i + n) % mh);
                tbl[i * (1 + mh)] = @intCast(cnt);
                for (0..cnt) |j| {
                    const e = held[(i + j) % nh];
                    who[i * mh + j] = e;
                    tbl[i * (1 + mh) + 1 + j] = if (resident) @intCast(e) else x.peek(li, e).?;
                }
            }
            try gpu.put(d.tbl, @ptrCast(tbl[0 .. n * (1 + mh)]));
            for ([_]bool{ false, true }) |batched| {
                if (batched and n < 2) continue;
                try gpu.put(d.yk, @ptrCast(d.poison));
                if (batched) {
                    try t.expect(x.canBatchRows(false));
                    try x.hitsRowsBatch(pool, d.tbl, 1 + mh, n, d.tk.xq, d.tk.xs, d.b.gu, d.b.aq, d.b.as, d.b.grp, d.yk, null);
                } else for (0..n) |i| try x.hitsRow(pool, d.tbl + i * (1 + mh) * 4, d.tk.xq + i * H, d.tk.xs + i * (H / 64) * 4, d.yk + i * mh * H * 4);
                try gpu.get(d.got, d.yk);
                for (0..n) |i| for (0..mh) |j| {
                    const g: []const u32 = @ptrCast(d.got[(i * mh + j) * H ..][0..H]);
                    if (j >= tbl[i * (1 + mh)]) {
                        try t.expect(std.mem.allEqual(u32, g, none)); // nothing written past the hits
                        continue;
                    }
                    const e = who[i * mh + j];
                    t.expectEqualSlices(u32, @ptrCast(d.want[(e * nmax + i) * H ..][0..H]), g) catch |er| {
                        std.debug.print("H {d} I {d} layer {d} expert {d} ({t}) token {d} of {d}, resident {}, batched {}, two sizes {}\n", .{ H, x.inter, li, e, bp.gu[e].kind, i, n, resident, batched, x.two != null });
                        return er;
                    };
                };
            }
        }
        return nh;
    }
};

test "the VRAM cache runs tcq3r and tcq4 experts of one layer as the CPU does, bit for bit (slots, resident; 1 to 16 rows)" {
    if (hal.metal or hal.hip) return testkit.skip("no kernels for trellis experts", .{});
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return testkit.noGpu("no device", .{});
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const E = Bed.E;
    const saved = .{ xcache.one_size, xcache.slab_bytes };
    defer {
        xcache.one_size = saved[0];
        xcache.slab_bytes = saved[1];
    }
    xcache.slab_bytes = 4 << 20;
    // the real shape with slots of one size and of two, then small ones
    for ([_][2]usize{ .{ 2048, 512 }, .{ 2048, 512 }, .{ 256, 128 }, .{ 1024, 384 } }, [_]bool{ true, false, true, true }) |shape, one| {
        const H, const I = shape;
        xcache.one_size = one;
        const r = try rig(a, rnd, H, I, E, &.{ null, .{ .tcq3r, .tcq3r }, .{ .tcq3r, .tcq4 }, .{ .tcq4, .tcq4 } });
        const L = r.layers.len;
        const x = (try xcache.XCache.init(gpa, gpu, L, E, H, I, L * E * xcache.XCache.slotBytes(H, I), mh, .{ .fills = E })).?;
        defer x.deinit();
        try x.takeFormats(r.layers);
        if (!x.region.fixed) try t.expectEqual(!one, x.two != null);
        var d = try Bed.init(a, rnd, x);
        defer d.deinit();
        var n: usize = 0;
        for (r.layers, 0..) |ob, li| {
            const bp = ob.?;
            d.cpu(bp);
            try d.fill(li, bp);
            const held = try d.check(li, bp, false);
            if (one) try t.expectEqual(E, held);
            n += held;
            try x.makeResident(li, bp, .experts); // (its slots stay, unused)
            try t.expectEqual(E, try d.check(li, bp, true));
        }
        try t.expect(n >= L * E - 4);
        // fewer slots, then as many as before: what stays, some of it moved between slabs, is still right
        for (x.res) |*p| {
            hal.Backend.syncStream(gpu.stream) catch {};
            hal.Backend.free(p.*);
            p.* = 0;
        }
        for ([_]usize{ 5, 7, 2, E }) |q| {
            try x.setQuota(0, q);
            var left: usize = 0;
            for (r.layers, 0..) |ob, li| {
                d.cpu(ob.?);
                left += try d.check(li, ob.?, false);
                try d.fill(li, ob.?);
                _ = try d.check(li, ob.?, false);
            }
            try t.expect(left > 0);
        }
        // a resize that fails once the new slot numbers are in keeps them (they were freed: deinit's double free)
        if (x.two != null) {
            xcache.fail_copy = 0;
            defer xcache.fail_copy = null;
            var failed = false;
            for ([_]usize{ 2, E, 1, E / 2, 3, E }) |q| { // until one of them has an entry to move
                x.setQuota(0, q) catch |e| {
                    try t.expectEqual(error.GpuTransferFailed, e);
                    failed = true;
                    break;
                };
                for (r.layers, 0..) |ob, li| {
                    d.cpu(ob.?);
                    try d.fill(li, ob.?);
                }
            }
            try t.expect(failed);
            try t.expectEqual(x.s.total(), x.phys.len);
        }
        try t.expect(!gpu.failed);
    }
}

test "a wide layer: halves of any two of bp2, tcq3r, tcq4, q6 and q8s; alike experts keep their own kernels" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(1);
    const r = try rig(a, prng.random(), 256, 128, 8, &.{ wide_mark, .{ .bp2, .tcq3r }, .{ .tcq3r, .tcq4 }, .{ .q8s, .q8s }, .{ .bp2, .q6 }, .{ .tcq3r, .q8s }, null });
    const m = r.layers;
    try t.expect(bpx.isWide(m[0].?) and m[0].?.cacheable_.?);
    // alike, but tcq3r beside a format that is no trellis: no other kernels
    try t.expect(bpx.isWide(m[1].?) and bpx.isWide(m[5].?));
    for ([_]usize{ 2, 3, 4, 6 }) |li| try t.expect(!bpx.isWide(m[li].?) and m[li].?.cacheable_.?);
    try t.expectEqual(@as(u6, 0o01), bpx.wideCode(m[1].?, 0));
    try t.expectEqual(@as(u6, 0o14), bpx.wideCode(m[5].?, 0));
    // a half in a format the wide kernels lack leaves the layer to the CPU
    const n = try rig(a, prng.random(), 256, 128, 8, &.{.{ .bp2, .q4 }});
    var two = n.layers[0].?;
    var gu = try a.dupe(bpx.XMat, two.gu);
    gu[1] = m[2].?.gu[1];
    two.gu = gu;
    two.cacheable_ = null;
    try t.expect(!bpx.isWide(two) and !bpx.cacheable(two));
}

test "a wide layer: the plan counts its packed bytes and puts every layer in VRAM when they fit" {
    if (hal.metal or hal.hip or hal.vulkan()) return testkit.skip("wide layers are CUDA's", .{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(1);
    const E = 8;
    const r = try rig(a, prng.random(), 2048, 512, E, &.{ wide_mark, wide_mark, wide_mark, wide_mark });
    const L = r.layers.len;
    const Lay = struct { moe: struct { bp: ?bpx.Layer } };
    var ls: [4]Lay = undefined;
    for (&ls, r.layers) |*v, b| v.* = .{ .moe = .{ .bp = b } };
    const model: struct { layers: []Lay } = .{ .layers = &ls };
    const widest = bpx.widest(model);
    try t.expectEqual([2]u8{ 8, 8 }, widest);
    var packed_: u64 = 0;
    for (r.layers) |b| packed_ += xcache.XCache.residentBytes(2048, 512, widest, b.?);
    const mean = xcache.XCache.planBytes(2048, 512, model);
    try t.expect(mean < xcache.XCache.slotBytesBits(2048, 512, widest));
    try t.expect(L * E * mean >= packed_ and L * E * mean < packed_ + L * E * 256);
    const z: placement.Sizes = .{ .trunk = .{ 0, 0, 0 }, .mirror_tok = 0, .mtp_dense = 0, .mtp_tok = 0, .slot = mean, .layers = L, .experts = E, .experts_file = 0, .conv_tok = 0, .conv_fixed = 0 };
    try t.expectEqual(L, placement.split(z, L * E * mean, .{}).layers);
    try t.expect(placement.split(z, L * E * mean - 1, .{}).layers < L);
}

test "the VRAM cache runs wide layers as the CPU does, bit for bit (every pair of bp2, tcq3r, tcq4, q6, q8s; slots, packed resident layers)" {
    if (hal.metal or hal.hip or hal.vulkan()) return testkit.skip("wide layers are CUDA's", .{});
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return testkit.noGpu("no device", .{});
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(13);
    const rnd = prng.random();
    const E = Bed.E;
    const saved = .{ xcache.one_size, xcache.slab_bytes };
    defer {
        xcache.one_size = saved[0];
        xcache.slab_bytes = saved[1];
    }
    for ([_][2]usize{ .{ 2048, 512 }, .{ 2048, 512 }, .{ 256, 128 }, .{ 1024, 384 } }, [_]bool{ true, false, true, false }, [_]usize{ 4 << 20, 4 << 20, 4 << 20, 4 << 20 }) |shape, one, slab| {
        xcache.slab_bytes = slab; // (several slabs a class, and each class at least one)
        const H, const I = shape;
        xcache.one_size = one;
        // wide layers beside a tcq3r/tcq4 one and a uniform bp3/q4 one, which keep their own kernels in the same pool
        const r = try rig(a, rnd, H, I, E, &.{ wide_mark, null, wide_mark, .{ .bp3, .q4 }, .{ .q6, .q6 }, wide_mark, .{ .bp2, .tcq3r }, wide_mark });
        const L = r.layers.len;
        try t.expect(bpx.isWide(r.layers[0].?) and !bpx.isWide(r.layers[1].?) and !bpx.isWide(r.layers[4].?) and bpx.isWide(r.layers[6].?));
        const x = (try xcache.XCache.init(gpa, gpu, L, E, H, I, L * E * xcache.XCache.slotBytesBits(H, I, .{ 8, 8 }), mh, .{ .fills = E, .bits = .{ 8, 8 } })).?;
        defer x.deinit();
        try x.takeFormats(r.layers);
        if (!x.region.fixed) try t.expectEqual(!one, x.two != null);
        if (x.two) |w| try t.expectEqual(@as(usize, 15), w.sh.n);
        var d = try Bed.init(a, rnd, x);
        defer d.deinit();
        var n: usize = 0;
        for (r.layers, 0..) |ob, li| {
            const bp = ob.?;
            d.cpu(bp);
            try d.fill(li, bp);
            const held = try d.check(li, bp, false);
            if (one) try t.expectEqual(E, held);
            n += held;
            try x.makeResident(li, bp, .experts);
            try t.expectEqual(E, try d.check(li, bp, true));
        }
        // (fifteen sizes in whole slabs: a class may end a slab short)
        try t.expect(n >= if (one) L * E - 4 else L * E * 3 / 4);
        // a wide resident layer takes its experts' own bytes, not a slot each
        const packed_ = xcache.XCache.residentBytes(H, I, .{ 8, 8 }, r.layers[0].?);
        try t.expectEqual(packed_, x.rlen[0]);
        try t.expect(packed_ < E * x.slot_bytes);
        for (x.res) |*p| {
            hal.Backend.syncStream(gpu.stream) catch {};
            hal.Backend.free(p.*);
            p.* = 0;
        }
        for ([_]usize{ 5, 7, 2, E }) |q| {
            try x.setQuota(0, q);
            var left: usize = 0;
            for (r.layers, 0..) |ob, li| {
                d.cpu(ob.?);
                left += try d.check(li, ob.?, false);
                try d.fill(li, ob.?);
                _ = try d.check(li, ob.?, false);
            }
            try t.expect(left > 0);
        }
        try t.expect(!gpu.failed);
    }
}

/// The wide tiny model's experts as random tcq3r and tcq4 ones, both in every layer (from `seed`).
pub fn trellisFile(w: *det.Wide, rotation: ?u64, seed: u64) !void {
    const k = [_]Kind{ .tcq3r, .tcq4, .tcq3r };
    return kindsFile(w, rotation, seed, &k, &k);
}

/// The wide tiny model with expert e of every layer in gu[e % gu.len] and dn[e % dn.len], random weights.
pub fn kindsFile(w: *det.Wide, rotation: ?u64, seed: u64, gu: []const Kind, dn: []const Kind) !void {
    const a = w.arena.allocator();
    var l = bpx.Layout.forModel(&w.model);
    const n = l.layers * l.experts;
    const ge = try a.alloc(Kind, n);
    const de = try a.alloc(Kind, n);
    for (ge, de, 0..) |*g, *d, i| {
        g.* = gu[i % gu.len];
        d.* = dn[i % dn.len];
    }
    l.plan.gu_e = ge;
    l.plan.dn_e = de;
    for (0..l.layers) |li| {
        l.plan.gu[li] = ge[li * l.experts];
        l.plan.dn[li] = de[li * l.experts];
    }
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    @memset(bytes, 0);
    const h = xl.Header.make(@import("../loading/file/xfile.zig").fingerprint(&w.model), l, rotation);
    @memcpy(bytes[0..@sizeOf(xl.Header)], std.mem.asBytes(&h));
    xl.Header.writeKindTable(l, bytes[@sizeOf(xl.Header)..][0 .. n * 2]);
    var prng = std.Random.DefaultPrng.init(seed);
    for (0..l.layers) |li| for (0..l.experts) |e| {
        const gs: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.guScalesAt(li, e)));
        const ds: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.dnScalesAt(li, e)));
        randomMat(prng.random(), l.guKind(li, e), bytes[l.guPlanesAt(li, e)..][0..l.guExp(li, e)], gs[0..l.guScales()]);
        randomMat(prng.random(), l.dnKind(li, e), bytes[l.dnDataAt(li, e)..][0..l.dnExp(li, e)], ds[0..l.dnScales()]);
    };
    try bpx.attach(&w.model, bytes);
}

test "a whole model with tcq3r and tcq4 experts decodes on the GPU's cache as with every expert on the CPU, bit for bit" {
    if (hal.metal or hal.hip) return testkit.skip("no kernels for trellis experts", .{});
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return testkit.noGpu("no device", .{});
    defer gpu.deinit();
    const xroute = @import("../choosing/xroute.zig");
    const saved = .{ xcache.one_size, xroute.on };
    defer {
        xcache.one_size = saved[0];
        xroute.on = saved[1];
        det.all_resident = false;
    }
    const pool = try @import("../../hardware/cpu/pool.zig").Pool.create(gpa, t.io, 4);
    defer pool.destroy();
    for ([_]?u64{ null, 0x5eed }) |rotation| {
        var w: det.Wide = undefined;
        try w.init();
        defer w.deinit();
        try trellisFile(&w, rotation, 5);
        _ = try @import("../loading/offload.zig").upload(gpu, &w.model, .{ .reserve = 0 });
        const off = try det.run(&w, gpu, pool, 0, null);
        defer gpa.free(off);
        for ([_]usize{ 2, 5, 8 }) |slots| for ([_]bool{ true, false }) |one| for ([_]bool{ false, true }) |routed| {
            xcache.one_size = one; // (two sizes: a pool this small is one slab, all slots of one size)
            xroute.on = routed; // the GPU looks the slots up
            var s: [2]u64 = undefined;
            const on = try det.run(&w, gpu, pool, slots, &s);
            defer gpa.free(on);
            try t.expect(s[0] > 0 and (det.last_xr[0] > 0) == (routed and !hal.vulkan())); // experts ran on the GPU (routed by it on CUDA)
            try t.expectEqualSlices(u32, @ptrCast(off), @ptrCast(on));
        };
        det.all_resident = true; // routed on the GPU, the tables naming experts
        const res = try det.run(&w, gpu, pool, 0, null);
        det.all_resident = false;
        defer gpa.free(res);
        try t.expectEqualSlices(u32, @ptrCast(off), @ptrCast(res));
    }
    try t.expect(!gpu.failed);
}

test "a whole model with halves in bp2, tcq3r, tcq4, q6 and q8s in every layer decodes on the GPU's cache as with every expert on the CPU, bit for bit" {
    if (hal.metal or hal.hip or hal.vulkan()) return testkit.skip("wide layers are CUDA's", .{});
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return testkit.noGpu("no device", .{});
    defer gpu.deinit();
    const xroute = @import("../choosing/xroute.zig");
    const saved = .{ xcache.one_size, xroute.on, det.cache_opts, xcache.slab_bytes };
    defer {
        xcache.one_size = saved[0];
        xroute.on = saved[1];
        det.cache_opts = saved[2];
        xcache.slab_bytes = saved[3];
        det.all_resident = false;
    }
    det.cache_opts.bits = .{ 8, 8 };
    const pool = try @import("../../hardware/cpu/pool.zig").Pool.create(gpa, t.io, 4);
    defer pool.destroy();
    for ([_]?u64{ null, 0x5eed }) |rotation| {
        var w: det.Wide = undefined;
        try w.init();
        defer w.deinit();
        try kindsFile(&w, rotation, 7, &wide_kinds, &(wide_kinds ++ .{ .tcq3r, .tcq4 }));
        for (w.model.layers) |*l| try t.expect(bpx.isWide(l.moe.bp.?) and bpx.cacheable(l.moe.bp.?));
        _ = try @import("../loading/offload.zig").upload(gpu, &w.model, .{ .reserve = 0 });
        const off = try det.run(&w, gpu, pool, 0, null);
        defer gpa.free(off);
        for ([_]usize{ 2, 5, 8 }) |slots| for ([_]bool{ true, false }) |one| for ([_]bool{ false, true }) |routed| {
            xcache.one_size = one;
            xroute.on = routed;
            var s: [2]u64 = undefined;
            const on = try det.run(&w, gpu, pool, slots, &s);
            defer gpa.free(on);
            try t.expect(s[0] > 0 and (det.last_xr[0] > 0) == routed);
            try t.expectEqualSlices(u32, @ptrCast(off), @ptrCast(on));
        };
        det.all_resident = true; // routed on the GPU, the tables naming experts, the layers packed
        const res = try det.run(&w, gpu, pool, 0, null);
        det.all_resident = false;
        defer gpa.free(res);
        try t.expectEqualSlices(u32, @ptrCast(off), @ptrCast(res));
    }
    try t.expect(!gpu.failed);
}

// ZINC_XMIX_BENCH=1: microseconds an expert (gate_up, act, down) by format, on weights read once in a while (cold: past
// the card's L2, as in decode) and over and over (hot), one word and rounds of 2, 4 and 8.
test "expert kernels by format: microseconds an expert on the GPU" {
    if (std.c.getenv("ZINC_XMIX_BENCH") == null) return testkit.skip("ZINC_XMIX_BENCH=1 only", .{});
    const gpa = t.allocator;
    const gpu = try Gpu.init(gpa, 0);
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    const H = 2048;
    const I = 512;
    const slot = xcache.XCache.slotBytes(H, I);
    const S = 512; // slots: 830 MB, far past any L2
    try testkit.needVram(1400);
    const x = (try xcache.XCache.init(gpa, gpu, 1, S, H, I, S * slot, mh, .{})).?;
    defer x.deinit();
    { // random bytes are valid tiles of every format; the scales' exponents must be sane
        const buf = try a.alloc(u8, slot);
        for (0..S) |s| {
            rnd.bytes(buf);
            for ([_][2]usize{ .{ x.off[1], x.off[2] }, .{ x.off[3], x.slot_bytes } }) |r| for (std.mem.bytesAsSlice(u16, @as([]align(2) u8, @alignCast(buf[r[0]..r[1]])))) |*v| {
                v.* = 0x1400 | (v.* & 0x7FF) | (v.* & 0x801F);
            };
            try hal.Backend.upload(x.pool + s * x.stride, buf, gpu.stream);
            try hal.Backend.syncStream(gpu.stream);
        }
    }
    const nmax = 8;
    const tk = try tokens(a, rnd, x, nmax);
    defer freeToks(gpu, tk);
    const b = try Batch.init(gpu, nmax, I);
    defer b.deinit(gpu);
    const yk = try gpu.allocF32(nmax * mh * H);
    defer gpu.freeDev(yk);
    const T = 64; // tables, each its own experts: 64 x 8 slots
    const tb = try gpu.allocF32(T * nmax * (1 + mh));
    defer gpu.freeDev(tb);
    const Case = struct { name: []const u8, gu: Kind, dn: Kind, mix: bool = false };
    const cases = [_]Case{ .{ .name = "bp3 + q4 (today)", .gu = .bp3, .dn = .q4 }, .{ .name = "q4 + q4", .gu = .q4, .dn = .q4 }, .{ .name = "tcq4", .gu = .tcq4, .dn = .tcq4 }, .{ .name = "tcq3r", .gu = .tcq3r, .dn = .tcq3r }, .{ .name = "1 tcq4 : 3 tcq3r", .gu = .tcq3r, .dn = .tcq3r, .mix = true } };
    var d1: [1]u8 align(64) = undefined;
    var s1: [1]u16 = undefined;
    std.debug.print("us an expert and row (gate_up + act + down), median of 9; rounds: every row its own 8 experts / 3 of them every row's / all 8\n", .{});
    for (cases) |c| {
        const gx = [1]bpx.XMat{.init(c.gu, 8, 128, &d1, &s1)};
        const dx = [1]bpx.XMat{.init(c.dn, 8, 128, &d1, &s1)};
        const bp: bpx.Layer = .{ .gu = &gx, .dn = &dx, .mix_ = c.gu == .tcq3r };
        if (bpx.onMix(bp)) try x.mixKernels();
        x.setLayer(bp);
        if (c.mix) {
            x.fm = .{ Kind.tcq3r.gpuFmt(), Kind.tcq4.gpuFmt() };
            x.fd = x.fm;
        }
        std.debug.print("{s:<18}", .{c.name});
        for ([_]bool{ true, false }) |hot| for ([_]usize{ 1, 2, 4, 8 }) |n| for ([_]usize{ 0, 3, mh }) |same| { // of a row's 8, the experts every row has
            if (n == 1 and same > 0 or hot and n > 1) continue; // (hot and cold differ little: the tiles are read once a launch)
            const tbl = try a.alloc(u32, T * nmax * (1 + mh));
            for (0..T) |ti| for (0..n) |i| {
                const row = tbl[(ti * n + i) * (1 + mh) ..][0 .. 1 + mh];
                row[0] = mh;
                for (row[1..], 0..) |*s, j| {
                    const id: usize = (if (hot) 0 else ti * mh * n) + (if (j < same) 0 else i * mh) + j;
                    s.* = @as(u32, @intCast(id * 7 % S)) | if (c.mix and j % 4 == 1) @as(u32, 1) << 30 else 0;
                }
            };
            try gpu.put(tb, @ptrCast(tbl[0 .. T * n * (1 + mh)]));
            var us: [9]f64 = undefined;
            const t_warm = Gpu.now(); // the card's clocks up
            while (Gpu.now() - t_warm < 50_000_000) {
                for (0..8) |_| try x.hitsRow(x.pool, tb, tk.xq, tk.xs, yk);
                try hal.Backend.syncStream(gpu.stream);
            }
            for (&us) |*u| {
                try hal.Backend.syncStream(gpu.stream);
                const t0 = Gpu.now();
                for (0..T) |ti| {
                    const tp = tb + ti * n * (1 + mh) * 4;
                    if (n == 1) try x.hitsRow(x.pool, tp, tk.xq, tk.xs, yk) else try x.hitsRowsBatch(x.pool, tp, 1 + mh, n, tk.xq, tk.xs, b.gu, b.aq, b.as, b.grp, yk, null);
                }
                try hal.Backend.syncStream(gpu.stream);
                u.* = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3 / @as(f64, @floatFromInt(T * n * mh));
            }
            std.mem.sort(f64, &us, {}, std.sort.asc(f64));
            if (n == 1) std.debug.print(" | {s} 1: {d:.2}", .{ if (hot) "hot" else "cold", us[4] }) else if (same == 0) std.debug.print("  {d}: {d:.2}", .{ n, us[4] }) else std.debug.print("/{d:.2}", .{us[4]});
        };
        std.debug.print("\n", .{});
    }
}
