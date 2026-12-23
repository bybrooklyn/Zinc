//! `zn quant --gptq`'s matrix products on CUDA (gpu/gptq.cu), bit-identical to linalg.gemm:
//! the same sums in the same order, no FMA. Each calling thread takes a Slot (a stream
//! and device buffers); a failed GPU call returns an error and the run stops.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;

const ptx: [:0]const u8 = @embedFile("../gpu/gptq.ptx");

const trans_a: u32 = 1;
const trans_b: u32 = 2;
const lower: u32 = 4;
const zero: u32 = 8;

pub const Dev = struct {
    gpa: std.mem.Allocator,
    mod: hal.Module,
    gemm: hal.Func,
    copy: hal.Func,
    rowdot: hal.Func,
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
            .copy = B.getFunc(mod, "gq_copy") catch return null,
            .rowdot = B.getFunc(mod, "gq_rowdot") catch return null,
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

const Name = enum { a, b, c, w, e, t, y, dot };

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

    fn up(s: *Slot, name: Name, data: []const f32) !hal.DevPtr {
        const p = try s.buf(name, data.len * 4);
        try B.upload(p, std.mem.sliceAsBytes(data), s.stream);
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
        try B.launch(s.d.gemm, .{ @intCast((n + 63) / 64), @intCast((m + 63) / 64), 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
    }

    fn cp(s: *Slot, src: hal.DevPtr, dst: hal.DevPtr, rows: usize, cols: usize, sstride: usize, dstride: usize) !void {
        var v = .{ src, dst, @as(u32, @intCast(rows)), @as(u32, @intCast(cols)), @as(u32, @intCast(sstride)), @as(u32, @intCast(dstride)) };
        var ps: [6]?*anyopaque = undefined;
        inline for (0..6) |i| ps[i] = &v[i];
        try B.launch(s.d.copy, .{ @intCast((rows * cols + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, s.stream, &ps);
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
};
