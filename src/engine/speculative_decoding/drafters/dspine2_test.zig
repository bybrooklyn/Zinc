//! The kernels of DSpine2's second design against plain loops, and whole passes of a real checkpoint against
//! answers made by another implementation (opt-in: the drafter's and the target's files, 2 GB of VRAM).
const std = @import("std");
const testing = std.testing;
const testkit = @import("../../../tests/testkit.zig");
const hal = @import("../../hardware/hal.zig");
const sf = @import("../../../model_files/packages/safetensors.zig");
const Checkpoint = @import("../../models/qwen4/checkpoint.zig").Checkpoint;
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const DSpine2 = @import("dspine2.zig").DSpine2;
const mem = @import("../../memory_planner/mem.zig");
const sampler = @import("../../text_generation/choosing_words/sampler.zig");

const H = 2048;

/// CUDA's card, or Vulkan's.
pub fn card() !*Gpu {
    if (hal.metal or hal.hip) return testkit.skip("DSpine2 runs on CUDA and Vulkan", .{});
    return Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
}

fn up(gpu: *Gpu, x: anytype) !hal.DevPtr {
    const p = try gpu.allocF32((x.len * @sizeOf(std.meta.Child(@TypeOf(x))) + 3) / 4);
    errdefer gpu.freeDev(p);
    try hal.Backend.upload(p, std.mem.sliceAsBytes(x), gpu.stream);
    try hal.Backend.syncStream(gpu.stream);
    return p;
}

pub fn near(want: f32, got: f32, tol: f32) !void {
    try testing.expectApproxEqAbs(want, got, tol * (1 + @abs(want)));
}

test "ds2_top16: each row's 16 best core logits and their softmax, the lower index of equal ones, on the GPU" {
    const gpu = try card();
    defer gpu.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var prng = std.Random.DefaultPrng.init(16);
    const S = 6;
    const x = try a.alloc(f32, S * 8192);
    for (x) |*v| v.* = @round(prng.random().floatNorm(f32) * 64) / 8; // coarse: many are equal
    for (0..8192) |j| x[5 * 8192 + j] = -3; // a row of equal ones
    const px = try up(gpu, x);
    defer gpu.freeDev(px);
    const pi = try gpu.allocF32(S * 8704);
    defer gpu.freeDev(pi);
    const pp = try gpu.allocF32(S * 8704);
    defer gpu.freeDev(pp);
    const pn = try gpu.allocF32(S);
    defer gpu.freeDev(pn);
    var beta: f32 = 1.7;
    var args = [_]?*anyopaque{ @ptrCast(@constCast(&px)), &beta, @ptrCast(@constCast(&pi)), @ptrCast(@constCast(&pp)), @ptrCast(@constCast(&pn)) };
    try gpu.launch(try gpu.func("ds2_top16"), .{ S, 1, 1 }, .{ 256, 1, 1 }, 0, &args);
    var n: [S]f32 = undefined;
    try gpu.get(&n, pn);
    for (0..S) |r| {
        const row: []const f32 = x[r * 8192 ..][0..8192];
        const order = try a.alloc(u32, 8192);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, row, struct {
            fn less(v: []const f32, l: u32, g: u32) bool {
                return v[l] > v[g] or (v[l] == v[g] and l < g);
            }
        }.less);
        var ids: [16]f32 = undefined;
        var ps: [16]f32 = undefined;
        try gpu.get(&ids, pi + r * 8704 * 4);
        try gpu.get(&ps, pp + r * 8704 * 4);
        try testing.expectEqual(@as(u32, 16), @as(u32, @bitCast(n[r])));
        var sum: f32 = 0;
        for (order[0..16]) |i| sum += @exp((row[i] - row[order[0]]) * beta);
        for (order[0..16], ids, ps) |i, id, p| {
            try testing.expectEqual(i, @as(u32, @bitCast(id)));
            try near(@exp((row[i] - row[order[0]]) * beta) / sum, p, 1e-5);
        }
    }
}

test "ds2_hear: a row hears the rows up to its own, 8 heads with a distance penalty each, on the GPU" {
    const gpu = try card();
    defer gpu.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    var q: [7 * 512]f32 = undefined;
    var kv: [7 * 1024]f32 = undefined;
    for (&q) |*v| v.* = prng.random().floatNorm(f32);
    for (&kv) |*v| v.* = prng.random().floatNorm(f32);
    const pq = try up(gpu, q[0..]);
    defer gpu.freeDev(pq);
    const pk = try up(gpu, kv[0..]);
    defer gpu.freeDev(pk);
    const pu = try gpu.allocF32(q.len);
    defer gpu.freeDev(pu);
    var args = [_]?*anyopaque{ @ptrCast(@constCast(&pq)), @ptrCast(@constCast(&pk)), @ptrCast(@constCast(&pu)) };
    try gpu.launch(try gpu.func("ds2_hear"), .{ 7, 1, 1 }, .{ 512, 1, 1 }, 0, &args);
    var u: [q.len]f32 = undefined;
    try gpu.get(&u, pu);
    for (0..7) |i| for (0..8) |h| {
        const slope = 0.25 * std.math.pow(f64, 2, @as(f64, @floatFromInt(h)) / 7);
        var e: [7]f64 = undefined;
        var sum: f64 = 0;
        for (0..i + 1) |j| {
            var s: f64 = 0;
            for (h * 64..h * 64 + 64) |t| s += @as(f64, q[i * 512 + t]) * kv[j * 1024 + t];
            e[j] = @exp(s / 8 - slope * @as(f64, @floatFromInt(i - j)));
            sum += e[j];
        }
        for (h * 64..h * 64 + 64) |t| {
            var o: f64 = 0;
            for (0..i + 1) |j| o += e[j] / sum * kv[j * 1024 + 512 + t];
            try near(@floatCast(o), u[i * 512 + t], 1e-5);
        }
    };
}

fn bfBits(x: f32) u16 {
    return @truncate(@as(u32, @bitCast(x)) >> 16);
}

// ds2_attn_part + ds2_attn_fin against the old formula in f64: each row's 16 heads over the shared keys (lst's n
// positions, or the first n rows when lst is absent) and the block's own rows 0..r, with the learned sink.
fn attnCase(gpu: *Gpu, a: std.mem.Allocator, n: usize, use_lst: bool) !void {
    var prng = std.Random.DefaultPrng.init(0xa77 + n);
    const rnd = prng.random();
    const P = 3100; // rows of the target's cache
    const K = try a.alloc(u16, P * 512);
    const V = try a.alloc(u16, P * 512);
    for (K) |*v| v.* = bfBits(rnd.floatNorm(f32));
    for (V) |*v| v.* = bfBits(rnd.floatNorm(f32));
    const kb = try a.alloc(f32, 7 * 512);
    const vb = try a.alloc(f32, 7 * 512);
    const q = try a.alloc(f32, 7 * 16 * 256);
    const qin = try a.alloc(f32, 7 * 8192);
    const sink = try a.alloc(f32, 16);
    for (kb) |*v| v.* = rnd.floatNorm(f32);
    for (vb) |*v| v.* = rnd.floatNorm(f32);
    for (q) |*v| v.* = rnd.floatNorm(f32);
    for (qin) |*v| v.* = rnd.floatNorm(f32);
    for (sink) |*v| v.* = rnd.floatNorm(f32);
    const pos = try a.alloc(u32, n);
    for (pos, 0..) |*p, i| p.* = if (use_lst) @intCast(i + i / 2) else @intCast(i);
    const pq = try up(gpu, q);
    defer gpu.freeDev(pq);
    const pkb = try up(gpu, kb);
    defer gpu.freeDev(pkb);
    const pvb = try up(gpu, vb);
    defer gpu.freeDev(pvb);
    const pqin = try up(gpu, qin);
    defer gpu.freeDev(pqin);
    const pK = try up(gpu, K);
    defer gpu.freeDev(pK);
    const pV = try up(gpu, V);
    defer gpu.freeDev(pV);
    const psink = try up(gpu, sink);
    defer gpu.freeDev(psink);
    const plst: hal.DevPtr = if (use_lst) try up(gpu, pos) else 0;
    defer if (plst != 0) gpu.freeDev(plst);
    const pcnt = try up(gpu, &[_]u32{@intCast(n)});
    defer gpu.freeDev(pcnt);
    const ppart = try gpu.allocF32(33 * 7 * 16 * 256);
    defer gpu.freeDev(ppart);
    const ppst = try gpu.allocF32(33 * 7 * 16 * 2);
    defer gpu.freeDev(ppst);
    const pout = try gpu.allocF32(7 * 16 * 256);
    defer gpu.freeDev(pout);
    const pstats = try gpu.allocF32(7 * 32);
    defer gpu.freeDev(pstats);
    var a1 = [_]?*anyopaque{ @ptrCast(@constCast(&pq)), @ptrCast(@constCast(&pkb)), @ptrCast(@constCast(&pvb)), @ptrCast(@constCast(&pK)), @ptrCast(@constCast(&pV)), @ptrCast(@constCast(&ppart)), @ptrCast(@constCast(&ppst)), @ptrCast(@constCast(&plst)), @ptrCast(@constCast(&pcnt)) };
    try gpu.launch(try gpu.func("ds2_attn_part"), .{ 33, 2, 7 }, .{ 256, 1, 1 }, 0, &a1);
    var a2 = [_]?*anyopaque{ @ptrCast(@constCast(&ppart)), @ptrCast(@constCast(&ppst)), @ptrCast(@constCast(&psink)), @ptrCast(@constCast(&pqin)), @ptrCast(@constCast(&pout)), @ptrCast(@constCast(&pstats)) };
    try gpu.launch(try gpu.func("ds2_attn_fin"), .{ 16, 7, 1 }, .{ 256, 1, 1 }, 0, &a2);
    const out = try a.alloc(f32, 7 * 16 * 256);
    const stats = try a.alloc(f32, 7 * 32);
    try gpu.get(out, pout);
    try gpu.get(stats, pstats);
    for (0..7) |r| for (0..16) |h| {
        const g = h / 8;
        const nk = n + r + 1;
        const e = try a.alloc(f64, nk);
        var mx: f64 = -std.math.inf(f64);
        for (0..nk) |j| {
            var s: f64 = 0;
            for (0..256) |t| {
                const kv: f64 = if (j < n)
                    @as(f32, @bitCast(@as(u32, K[@as(usize, pos[j]) * 512 + g * 256 + t]) << 16))
                else
                    kb[((j - n) * 2 + g) * 256 + t];
                s += @as(f64, q[(r * 16 + h) * 256 + t]) / 16.0 * kv;
            }
            e[j] = s;
            mx = @max(mx, s);
        }
        var sum: f64 = 0;
        for (e) |*x| {
            x.* = @exp(x.* - mx);
            sum += x.*;
        }
        const lse = mx + @log(sum);
        const ps = 1 / (1 + @exp(-(@as(f64, sink[h]) - lse)));
        try near(@floatCast(ps), stats[r * 32 + h], 1e-4);
        try near(@floatCast(std.math.tanh(0.1 * lse)), stats[r * 32 + 16 + h], 1e-4);
        for (0..256) |t| {
            var o: f64 = 0;
            for (0..nk) |j| {
                const vv: f64 = if (j < n)
                    @as(f32, @bitCast(@as(u32, V[@as(usize, pos[j]) * 512 + g * 256 + t]) << 16))
                else
                    vb[((j - n) * 2 + g) * 256 + t];
                o += e[j] * vv;
            }
            const gate = 1 / (1 + @exp(-@as(f64, qin[r * 8192 + h * 512 + 256 + t])));
            try near(@floatCast(o / sum * (1 - ps) * gate), out[(r * 16 + h) * 256 + t], 1e-4);
        }
    };
}

test "ds2_attn_part and ds2_attn_fin: each row's heads over the shared keys and its own, the old formula, on the GPU" {
    const gpu = try card();
    defer gpu.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try attnCase(gpu, a, 2052, true);
    try attnCase(gpu, a, 150, false);
    try attnCase(gpu, a, 0, false);
}

test "ds2_tail_e: the tail's input is the row's state and the last token's normed embedding, on the GPU" {
    const gpu = try card();
    defer gpu.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var prng = std.Random.DefaultPrng.init(3);
    const table = try a.alloc(u16, 4 * H);
    for (table) |*v| v.* = sf.f32ToBf16(prng.random().floatNorm(f32) * 0.02);
    const h = try a.alloc(f32, H);
    const w = try a.alloc(f32, H);
    for (h, w) |*x, *y| {
        x.* = prng.random().floatNorm(f32);
        y.* = 1 + 0.1 * prng.random().floatNorm(f32);
    }
    const tok = [_]u32{2};
    var ptrs: [5]hal.DevPtr = @splat(0);
    defer for (ptrs) |p| if (p != 0) gpu.freeDev(p);
    ptrs[0] = try up(gpu, tok[0..]);
    ptrs[1] = try up(gpu, h);
    ptrs[2] = try up(gpu, table);
    ptrs[3] = try up(gpu, w);
    ptrs[4] = try gpu.allocF32(2 * H);
    var args: [5]?*anyopaque = undefined;
    for (&args, &ptrs) |*x, *p| x.* = p;
    try gpu.launch(try gpu.func("ds2_tail_e"), .{ 1, 1, 1 }, .{ 512, 1, 1 }, 0, &args);
    var cat: [2 * H]f32 = undefined;
    try gpu.get(&cat, ptrs[4]);
    var e: [H]f32 = undefined;
    var ss: f64 = 0;
    for (&e, table[2 * H ..][0..H]) |*x, v| {
        x.* = @bitCast(@as(u32, v) << 16);
        ss += @as(f64, x.*) * x.*;
    }
    try testing.expectEqualSlices(f32, h, cat[0..H]);
    for (e, w, cat[H..]) |x, y, got| try near(@floatCast(x / @sqrt(ss / H + 1e-6) * y), got, 1e-6);
}

test "ds2_dice: the draws and their q are sampler.drawOwn's for the same random numbers, on the GPU" {
    const gpu = try card();
    defer gpu.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var prng = std.Random.DefaultPrng.init(0x0d1ce);
    const rnd = prng.random();
    const n = sampler.own_top;
    const rows = 7;
    const list = 3 * rows + 2; // where ds2_dice's candidates start in out
    const x = try a.alloc(f32, n);
    const ids = try a.alloc(i32, n);
    const cases = [_]sampler.SampleParams{
        .{ .temperature = 1, .top_p = 0.95, .top_k = 20 },
        .{ .temperature = 0.7, .top_p = 1, .top_k = 0 },
        .{ .temperature = 1.3, .top_p = 0.8, .top_k = 0 },
        .{ .temperature = 0.05, .top_p = 1, .top_k = 3 },
    };
    for (0..48) |round| {
        const params = cases[round % cases.len];
        const s: u32 = @intCast(round % rows);
        // scores with ties, places without a token, and in one round no token at all
        for (x, ids, 0..) |*v, *id, i| {
            v.* = @round(rnd.floatNorm(f32) * 3 * 64) / 64;
            id.* = if (round == 47 or rnd.uintLessThan(u8, 8) == 0) -1 else @intCast(1000 + 3 * i);
            if (id.* < 0) v.* = -1e9;
        }
        const r = rnd.int(u64);
        var par: [3 + 2 * rows]f32 = @splat(0);
        par[0..3].* = .{ sampler.ownInvT(params), @bitCast(params.top_k), params.top_p };
        par[3 + 2 * s ..][0..2].* = .{ @bitCast(@as(u32, @truncate(r))), @bitCast(@as(u32, @intCast(r >> 32))) };
        var ptrs: [4]hal.DevPtr = @splat(0);
        defer for (ptrs) |p| if (p != 0) gpu.freeDev(p);
        ptrs[0] = try up(gpu, x);
        ptrs[1] = try up(gpu, ids);
        ptrs[2] = try up(gpu, par[0..]);
        ptrs[3] = try gpu.allocF32(list + 2 * rows * n);
        var row = s;
        var args: [5]?*anyopaque = .{ &ptrs[0], &ptrs[1], &ptrs[2], &ptrs[3], &row };
        try gpu.launch(try gpu.func("ds2_dice"), .{ 1, 1, 1 }, .{ n, 1, 1 }, 0, &args);
        const out = try a.alloc(f32, list + 2 * rows * n);
        try gpu.get(out, ptrs[3]);
        var qi: [n]u32 = undefined;
        var qv: [n]f32 = undefined;
        const kept: u32 = @bitCast(out[2 * rows + 2 + s]);
        const want = sampler.drawOwn(x, ids, params, r, &qi, &qv) orelse {
            try testing.expectEqual(0, kept);
            continue;
        };
        try testing.expectEqual(want.ids.len, kept);
        for (want.ids, want.w, 0..) |id, w, j| {
            const e = out[list + 2 * rows * j + 2 * s ..];
            try testing.expectEqual(id, @as(u32, @bitCast(e[0])));
            try testing.expect(@abs(w - e[1]) <= 8); // (the two exps, of 2^24)
        }
        try testing.expectEqual(want.x, @as(u32, @bitCast(out[1 + s])));
        // the likeliest's confidence, as ds2_argmax gives it
        var top = -std.math.inf(f32);
        for (x, ids) |v, id| if (id >= 0) {
            top = @max(top, v);
        };
        var sum: f64 = 0;
        for (x, ids) |v, id| if (id >= 0) {
            sum += @exp(v - top);
        };
        try near(@floatCast(1 / sum), out[1 + rows + s], 1e-5);
    }
}

const Target = struct { drafter: []const u8, embed_file: []const u8, embed: []const u8, head_file: []const u8, head: []const u8 };
const Case = struct { pos: usize, anchor: u32, nb: usize, wide: bool, tokens: [7]u32, conf: [7]f32 };

// ZINC_DS2_CASE: a folder dev_tools/drafter/dspine2_ref.py made: target.json and cases 0, 1, ...: a pass's inputs (taps, bnd,
// state: f32; k, v: bf16) and what comes out (case.json, the last layer's normed rows in hn-int8.f32). With float inputs to
// the int8 matrices the two agree closely. The engine rounds those inputs to int8 too: a difference in the last bit turns
// a rounding over, and layer by layer that grows to the size of the rounding itself, so there only the size is checked.
test "a pass of a real DSpine2 checkpoint drafts what another implementation drafts, on the GPU (ZINC_DS2_CASE)" {
    const root = std.mem.span(std.c.getenv("ZINC_DS2_CASE") orelse return testkit.skip("set ZINC_DS2_CASE to a folder of cases", .{}));
    const io = testing.io;
    const gpa = testing.allocator;
    const gpu = try card();
    defer gpu.deinit();
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = std.Io.Dir.cwd();
    const json = struct {
        fn of(comptime T: type, al: std.mem.Allocator, text: []const u8) !T {
            return std.json.parseFromSliceLeaky(T, al, text, .{ .ignore_unknown_fields = true });
        }
    }.of;
    const t = try json(Target, a, try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/target.json", .{root}), a, .limited(1 << 20)));
    var ck = Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addFile(io, t.embed_file);
    if (!std.mem.eql(u8, t.embed_file, t.head_file)) try ck.addFile(io, t.head_file);
    const embed = try ck.mat(t.embed, (ck.get(t.embed) orelse return error.MissingTensor).shape);
    const head = try ck.mat(t.head, (ck.get(t.head) orelse return error.MissingTensor).shape);
    try gpu.uploadQ8(head);
    defer gpu.drop(head);
    const held = mem.vram.getPtrConst(.mtp);
    const before = held.get();
    const d = try DSpine2.load(io, gpa, gpu, t.drafter, embed, head, 40);
    defer d.deinit();
    d.min_p = 0; // all seven
    const took = held.get() - before;
    const plan = DSpine2.gpuBytes((try cwd.statFile(io, try std.fmt.allocPrint(a, "{s}/model.safetensors", .{t.drafter}), .{})).size);
    std.debug.print("the drafter holds {d} MB of VRAM, the plan says {d}\n", .{ took >> 20, plan >> 20 });
    try testing.expect(took <= plan and took > plan - plan / 16);
    var n: usize = 0;
    while (true) : (n += 1) {
        const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ root, n });
        const c = try json(Case, a, cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/case.json", .{dir}), a, .limited(1 << 20)) catch |e| if (n > 0) break else return e);
        const files = [_][]const u8{ "taps.f32", "bnd.f32", "state.f32", "k.bf16", "v.bf16" };
        var ptrs: [files.len]hal.DevPtr = @splat(0);
        defer for (ptrs) |p| if (p != 0) gpu.freeDev(p);
        for (files, &ptrs) |f, *p| p.* = try up(gpu, try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f }), a, .limited(1 << 30)));
        var in: @import("dspine2.zig").Input = .{ .anchor = c.anchor, .pos = c.pos, .taps = ptrs[0], .bnd = .{ ptrs[1], ptrs[1] + 3 * H * 4 }, .nb = c.nb, .k = undefined, .v = undefined, .state = .{ ptrs[2], ptrs[2] + 32 * 128 * 128 * 4 } };
        for (&in.k, &in.v, 0..) |*k, *v, i| {
            k.* = ptrs[3] + i * c.pos * 1024;
            v.* = ptrs[4] + i * c.pos * 1024;
        }
        const want = std.mem.bytesAsSlice(f32, try cwd.readFileAllocOptions(io, try std.fmt.allocPrint(a, "{s}/hn-int8.f32", .{dir}), a, .limited(1 << 20), .of(f32), null));
        for ([_]bool{ false, true }) |act8| {
            gpu.act8 = act8; // (the device step turns it on)
            var got: [7]u32 = undefined;
            var conf: [7]f32 = undefined;
            try testing.expectEqual(@as(usize, 7), try d.draft(in, c.wide, &got, &conf));
            const hn = try a.alloc(f32, 7 * H);
            try gpu.get(hn, d.b.hn);
            var off: [7]f64 = undefined;
            for (&off, 0..) |*o, r| {
                var dd: f64 = 0;
                var ww: f64 = 0;
                for (want[r * H ..][0..H], hn[r * H ..][0..H]) |x, y| {
                    dd += (@as(f64, x) - y) * (@as(f64, x) - y);
                    ww += @as(f64, x) * x;
                }
                o.* = @sqrt(dd / ww);
            }
            std.mem.sort(f64, &off, {}, std.sort.asc(f64));
            var unsure: f32 = 0;
            for (c.conf, conf) |x, y| unsure = @max(unsure, @abs(x - y));
            const bits = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.asBytes(&conf)), std.mem.sliceAsBytes(hn));
            std.debug.print("case {d}, {s} inputs: {any}, rows off by {e:.1} (middle), {e:.1} (most), confidence by {e:.1} (bits {x})\n", .{ n, if (act8) "int8" else "float", got, off[3], off[6], unsure, bits });
            if (act8) {
                try testing.expect(off[3] < 0.3);
                continue;
            }
            try testing.expectEqualSlices(u32, &c.tokens, &got);
            try testing.expect(off[6] < 1e-3 and unsure < 5e-3);
        }
    }
}
