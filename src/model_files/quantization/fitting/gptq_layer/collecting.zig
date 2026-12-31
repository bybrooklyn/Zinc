//! What each expert sees, collected.
const std = @import("std");
pub const Model = @import("../../../../engine/models/qwen4/model.zig").Model;
pub const Pool = @import("../../../../engine/hardware/cpu/pool.zig").Pool;
pub const gptq = @import("../gptq.zig");
pub const rot = @import("../../../../engine/experts/loading/rot.zig");
const gq = @import("../gptq_gpu.zig");

/// Every routed expert's inputs of one layer, with token indices.
pub const Collector = struct {
    gpa: std.mem.Allocator,
    k: usize,
    H: usize,
    I: usize,
    base: *const usize,
    xs: []std.ArrayList(f32),
    act: []std.ArrayList(f32),
    tok: []std.ArrayList(u32),
    all: std.ArrayList(f32) = .empty,
    failed: bool = false,

    pub fn init(gpa: std.mem.Allocator, m: *const Model, base: *const usize) !Collector {
        const E = m.cfg.num_experts;
        const c: Collector = .{ .gpa = gpa, .k = m.cfg.top_k, .H = m.cfg.hidden_size, .I = m.cfg.moe_inter, .base = base, .xs = try gpa.alloc(std.ArrayList(f32), E), .act = try gpa.alloc(std.ArrayList(f32), E), .tok = try gpa.alloc(std.ArrayList(u32), E) };
        for (c.xs, c.act, c.tok) |*a, *b, *t| {
            a.* = .empty;
            b.* = .empty;
            t.* = .empty;
        }
        return c;
    }

    pub fn clear(c: *Collector) void {
        for (c.xs, c.act, c.tok) |*a, *b, *t| {
            a.clearAndFree(c.gpa);
            b.clearAndFree(c.gpa);
            t.clearAndFree(c.gpa);
        }
        c.all.clearAndFree(c.gpa);
    }

    pub fn deinit(c: *Collector) void {
        c.clear();
        c.gpa.free(c.xs);
        c.gpa.free(c.act);
        c.gpa.free(c.tok);
    }

    /// Every expert down to at most `cap` evenly spaced tokens.
    pub fn capTo(c: *Collector, cap: usize) void {
        for (c.xs, c.act, c.tok) |*a, *b, *t| {
            const n = t.items.len;
            if (n <= cap) continue;
            for (0..cap) |i| {
                const s = i * n / cap;
                @memmove(a.items[i * c.H ..][0..c.H], a.items[s * c.H ..][0..c.H]);
                @memmove(b.items[i * c.I ..][0..c.I], b.items[s * c.I ..][0..c.I]);
                t.items[i] = t.items[s];
            }
            a.shrinkAndFree(c.gpa, cap * c.H);
            b.shrinkAndFree(c.gpa, cap * c.I);
            t.shrinkAndFree(c.gpa, cap);
        }
    }

    pub fn count(c: *const Collector, e: usize) usize {
        return c.tok[e].items.len;
    }

    pub fn hook(c: *Collector) @import("../../../../engine/models/qwen4/state.zig").Collect {
        return .{ .ctx = c, .tokens = tokens, .expert = expert };
    }

    fn tokens(ctx: *anyopaque, x: []const f32) void {
        const c: *Collector = @ptrCast(@alignCast(ctx));
        c.all.appendSlice(c.gpa, x) catch {
            c.failed = true;
        };
    }

    pub fn expert(ctx: *anyopaque, e: usize, slots: []const u32, xs: []const f32, act: []const f32) void {
        const c: *Collector = @ptrCast(@alignCast(ctx));
        c.xs[e].appendSlice(c.gpa, xs) catch {
            c.failed = true;
        };
        c.act[e].appendSlice(c.gpa, act) catch {
            c.failed = true;
        };
        for (slots) |s| c.tok[e].append(c.gpa, @intCast(c.base.* + s / c.k)) catch {
            c.failed = true;
        };
    }
};

/// Mean of x x^T over the rows of all parts (lower triangle). The parts' Grams are
/// computed in waves across the pool but summed in part order, so the result is
/// bit-identical one part at a time; a 256-row part's Gram is one gemm k-block.
pub fn avgGram(gpa: std.mem.Allocator, pool: ?*Pool, parts: []const []const f32, d: usize) ![]f32 {
    const T = 8;
    const Job = struct {
        parts: []const []const f32,
        d: usize,
        base: usize = 0,
        part: [T][]f32,
        xt: [T][]f32,
        fn work(p: *anyopaque, g: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            const x = j.parts[j.base + g];
            const n = x.len / j.d;
            if (n == 0) return @memset(j.part[g], 0);
            @import("../gptq.zig").gram(x, n, j.d, j.xt[g][0 .. j.d * n], j.part[g]);
        }
    };
    var job: Job = .{ .parts = parts, .d = d, .part = undefined, .xt = undefined };
    var most: usize = 0;
    var rows: usize = 0;
    for (parts) |x| {
        most = @max(most, x.len / d);
        rows += x.len / d;
    }
    const buf = try gpa.alloc(f32, T * (d * d + d * @max(most, 1)));
    defer gpa.free(buf);
    @memset(buf, 0);
    for (0..T) |g| {
        job.part[g] = buf[g * (d * d + d * @max(most, 1)) ..][0 .. d * d];
        job.xt[g] = buf[g * (d * d + d * @max(most, 1)) + d * d ..][0 .. d * @max(most, 1)];
    }
    const out = try gpa.alloc(f32, d * d);
    @memset(out, 0);
    var base: usize = 0;
    while (base < parts.len) : (base += T) {
        const cnt = @min(T, parts.len - base);
        job.base = base;
        if (pool) |p| p.run(cnt, &job, Job.work) else for (0..cnt) |g| Job.work(&job, g);
        for (0..cnt) |g| for (out, job.part[g]) |*o, v| {
            o.* += v;
        };
    }
    const inv: f32 = 1 / @as(f32, @floatFromInt(@max(1, rows)));
    for (out) |*o| o.* *= inv;
    return out;
}

/// avgGram of the rows of x [n x d] in 256-row blocks (gemm's k-block), summed in
/// order: bit-identical to StreamH's iall accumulation over the same rows.
pub fn avgRows(gpa: std.mem.Allocator, pool: ?*Pool, x: []const f32, d: usize) ![]f32 {
    const n = x.len / d;
    const nb = (n + 255) / 256;
    const parts = try gpa.alloc([]const f32, @max(nb, 1));
    defer gpa.free(parts);
    for (0..@max(nb, 1)) |i| {
        const lo = @min(i * 256, n);
        const hi = @min((i + 1) * 256, n);
        parts[i] = x[lo * d .. hi * d];
    }
    return avgGram(gpa, pool, parts[0..@max(nb, 1)], d);
}

/// H for inputs x [n x d] (lower), blended with the layer average; xt gets X^T.
pub fn buildH(x: []const f32, n: usize, d: usize, avg: ?[]const f32, prior: f32, xt: []f32, h: []f32) void {
    gptq.gram(x, n, d, xt, h);
    const nf: f32 = @floatFromInt(n);
    const p: f32 = if (avg != null) prior else 0;
    const inv = 1 / @max(nf + p, 1);
    if (avg) |a| {
        for (h, a) |*o, v| o.* = (o.* + p * v) * inv;
    } else for (h) |*o| {
        o.* *= inv;
    }
}

/// Per-expert Hessians streamed during the walk: the hooks only buffer rows; past
/// `hold_max` bytes, and at the layer's end (flushAll), they are flushed into the summed
/// Grams on the pool, in blocks of exactly 256 rows (gemm's k-block, so the sums
/// are bit-identical to one Gram over all rows, whatever the hook's chunk sizes).
/// Past `cap` an expert thins out (see `thin`). With a rotation (`rot_gu`/`rot_dn`) the
/// rows are rotated (R x) before their Gram, so every Gram already is R H R^T -- the same
/// basis the in-memory path's rotated inputs give -- and the layer averages built from
/// them rotate with the experts.
pub const StreamH = struct {
    gpa: std.mem.Allocator,
    H: usize,
    I: usize,
    E: usize,
    counts: []usize,
    hgu: []f32,
    hdn: []f32,
    iall: []f32,
    iall_buf: std.ArrayList(f32) = .empty,
    iall_n: usize = 0,
    bp: []std.ArrayList(f32),
    ba: []std.ArrayList(f32),
    cap: usize = 0,
    /// Per expert: one row in `every` is taken, and how many to pass over before the next.
    every: []usize,
    skip: []usize,
    failed: bool = false,
    /// Rotation signs for gate_up/down inputs (owned by the fill loop), or null.
    rot_gu: ?[]const f32 = null,
    rot_dn: ?[]const f32 = null,
    /// Flushes run one expert a task on it (null: the caller's thread).
    pool: ?*Pool = null,
    /// The Grams on CUDA (bit-identical), or null.
    gpu: ?*gq.Dev = null,
    /// Every sample_every-th token's input, not rotated (0: none), for downAvg.
    sample: std.ArrayList(f32) = .empty,
    sample_every: usize = 0,
    /// Floats buffered and not yet in a Gram.
    held: usize = 0,
    /// Buffered floats that force a flush mid-walk: RAM stays bounded at any token count.
    hold_max: usize = (2 << 30) / @sizeOf(f32),

    pub const flush_at = 256;

    pub fn init(gpa: std.mem.Allocator, m: *const Model, cap: usize) !StreamH {
        const c = &m.cfg;
        const E = c.num_experts;
        const s: StreamH = .{ .gpa = gpa, .H = c.hidden_size, .I = c.moe_inter, .E = E, .counts = try gpa.alloc(usize, E), .hgu = try gpa.alloc(f32, E * c.hidden_size * c.hidden_size), .hdn = try gpa.alloc(f32, E * c.moe_inter * c.moe_inter), .iall = try gpa.alloc(f32, c.hidden_size * c.hidden_size), .bp = try gpa.alloc(std.ArrayList(f32), E), .ba = try gpa.alloc(std.ArrayList(f32), E), .every = try gpa.alloc(usize, E), .skip = try gpa.alloc(usize, E), .cap = if (cap == 0) 0 else @max(2, cap - cap % 2) }; // even: thin halves it
        for (s.bp, s.ba) |*a, *b| {
            a.* = .empty;
            b.* = .empty;
        }
        @memset(s.counts, 0);
        @memset(s.every, 1);
        @memset(s.skip, 0);
        @memset(s.hgu, 0);
        @memset(s.hdn, 0);
        @memset(s.iall, 0);
        return s;
    }

    pub fn deinit(s: *StreamH) void {
        s.gpa.free(s.counts);
        s.gpa.free(s.every);
        s.gpa.free(s.skip);
        s.gpa.free(s.hgu);
        s.gpa.free(s.hdn);
        s.gpa.free(s.iall);
        s.iall_buf.deinit(s.gpa);
        s.sample.deinit(s.gpa);
        for (s.bp, s.ba) |*a, *b| {
            a.deinit(s.gpa);
            b.deinit(s.gpa);
        }
        s.gpa.free(s.bp);
        s.gpa.free(s.ba);
    }

    pub fn clear(s: *StreamH) void {
        @memset(s.counts, 0);
        @memset(s.every, 1);
        @memset(s.skip, 0);
        @memset(s.hgu, 0);
        @memset(s.hdn, 0);
        @memset(s.iall, 0);
        s.iall_buf.clearRetainingCapacity();
        s.sample.clearRetainingCapacity();
        s.iall_n = 0;
        s.held = 0;
        // freed: an expert busy in one layer would keep its room in all later ones
        for (s.bp, s.ba) |*a, *b| {
            a.clearAndFree(s.gpa);
            b.clearAndFree(s.gpa);
        }
    }

    /// Rows into the rotated basis, once, right before their Gram: R H R^T, as the
    /// weights W R^T. (Rotating the summed H would differ in rounding.)
    fn turn(signs: ?[]const f32, rows: []f32) void {
        if (signs) |r| rot.rotateRows(r, rows);
    }

    pub fn hook(s: *StreamH) @import("../../../../engine/models/qwen4/state.zig").Collect {
        return .{ .ctx = s, .tokens = shTokens, .expert = shExpert };
    }

    fn shTokens(ctx: *anyopaque, x: []const f32) void {
        const s: *StreamH = @ptrCast(@alignCast(ctx));
        s.iall_buf.appendSlice(s.gpa, x) catch {
            s.failed = true;
            return;
        };
        if (s.sample_every > 0) for (0..x.len / s.H) |t| {
            if ((s.iall_n + t) % s.sample_every == 0) s.sample.appendSlice(s.gpa, x[t * s.H ..][0..s.H]) catch {
                s.failed = true;
            };
        };
        s.iall_n += x.len / s.H;
        s.held += x.len;
        s.bound() catch {
            s.failed = true;
        };
    }

    fn flushIallBlock(s: *StreamH) !usize {
        const xt = try s.gpa.alloc(f32, s.H * flush_at);
        defer s.gpa.free(xt);
        turn(s.rot_gu, s.iall_buf.items[0 .. flush_at * s.H]);
        gptq.gramAdd(s.iall_buf.items[0 .. flush_at * s.H], flush_at, s.H, xt, s.iall, 1);
        const rest = s.iall_buf.items.len - flush_at * s.H;
        if (rest > 0) std.mem.copyForwards(f32, s.iall_buf.items[0..rest], s.iall_buf.items[flush_at * s.H ..]);
        s.iall_buf.shrinkRetainingCapacity(rest);
        return flush_at;
    }

    fn flushIall(s: *StreamH) !void {
        while (s.iall_buf.items.len / s.H >= flush_at) _ = try s.flushIallBlock();
        if (s.iall_buf.items.len == 0) return;
        const n = s.iall_buf.items.len / s.H;
        const xt = try s.gpa.alloc(f32, s.H * @max(n, 1));
        defer s.gpa.free(xt);
        turn(s.rot_gu, s.iall_buf.items);
        gptq.gramAdd(s.iall_buf.items, n, s.H, xt, s.iall, 1);
        s.iall_buf.clearRetainingCapacity();
    }

    fn shExpert(ctx: *anyopaque, e: usize, slots: []const u32, xs: []const f32, act: []const f32) void {
        const s: *StreamH = @ptrCast(@alignCast(ctx));
        _ = slots;
        s.add(e, xs, act) catch {
            s.failed = true;
        };
    }

    pub fn add(s: *StreamH, e: usize, xs: []const f32, act: []const f32) !void {
        const n = @min(xs.len / s.H, act.len / s.I);
        if (s.cap == 0) return s.keep(e, n, xs, act);
        var i: usize = 0;
        while (i < n) {
            const pass = @min(s.skip[e], n - i);
            s.skip[e] -= pass;
            i += pass;
            if (i == n) return;
            if (s.counts[e] == s.cap) try s.thin(e);
            const take = if (s.every[e] == 1) @min(n - i, s.cap - s.counts[e]) else 1;
            try s.keep(e, take, xs[i * s.H ..], act[i * s.I ..]);
            i += take;
            s.skip[e] = s.every[e] - 1;
        }
    }

    /// Full, and more rows come: what is summed counts half from here on and only half as
    /// many rows are taken. So every stretch of the text weighs by its own rows, without
    /// knowing beforehand how many there will be, and without holding any to drop later.
    /// An expert that never gets past `cap` keeps each row whole.
    fn thin(s: *StreamH, e: usize) !void {
        try s.flush(e);
        for (s.hgu[e * s.H * s.H ..][0 .. s.H * s.H]) |*v| v.* *= 0.5;
        for (s.hdn[e * s.I * s.I ..][0 .. s.I * s.I]) |*v| v.* *= 0.5;
        s.counts[e] /= 2;
        s.every[e] *= 2;
    }

    fn keep(s: *StreamH, e: usize, take: usize, xs: []const f32, act: []const f32) !void {
        if (take == 0) return;
        try s.bp[e].appendSlice(s.gpa, xs[0 .. take * s.H]);
        try s.ba[e].appendSlice(s.gpa, act[0 .. take * s.I]);
        s.counts[e] += take;
        s.held += take * (s.H + s.I);
        try s.bound();
    }

    /// Past hold_max, every full block goes into its Gram.
    fn bound(s: *StreamH) !void {
        if (s.held < s.hold_max) return;
        try s.drain(false);
        s.held = 0;
        for (s.bp, s.ba) |a, b| s.held += a.items.len + b.items.len;
        s.held += s.iall_buf.items.len;
    }

    /// Full blocks (`all`: and the rest) of every expert and of the layer average, one
    /// pool task each.
    fn drain(s: *StreamH, all: bool) !void {
        const Job = struct {
            s: *StreamH,
            all: bool,
            failed: std.atomic.Value(bool) = .init(false),
            fn work(p: *anyopaque, e: usize) void {
                const j: *@This() = @ptrCast(@alignCast(p));
                j.one(e) catch j.failed.store(true, .monotonic);
            }
            fn one(j: *@This(), e: usize) !void {
                const x = j.s;
                if (e == x.E) {
                    if (x.gpu) |d| {
                        const slot = try d.acquire();
                        defer d.release(slot);
                        return gramOn(slot, &x.iall_buf, x.H, x.iall, x.rot_gu, j.all);
                    }
                    if (j.all) return x.flushIall();
                    while (x.iall_buf.items.len / x.H >= flush_at) _ = try x.flushIallBlock();
                } else if (x.gpu) |d| {
                    const slot = try d.acquire();
                    defer d.release(slot);
                    try x.flushOn(slot, e, j.all);
                } else if (j.all) try x.flush(e) else while (x.bp[e].items.len / x.H >= flush_at) try x.flushBlock(e);
            }
        };
        var job: Job = .{ .s = s, .all = all };
        if (s.pool) |p| p.run(s.E + 1, &job, Job.work) else for (0..s.E + 1) |e| Job.work(&job, e);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Expert e's full blocks (`all`: every row) into its Grams on the GPU, in one call
    /// each: its k-blocks are the CPU's 256-row flushes.
    fn flushOn(s: *StreamH, slot: *gq.Slot, e: usize, all: bool) !void {
        try gramOn(slot, &s.bp[e], s.H, s.hgu[e * s.H * s.H ..][0 .. s.H * s.H], s.rot_gu, all);
        try gramOn(slot, &s.ba[e], s.I, s.hdn[e * s.I * s.I ..][0 .. s.I * s.I], s.rot_dn, all);
    }

    fn gramOn(slot: *gq.Slot, rows: *std.ArrayList(f32), d: usize, h: []f32, signs: ?[]const f32, all: bool) !void {
        var n = rows.items.len / d;
        if (!all) n -= n % flush_at;
        if (n == 0) return;
        turn(signs, rows.items[0 .. n * d]);
        try slot.gram(rows.items[0 .. n * d], n, d, h);
        const rest = rows.items.len - n * d;
        if (rest > 0) std.mem.copyForwards(f32, rows.items[0..rest], rows.items[n * d ..]);
        rows.shrinkRetainingCapacity(rest);
    }

    fn flushBlock(s: *StreamH, e: usize) !void {
        const xt = try s.gpa.alloc(f32, s.H * flush_at);
        defer s.gpa.free(xt);
        const xt2 = try s.gpa.alloc(f32, s.I * flush_at);
        defer s.gpa.free(xt2);
        turn(s.rot_gu, s.bp[e].items[0 .. flush_at * s.H]);
        turn(s.rot_dn, s.ba[e].items[0 .. flush_at * s.I]);
        gptq.gramAdd(s.bp[e].items[0 .. flush_at * s.H], flush_at, s.H, xt, s.hgu[e * s.H * s.H ..][0 .. s.H * s.H], 1);
        gptq.gramAdd(s.ba[e].items[0 .. flush_at * s.I], flush_at, s.I, xt2, s.hdn[e * s.I * s.I ..][0 .. s.I * s.I], 1);
        const rest_p = s.bp[e].items.len - flush_at * s.H;
        if (rest_p > 0) std.mem.copyForwards(f32, s.bp[e].items[0..rest_p], s.bp[e].items[flush_at * s.H ..]);
        s.bp[e].shrinkRetainingCapacity(rest_p);
        const rest_a = s.ba[e].items.len - flush_at * s.I;
        if (rest_a > 0) std.mem.copyForwards(f32, s.ba[e].items[0..rest_a], s.ba[e].items[flush_at * s.I ..]);
        s.ba[e].shrinkRetainingCapacity(rest_a);
    }

    pub fn flush(s: *StreamH, e: usize) !void {
        while (s.bp[e].items.len / s.H >= flush_at) try s.flushBlock(e);
        if (s.bp[e].items.len == 0) return;
        const xt = try s.gpa.alloc(f32, s.H * @max(s.bp[e].items.len / s.H, 1));
        defer s.gpa.free(xt);
        const xt2 = try s.gpa.alloc(f32, s.I * @max(s.ba[e].items.len / s.I, 1));
        defer s.gpa.free(xt2);
        turn(s.rot_gu, s.bp[e].items);
        turn(s.rot_dn, s.ba[e].items);
        gptq.gramAdd(s.bp[e].items, s.bp[e].items.len / s.H, s.H, xt, s.hgu[e * s.H * s.H ..][0 .. s.H * s.H], 1);
        gptq.gramAdd(s.ba[e].items, s.ba[e].items.len / s.I, s.I, xt2, s.hdn[e * s.I * s.I ..][0 .. s.I * s.I], 1);
        s.bp[e].clearRetainingCapacity();
        s.ba[e].clearRetainingCapacity();
    }

    pub fn flushAll(s: *StreamH) !void {
        try s.drain(true);
        s.held = 0;
    }
};

/// Tokens a layer that downAvg sees: 8 a column of down.
pub const down_sample = 4096;

/// The mean of h h^T (lower) over the sampled tokens xt [H x n], h = silu(gate x) * up x of
/// this expert's own gate_up gu: the prior of its down. Other experts' hidden units are
/// other features, so their average says nothing about this one's.
pub fn downAvg(gpa: std.mem.Allocator, gu: []const f32, xt: []const f32, n: usize, H: usize, I: usize, signs: ?[]const f32) ![]f32 {
    const y = try gpa.alloc(f32, 2 * I * n);
    defer gpa.free(y);
    @memset(y, 0);
    @import("../../../../engine/hardware/cpu/linalg.zig").gemm(2 * I, n, H, 1, gu.ptr, H, xt.ptr, n, y.ptr, n);
    const a = try gpa.alloc(f32, n * I);
    defer gpa.free(a);
    for (0..n) |t| for (a[t * I ..][0..I], 0..) |*v, i| {
        v.* = @import("../../../../engine/hardware/cpu/math.zig").silu(y[i * n + t]) * y[(I + i) * n + t];
    };
    if (signs) |r| rot.rotateRows(r, a);
    const h = try gpa.alloc(f32, I * I);
    gptq.gram(a, n, I, y[0 .. I * n], h);
    const inv = 1 / @as(f32, @floatFromInt(n));
    for (h) |*v| v.* *= inv;
    return h;
}
