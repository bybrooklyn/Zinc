//! Rotated experts (rot.zig) in the VRAM expert cache: x rotated and quantized into buffers
//! of its own (the router and shared expert keep the plain int8 x), h rotated per hit in
//! place of k_xe_act (xexact.cuh: the CPU's bits). One block an FWHT: sizes up to max_n.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;

const Ptr = hal.DevPtr;
pub const max_n = 2048; // matvec.cu ROT_MAX

pub const XRot = struct {
    gpu: *Gpu,
    hidden: usize,
    xq: Ptr, // [hidden] i8
    xs: Ptr, // [hidden / 64] f32
    k_x: hal.Func,
    k_act: hal.Func,

    /// null if a size is past max_n.
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, hidden: usize, inter: usize) !?*XRot {
        if (hidden > max_n or inter > max_n) return null;
        const r = try gpa.create(XRot);
        errdefer gpa.destroy(r);
        const xq = try gpu.allocFor(.scratch, hidden / 4);
        errdefer gpu.freeDev(xq);
        const xs = try gpu.allocFor(.scratch, hidden / 64);
        errdefer gpu.freeDev(xs);
        r.* = .{ .gpu = gpu, .hidden = hidden, .xq = xq, .xs = xs, .k_x = try gpu.func("k_xe_rot_x"), .k_act = try gpu.func("k_xe_act_rot") };
        return r;
    }

    pub fn deinit(r: *XRot, gpa: std.mem.Allocator) void {
        r.gpu.freeDev(r.xq);
        r.gpu.freeDev(r.xs);
        gpa.destroy(r);
    }

    /// xq/xs = int8 of R x for x [hidden] in VRAM.
    pub fn x(r: *XRot, xp: Ptr, seed: u32) !void {
        return r.xTo(xp, r.xq, r.xs, seed);
    }

    /// The same into xq and xs.
    pub fn xTo(r: *XRot, xp: Ptr, xq: Ptr, xs: Ptr, seed: u32) !void {
        return r.xToRows(xp, xq, xs, seed, 1);
    }

    /// n rows, one after another (more than one: Metal).
    pub fn xToRows(r: *XRot, xp: Ptr, xq: Ptr, xs: Ptr, seed: u32, rows: usize) !void {
        var px = xp;
        var pq = xq;
        var ps = xs;
        var n: u32 = @intCast(r.hidden);
        var s = seed;
        var p = [_]?*anyopaque{ &px, &pq, &ps, &n, &s };
        try r.gpu.launch(r.k_x, .{ @intCast(rows), 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
    }

    /// aq/as[i] = int8 of R2 (silu(gate) * up) of gu[i], for the hits i < count[0].
    pub fn act(r: *XRot, gu: Ptr, count: Ptr, aq: Ptr, as: Ptr, inter: usize, hits: usize, seed: u32) !void {
        return r.actRows(gu, count, aq, as, inter, hits, seed, 1);
    }

    /// Rows of `hits` places each, one after another (more than one: Metal); counts lie 1 + hits apart.
    pub fn actRows(r: *XRot, gu: Ptr, count: Ptr, aq: Ptr, as: Ptr, inter: usize, hits: usize, seed: u32, rows: usize) !void {
        var pg = gu;
        var pc = count;
        var pq = aq;
        var ps = as;
        var n: u32 = @intCast(inter);
        var s = seed;
        var p = [_]?*anyopaque{ &pg, &pc, &pq, &ps, &n, &s };
        try r.gpu.launch(r.k_act, .{ @intCast(hits), @intCast(rows), 1 }, .{ @intCast(@min(1024, inter / 2)), 1, 1 }, 0, &p);
    }
};
