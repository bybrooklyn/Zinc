//! `zn quant --gptq`'s matrix products on CUDA (engine/hardware/nvidia/kernels/gptq.cu), bit-identical to linalg.gemm:
//! the same sums in the same order, no FMA. Each calling thread takes a Slot (a stream
//! and device buffers); a failed GPU call returns an error and the run stops.
const std = @import("std");
const hal = @import("../../../engine/hardware/hal.zig");
const B = hal.Backend;
const Mat = @import("../../../engine/hardware/cpu/mat.zig").Mat;

const ptx: [:0]const u8 = @embedFile("../../../engine/hardware/nvidia/kernels/gptq.ptx");

const trans_a: u32 = 1;
const trans_b: u32 = 2;
const lower: u32 = 4;
const zero: u32 = 8;
const bf16: u32 = 16; // B is BF16 (another kernel)

pub const Dev = struct {
    gpa: std.mem.Allocator,
    mod: hal.Module,
    gemm: hal.Func,
    gemm16: hal.Func,
    rows: hal.Func,
    act: hal.Func,
    sum: hal.Func,
    copy: hal.Func,
    rowdot: hal.Func,
    trellis4: hal.Func,
    trellis3r: hal.Func,
    grid: hal.Func,
    mutex: std.atomic.Mutex = .unlocked,
    free: std.ArrayList(*Slot) = .empty,
    all: std.ArrayList(*Slot) = .empty,

    /// Null without a CUDA device (the caller then stays on the CPU).
    pub fn init(gpa: std.mem.Allocator) ?*Dev {
        if (hal.metal or hal.hip or hal.vulkan()) return null;
        const mod = B.loadPtx(ptx) catch return null;
        const d = gpa.create(Dev) catch return null;
        d.* = .{
            .gpa = gpa,
            .mod = mod,
            .gemm = B.getFunc(mod, "gq_gemm") catch return null,
            .gemm16 = B.getFunc(mod, "gq_gemm16") catch return null,
            .rows = B.getFunc(mod, "gq_rows") catch return null,
            .act = B.getFunc(mod, "gq_act") catch return null,
            .sum = B.getFunc(mod, "gq_sum") catch return null,
            .copy = B.getFunc(mod, "gq_copy") catch return null,
            .rowdot = B.getFunc(mod, "gq_rowdot") catch return null,
            .trellis4 = B.getFunc(mod, "gq_trellis4") catch return null,
            .trellis3r = B.getFunc(mod, "gq_trellis3r") catch return null,
            .grid = B.getFunc(mod, "gq_grid") catch return null,
        };
        return d;
    }

    pub fn deinit(d: *Dev) void {
        for (d.all.items) |s| {
            for (&s.bufs) |*b| if (b.p != 0) B.free(b.p);
            B.destroyStream(s.stream);
            d.gpa.destroy(s);
        }
        d.all.deinit(d.gpa);
        d.free.deinit(d.gpa);
        B.unloadModule(d.mod);
        d.gpa.destroy(d);
    }

    fn lock(d: *Dev) void {
        while (!d.mutex.tryLock()) std.Thread.yield() catch {};
    }

    pub fn acquire(d: *Dev) !*Slot {
        d.lock();
        defer d.mutex.unlock();
        if (d.free.pop()) |s| return s;
        const s = try d.gpa.create(Slot);
        errdefer d.gpa.destroy(s);
        s.* = .{ .d = d, .stream = B.createStream() };
        try d.all.append(d.gpa, s);
        try d.free.ensureTotalCapacity(d.gpa, d.all.items.len);
        return s;
    }

    pub fn release(d: *Dev, s: *Slot) void {
        d.lock();
        defer d.mutex.unlock();
        d.free.appendAssumeCapacity(s);
    }
};

const Name = enum {
    a,
    b,
    c,
    w,
    e,
    t,
    y,
    dot,
    v,
    codes,
    scales,
    // Experts': a layer's weights, a chunk's inputs, slots, weights, gate_up and down outputs
    gu,
    dn,
    x,
    xs,
    order,
    wts,
    at,
    ygu,
    act,
    ydn,
    out,
};

pub const Slot = struct {
    d: *Dev,
    stream: hal.Stream,
    bufs: [std.enums.values(Name).len]struct { p: hal.DevPtr = 0, cap: usize = 0 } = @splat(.{}),

    fn buf(s: *Slot, name: Name, bytes: usize) !hal.DevPtr {
        const b = &s.bufs[@backingInt(name)];
        if (b.cap < bytes) {
            if (b.p != 0) B.free(b.p);
            b.* = .{};
            b.p = try B.alloc(bytes);
            b.cap = bytes;
        }
        return b.p;
    }

    fn up(s: *Slot, name: Name, data: anytype) !hal.DevPtr {
        const bytes = std.mem.sliceAsBytes(data);
        const p = try s.buf(name, bytes.len);
        try B.upload(p, bytes, s.stream);
        return p;
    }

    fn down(s: *Slot, data: anytype, p: hal.DevPtr) !void {
        try B.download(std.mem.sliceAsBytes(data), p, s.stream);
        try B.syncStream(s.stream);
    }

    fn mm(s: *Slot, a: hal.DevPtr, b: hal.DevPtr, c: hal.DevPtr, m: usize, n: usize, k: usize, lda: usize, ldb: usize, ldc: usize, alpha: f32, flags: u32) !void {
        var v = .{ a, b, c, @as(u32, @intCast(m)), @as(u32, @intCast(n)), @as(u32, @intCast(k)), @as(u32, @intCast(lda)), @as(u32, @intCast(ldb)), @as(u32, @intCast(ldc)), alpha, flags };
        var ps: [11]?*anyopaque = undefined;
        inline for (0..11) |i| ps[i] = &v[i];
        try B.launch(if (flags & bf16 != 0) s.d.gemm16 else s.d.gemm, .{ @intCast((n + 63) / 64), @intCast((m + 63) / 64), 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
    }

    fn cp(s: *Slot, src: hal.DevPtr, dst: hal.DevPtr, rows: usize, cols: usize, sstride: usize, dstride: usize) !void {
        var v = .{ src, dst, @as(u32, @intCast(rows)), @as(u32, @intCast(cols)), @as(u32, @intCast(sstride)), @as(u32, @intCast(dstride)) };
        var ps: [6]?*anyopaque = undefined;
        inline for (0..6) |i| ps[i] = &v[i];
        try B.launch(s.d.copy, .{ @intCast((rows * cols + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
    }

    /// A kernel with one thread per element.
    fn flat(s: *Slot, f: hal.Func, n: usize, args: anytype) !void {
        var v = args;
        var ps: [args.len]?*anyopaque = undefined;
        inline for (0..args.len) |i| ps[i] = &v[i];
        try B.launch(f, .{ @intCast((n + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
    }

    /// h += X^T X (lower, as linalg.gemmLower) for x [n x d].
    pub fn gram(s: *Slot, x: []const f32, n: usize, d: usize, h: []f32) !void {
        if (n == 0) return;
        const px = try s.up(.a, x[0 .. n * d]);
        const ph = try s.up(.c, h[0 .. d * d]);
        try s.mm(px, px, ph, d, d, n, d, d, d, 1, trans_a | lower);
        try s.down(h[0 .. d * d], ph);
    }

    /// The weights and GPTQ's C for one solve.
    pub fn solveBegin(s: *Slot, rows: usize, d: usize, w: []const f32, c: []const f32) !void {
        _ = try s.up(.w, w[0 .. rows * d]);
        _ = try s.up(.b, c[0 .. d * d]);
        _ = try s.buf(.e, rows * d * 4);
    }

    /// The errors of columns [b0, b0 + wd), as the CPU rounded them.
    pub fn solveErr(s: *Slot, rows: usize, d: usize, b0: usize, wd: usize, e: []const f32, t: []f32) !void {
        for (0..rows) |r| @memcpy(t[r * wd ..][0..wd], e[r * d + b0 ..][0..wd]);
        const pt = try s.up(.t, t[0 .. rows * wd]);
        try s.cp(pt, s.bufs[@backingInt(Name.e)].p + b0 * 4, rows, wd, wd, d);
    }

    /// t [rows x g] = w's columns [b0, b0 + wd) + e[:, ..b0] * c[..b0, b0 .. b0 + wd].
    pub fn solveT(s: *Slot, rows: usize, d: usize, b0: usize, wd: usize, g: usize, t: []f32) !void {
        const pt = try s.buf(.t, rows * g * 4);
        const pw = s.bufs[@backingInt(Name.w)].p;
        try s.cp(pw + b0 * 4, pt, rows, wd, d, g);
        if (b0 > 0) try s.mm(s.bufs[@backingInt(Name.e)].p, s.bufs[@backingInt(Name.b)].p + b0 * 4, pt, rows, wd, b0, d, d, g, 1, 0);
        try s.down(t[0 .. rows * g], pt);
    }

    /// The whole solve in the 4-bit trellis file's format (gptq.trellis's bits 14 and 24), the same bits as on the CPU;
    /// w and e stay resident for outErr.
    pub fn solveTrellis4(s: *Slot, tries: u32, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, codes: []u8, scales: []f16) !void {
        return s.solveRows(s.d.trellis4, tries, rows, d, w, c, v, codes, scales);
    }

    /// The same in the 3-bit row trellis format (quant/quant_tcq3r.c's encoder, bit for bit): codes get u << 1 | P,
    /// scales the file's u16s, both as packBpx takes them.
    pub fn solveTrellis3r(s: *Slot, tries: u32, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, codes: []u8, scales: []f16) !void {
        return s.solveRows(s.d.trellis3r, tries, rows, d, w, c, v, codes, scales);
    }

    /// GPTQ's rounding on a plain grid of `levels` values, scales per 128 weights (gq_grid): feedback
    /// (`gptq`), and with `search` 1 or 2 (gq_grid's ranges) 13 scales tried per group, or with no feedback (`plain`, rtn's rule).
    /// w and c as solveBegin; e stays resident for outErr. Codes are not kept.
    pub fn solveGrid(s: *Slot, levels: u32, search: u32, plain: bool, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32) !void {
        const G = 128;
        const ng = d / G;
        try s.solveBegin(rows, d, w, c);
        const pv = try s.up(.v, v[0..d]);
        const pt = try s.buf(.t, rows * G * 4);
        const pw = s.bufs[@backingInt(Name.w)].p;
        const pc = s.bufs[@backingInt(Name.b)].p;
        const pe = s.bufs[@backingInt(Name.e)].p;
        for (0..ng) |g| {
            const b0 = g * G;
            try s.cp(pw + b0 * 4, pt, rows, G, d, G);
            if (b0 > 0 and !plain) try s.mm(pe, pc + b0 * 4, pt, rows, G, b0, d, d, G, 1, 0);
            var a = .{ pt, pw + b0 * 4, pc + (b0 * d + b0) * 4, pv + b0 * 4, pe + b0 * 4, @as(u32, @intCast(d)), levels, search, @as(u32, @intFromBool(!plain)) };
            var ps_: [a.len]?*anyopaque = undefined;
            inline for (0..a.len) |i| ps_[i] = &a[i];
            try B.launch(s.d.grid, .{ @intCast(rows), 1, 1 }, .{ 128, 1, 1 }, 0, s.stream, &ps_);
        }
    }

    /// Group by group: the targets, then `f`, one block a row.
    fn solveRows(s: *Slot, f: hal.Func, tries: u32, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, codes: []u8, scales: []f16) !void {
        const G = 128;
        const ng = d / G;
        try s.solveBegin(rows, d, w, c);
        const pv = try s.up(.v, v[0..d]);
        const pt = try s.buf(.t, rows * G * 4);
        const pk = try s.buf(.codes, rows * d);
        const ps = try s.buf(.scales, rows * ng * 2);
        const pw = s.bufs[@backingInt(Name.w)].p;
        const pc = s.bufs[@backingInt(Name.b)].p;
        const pe = s.bufs[@backingInt(Name.e)].p;
        for (0..ng) |g| {
            const b0 = g * G;
            try s.cp(pw + b0 * 4, pt, rows, G, d, G);
            if (b0 > 0) try s.mm(pe, pc + b0 * 4, pt, rows, G, b0, d, d, G, 1, 0);
            var a = .{ pt, pw + b0 * 4, pc + (b0 * d + b0) * 4, pv + b0 * 4, pe + b0 * 4, pk + b0, ps + g * 2, @as(u32, @intCast(d)), @as(u32, @intCast(ng)), tries };
            var ps_: [a.len]?*anyopaque = undefined;
            inline for (0..a.len) |i| ps_[i] = &a[i];
            try B.launch(f, .{ @intCast(rows), 1, 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps_);
        }
        try B.download(std.mem.sliceAsBytes(scales[0 .. rows * ng]), ps, s.stream);
        try s.down(codes[0 .. rows * d], pk);
    }

    /// The last solve's e = w - q, from the card.
    pub fn readErr(s: *Slot, out: []f32) !void {
        try s.down(out, s.bufs[@backingInt(Name.e)].p);
    }

    /// sum((M H) .* M) row by row, for the resident matrix at pm and symmetric H.
    fn trace(s: *Slot, pm: hal.DevPtr, ph: hal.DevPtr, rows: usize, d: usize, out: []f64) !f64 {
        const py = try s.buf(.y, rows * d * 4);
        const pdot = try s.buf(.dot, rows * 8);
        try s.mm(pm, ph, py, rows, d, d, d, d, d, 1, zero);
        var v = .{ py, pm, pdot, @as(u32, @intCast(rows)), @as(u32, @intCast(d)) };
        var ps: [5]?*anyopaque = undefined;
        inline for (0..5) |i| ps[i] = &v[i];
        try B.launch(s.d.rowdot, .{ @intCast((rows + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
        try s.down(out[0..rows], pdot);
        var sum: f64 = 0;
        for (out[0..rows]) |x| sum += x;
        return sum;
    }

    /// gptq.outErrH: hsym is H with both triangles; w and e are those of the last solve
    /// when `resident`, else uploaded here.
    pub fn outErr(s: *Slot, rows: usize, d: usize, w: []const f32, e: []const f32, hsym: []const f32, resident: bool, out: []f64) ![2]f64 {
        const pw = if (resident) s.bufs[@backingInt(Name.w)].p else try s.up(.w, w[0 .. rows * d]);
        const pe = if (resident) s.bufs[@backingInt(Name.e)].p else try s.up(.e, e[0 .. rows * d]);
        const ph = try s.up(.b, hsym[0 .. d * d]);
        return .{ try s.trace(pw, ph, rows, d, out), try s.trace(pe, ph, rows, d, out) };
    }
    /// Relative squared output error ||E X^T||^2 / ||W X^T||^2 of GPTQ on a grid of `levels` values, scales per 128
    /// weights (3 and 4 levels: 26 scales a group, 0.7 to 1.3 and 0.5 to 2.0 of the fit; more levels: 13 from 0.7 to 1.3). w [rows x d]; c: GPTQ's C and v: vjj2 from gptq.prepare;
    /// hsym: H with both triangles (outErr). e stays resident on the card. dots: rows f64 scratch.
    pub fn gridErr(s: *Slot, levels: u32, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, hsym: []const f32, dots: []f64) !f64 {
        try s.solveGrid(levels, if (levels <= 4) 2 else 1, false, rows, d, w, c, v);
        const r = try s.outErr(rows, d, w, &.{}, hsym, true, dots);
        return r[1] / r[0];
    }

    /// As gridErr, rounding to nearest with the fitted scales and no feedback (gptq.rtn's rule).
    pub fn plainErr(s: *Slot, levels: u32, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, hsym: []const f32, dots: []f64) !f64 {
        try s.solveGrid(levels, 0, true, rows, d, w, c, v);
        const r = try s.outErr(rows, d, w, &.{}, hsym, true, dots);
        return r[1] / r[0];
    }
};

/// The calibration walk's routed BF16 experts on the card (moe.chosen), one layer's weights
/// in VRAM at a time. The sums run in another order than the CPU's: equal within rounding.
pub const Experts = struct {
    gpa: std.mem.Allocator,
    s: *Slot,
    layer: ?usize = null,
    at: []u32 = &.{},
    act: []f32 = &.{},
    /// A GPU call failed: the CPU does the rest.
    off: bool = false,

    /// Room left for the Grams' slots, and for a chunk's rows.
    const spare = 5 << 30;

    /// Null when a layer's weights (`bytes`) leave too little VRAM: the CPU then.
    pub fn init(gpa: std.mem.Allocator, d: *Dev, bytes: usize) ?Experts {
        const m = B.memInfo() orelse return null;
        if (m.free < bytes + spare) return null;
        return .{ .gpa = gpa, .s = d.acquire() catch return null };
    }

    /// The slot stays the Dev's.
    pub fn deinit(x: *Experts) void {
        x.drop();
        x.gpa.free(x.at);
        x.gpa.free(x.act);
    }

    fn drop(x: *Experts) void {
        B.syncStream(x.s.stream) catch {};
        for (&x.s.bufs) |*b| {
            if (b.p != 0) B.free(b.p);
            b.* = .{};
        }
        x.off = true;
    }

    /// out [n x H] = the routed sums of xin [n x H] for layer li, and each routed slot's
    /// silu(gate) * up in `order`'s order; null: nothing done, the caller's CPU path runs.
    /// start, order, wts: moe.Batch's.
    pub fn run(x: *Experts, li: usize, gu: Mat, dn: Mat, start: []const u32, order: []const u32, wts: []const f32, xin: []const f32, out: []f32) ?[]const f32 {
        if (x.off or gu.enc != .bf16 or dn.enc != .bf16) return null;
        return x.go(li, gu, dn, start, order, wts, xin, out) catch {
            x.drop();
            return null;
        };
    }

    fn go(x: *Experts, li: usize, gu: Mat, dn: Mat, start: []const u32, order: []const u32, wts: []const f32, xin: []const f32, out: []f32) ![]const f32 {
        const s = x.s;
        const H = gu.cols;
        const I = dn.cols;
        const n = xin.len / H;
        const k = wts.len / n;
        const ns = order.len;
        if (x.act.len < ns * I) x.act = try x.gpa.realloc(x.act, wts.len * I);
        if (x.at.len < wts.len) x.at = try x.gpa.realloc(x.at, wts.len);
        const at = x.at[0..wts.len];
        @memset(at, std.math.maxInt(u32));
        for (order, 0..) |slot, r| {
            var i = slot / k * k;
            while (at[i] != std.math.maxInt(u32)) i += 1;
            at[i] = @intCast(r);
        }
        if (ns == 0) {
            @memset(out, 0);
            return x.act[0..0];
        }
        if (x.layer != li) {
            x.layer = null;
            gu.willNeed();
            dn.willNeed();
            _ = try s.up(.gu, gu.data);
            _ = try s.up(.dn, dn.data);
            x.layer = li;
        }
        const pgu = s.bufs[@backingInt(Name.gu)].p;
        const pdn = s.bufs[@backingInt(Name.dn)].p;
        const px = try s.up(.x, xin);
        const po = try s.up(.order, order);
        const pw = try s.up(.wts, wts);
        const pat = try s.up(.at, at);
        const xs = try s.buf(.xs, ns * H * 4);
        const ygu = try s.buf(.ygu, ns * 2 * I * 4);
        const act = try s.buf(.act, ns * I * 4);
        const ydn = try s.buf(.ydn, ns * H * 4);
        const po2 = try s.buf(.out, n * H * 4);
        try s.flat(s.d.rows, ns * H, .{ px, po, xs, num(ns), num(k), num(H) });
        for (start[0 .. start.len - 1], start[1..], 0..) |a, b, e| {
            if (b > a) try s.mm(xs + a * H * 4, pgu + e * 2 * I * H * 2, ygu + a * 2 * I * 4, b - a, 2 * I, H, H, H, 2 * I, 1, trans_b | zero | bf16);
        }
        try s.flat(s.d.act, ns * I, .{ ygu, act, num(ns), num(I) });
        for (start[0 .. start.len - 1], start[1..], 0..) |a, b, e| {
            if (b > a) try s.mm(act + a * I * 4, pdn + e * H * I * 2, ydn + a * H * 4, b - a, H, I, I, I, H, 1, trans_b | zero | bf16);
        }
        try s.flat(s.d.sum, n * H, .{ ydn, pw, po, pat, po2, num(n), num(k), num(H) });
        try B.download(std.mem.sliceAsBytes(x.act[0 .. ns * I]), act, s.stream);
        try s.down(out, po2);
        return x.act[0 .. ns * I];
    }
};

fn num(v: usize) u32 {
    return @intCast(v);
}
