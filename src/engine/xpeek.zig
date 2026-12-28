//! ZINC_PEEK=K (off): the next layer's experts guessed and read early on a Mac (xgpu.zig). The guess is the
//! next layer's router on this layer's MoE input, K experts a row, on the GPU beside this layer's own routing.
//! Those not wired go to xahead's threads once every read this layer needs is under way. A guess only moves a
//! read forward: no bit of the output changes, and no score.
const std = @import("std");
const Ptr = @import("../gpu/hal.zig").DevPtr;
const Gpu = @import("gpu.zig").Gpu;
const Mat = @import("mat.zig").Mat;
const Model = @import("model.zig").Model;
const Ahead = @import("xahead.zig").Ahead;

pub var test_k: ?usize = null;

pub fn asked() usize {
    if (test_k) |k| return k;
    const v = std.c.getenv("ZINC_PEEK") orelse return 0;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
}

/// The guessed experts of `rows` tables [n | k experts] that `wired` does not hold, each once, into out.
pub fn pick(tables: []const u32, rows: usize, k: usize, experts: usize, ctx: anytype, wired: fn (@TypeOf(ctx), u32) bool, out: []u32) usize {
    var n: usize = 0;
    for (0..rows) |t| {
        const row = tables[t * (1 + k) ..][0 .. 1 + k];
        for (row[1..][0..@min(row[0], k)]) |e| {
            if (e >= experts or n == out.len or wired(ctx, e)) continue;
            if (std.mem.findScalar(u32, out[0..n], e) != null) continue;
            out[n] = e;
            n += 1;
        }
    }
    return n;
}

pub const Peek = struct {
    k: usize, // a row
    open: usize, // layers that may be sent and not served
    rows: usize, // most a round
    routers: []Mat,
    logits: Ptr,
    tables: Ptr, // [open][rows][1 + k]
    wts: Ptr,
    list: [128]u32 = undefined, // what is asked for, of layer `li`
    n: usize = 0,
    li: usize = 0,
    /// Since the start: asked for, of them used by their layer, and of those the ones in memory when it came.
    guessed: u64 = 0,
    used: u64 = 0,
    in_time: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model, open: usize, rows: usize, k: usize) !Peek {
        const routers = try gpa.alloc(Mat, model.layers.len);
        errdefer gpa.free(routers);
        for (routers, model.layers) |*r, *l| r.* = l.moe.router;
        const logits = try gpu.allocFor(.scratch, rows * model.cfg.num_experts);
        errdefer gpu.freeDev(logits);
        const tables = try gpu.allocFor(.scratch, open * rows * (1 + k));
        errdefer gpu.freeDev(tables);
        const wts = try gpu.allocFor(.scratch, rows * k);
        return .{ .k = k, .open = open, .rows = rows, .routers = routers, .logits = logits, .tables = tables, .wts = wts };
    }

    pub fn deinit(p: *Peek, gpa: std.mem.Allocator, gpu: *Gpu) void {
        for ([_]Ptr{ p.logits, p.tables, p.wts }) |b| gpu.freeDev(b);
        gpa.free(p.routers);
    }

    fn table(p: *const Peek, slot: usize) Ptr {
        return p.tables + 4 * slot * p.rows * (1 + p.k);
    }

    /// Sends the guess for the layer after li, into slot's table: beside li's own routing, before the CPU is told.
    pub fn launch(p: *Peek, gpu: *Gpu, route: @import("../gpu/hal.zig").Func, slot: u64, li: usize, x: Ptr, n: usize, experts: usize) !void {
        if (li + 1 >= p.routers.len) return;
        try gpu.mmDev(p.routers[li + 1], n, x, p.logits);
        var l = p.logits;
        var e: u32 = @intCast(experts);
        var k: u32 = @intCast(p.k);
        var norm: u32 = 1;
        var t = p.table(@intCast(slot % p.open));
        var w = p.wts;
        var q = [_]?*anyopaque{ &l, &e, &k, &norm, &t, &w };
        try gpu.launch(route, .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &q);
    }

    /// Slot's guesses, of layer li: those to ask for are kept for `post` and for the count.
    pub fn take(p: *Peek, slot: u64, li: usize, n: usize, experts: usize, ctx: anytype, wired: fn (@TypeOf(ctx), u32) bool) void {
        p.n = 0;
        p.li = li;
        if (li >= p.routers.len) return;
        const t = @as([*]const u32, @ptrFromInt(p.table(@intCast(slot % p.open))));
        p.n = pick(t[0 .. n * (1 + p.k)], n, p.k, experts, ctx, wired, &p.list);
        p.guessed += p.n;
    }

    pub fn post(p: *const Peek, a: *Ahead, experts: usize) void {
        for (p.list[0..p.n]) |e| a.ask(p.li * experts + e, true);
        a.wake();
    }

    pub fn has(p: *const Peek, li: usize, e: u32) bool {
        return p.li == li and std.mem.findScalar(u32, p.list[0..p.n], e) != null;
    }
};

test "guesses: each once, only those not wired, no more than fit" {
    const Wired = struct {
        fn f(_: void, e: u32) bool {
            return e == 7;
        }
    };
    const tables = [_]u32{ 3, 1, 7, 2, 3, 2, 9, 99 }; // two rows of 3; 99 is no expert
    var out: [8]u32 = undefined;
    const n = pick(&tables, 2, 3, 16, {}, Wired.f, &out);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 9 }, out[0..n]);
    try std.testing.expectEqual(@as(usize, 2), pick(&tables, 2, 3, 16, {}, Wired.f, out[0..2]));
}
