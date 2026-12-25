//! Routed experts on the GPU of a Mac that holds only part of them: those in slots of our own
//! (xown.zig) are read where they stand, and the CPU reads the missing ones into places of their own
//! while the GPU computes the others. The GPU makes the choice and looks the slots up itself, so a
//! layer is sent before the one before it is done. Two counts keep the order:
//!   chosen  the GPU raises it: this layer's list can be read
//!   ready   the CPU raises it: what was missing is there, the GPU goes on
//! Layers depend on each other, so one set of places serves all: when a layer has chosen, the one
//! before has read its own. The arithmetic is k_mx_sel's and k_xe_sum's, so no bit depends on who was there.
//! Whatever waits for the GPU has to serve first (B.before_wait), or both would wait for ever.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const State = @import("state.zig").State;
const Model = @import("model.zig").Model;
const Pool = @import("pool.zig").Pool;
const bpx = @import("bpx.zig");
const prefetch = @import("prefetch.zig");
const readFile = @import("xahead.zig").readFile;
const vmem = @import("../sys/vmem.zig");
const xtier = @import("xtier.zig");
const xwrap = @import("xwrap.zig");
const xown = @import("xown.zig");
const XRot = @import("xrot.zig").XRot;
const metal = @import("../gpu/metal.zig");
const tape = @import("../gpu/metal_tape.zig");

const Ptr = hal.DevPtr;
const none = std.math.maxInt(u32);
/// Layers sent and not served: far fewer than the command buffers metal_hal.c keeps before it waits.
const most_open = 8;
const Fmt = struct { gu: u32, dn: u32 };

/// The kernel's number of a layer's half; null: no kernel, or not all of one format and size.
fn fmtOf(ms: []const bpx.XMat, rows: usize, cols: usize) ?u32 {
    for (ms) |*m| if (m.kind != ms[0].kind or m.rows != rows or m.cols != cols) return null;
    return switch (ms[0].kind) {
        .bp2, .bp3, .q4, .q8 => ms[0].kind.bits(),
        else => null,
    };
}

pub const XSlots = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    o: *xown.Own,
    fmt: []Fmt, // [layer]
    experts: usize,
    hidden: usize,
    inter: usize,
    k: usize,
    rot: ?*XRot,
    f: struct { route: hal.Func, find: hal.Func, quant: hal.Func, mx: hal.Func, act: hal.Func, sum: hal.Func },
    owned: [11]Ptr = @splat(0),
    miss: []align(std.heap.page_size_min) u8, // k places for those not in a slot
    chosen: metal.Gate,
    ready: metal.Gate,
    n_wired: usize = 0, // chunks the GPU reaches

    pool: ?*Pool = null, // the step's
    sent: u64 = 0, // layers sent, since the start: a layer's number in both counts
    served: u64 = 0,
    flushed: u64 = 0,
    li: [most_open]usize = undefined, // [number % most_open]
    layers_run: u64 = 0, // (tests, and what a run was made of)
    missed: u64 = 0,

    /// For the slots this model's experts have; null: none, or something stands in the way.
    fn init(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model, o: *xown.Own) !?*XSlots {
        const c = &model.cfg;
        if (c.top_k > xwrap.max_k or c.hidden_size % 64 != 0 or c.moe_inter % 64 != 0) return null;
        const rotated = o.live[0].rot != null;
        const x = try gpa.create(XSlots);
        errdefer gpa.destroy(x);
        const fmt = try gpa.alloc(Fmt, o.live.len);
        errdefer gpa.free(fmt);
        for (fmt, o.live) |*f, l| f.* = .{
            .gu = if ((l.rot != null) == rotated) fmtOf(l.gu, 2 * c.moe_inter, c.hidden_size) orelse 0 else 0,
            .dn = fmtOf(l.dn, c.hidden_size, c.moe_inter) orelse 0,
        };
        for (fmt) |f| if (f.gu == 0 or f.dn == 0) {
            gpa.free(fmt);
            gpa.destroy(x);
            return null;
        };
        const rot = if (rotated) try XRot.init(gpa, gpu, c.hidden_size, c.moe_inter) orelse return error.NoRotation else null;
        errdefer if (rot) |r| r.deinit(gpa);
        const miss = try vmem.mmap(null, c.top_k * o.stride, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        errdefer vmem.munmap(miss);
        const chosen = metal.Gate.create() orelse return error.NoEvent;
        errdefer chosen.destroy();
        const ready = metal.Gate.create() orelse return error.NoEvent;
        errdefer ready.destroy();
        x.* = .{ .gpa = gpa, .gpu = gpu, .o = o, .fmt = fmt, .experts = c.num_experts, .hidden = c.hidden_size, .inter = c.moe_inter, .k = c.top_k, .rot = rot, .miss = miss, .chosen = chosen, .ready = ready, .f = .{
            .route = try gpu.func("k_route"),
            .find = try gpu.func("k_xs_find"),
            .quant = try gpu.func("k_xe_quant"),
            .mx = try gpu.func("k_mx_slot"),
            .act = try gpu.func("k_xe_act"),
            .sum = try gpu.func("k_xe_sum"),
        } };
        errdefer for (x.owned) |p| if (p != 0) gpu.freeDev(p);
        const k = x.k;
        const H = x.hidden;
        const I = x.inter;
        const sizes = [x.owned.len]usize{ 1 + k, k, k * 2 * I, k * I / 4, k * I / 64, k * H, H / 4, H / 64, 3 * k, fmt.len * x.experts, 2 * (xown.max_chunks + 1) };
        for (&x.owned, sizes) |*p, n| p.* = try gpu.allocFor(.scratch, n);
        x.chunks()[xown.max_chunks] = B.wire(miss, gpu.stream) orelse return error.NotWired;
        o.dropChunk = .{ .ctx = x, .f = dropped };
        return x;
    }

    /// No step runs.
    pub fn deinit(x: *XSlots) void {
        B.syncStream(x.gpu.stream) catch {};
        if (current()) |o| if (o == x.o) { // (else it is gone, and gave its chunks back then)
            while (!o.mu.tryLock()) std.atomic.spinLoopHint();
            defer o.mu.unlock();
            o.dropChunk = null;
            for (0..x.n_wired) |i| B.unwire(o.chunk(i));
        };
        B.unwire(x.miss);
        vmem.munmap(x.miss);
        x.chosen.destroy();
        x.ready.destroy();
        for (x.owned) |p| x.gpu.freeDev(p);
        if (x.rot) |r| r.deinit(x.gpa);
        x.gpa.free(x.fmt);
        x.gpa.destroy(x);
    }

    /// xown: the last chunk goes. No step runs, or none of this one's layers is sent yet, and every
    /// step waits for its end.
    fn dropped(ctx: *anyopaque, i: usize) void {
        const x: *XSlots = @ptrCast(@alignCast(ctx));
        if (i >= x.n_wired) return;
        B.unwire(x.o.chunk(i));
        x.n_wired = i;
    }

    fn chunks(x: *XSlots) *[xown.max_chunks + 1]u64 {
        return @ptrFromInt(x.owned[10]);
    }
    fn words(p: Ptr, n: usize) []u32 {
        return @as([*]u32, @ptrFromInt(p))[0..n];
    }

    /// The table of this step: after xown.passed, with nothing of an earlier step under way.
    fn begin(x: *XSlots, pool: ?*Pool) void {
        const o = x.o;
        x.pool = pool;
        while (x.n_wired < o.n_chunks) : (x.n_wired += 1)
            x.chunks()[x.n_wired] = B.wire(o.chunk(x.n_wired), x.gpu.stream) orelse break; // (refused: read like the missing ones)
        const n = x.n_wired * xown.slots_per_chunk;
        for (words(x.owned[9], o.slot_of.len), o.slot_of) |*w, *s| {
            const v = s.load(.monotonic);
            w.* = if (v >= 0 and v < n) @intCast(v) else none; // (-1 to the kernel)
        }
        B.before_wait = .{ .ctx = x, .f = beforeWait };
    }

    /// The step is over, or failed: then what the GPU still waits for is let through and thrown away.
    pub fn end(x: *XSlots) void {
        B.before_wait = null;
        if (x.served != x.sent) x.giveUp();
        x.flushed = x.sent;
        B.syncStream(x.gpu.stream) catch {}; // (nothing is left of a step that went well)
    }

    /// Whether layer li of the running model is one of the tier's.
    pub fn has(x: *const XSlots, li: usize, bp: bpx.Layer) bool {
        return li < x.o.live.len and x.o.live[li].gu.ptr == bp.gu.ptr;
    }

    /// d.y = layer li's routed experts of d.xl, and the shared expert (d.shy): all of it sent, and what
    /// is known of earlier layers served.
    pub fn run(x: *XSlots, d: *Dev, c: anytype, li: usize, m: anytype, scale_done: bool) !void {
        const gpu = x.gpu;
        const s = gpu.stream;
        const bp = m.bp.?;
        while (x.sent - x.served >= most_open) x.serve();
        var table, var wts, var gu, var aq, var as, var yk, var xq, var xs, var list, const where, _ = x.owned;
        var k: u32 = @intCast(x.k);
        var H: u32 = @intCast(x.hidden);
        var I: u32 = @intCast(x.inter);
        {
            var l = d.xl + 4 * x.hidden;
            var e: u32 = @intCast(x.experts);
            var nm: u32 = @intFromBool(c.norm_topk_prob);
            var p = [_]?*anyopaque{ &l, &e, &k, &nm, &table, &wts };
            try gpu.launch(x.f.route, .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
            var w = where + 4 * li * x.experts;
            var q = [_]?*anyopaque{ &table, &w, &list, &k };
            try gpu.launch(x.f.find, .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &q);
        }
        x.li[x.sent % most_open] = li;
        x.sent += 1;
        x.chosen.signal(x.sent, s);
        // what needs nobody: the CPU reads meanwhile
        try d.shared(c, m, scale_done);
        if (x.rot) |r| {
            try r.x(d.xl, bp.rot.?.gu_seed);
            xq = r.xq;
            xs = r.xs;
        } else {
            var px = d.xl;
            var p = [_]?*anyopaque{ &px, &xq, &xs, &H };
            try gpu.launch(x.f.quant, .{ (H / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        const f = x.fmt[li];
        try x.matrices(0, 0, f.gu, xq, xs, 0, gu, 2 * x.inter, x.hidden);
        if (B.eager()) x.serve();
        x.ready.wait(x.sent, s);
        try x.matrices(2, 0, f.gu, xq, xs, 0, gu, 2 * x.inter, x.hidden);
        if (x.rot) |r| try r.act(gu, table, aq, as, x.inter, x.k, bp.rot.?.dn_seed) else {
            var p = [_]?*anyopaque{ &gu, &table, &aq, &as, &I };
            try gpu.launch(x.f.act, .{ (I / 64 + 7) / 8, k, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        try x.matrices(1, 2, f.dn, aq, as, x.inter, yk, x.hidden, x.inter);
        var no: Ptr = 0;
        var y = d.y;
        var p = [_]?*anyopaque{ &yk, &no, &no, &wts, &table, &y, &H };
        try gpu.launch(x.f.sum, .{ (H + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        x.layers_run += 1;
        while (x.served < x.sent and x.chosen.value() > x.served) x.serve();
        if (x.sent - x.served <= 2) x.flush(); // the GPU is about to run out of work
    }

    /// The matrices of list `which` (k_xs_find's three), pieces `off[piece]` of their slots.
    fn matrices(x: *XSlots, which: usize, piece: usize, fmt: u32, xq: Ptr, xs: Ptr, xstride: usize, out: Ptr, rows: usize, cols: usize) !void {
        var ch = x.owned[10];
        var list = x.owned[8] + 4 * which * x.k;
        var per: u32 = xown.slots_per_chunk;
        var stride: u64 = x.o.stride;
        var od: u32 = @intCast(x.o.off[piece]);
        var os: u32 = @intCast(x.o.off[piece + 1]);
        var q = xq;
        var s = xs;
        var st: u64 = xstride;
        var o = out;
        var r: u32 = @intCast(rows);
        var c: u32 = @intCast(cols);
        var f = fmt;
        var p = [_]?*anyopaque{ &ch, &list, &per, &stride, &od, &os, &q, &s, &st, &o, &r, &c, &f };
        try x.gpu.launch(x.f.mx, .{ xwrap.groups(rows, cols), @intCast(x.k), 1 }, .{ 256, 1, 1 }, 0, &p);
    }

    fn flush(x: *XSlots) void {
        if (x.flushed == x.sent) return;
        B.flushStream(x.gpu.stream);
        x.flushed = x.sent;
    }

    fn beforeWait(ctx: *anyopaque) void {
        const x: *XSlots = @ptrCast(@alignCast(ctx));
        while (x.served < x.sent) x.serve();
    }

    const Read = struct { x: *XSlots, li: usize, e: [xwrap.max_k]u32 = undefined, at: [xwrap.max_k]usize = undefined };

    /// The oldest layer not served: its missing experts read, and the GPU let on.
    fn serve(x: *XSlots) void {
        const no = x.served + 1;
        if (x.flushed < no) x.flush();
        var spins: u32 = 0;
        while (x.chosen.value() < no) {
            spins +%= 1;
            // (a failed command buffer signals nothing; the wait after this one reports it)
            if (spins % (1 << 16) == 0 and B.broken(x.gpu.stream)) return x.giveUp();
            std.atomic.spinLoopHint();
        }
        const li = x.li[x.served % most_open];
        const table = words(x.owned[0], 1 + x.k);
        const list = words(x.owned[8], 3 * x.k);
        const n = @min(table[0], x.k);
        var sel: [xwrap.max_k]u32 = undefined; // (the next layer writes over the table)
        @memcpy(sel[0..n], table[1..][0..n]);
        var r: Read = .{ .x = x, .li = li };
        var nr: usize = 0;
        for (sel[0..n], 0..) |e, i| if (list[i] == none) {
            r.e[nr] = e;
            r.at[nr] = i;
            nr += 1;
        };
        // two tasks an expert: its large half, its small one
        if (x.pool != null and nr > 0) x.pool.?.run(2 * nr, &r, read) else for (0..2 * nr) |t| read(&r, t);
        for (r.at[0..nr]) |i| {
            const v: u32 = @intCast(xown.max_chunks * xown.slots_per_chunk + i);
            list[x.k + i] = v;
            list[2 * x.k + i] = v;
        }
        x.served = no;
        x.ready.set(no);
        x.missed += nr;
        x.o.note(li, sel[0..n]);
    }

    fn giveUp(x: *XSlots) void {
        x.served = x.sent;
        x.ready.set(x.sent);
    }

    fn read(ctx: *anyopaque, t: usize) void {
        const r: *Read = @ptrCast(@alignCast(ctx));
        const o = r.x.o;
        var rs: [4][]const u8 = undefined;
        _ = prefetch.ranges(o.t.layers[r.li], &.{r.e[t / 2]}, &rs);
        const to = r.x.miss[r.at[t / 2] * o.stride ..][0..o.stride];
        const h = t % 2 * 2;
        for (rs[h..][0..2], o.off[h..][0..2]) |from, at| {
            const b = to[at..][0..from.len];
            if (!readFile(from, b)) @memcpy(b, from); // (by page faults)
        }
    }
};

fn current() ?*xown.Own {
    return if (xtier.current) |t| t.own else null;
}

/// Before a step's layers, after xown.passed: whether they run here (d.xs). `end` when it is over.
pub fn begin(d: *Dev, model: *const Model, pool: ?*Pool) bool {
    const o = current() orelse return false;
    if (o.n_chunks == 0 or d.xs_off or tape.mode != .off) return false; // (a tape cannot carry addresses)
    const bp = model.layers[0].moe.bp orelse return false;
    if (o.live.len != model.layers.len or o.live[0].gu.ptr != bp.gu.ptr) return false; // (a draft head)
    if (d.xs) |x| if (x.o != o) {
        x.deinit();
        d.xs = null;
    };
    if (d.xs == null) {
        const quiet = @import("builtin").is_test;
        const off = if (std.c.getenv("ZINC_XOWN_GPU")) |v| v[0] == '0' else false;
        var why: []const u8 = "ZINC_XOWN_GPU=0";
        d.xs = if (off) null else blk: {
            why = "no kernel for them";
            break :blk XSlots.init(d.gpa, d.gpu, model, o) catch |e| no: {
                why = @errorName(e);
                break :no null;
            };
        };
        d.xs_off = d.xs == null;
        if (!quiet) if (d.xs_off) std.debug.print("zn: experts in slots stay on the CPU ({s})\n", .{why}) else std.debug.print("zn: experts in slots run on the GPU\n", .{});
    }
    const x = d.xs orelse return false;
    x.begin(pool);
    return true;
}

test {
    if (hal.metal) _ = @import("xown_gpu_test.zig");
}
