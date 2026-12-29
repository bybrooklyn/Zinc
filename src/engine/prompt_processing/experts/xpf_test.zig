//! Streamed prefill experts (xpf.zig) against the CPU's bitplane kernels, small shapes.
const std = @import("std");
pub const testing = std.testing;
const hal = @import("../../hardware/hal.zig");
const bpx = @import("../../experts/loading/bpx.zig");
const rot = @import("../../experts/loading/rot.zig");
const moe = @import("../../experts/choosing/moe.zig");
const xpf = @import("xpf.zig");
const xhot = @import("xhot.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
const xcache = @import("../../experts/vram_cache/xcache.zig");

pub const H = 256;
pub const I = 128;
pub const E = 8;
pub const K = 2;
pub const L = 3;
pub const N = 80;
const seed = 77;

pub const Rig = struct {
    bytes: []align(4096) u8,
    layers: [L]?bpx.Layer,
};

/// Three layers in the file layout, the middle one rotated.
pub fn rig(a: std.mem.Allocator, rnd: std.Random) !Rig {
    return rigOf(a, rnd, .bp3, .q4);
}

/// Any bits are a trellis code; scales as weights of about 0.05 (tcq3r's with any start state).
fn randomTrellis(rnd: std.Random, k: bpx.Kind, data: []u8, scales: []u16) void {
    rnd.bytes(data);
    for (scales) |*v| v.* = @bitCast(@as(f16, @floatCast(0.0008 + 0.0008 * rnd.float(f32))));
    if (k == .tcq3r) for (scales) |*v| {
        v.* = (v.* & 0x7FE0) | (rnd.int(u16) & 0x801F); // (& and | bind alike)
    };
}

/// rig with every layer's gate_up and down in formats gu, dn.
pub fn rigOf(a: std.mem.Allocator, rnd: std.Random, gu: bpx.Kind, dn: bpx.Kind) !Rig {
    return rigPlan(a, rnd, .uniform(gu, dn));
}

/// Layers of tcq3r experts with a tcq4 one here and there.
pub fn rigMixed(a: std.mem.Allocator, rnd: std.Random) !Rig {
    const ks = try a.alloc(bpx.Kind, L * E);
    for (ks, 0..) |*k, i| k.* = if (i % 3 == 1) .tcq4 else .tcq3r;
    var p: bpx.Plan = .{ .gu_e = ks, .dn_e = ks };
    for (0..L) |li| {
        p.gu[li] = ks[li * E];
        p.dn[li] = ks[li * E];
    }
    return rigPlan(a, rnd, p);
}

fn rigPlan(a: std.mem.Allocator, rnd: std.Random, plan: bpx.Plan) !Rig {
    const l: bpx.Layout = .{ .layers = L, .experts = E, .hidden = H, .inter = I, .plan = plan };
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    @memset(bytes, 0);
    var r: Rig = .{ .bytes = bytes, .layers = undefined };
    const wg = try a.alloc(f32, 2 * I * H);
    const wd = try a.alloc(f32, H * I);
    for (0..L) |li| {
        const rt: ?rot.Rot = if (li == 1) try rot.Rot.init(a, seed, li, H, I) else null;
        for (0..E) |e| {
            for (wg) |*v| v.* = rnd.floatNorm(f32) * 0.05;
            for (wd) |*v| v.* = rnd.floatNorm(f32) * 0.05;
            const gs: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.guScalesAt(li, e)));
            const ds: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.dnScalesAt(li, e)));
            const gu = l.guKind(li, e);
            const dn = l.dnKind(li, e);
            if (gu.rowTrellis()) randomTrellis(rnd, gu, bytes[l.guPlanesAt(li, e)..][0..l.guExp(li, e)], gs[0..l.guScales()]) else _ = bpx.quantExpertKind(null, Mat{ .enc = .f32, .rows = 2 * I, .cols = H, .data = std.mem.sliceAsBytes(wg) }, 0, 2 * I, gu, null, if (rt) |x| x.gu else null, bytes[l.guPlanesAt(li, e)..][0..l.guPlanes(li)], gs[0..l.guScales()]);
            if (dn.rowTrellis()) randomTrellis(rnd, dn, bytes[l.dnDataAt(li, e)..][0..l.dnExp(li, e)], ds[0..l.dnScales()]) else _ = bpx.quantExpertKind(null, Mat{ .enc = .f32, .rows = H, .cols = I, .data = std.mem.sliceAsBytes(wd) }, 0, H, dn, null, if (rt) |x| x.dn else null, bytes[l.dnDataAt(li, e)..][0..l.dnData(li)], ds[0..l.dnScales()]);
        }
        r.layers[li] = try bpx.layerAt(a, bytes, l, li, if (li == 1) seed else null);
    }
    return r;
}

pub const Chunk = struct { b: moe.Batch, x: []f32 };

/// n tokens of random x, each routed to K distinct experts: expert 2 takes most tokens
/// (several work items), expert 5 none.
pub fn chunk(a: std.mem.Allocator, rnd: std.Random, n: usize) !Chunk {
    var b: moe.Batch = undefined;
    b.sel = try a.alloc(u32, n * K);
    b.wts = try a.alloc(f32, n * K);
    b.order = try a.alloc(u32, n * K);
    b.start = try a.alloc(u32, E + 1);
    for (0..n) |t| {
        const e0: u32 = if (rnd.float(f32) < 0.9) 2 else notFive(rnd);
        var e1 = notFive(rnd);
        while (e1 == e0) e1 = notFive(rnd);
        b.sel[t * K] = e0;
        b.sel[t * K + 1] = e1;
        const w = rnd.float(f32);
        b.wts[t * K] = w;
        b.wts[t * K + 1] = 1 - w;
    }
    moe.sortSlots(&b, n * K, E);
    const x = try a.alloc(f32, n * H);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    return .{ .b = b, .x = x };
}

fn notFive(rnd: std.Random) u32 {
    const e = rnd.uintLessThan(u32, E - 1);
    return if (e >= 5) e + 1 else e;
}

/// The CPU's sum over the slots whose expert is in `ids` (null: all).
pub fn cpuRef(a: std.mem.Allocator, l: bpx.Layer, c: Chunk, n: usize, ids: ?[]const u16) ![]f32 {
    const out = try a.alloc(f32, n * H);
    @memset(out, 0);
    for (0..n * K) |slot| {
        const e = c.b.sel[slot];
        if (ids) |d| if (std.mem.indexOfScalar(u16, d, @intCast(e)) == null) continue;
        const t = slot / K;
        var xr: [H]f32 align(64) = c.x[t * H ..][0..H].*;
        var aq: [H]i8 align(64) = undefined;
        var sum: [H / bpx.ag]i32 = undefined;
        var s: [H / bpx.ag]f32 = undefined;
        bpx.quantRot(bpx.guSigns(l), &xr, &aq, &sum, &s);
        var y: [H]f32 = undefined;
        bpx.expertTokens(l, e, &.{&aq}, &.{&sum}, &.{&s}, I, &.{&y}, .prefill);
        for (out[t * H ..][0..H], y) |*o, v| o.* += c.b.wts[slot] * v;
    }
    return out;
}

pub fn relErr(want: []const f32, got: []const f32) f64 {
    var num: f64 = 0;
    var den: f64 = 0;
    for (want, got) |w, g| {
        num += (w - g) * (w - g);
        den += w * w;
    }
    return @sqrt(num / den);
}

pub fn run(gpu: *Gpu, x: *xpf.XPf, a: std.mem.Allocator, r: Rig, c: Chunk, n: usize, li: usize) ![]f32 {
    const xd = try gpu.allocF32(n * H);
    defer gpu.freeDev(xd);
    const yd = try gpu.allocF32(n * H);
    defer gpu.freeDev(yd);
    try gpu.put(xd, c.x);
    try x.launch(li, &c.b, n, xd);
    const acc = x.eg < E;
    if (acc) try gpu.put(yd, try cpuRef(a, r.layers[li].?, c, n, x.cpuIds(li)));
    try x.finish(n, yd, acc);
    const got = try a.alloc(f32, n * H);
    try gpu.get(got, yd);
    return got;
}

test "experts the VRAM cache holds are not re-copied: device copies, bit-identical" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(21);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const c = try chunk(a, rnd, N);
    // the decode cache, layer 0 resident (every expert held), layer 1 slots for 2
    const saved_slab = xcache.slab_bytes;
    xcache.slab_bytes = 1 << 16;
    defer xcache.slab_bytes = saved_slab;
    const sb = xcache.XCache.slotBytesBits(H, I, .{ 3, 4 }); // the rig's BP3/Q4 experts (the streamer's spans)
    const xcch = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 2 * L * sb, K, .{ .res_layers = 1, .bits = .{ 3, 4 } })).?;
    defer xcch.deinit();
    try xcch.makeResident(0, r.layers[0].?, .experts);
    // fill two slots of layer 2 through the cache's own miss/fill path
    try xcch.missed(2, 1, r.layers[2].?);
    try xcch.missed(2, 3, r.layers[2].?);
    _ = xcch.decide();
    try xcch.flushFills();
    for ([_]bool{ true, false }) |pin| {
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = pin, .cpu = 0, .mb = 64 })).?;
        defer x.deinit();
        if (x.stager) |st| st.step = 5000;
        // baseline: no cache attached, every expert streams from RAM
        try testing.expect(try x.begin(N));
        // the baseline copies the whole chunk's layers ahead (begin seeks layer 0)
        var bl: [L][]f32 = undefined;
        for (0..L) |li| bl[li] = try run(gpu, x, a, r, c, N, li);
        const c0 = x.copied;
        const base = try run(gpu, x, a, r, c, N, 0);
        try testing.expectEqual(x.reused, 0);
        _ = c0;
        // attach the cache: layer 0 resident (all held), layer 2 two slots (experts 1, 3)
        x.attachCache(cacheOf(xcch));
        defer x.attachCache(null);
        try x.share(x.eg - 1); // drains the copies in flight (a new chunk from the cache)
        try x.share(x.eg + 1);
        // a warm pass (pieces still in flight from the baseline go unused), then the
        // measured one: between two begins exactly one cycle of pieces issues
        for (0..2) |pass| {
            try testing.expect(try x.begin(N));
            const r1 = x.reused;
            const c1 = x.copied;
            var got: [L][]f32 = undefined;
            for (0..L) |li| got[li] = try run(gpu, x, a, r, c, N, li);
            if (pass == 0) continue;
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(base), std.mem.sliceAsBytes(got[0]));
            try testing.expect(try x.begin(N));
            // one cycle: layer 0's E experts and layer 2's two slots reused, the rest
            // (layer 1's E and layer 2's other E-2) streamed from RAM
            try testing.expectEqual(@as(u64, E + 2), x.reused - r1);
            try testing.expectEqual(@as(u64, (L * E - (E + 2)) * sb), x.copied - c1);
            // the slot layer (2) and the streamed rotated one (1): bit-identical too
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(bl[1]), std.mem.sliceAsBytes(got[1]));
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(bl[2]), std.mem.sliceAsBytes(got[2]));
        }
    }
}

/// The streamer's view of an XCache, as prefill_dev.cacheSrc builds it.
pub fn cacheOf(xcch: *xcache.XCache) xpf.CacheSrc {
    const Ad = struct {
        fn held(ctx: *anyopaque, li: usize, e: usize) ?@import("../../hardware/hal.zig").DevPtr {
            const p: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return p.held(li, e);
        }
        fn share(ctx: *anyopaque, li: usize) f32 {
            const p: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return p.heldShare(li); // occupancy (landed slots), not the quota
        }
        fn ready(ctx: *anyopaque) anyerror!void {
            const p: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return p.waitFills();
        }
        fn tight(ctx: *anyopaque, li: usize) bool {
            const p: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return p.tight(li);
        }
    };
    return .{ .ctx = xcch, .held = Ad.held, .held_share = Ad.share, .ready = Ad.ready, .tight = Ad.tight };
}

test "a fill still uploading is not what the streamer copies (D3 fills, B3 reuse)" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(22);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const c = try chunk(a, rnd, N);
    const saved_slab = xcache.slab_bytes;
    xcache.slab_bytes = 1 << 16;
    defer xcache.slab_bytes = saved_slab;
    const sb = xcache.XCache.slotBytesBits(H, I, .{ 3, 4 });
    for ([_]bool{ true, false }) |pin| {
        const xcch = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 2 * L * sb, K, .{ .bits = .{ 3, 4 } })).?;
        defer xcch.deinit();
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = pin, .cpu = 0, .mb = 64 })).?;
        defer x.deinit();
        if (x.stager) |st| st.step = 5000;
        try testing.expect(try x.begin(N));
        var bl: [L][]f32 = undefined;
        for (0..L) |li| bl[li] = try run(gpu, x, a, r, c, N, li);
        x.attachCache(cacheOf(xcch));
        defer x.attachCache(null);
        try x.share(x.eg - 1); // drain and rewind: the next begin issues every piece anew
        try x.share(x.eg + 1);
        // the main stream busy 200 ms: the fills below wait on its tail (fmain), so they
        // land only after it. begin queues the first two layers' pieces at once (the ring
        // holds 2 * ppl), so layer 0's slots are what a copy stream would read too early.
        try gpu.spinNs(200_000_000);
        try xcch.missed(0, 1, r.layers[0].?);
        try xcch.missed(0, 3, r.layers[0].?);
        _ = xcch.decide();
        try xcch.flushFills();
        try testing.expect(try x.begin(N));
        var got: [L][]f32 = undefined;
        for (0..L) |li| got[li] = try run(gpu, x, a, r, c, N, li);
        try testing.expect(x.reused >= 2);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(bl[0]), std.mem.sliceAsBytes(got[0]));
    }
}

test "streamed experts match the CPU's, plain and rotated, pinned and staged, with a CPU share" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    var worst: f64 = 0;
    defer std.debug.print("streamed experts vs CPU: relative difference at most {d:.4}\n", .{worst});
    for ([_]bool{ true, false }) |pin| for ([_]f32{ 0, 0.25 }) |cpu| {
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = pin, .cpu = cpu, .mb = 64 })).?;
        defer x.deinit();
        try testing.expectEqual(pin, x.stager == null);
        if (x.stager) |st| st.step = 5000; // several staging buffers a span
        // three chunks: the second skips layer 1 (its copies in flight go unused), the
        // third comes after the VRAM was given back
        for (0..3) |round| {
            const n: usize = if (round == 1) 17 else N;
            if (round == 2) x.release();
            if (round == 1) try x.share(E - 3); // a new share between chunks (drains the copies)
            try testing.expect(try x.begin(n));
            for (0..L) |li| {
                if (round == 1 and li == 1) continue;
                const c = try chunk(a, rnd, n);
                const want = try cpuRef(a, r.layers[li].?, c, n, null);
                const e = relErr(want, try run(gpu, x, a, r, c, n, li));
                worst = @max(worst, e);
                if (e >= 0.03) std.debug.print("pin {} cpu {d} layer {d}: relative difference {d:.4}\n", .{ pin, cpu, li, e });
                try testing.expect(e < 0.03);
            }
        }
    };
}

fn grantMin(min: u64, _: u64) u64 {
    return min;
}

test "the tensor-core expert tiles give the dp4a tiles' floats, plain and rotated" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!gpu.hasTc()) return error.SkipZigTest;
    const g = @import("../../hardware/gpu.zig");
    defer g.tc_off = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    for (0..2) |li| {
        const c = try chunk(a, rnd, N);
        var got: [2][]f32 = undefined;
        for (&got, [_]bool{ false, true }) |*out, off| {
            g.tc_off = off; // read at init: the tiles' kernels
            const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 })).?;
            defer x.deinit();
            out.* = try run(gpu, x, a, r, c, N, li);
        }
        try testing.expectEqualSlices(f32, got[1], got[0]); // bit for bit
    }
}

test "the GEMMs decode the tiles exactly; the smallest ring the planner can grant streams" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    xpf.planner = grantMin;
    defer xpf.planner = null;
    xpf.XPf.no_alias_gu = true;
    defer xpf.XPf.no_alias_gu = false;
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 })).?;
    defer x.deinit();
    try testing.expectEqual(x.ppl, x.R); // the floor: a layer
    const c = try chunk(a, rnd, N);
    const l = r.layers[0].?;
    _ = try run(gpu, x, a, r, c, N, 0);
    // gate_up and down from the kernels' own int8 inputs, in floats on the host
    const P = N * K;
    const xq = try a.alloc(f32, N * H / 4);
    const xs = try a.alloc(f32, N * H / 64);
    const gu = try a.alloc(f32, P * 2 * I);
    const aq = try a.alloc(f32, P * I / 4);
    const as = try a.alloc(f32, P * I / 64);
    const yk = try a.alloc(f32, P * H);
    for ([_][]f32{ xq, xs, gu, aq, as, yk }, [_]u64{ x.xq, x.xs, x.gu, x.aq, x.as, x.yk }) |h, d| try gpu.get(h, d);
    const xi: []const i8 = @ptrCast(xq);
    const ai: []const i8 = @ptrCast(aq);
    var codes: [H]u8 = undefined;
    for (0..P) |p| {
        const slot = c.b.order[p];
        const e = c.b.sel[slot];
        const t = slot / K;
        for (0..2 * I) |row| {
            bpx.bp3Row(&l.gu[e].asBp3(), row, codes[0..H]);
            const want = dot(codes[0..H], 3.5, l.gu[e].scales, row, xi[t * H ..][0..H], xs[t * H / 64 ..]);
            try testing.expectApproxEqAbs(want, gu[p * 2 * I + row], 1e-4 * (1 + @abs(want)));
        }
        for (0..H) |row| {
            bpx.q4Row(&l.dn[e].asQ4(), row, codes[0..I]);
            const want = dot(codes[0..I], 7.5, l.dn[e].scales, row, ai[p * I ..][0..I], as[p * I / 64 ..]);
            try testing.expectApproxEqAbs(want, yk[p * H + row], 1e-4 * (1 + @abs(want)));
        }
    }
}

fn dot(codes: []const u8, zp: f32, scales: [*]const u16, row: usize, q: []const i8, qs: []const f32) f32 {
    const ng = codes.len / 128;
    var s: f64 = 0;
    for (codes, q, 0..) |cd, v, i| {
        const w: f32 = @as(f16, @bitCast(bpx.scaleAt(scales, row, i / 128, ng)));
        s += @as(f64, w * (@as(f32, @floatFromInt(cd)) - zp)) * @as(f64, @as(f32, @floatFromInt(v)) * qs[i / 64]);
    }
    return @floatCast(s);
}

test "widened tiny model: a GPU-resident prefill with streamed experts matches the CPU prefill" {
    const gpa = testing.allocator;
    const mz = @import("../../models/qwen4/model.zig");
    const rt = @import("../../experts/loading/rot_test.zig");
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ck = mz.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(try rt.widen(a));
    var model = try mz.Model.init(gpa, &ck, try rt.wideConfig(a));
    defer model.deinit();
    const l = bpx.Layout.forModel(&model);
    const file = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    var sink: bpx.MemSink = .{ .bytes = file };
    _ = try bpx.fillRot(gpa, null, &model, null, rot.default_seed, false, &sink, null);
    try bpx.attach(&model, file);
    _ = try @import("../../experts/loading/offload.zig").upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    const toks = [_]u32{ 7, 231, 101, 88, 175, 303, 257, 283, 173, 28, 34, 9, 140, 66 };
    var cpu = try mz.State.init(gpa, &model);
    defer cpu.deinit();
    const want = try a.dupe(f32, (try model.prefill(&cpu, &toks, true, null)).?);
    defer xpf.Opts.override = null;
    // streamed experts, all of them and half (the rest on the CPU beside), then none, for
    // scale; last half again, the CPU's half picked by the chunk before (adapt); then all
    // again with skip (late pieces copy only routed experts)
    var kls: [5]f64 = undefined;
    var outs: [5][]f32 = undefined;
    for ([_]f32{ 0, 0.5, -1, 0.5, 0 }, &kls, &outs, 0..) |share, *kl, *out, i| {
        xpf.Opts.override = if (share < 0) .{ .min_tokens = 1000 } else .{ .min_tokens = 4, .piece = 5, .mb = 64, .cpu = share, .adapt = i == 3, .order = if (i == 3) .hot else .auto, .skip = i == 4, .early = 1 };
        if (dev.xpf) |x| x.deinit();
        dev.xpf = null;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 6; // chunks of 6, 6 and 2 (the last on the CPU)
        const l0 = xpf.XPf.launches;
        out.* = try a.dupe(f32, (try model.prefill(&g, &toks, true, null)).?);
        kl.* = @import("../../../model_files/quantization/measuring/kld.zig").kl(want, out.*);
        try testing.expectEqual(share >= 0, dev.xpf != null);
        try testing.expectEqual(share >= 0, xpf.XPf.launches > l0);
    }
    std.debug.print("widened tiny resident prefill vs CPU prefill: KL {e:.2} streamed experts, {e:.2} half streamed, {e:.2} CPU experts\n", .{ kls[0], kls[1], kls[2] });
    try testing.expect(kls[0] < 1e-3 and kls[1] < 1e-3 and kls[3] < 1e-3);
    // the trunk's rounding dominates those (they agree to 3 digits): the experts' own error,
    // against the same trunk with its experts on the CPU
    const kld = @import("../../../model_files/quantization/measuring/kld.zig");
    const own = [3]f64{ kld.kl(outs[2], outs[0]), kld.kl(outs[2], outs[1]), kld.kl(outs[2], outs[3]) };
    std.debug.print("vs the resident prefill with CPU experts: KL {e:.2} streamed, {e:.2} half, {e:.2} half adapted\n", .{ own[0], own[1], own[2] });
    // one int8 input on the edge between two steps may round the other way: some 1e-6 for a prompt it happens to
    // (2 to 4 of 10 prompts, by nothing but the order of the trunk's sums), so six prompts: none far off, most the same
    var same: usize = 0;
    for (0..6) |n| {
        var ts = toks;
        if (n > 0) for (&ts, 0..) |*x, k| {
            x.* = @intCast((x.* * (n * 2 + 1) + k * n * 7) % 300);
        };
        var o: [3][]f32 = undefined;
        for ([_]f32{ 0, 0.5, -1 }, &o) |share, *out| {
            xpf.Opts.override = if (share < 0) .{ .min_tokens = 1000 } else .{ .min_tokens = 4, .piece = 5, .mb = 64, .cpu = share, .adapt = false, .order = .auto, .skip = false, .early = 1 };
            if (dev.xpf) |x| x.deinit();
            dev.xpf = null;
            var g = try mz.State.init(gpa, &model);
            defer g.deinit();
            g.gpu = gpu;
            g.trunk = dev;
            g.prefill_chunk = 6;
            out.* = try a.dupe(f32, (try model.prefill(&g, &ts, true, null)).?);
        }
        for (o[0..2]) |x| {
            const d = kld.kl(o[2], x);
            try testing.expect(d < 1e-4);
            same += @intFromBool(d < 1e-9);
        }
    }
    std.debug.print("six prompts, streamed and half streamed: {d} of 12 the same as with CPU experts\n", .{same});
    try testing.expect(same >= 7);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(outs[0]), std.mem.sliceAsBytes(outs[4]));
    // adapted, token 0's experts of one layer land on the GPU, whose rotated int8 inputs
    // round one value the other way (sums in another order): ~7e-3 on its slots
    try testing.expect(own[2] < 1e-4);
    // the lm_head (80 KB) lent to the ring (two one-expert slots beside the work buffers):
    // the same floats as the ring from the driver, and the logits after its bytes go back
    const pd = @import("../prefill_dev.zig");
    defer pd.pin = null;
    defer pd.lend_min = 1024;
    defer xpf.XPf.min_ring = null;
    pd.pin = 6;
    xpf.XPf.min_ring = 1;
    xpf.Opts.override = .{ .min_tokens = 4, .piece = 1, .mb = 64, .cpu = 0 };
    var lend_outs: [2][]f32 = undefined;
    for ([_]usize{ std.math.maxInt(usize), 0 }, &lend_outs) |lm, *out| {
        pd.lend_min = lm;
        if (dev.xpf) |x| x.deinit();
        dev.xpf = null;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 6;
        const c0 = xpf.XPf.carves;
        out.* = try a.dupe(f32, (try model.prefill(&g, &toks, true, null)).?);
        try testing.expectEqual(lm == 0, xpf.XPf.carves > c0);
    }
    try testing.expectEqualSlices(f32, lend_outs[0], lend_outs[1]);
    // the prompt in one chunk (no lend planned), once with the ring from the driver and once
    // with a planner that refuses the ring's size and grants less (attention took the VRAM):
    // refused, the lm_head lent after all, the ring asks again and fits there. The same floats
    const Short = struct {
        var ring: u64 = 0; // the first ask: the ring and its buffers
        fn grant(min: u64, ask: u64) u64 {
            if (ring == 0) ring = min;
            return if (min >= ring) 0 else ask;
        }
    };
    defer xpf.planner = null;
    pd.pin = 16;
    pd.lend_min = 0;
    var one: [2][]f32 = undefined;
    for (&one, 0..) |*out, i| {
        Short.ring = 0;
        xpf.planner = if (i == 0) null else Short.grant;
        if (dev.xpf) |x| x.deinit();
        dev.xpf = null;
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 16;
        const f0 = pd.lends_after_refusal;
        const c0 = xpf.XPf.carves;
        out.* = try a.dupe(f32, (try model.prefill(&g, &toks, true, null)).?);
        try testing.expectEqual(f0 + i, pd.lends_after_refusal);
        try testing.expectEqual(i == 1, xpf.XPf.carves > c0);
    }
    try testing.expectEqualSlices(f32, one[0], one[1]);
    // the next slice, its streamer kept from the last one (no ring held): refused again, lent
    // again, on the GPU again (12-21: only a new streamer's refusal was seen, and every later
    // slice of a long prompt ran its experts on the CPU)
    {
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 16;
        try testing.expectEqual(@as(@import("../../hardware/hal.zig").DevPtr, 0), dev.xpf.?.ring);
        const f0 = pd.lends_after_refusal;
        const l0 = xpf.XPf.launches;
        try testing.expectEqualSlices(f32, one[0], (try model.prefill(&g, &toks, true, null)).?);
        try testing.expectEqual(f0 + 1, pd.lends_after_refusal);
        try testing.expect(xpf.XPf.launches > l0);
        try testing.expect(gpu.lent_copy == null); // nothing ahead: not kept
    }
    try testing.expect(!gpu.failed);
}

test "experts streamed through a matrix's lent VRAM give the same floats; restore gives it back" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(6);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const c = try chunk(a, rnd, N);
    const plain = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 })).?;
    const want = try run(gpu, plain, a, r, c, N, 0);
    const slot = plain.slot_bytes;
    const act = plain.act;
    const ppl = plain.ppl;
    plain.deinit();
    defer xpf.lent = null;
    // a lender with room for the ring and work buffers, then for a layer's ring alone
    for ([_]usize{ act + 2 * ppl * slot + 4096, ppl * slot + 1024 }, [_]bool{ true, false }) |bytes, all| {
        const cols = 512;
        const rows = (bytes + 2 * cols - 1) / (2 * cols);
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = @as(u16, 0x3c00) + rnd.uintLessThan(u16, 512); // ~1.0-1.5
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.upload(m);
        defer gpu.drop(m);
        const xv = try a.alloc(f32, cols);
        for (xv) |*v| v.* = rnd.float(f32) - 0.5;
        const y0 = try a.alloc(f32, rows);
        try testing.expect(gpu.matvec(m, xv, y0));
        const l = (try gpu.lend(m)).?;
        xpf.lent = .{ .dev = l.dev, .bytes = l.host.len };
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3 })).?;
        try testing.expect(x.carve and x.ring == l.dev);
        try testing.expectEqual(all, x.own == 0);
        const got = try run(gpu, x, a, r, c, N, 0);
        for (want, got) |w, g| try testing.expectEqual(w, g);
        x.deinit(); // (releases: the lent VRAM is not freed)
        xpf.lent = null;
        try gpu.restore(l, true); // kept for the next slice: lent again without a copy down
        const l2 = (try gpu.lend(m)).?;
        try testing.expect(l2.host.ptr == l.host.ptr and gpu.lent_copy == null);
        try gpu.restore(l2, false);
        try testing.expect(gpu.lent_copy == null);
        const y1 = try a.alloc(f32, rows);
        try testing.expect(gpu.matvec(m, xv, y1));
        try testing.expectEqualSlices(f32, y0, y1);
    }
}

test {
    _ = @import("xpf_cost_test.zig");
    _ = @import("xpf_resident_test.zig");
}
