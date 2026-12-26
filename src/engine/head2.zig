//! ZINC_HEAD2=1 (CUDA, off by default): the vocabulary head in two steps. The lm_head lies in VRAM with 4 bits and scores every
//! word; the best 1,024 then get their int8 row's score, read by the card from page-locked RAM (2 MB a token), in place in the
//! logits row. Whoever reads the row (argmax, sampling, a drafter) needs to know nothing of it. Half the head's VRAM and reads,
//! for 0.5 GB of RAM.
//! Open: a restricted output (a grammar's allowed words) gets exact scores in Model.headLogits only; the device step, verify
//! rounds and constrained.zig read the row, where a word outside the best 1,024 has its 4-bit score.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const Mat = @import("mat.zig").Mat;
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const Pool = @import("pool.zig").Pool;

pub const Head2 = struct {
    /// Words with an exact score. Measured: KL 0.0006 at 1,024, 0.0147 for 4 bits alone.
    pub const best = 1024;
    /// Rows a launch: more go in turns through the same ids.
    const most = 64;

    key: [*]const u8,
    rows: usize,
    cols: usize,
    rb: usize,
    ring: hal.HostRing,
    ids: hal.DevPtr,
    topk: hal.Func,
    fixer: hal.Func,

    pub fn init(gpu: *Gpu, m: Mat, pool: ?*Pool) !Head2 {
        if (hal.vulkan() or hal.hip or hal.metal or m.cols % 2048 != 0 or m.rows < best) return error.Unsupported;
        const rb = Gpu.q8gRowBytes(m.cols, 6);
        var ring = try hal.Backend.allocHostRing(m.rows * rb);
        errdefer hal.Backend.freeHostRing(&ring);
        var fill: Fill = .{ .m = m, .rb = rb, .out = @ptrCast(ring.host_ptr.?), .gpa = gpu.gpa };
        const parts = (m.rows + Fill.rows - 1) / Fill.rows;
        if (pool) |p| p.run(parts, &fill, Fill.part) else for (0..parts) |i| Fill.part(&fill, i);
        if (fill.failed.load(.acquire)) return error.OutOfMemory;
        const topk = try gpu.func("ds2_topk");
        const fixer = try gpu.func("head2_fix");
        return .{ .key = m.data.ptr, .rows = m.rows, .cols = m.cols, .rb = rb, .ring = ring, .ids = try hal.Backend.allocFor(.scratch, most * best * 4), .topk = topk, .fixer = fixer };
    }

    pub fn deinit(h: *Head2) void {
        hal.Backend.free(h.ids);
        hal.Backend.freeHostRing(&h.ring);
    }

    /// Whether m is the whole head (a drafter's product with its first rows stays the 4-bit one).
    pub fn of(h: *const Head2, m: Mat) bool {
        return m.data.ptr == h.key and m.rows == h.rows;
    }

    /// y [n][V]: the 4-bit scores of x [n][C], its best words put right.
    pub fn fix(h: *Head2, gpu: *Gpu, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
        var at: usize = 0;
        while (at < n) : (at += most) {
            const k: u32 = @intCast(@min(most, n - at));
            var xp = x + at * h.cols * 4;
            var yp = y + at * h.rows * 4;
            var ids = h.ids;
            var V: u32 = @intCast(h.rows);
            var K: u32 = best;
            var width: f32 = 32; // scores this far under the best one can still be among them
            var extra: i32 = 0;
            var p1 = [_]?*anyopaque{ &yp, &V, &K, &width, &ids, &extra };
            try gpu.launch(h.topk, .{ k, 1, 1 }, .{ 1024, 1, 1 }, 0, &p1);
            var rows = h.ring.dev_ptr;
            var rb: u32 = @intCast(h.rb);
            var C: u32 = @intCast(h.cols);
            var p2 = [_]?*anyopaque{ &xp, &ids, &rows, &rb, &C, &V, &K, &yp };
            try gpu.launch(h.fixer, .{ best / 8, k, 1 }, .{ 256, 1, 1 }, 0, &p2);
        }
    }

    /// Words a grammar allows: their exact scores from the host's side, wherever the coarse head put them.
    pub fn exact(h: *const Head2, x: []const f32, ids: []const u32, out: []f32) void {
        const all: [*]const u8 = @ptrCast(h.ring.host_ptr.?);
        for (ids, out) |id, *o| {
            const row = all[id * h.rb ..][0..h.rb];
            var s: f32 = 0;
            for (0..h.cols / 64) |g| {
                var p: f32 = 0;
                for (x[g * 64 ..][0..64], row[g * 64 ..][0..64]) |v, c| p += v * @as(f32, @floatFromInt(@as(i8, @bitCast(c))));
                const sc: f16 = @bitCast(std.mem.readInt(u16, row[h.cols + 2 * g ..][0..2], .little));
                s += p * sc;
            }
            o.* = s;
        }
    }
};

const Fill = struct {
    const rows = 1024;
    m: Mat,
    rb: usize,
    out: [*]u8,
    gpa: std.mem.Allocator,
    failed: std.atomic.Value(bool) = .init(false),

    fn part(ctx: *anyopaque, i: usize) void {
        const f: *Fill = @ptrCast(@alignCast(ctx));
        const w = f.gpa.alloc(f32, f.m.cols) catch return f.failed.store(true, .release);
        defer f.gpa.free(w);
        for (i * rows..@min(f.m.rows, (i + 1) * rows)) |r| {
            f.m.row(r, w);
            gpu_mod.quantRowQ8G(w, f.out[r * f.rb ..][0..f.rb], 64);
        }
    }
};

test "two-step head: the best words get the int8 rows' scores, the others keep the 4-bit ones, a drafter's part is left alone" {
    const t = std.testing;
    const gpu = Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.vulkan() or hal.metal or hal.hip) return @import("../testkit.zig").skip("CUDA only (head2_fix)", .{});
    gpu.act8 = true;
    gpu.spec.model = &@import("descr.zig").qwen4_35b_a3b;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x4ead);
    const rnd = prng.random();
    const V = 4096;
    const C = 2048;
    const n_most = 70; // more rows than one launch takes
    const raw = try a.alloc(u16, V * C);
    for (raw) |*r| r.* = @import("../pack/safetensors.zig").f32ToBf16(rnd.floatNorm(f32) * 0.02);
    const m: Mat = .{ .enc = .bf16, .rows = V, .cols = C, .data = std.mem.sliceAsBytes(raw) };
    try gpu.uploadQ4(m);
    const xh = try a.alloc(f32, n_most * C);
    for (xh) |*x| x.* = rnd.floatNorm(f32);
    const dx = try gpu.allocF32(n_most * C);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(n_most * V);
    defer gpu.freeDev(dy);
    try gpu.put(dx, xh);
    const coarse = try a.alloc(f32, n_most * V);
    const got = try a.alloc(f32, n_most * V);
    const ids = try a.alloc(u32, V);
    for (ids, 0..) |*id, i| id.* = @intCast(i);
    const want = try a.alloc(f32, V);
    const order = try a.alloc(u32, V);
    for ([_]usize{ 1, 3, n_most }) |n| {
        if (gpu.head2) |*h| h.deinit();
        gpu.head2 = null;
        try gpu.mmDev(m, n, dx, dy);
        try gpu.get(coarse[0 .. n * V], dy);
        gpu.head2 = try Head2.init(gpu, m, null);
        try gpu.mmDev(m, n, dx, dy);
        try gpu.get(got[0 .. n * V], dy);
        for (0..n) |r| {
            const c: []f32 = coarse[r * V ..][0..V];
            gpu.head2.?.exact(xh[r * C ..][0..C], ids, want);
            @memcpy(order, ids);
            std.mem.sort(u32, order, c, struct {
                fn f(s: []f32, x: u32, y: u32) bool {
                    return s[x] > s[y];
                }
            }.f);
            var fixed: usize = 0;
            for (order, 0..) |id, place| {
                const g = got[r * V + id];
                if (g == c[id] and place >= Head2.best / 2) continue;
                try t.expect(place < Head2.best);
                try t.expectApproxEqAbs(want[id], g, 1e-4 * (1 + @abs(want[id])));
                fixed += 1;
            }
            try t.expect(fixed > Head2.best * 9 / 10); // (the cut is a histogram's: a bin's words less than 1,024)
        }
    }
    // a drafter's product with the first rows is the 4-bit one
    var part = m;
    part.rows = 2048;
    part.data = part.data[0 .. part.rows * part.rowBytes()];
    try gpu.mvDev(part, dx, dy);
    try gpu.get(got[0..2048], dy);
    const h = gpu.head2.?;
    gpu.head2 = null;
    try gpu.mvDev(part, dx, dy);
    try gpu.get(coarse[0..2048], dy);
    gpu.head2 = h;
    try t.expectEqualSlices(f32, coarse[0..2048], got[0..2048]);
}

test "a drafter that reads the head's int8 rows refuses a packed head, and takes the two-step head's rows" {
    const t = std.testing;
    const DSpine2 = @import("dspine2.zig").DSpine2;
    const gpu = Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.vulkan() or hal.metal or hal.hip) return @import("../testkit.zig").skip("CUDA only (dspine2)", .{});
    gpu.spec.model = &@import("descr.zig").qwen4_35b_a3b;
    const raw = try t.allocator.alloc(u16, 3 * 2048 * 2048);
    defer t.allocator.free(raw);
    for (raw, 0..) |*r, i| r.* = @import("../pack/safetensors.zig").f32ToBf16(@as(f32, @floatFromInt(i % 251)) - 125);
    var ms: [3]Mat = undefined; // 4, 6 and 8 bits
    for (&ms, 0..) |*m, k| m.* = .{ .enc = .bf16, .rows = 2048, .cols = 2048, .data = std.mem.sliceAsBytes(raw[k * 2048 * 2048 ..][0 .. 2048 * 2048]) };
    try gpu.uploadQ4(ms[0]);
    try gpu.uploadQ6(ms[1]);
    try gpu.uploadQ8(ms[2]);
    // past the check on the head it looks for its own file, which is not there
    try t.expectError(error.UnsupportedDFlash, DSpine2.load(t.io, t.allocator, gpu, "/nonexistent", ms[0], ms[0], 40));
    try t.expectError(error.UnsupportedDFlash, DSpine2.load(t.io, t.allocator, gpu, "/nonexistent", ms[1], ms[1], 40));
    try t.expectError(error.FileNotFound, DSpine2.load(t.io, t.allocator, gpu, "/nonexistent", ms[2], ms[2], 40));
    gpu.head2 = try Head2.init(gpu, ms[0], null);
    try t.expectError(error.FileNotFound, DSpine2.load(t.io, t.allocator, gpu, "/nonexistent", ms[0], ms[0], 40));
    // another head's rows are not this one's
    try t.expectError(error.UnsupportedDFlash, DSpine2.load(t.io, t.allocator, gpu, "/nonexistent", ms[1], ms[1], 40));
}
