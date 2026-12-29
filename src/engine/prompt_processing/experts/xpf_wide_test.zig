//! Prefill over wide layers held resident (xpf_wide.zig) against the CPU's kernels, small shapes.
const std = @import("std");
const testing = std.testing;
const hal = @import("../../hardware/hal.zig");
const bpx = @import("../../experts/loading/bpx.zig");
const rot = @import("../../experts/loading/rot.zig");
const moe = @import("../../experts/choosing/moe.zig");
const xpf = @import("xpf.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
const xcache = @import("../../experts/vram_cache/xcache.zig");

const H = 256;
const I = 128;
const E = 26; // every pair of the five formats, and one expert more
const L = 3; // the middle layer rotated
const seed = 77;
const formats = [_]bpx.Kind{ .bp2, .tcq3r, .tcq4, .q6, .q8s };

fn rig(a: std.mem.Allocator, rnd: std.Random) ![L]?bpx.Layer {
    const ge = try a.alloc(bpx.Kind, L * E);
    const de = try a.alloc(bpx.Kind, L * E);
    for (ge, de, 0..) |*g, *d, i| {
        const p = (i + i / E) % 25; // (each layer all 25 pairs)
        g.* = formats[p / 5];
        d.* = formats[p % 5];
    }
    var plan: bpx.Plan = .{ .gu_e = ge, .dn_e = de };
    for (0..L) |li| {
        plan.gu[li] = ge[li * E];
        plan.dn[li] = de[li * E];
    }
    const l: bpx.Layout = .{ .layers = L, .experts = E, .hidden = H, .inter = I, .plan = plan };
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    @memset(bytes, 0);
    const wg = try a.alloc(f32, 2 * I * H);
    const wd = try a.alloc(f32, H * I);
    var out: [L]?bpx.Layer = undefined;
    for (0..L) |li| {
        const rt: ?rot.Rot = if (li == 1) try rot.Rot.init(a, seed, li, H, I) else null;
        for (0..E) |e| {
            for (wg) |*v| v.* = rnd.floatNorm(f32) * 0.05;
            for (wd) |*v| v.* = rnd.floatNorm(f32) * 0.05;
            const gs: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.guScalesAt(li, e)));
            const ds: [*]u16 = @ptrCast(@alignCast(bytes.ptr + l.dnScalesAt(li, e)));
            const gu = l.guKind(li, e);
            const dn = l.dnKind(li, e);
            if (gu.rowTrellis()) randomTrellis(rnd, gu, bytes[l.guPlanesAt(li, e)..][0..l.guExp(li, e)], gs[0..l.guScales()]) else _ = bpx.quantExpertKind(null, Mat{ .enc = .f32, .rows = 2 * I, .cols = H, .data = std.mem.sliceAsBytes(wg) }, 0, 2 * I, gu, null, if (rt) |x| x.gu else null, bytes[l.guPlanesAt(li, e)..][0..l.guExp(li, e)], gs[0..l.guScales()]);
            if (dn.rowTrellis()) randomTrellis(rnd, dn, bytes[l.dnDataAt(li, e)..][0..l.dnExp(li, e)], ds[0..l.dnScales()]) else _ = bpx.quantExpertKind(null, Mat{ .enc = .f32, .rows = H, .cols = I, .data = std.mem.sliceAsBytes(wd) }, 0, H, dn, null, if (rt) |x| x.dn else null, bytes[l.dnDataAt(li, e)..][0..l.dnExp(li, e)], ds[0..l.dnScales()]);
        }
        out[li] = try bpx.layerAt(a, bytes, l, li, if (li == 1) seed else null);
    }
    return out;
}

/// Any bits are a trellis code; scales as weights of about 0.05 (tcq3r's with any start state).
fn randomTrellis(rnd: std.Random, k: bpx.Kind, data: []u8, scales: []u16) void {
    rnd.bytes(data);
    for (scales) |*v| v.* = @bitCast(@as(f16, @floatCast(0.0008 + 0.0008 * rnd.float(f32))));
    if (k == .tcq3r) for (scales) |*v| {
        v.* = (v.* & 0x7FE0) | (rnd.int(u16) & 0x801F);
    };
}

const Chunk = struct { b: moe.Batch, x: []f32, k: usize };

/// n tokens of random x. k = 1: token t to expert t mod E, so a row is one expert's alone. k = 2: expert 2 takes most
/// tokens (several work items), expert 5 none.
fn chunk(a: std.mem.Allocator, rnd: std.Random, n: usize, k: usize) !Chunk {
    var b: moe.Batch = undefined;
    b.sel = try a.alloc(u32, n * k);
    b.wts = try a.alloc(f32, n * k);
    b.order = try a.alloc(u32, n * k);
    b.start = try a.alloc(u32, E + 1);
    for (0..n) |t| {
        if (k == 1) {
            b.sel[t] = @intCast(t % E);
            b.wts[t] = 1;
            continue;
        }
        const e0: u32 = if (rnd.float(f32) < 0.6) 2 else notFive(rnd);
        var e1 = notFive(rnd);
        while (e1 == e0) e1 = notFive(rnd);
        b.sel[t * k ..][0..2].* = .{ e0, e1 };
        const w = rnd.float(f32);
        b.wts[t * k ..][0..2].* = .{ w, 1 - w };
    }
    moe.sortSlots(&b, n * k, E);
    const x = try a.alloc(f32, n * H);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    return .{ .b = b, .x = x, .k = k };
}

fn notFive(rnd: std.Random) u32 {
    const e = rnd.uintLessThan(u32, E - 1);
    return if (e >= 5) e + 1 else e;
}

/// The CPU's sum over the slots whose expert is in `ids` (null: all).
fn cpuRef(a: std.mem.Allocator, l: bpx.Layer, c: Chunk, ids: ?[]const u16) ![]f32 {
    const n = c.x.len / H;
    const out = try a.alloc(f32, n * H);
    @memset(out, 0);
    for (0..n * c.k) |slot| {
        if (ids) |d| if (std.mem.indexOfScalar(u16, d, @intCast(c.b.sel[slot])) == null) continue;
        const t = slot / c.k;
        var xr: [H]f32 align(64) = c.x[t * H ..][0..H].*;
        var aq: [H]i8 align(64) = undefined;
        var sum: [H / bpx.ag]i32 = undefined;
        var s: [H / bpx.ag]f32 = undefined;
        bpx.quantRot(bpx.guSigns(l), &xr, &aq, &sum, &s);
        var y: [H]f32 = undefined;
        bpx.expertTokens(l, c.b.sel[slot], &.{&aq}, &.{&sum}, &.{&s}, I, &.{&y}, .prefill);
        for (out[t * H ..][0..H], y) |*o, v| o.* += c.b.wts[slot] * v;
    }
    return out;
}

/// The largest relative difference of a row. The GEMMs sum their 64-column terms in another order than the CPU, so an
/// activation can round to the next int8 and move its row by some 1e-3: dev's prefill tests allow 0.03, and so does
/// this, but only for one row in a hundred past 0.001 (`loose`), which a wrong decode or place would not keep to.
fn rows(l: bpx.Layer, c: Chunk, li: usize, want: []const f32, got: []const f32, tally: *[2]usize) !f64 {
    var worst: f64 = 0;
    for (0..want.len / H) |t| {
        var num: f64 = 0;
        var den: f64 = 0;
        for (want[t * H ..][0..H], got[t * H ..][0..H]) |w, g| {
            num += (w - g) * (w - g);
            den += w * w;
        }
        const e = @sqrt(num / den);
        worst = @max(worst, e);
        tally[0] += 1;
        tally[1] += @intFromBool(e >= 0.001);
        if (!(e < 0.03)) {
            const at = c.b.sel[t * c.k];
            std.debug.print("k {d} n {d} layer {d} row {d} expert {d} ({s} {s}): relative difference {d}\n", .{ c.k, want.len / H, li, t, at, @tagName(l.gu[at].kind), @tagName(l.dn[at].kind), e });
            return error.TestUnexpectedResult;
        }
    }
    return worst;
}

test "prefill over every layer resident with halves of every format matches the CPU, chunks of 1 to 300 tokens" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!gpu.hasTc()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(31);
    const rnd = prng.random();
    const layers = try rig(a, rnd);
    for (layers) |l| try testing.expect(bpx.isWide(l.?));
    const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, L * E * xcache.XCache.slotBytesBits(H, I, .{ 8, 8 }), 2, .{ .bits = .{ 8, 8 } })).?;
    defer xc.deinit();
    try xc.takeFormats(&layers);
    for (layers, 0..) |l, li| try xc.makeResident(li, l.?, .experts);
    const res: xpf.XPf.Res = .{ .ptrs = xc.res, .stride = xc.slot_bytes, .off = xc.off, .rat = &xc.rat };
    var worst: f64 = 0;
    var tally = [2]usize{ 0, 0 };
    defer std.debug.print("wide prompt experts vs CPU: relative difference of a row at most {e}, past 0.001 in {d} of {d} rows\n", .{ worst, tally[1], tally[0] });
    for ([_]usize{ 1, 2 }) |k| {
        const x = (try xpf.XPf.initRes(gpa, gpu, testing.io, &layers, E, H, I, k, 300, .{ .piece = 3 }, res, true)).?;
        defer x.deinit();
        for (0..L) |li| try testing.expect(x.hasRes(li) and !x.has(li));
        try testing.expect(try x.beginMode(300, false));
        for ([_]usize{ 1, 31, 32, 33, 64, 65, 255, 256, 300 }) |n| for (0..L) |li| {
            const c = try chunk(a, rnd, n, k);
            const want = try cpuRef(a, layers[li].?, c, null);
            const xd = try gpu.allocF32(n * H);
            defer gpu.freeDev(xd);
            const yd = try gpu.allocF32(n * H);
            defer gpu.freeDev(yd);
            try gpu.put(xd, c.x);
            try x.launchRes(li, &c.b, n, xd);
            try x.finish(n, yd, false);
            const got = try a.alloc(f32, n * H);
            try gpu.get(got, yd);
            worst = @max(worst, try rows(layers[li].?, c, li, want, got, &tally));
        };
    }
    try testing.expect(tally[1] * 100 <= tally[0]);
}

/// The VRAM cache as a streamer's source of held experts (prefill_dev's cacheSrc).
const Held = struct {
    fn held(ctx: *anyopaque, li: usize, e: usize) ?hal.DevPtr {
        const x: *xcache.XCache = @ptrCast(@alignCast(ctx));
        return if (e % 2 == 0) x.held(li, e) else null;
    }
    fn share(_: *anyopaque, _: usize) f32 {
        return 0.5;
    }
    fn ready(_: *anyopaque) anyerror!void {}
    fn tight(ctx: *anyopaque, li: usize) bool {
        const x: *xcache.XCache = @ptrCast(@alignCast(ctx));
        return x.tight(li);
    }
};

test "prefill streams wide layers beside a resident one, from RAM and from the cache, with a CPU share, as the CPU" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!gpu.hasTc()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(47);
    const rnd = prng.random();
    const layers = try rig(a, rnd);
    const xc = (try xcache.XCache.init(gpa, gpu, L, E, H, I, L * E * xcache.XCache.slotBytesBits(H, I, .{ 8, 8 }), 2, .{ .bits = .{ 8, 8 } })).?;
    defer xc.deinit();
    try xc.takeFormats(&layers);
    for (layers, 0..) |l, li| try xc.makeResident(li, l.?, .experts);
    // layer 0 resident for the streamer, layers 1 and 2 streamed (the cache holds them: half of theirs copy from it)
    var ptrs = [_]hal.DevPtr{ xc.res[0], 0, 0 };
    const res: xpf.XPf.Res = .{ .ptrs = &ptrs, .stride = xc.slot_bytes, .off = xc.off, .rat = &xc.rat };
    var worst: f64 = 0;
    var tally = [2]usize{ 0, 0 };
    defer std.debug.print("streamed wide prompt experts vs CPU: relative difference of a row at most {e}, past 0.001 in {d} of {d} rows\n", .{ worst, tally[1], tally[0] });
    for ([_]bool{ false, true }) |held| for ([_]f32{ 0, 0.25 }) |cpu| for ([_]usize{ 1, 2 }) |k| {
        const x = (try xpf.XPf.initRes(gpa, gpu, testing.io, &layers, E, H, I, k, 300, .{ .piece = 5, .cpu = cpu, .mb = 256, .skip = cpu == 0 }, res, true)).?;
        defer x.deinit();
        try testing.expect(x.hasRes(0) and x.has(1) and x.has(2) and !x.has(0));
        if (held) {
            x.attachCache(.{ .ctx = xc, .held = Held.held, .held_share = Held.share, .ready = Held.ready, .tight = Held.tight });
            x.near = true;
        }
        for ([_]usize{ 300, 1, 33, 256 }) |n| {
            try testing.expect(try x.begin(n));
            for (0..L) |li| {
                const c = try chunk(a, rnd, n, k);
                const xd = try gpu.allocF32(n * H);
                defer gpu.freeDev(xd);
                const yd = try gpu.allocF32(n * H);
                defer gpu.freeDev(yd);
                try gpu.put(xd, c.x);
                if (x.hasRes(li)) try x.launchRes(li, &c.b, n, xd) else try x.launch(li, &c.b, n, xd);
                const acc = !x.hasRes(li) and x.eg < E;
                const want = try cpuRef(a, layers[li].?, c, null);
                if (acc) try gpu.put(yd, try cpuRef(a, layers[li].?, c, x.cpuIds(li)));
                try x.finish(n, yd, acc);
                const got = try a.alloc(f32, n * H);
                try gpu.get(got, yd);
                worst = @max(worst, try rows(layers[li].?, c, li, want, got, &tally));
            }
        }
        if (held) try testing.expect(x.reused > 0);
    };
    try testing.expect(tally[1] * 100 <= tally[0]);
}
