//! Routed experts on the GPU of a Mac, read where the experts file is mapped: one memory, so no
//! copy, no cache and no slots. A layer's matrices become one Metal buffer over the file's pages
//! (hostRegister); k_mx_sel finds expert e at a fixed stride. The arithmetic is the CPU's
//! experts' bit for bit (metal/experts.metal), so which side runs a layer changes no number.
//! Metal wires the whole of a buffer that a kernel reads from, a layer's cold experts too, so this is
//! for a Mac whose plan holds every expert anyway (placement_mac.zig). The layers left out, for room
//! or because a format has no kernel, run on the CPU beside the GPU (xshared.zig).
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const Model = @import("../../../models/qwen4/model.zig").Model;
const bpx = @import("../bpx.zig");
const XRot = @import("../../vram_cache/xrot.zig").XRot;
const libc = @import("../../../../operating_systems/pc.zig").c;

const Ptr = hal.DevPtr;
const G = bpx.xmat.G;
/// Most experts a token (k_route's list) and the widest matrix (experts.metal MX_COLS).
pub const max_k = 32;
const max_cols = 4096;

/// Every expert's gate_up (or down) of a layer: expert e's tiles at data + e * dstride.
const Half = struct {
    data: Ptr,
    scales: Ptr,
    dstride: u64,
    sstride: u64,
    fmt: u32,

    /// null: no kernel for the format, or the experts do not lie at one stride.
    fn of(ms: []const bpx.XMat) ?Half {
        if (ms.len == 0) return null;
        const m = &ms[0];
        const fmt: u32 = switch (m.kind) {
            .bp2, .bp3, .q4, .q8 => m.kind.bits(),
            .q6, .q8s, .tcq3, .tcq3r, .tcq4 => return null,
        };
        if (m.cols % G != 0 or m.cols > max_cols) return null;
        const h: Half = .{
            .data = @intFromPtr(m.data),
            .scales = @intFromPtr(m.scales),
            .dstride = if (ms.len > 1) @intFromPtr(ms[1].data) -% @intFromPtr(m.data) else tileBytes(m),
            .sstride = if (ms.len > 1) @intFromPtr(ms[1].scales) -% @intFromPtr(m.scales) else scaleBytes(m),
            .fmt = fmt,
        };
        // (uint4 and half4 loads)
        if (h.data % 16 != 0 or h.dstride % 16 != 0 or h.scales % 8 != 0 or h.sstride % 8 != 0) return null;
        if (h.dstride < tileBytes(m) or h.sstride < scaleBytes(m)) return null;
        for (ms, 0..) |*x, e| {
            if (x.kind != m.kind or x.rows != m.rows or x.cols != m.cols) return null;
            if (@intFromPtr(x.data) != h.data +% e *% h.dstride or @intFromPtr(x.scales) != h.scales +% e *% h.sstride) return null;
        }
        return h;
    }

    /// First and last byte + 1 of the tiles and scales of all n experts.
    fn span(h: Half, m: *const bpx.XMat, n: usize) [2]usize {
        const d = h.data + (n - 1) * h.dstride + tileBytes(m);
        const s = h.scales + (n - 1) * h.sstride + scaleBytes(m);
        return .{ @min(h.data, h.scales), @max(d, s) };
    }
};

fn tileBytes(m: *const bpx.XMat) usize {
    return m.n_row_tiles * m.n_groups * m.kind.tileBytes();
}
fn scaleBytes(m: *const bpx.XMat) usize {
    return m.n_row_tiles * m.n_groups * 8 * 2;
}

const Layer = struct { gu: Half, dn: Half, mem: []const u8 };

/// k_mx_sel's groups for a rows x cols matrix (256 threads each: 8 simdgroups of 32 / L row
/// quartets, L the 64-column terms a simdgroup takes at once).
pub fn groups(rows: usize, cols: usize) u32 {
    const nt = cols / 64;
    const l: usize = if (nt <= 8) 8 else if (nt <= 16) 16 else 32;
    return @intCast(std.math.divCeil(usize, rows, 32 * (32 / l)) catch unreachable);
}

/// Bytes of experts the GPU may wire, by the Mac's plan.
fn planned(working_set: u64) u64 {
    const pm = @import("../../../memory_planner/placement_mac.zig");
    if (comptime !@hasDecl(pm.Plan, "gpuExperts")) return 0; // (a plan that does not count what Metal wires)
    const pl = @import("../../../memory_planner/placement.zig");
    var z = pl.qwen4;
    if (pl.experts_file > 0) z.experts_file = pl.experts_file;
    const ram = if (@import("../../../../operating_systems/os.zig").macMem()) |r| r.total else return 0;
    return pm.plan(z, .{ .ram = ram, .working_set = working_set }, 1 << 20, @import("../../../memory_planner/ram_budget.zig").request).gpuExperts();
}

/// Bytes asked for by hand (ZINC_XRES_LAYERS): what the working set has left, less `slack`.
fn left(working_set: u64, held: u64, slack: u64) u64 {
    return working_set -| held -| slack;
}

/// Tests: the room, whatever the machine.
pub var room_test: ?u64 = null;

pub const XWrap = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    layers: []?Layer,
    n: usize = 0, // of them on the GPU
    bytes: u64 = 0,
    wired: bool = true, // their buffers exist (false between release and wake)
    hidden: usize,
    inter: usize,
    k: usize, // experts a token
    owned: [8]Ptr = @splat(0),
    f: struct { route: hal.Func, quant: hal.Func, mx: hal.Func, act: hal.Func, sum: hal.Func },
    rot: ?*XRot = null,
    layers_run: u64 = 0, // (tests: that the path ran)

    /// null: every layer's experts stay on the CPU (`why` says what stood in the way).
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model, budget: u64, most: usize, why: *[]const u8) !?*XWrap {
        const c = &model.cfg;
        why.* = "no bitplane experts file";
        if (model.layers.len == 0 or model.layers[0].moe.bp == null) return null;
        why.* = "too many experts a token for k_route";
        if (c.top_k > max_k) return null;
        why.* = "a rotation longer than its kernel takes";
        const rotated = model.layers[0].moe.bp.?.rot != null;
        const rot = if (rotated) try XRot.init(gpa, gpu, c.hidden_size, c.moe_inter) orelse return null else null;
        errdefer if (rot) |r| r.deinit(gpa);
        const x = try gpa.create(XWrap);
        errdefer gpa.destroy(x);
        const ls = try gpa.alloc(?Layer, model.layers.len);
        errdefer gpa.free(ls);
        @memset(ls, null);
        x.* = .{ .gpa = gpa, .gpu = gpu, .layers = ls, .hidden = c.hidden_size, .inter = c.moe_inter, .k = c.top_k, .rot = rot, .f = .{
            .route = try gpu.func("k_route"),
            .quant = try gpu.func("k_xe_quant"),
            .mx = try gpu.func("k_mx_sel"),
            .act = try gpu.func("k_xe_act"),
            .sum = try gpu.func("k_xe_sum"),
        } };
        errdefer x.dropMem();
        const sizes = [8]usize{ 1 + x.k, x.k, x.k * 2 * x.inter, x.k * x.inter / 4, x.k * x.inter / 64, x.k * x.hidden, x.hidden / 4, x.hidden / 64 };
        for (&x.owned, sizes) |*p, n| p.* = try gpu.allocFor(.scratch, n);
        why.* = "their formats have no Metal kernel";
        for (model.layers, ls) |*l, *out| {
            if (x.n == most) break;
            const bp = l.moe.bp orelse continue;
            if ((bp.rot != null) != rotated) continue;
            const gu = Half.of(bp.gu) orelse continue;
            const dn = Half.of(bp.dn) orelse continue;
            if (bp.gu[0].rows != 2 * x.inter or bp.gu[0].cols != x.hidden or bp.dn[0].rows != x.hidden or bp.dn[0].cols != x.inter) continue;
            const a = gu.span(&bp.gu[0], bp.gu.len);
            const b = dn.span(&bp.dn[0], bp.dn.len);
            const lo = @min(a[0], b[0]);
            const hi = @max(a[1], b[1]);
            // the two halves lie together in a file; matrices made one by one do not
            const used = 2 * (a[1] - a[0] + b[1] - b[0]);
            if (hi - lo > used) continue;
            if (x.bytes + (hi - lo) > budget) {
                if (x.n == 0) why.* = "no room for a layer of them";
                break;
            }
            const mem = @as([*]const u8, @ptrFromInt(lo))[0 .. hi - lo];
            if (!hal.Backend.hostRegister(mem)) {
                if (x.n == 0) why.* = "Metal refused the file's pages";
                break;
            }
            out.* = .{ .gu = gu, .dn = dn, .mem = mem };
            x.n += 1;
            x.bytes += hi - lo;
        }
        if (x.n == 0) {
            x.deinit();
            return null;
        }
        return x;
    }

    /// init with the room this Mac's plan gives, or the layers ZINC_XRES_LAYERS asks for, and a line
    /// that says what runs where. Never an error: without it the experts run on the CPU.
    pub fn make(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model) ?*XWrap {
        const quiet = @import("builtin").is_test;
        const m = hal.Backend.memInfo() orelse return null;
        const asked: ?usize = if (libc.getenv("ZINC_XRES_LAYERS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0 else null;
        const budget = room_test orelse if (asked != null) left(m.total, m.total -| m.free, 512 << 20) else planned(m.total);
        var why: []const u8 = "this Mac's memory does not hold all of them";
        const x = (if (budget == 0) null else init(gpa, gpu, model, budget, asked orelse model.layers.len, &why) catch |e| blk: {
            why = @errorName(e);
            break :blk null;
        }) orelse {
            if (!quiet) std.debug.print("zn: routed experts on the CPU, in the memory it shares with the GPU ({s})\n", .{why});
            return null;
        };
        if (!quiet) std.debug.print("zn: experts of {d} of {d} layers on the GPU, in place in the mapped file ({d:.2} GiB){s}\n", .{ x.n, model.layers.len, @as(f64, @floatFromInt(x.bytes)) / (1 << 30), if (x.n < model.layers.len) "; the others on the CPU" else "" });
        return x;
    }

    /// Between requests (Dev.dropXpf): Metal lets go of the file's pages, so macOS can take them.
    pub fn release(x: *XWrap) void {
        if (!x.wired) return;
        hal.Backend.syncStream(x.gpu.stream) catch {}; // nothing reads the pages when they go
        for (x.layers) |o| if (o) |l| hal.Backend.hostUnregister(l.mem);
        x.wired = false;
    }

    /// Before a step: the buffers again after a release. A layer Metal refuses now goes to the CPU.
    pub fn wake(x: *XWrap) void {
        if (x.wired) return;
        x.wired = true;
        for (x.layers) |*o| if (o.*) |l| if (!hal.Backend.hostRegister(l.mem)) {
            x.bytes -= l.mem.len;
            x.n -= 1;
            o.* = null;
        };
    }

    fn dropMem(x: *XWrap) void {
        for (&x.owned) |*p| {
            if (p.* != 0) x.gpu.freeDev(p.*);
            p.* = 0;
        }
    }

    pub fn deinit(x: *XWrap) void {
        x.release();
        x.dropMem();
        if (x.rot) |r| r.deinit(x.gpa);
        x.gpa.free(x.layers);
        x.gpa.destroy(x);
    }

    /// Whether layer li runs here: wrapped, and `bp` still the matrices that were.
    pub fn has(x: *const XWrap, li: usize, bp: bpx.Layer) bool {
        if (!x.wired or li >= x.layers.len or bp.gu.len == 0) return false;
        const l = x.layers[li] orelse return false;
        return l.gu.data == @intFromPtr(bp.gu[0].data) and l.dn.data == @intFromPtr(bp.dn[0].data);
    }

    /// moe.route on the GPU: the layer's choice and weights for run.
    pub fn route(x: *XWrap, logits: Ptr, experts: usize, norm: bool) !void {
        var l = logits;
        var e: u32 = @intCast(experts);
        var k: u32 = @intCast(x.k);
        var nm: u32 = @intFromBool(norm);
        var p = [_]?*anyopaque{ &l, &e, &k, &nm, &x.owned[0], &x.owned[1] };
        try x.gpu.launch(x.f.route, .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
    }

    /// y = layer li's routed experts of xf [hidden] (floats), as moe.runExperts sums them.
    pub fn run(x: *XWrap, li: usize, bp: bpx.Layer, xf: Ptr, y: Ptr) !void {
        const l = &x.layers[li].?;
        const gpu = x.gpu;
        var table, var wts, var gu, var aq, var as, var yk, var xq, var xs = x.owned;
        const k: u32 = @intCast(x.k);
        var px = xf;
        var H: u32 = @intCast(x.hidden);
        var I: u32 = @intCast(x.inter);
        if (x.rot) |r| {
            try r.x(xf, bp.rot.?.gu_seed);
            xq = r.xq;
            xs = r.xs;
        } else {
            var p = [_]?*anyopaque{ &px, &xq, &xs, &H };
            try gpu.launch(x.f.quant, .{ (H / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        try x.matrices(&l.gu, xq, xs, 0, gu, 2 * x.inter, x.hidden);
        if (x.rot) |r| try r.act(gu, table, aq, as, x.inter, x.k, bp.rot.?.dn_seed) else {
            var p = [_]?*anyopaque{ &gu, &table, &aq, &as, &I };
            try gpu.launch(x.f.act, .{ (I / 64 + 7) / 8, k, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        try x.matrices(&l.dn, aq, as, x.inter, yk, x.hidden, x.inter);
        var none: Ptr = 0;
        var out = y;
        var p = [_]?*anyopaque{ &yk, &none, &none, &wts, &table, &out, &H };
        try gpu.launch(x.f.sum, .{ (H + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        x.layers_run += 1;
    }

    /// The chosen experts' rows x cols matrices of h times their activations (xstride apart).
    fn matrices(x: *XWrap, h: *const Half, xq: Ptr, xs: Ptr, xstride: usize, out: Ptr, rows: usize, cols: usize) !void {
        var hh = h.*;
        var sel = x.owned[0] + 4;
        var cnt = x.owned[0];
        var q = xq;
        var s = xs;
        var st: u64 = xstride;
        var o = out;
        var r: u32 = @intCast(rows);
        var c: u32 = @intCast(cols);
        var p = [_]?*anyopaque{ &hh.data, &hh.scales, &hh.dstride, &hh.sstride, &sel, &cnt, &q, &s, &st, &o, &r, &c, &hh.fmt };
        try x.gpu.launch(x.f.mx, .{ groups(rows, cols), @intCast(x.k), 1 }, .{ 256, 1, 1 }, 0, &p);
    }
};

test "k_mx_sel's groups cover every row, one simdgroup's work each" {
    // 2048 columns: 32 terms, 4 rows a simdgroup, 32 a group; 512: 8 terms, 128 a group
    try std.testing.expectEqual(@as(u32, 32), groups(1024, 2048));
    try std.testing.expectEqual(@as(u32, 16), groups(2048, 512));
    try std.testing.expectEqual(@as(u32, 1), groups(8, 128));
    try std.testing.expectEqual(@as(u32, 2), groups(129, 512));
    try std.testing.expectEqual(@as(u32, 4), groups(256, 1024));
}

test "layers asked for by hand get what the working set has left" {
    const GiB = 1 << 30;
    try std.testing.expectEqual(@as(u64, 8 * GiB), left(11 * GiB, 5 * GiB / 2, GiB / 2));
    try std.testing.expectEqual(@as(u64, 0), left(GiB, 2 * GiB, 0));
}

test "a half is wrapped only at one stride, in a format with a kernel" {
    var bytes: [4 * 512]u8 align(16) = undefined;
    var sc: [4 * 8]u16 align(16) = undefined;
    var ms: [3]bpx.XMat = undefined;
    for (&ms, 0..) |*m, e| m.* = .init(.q4, 8, 128, bytes[e * 512 ..].ptr, sc[e * 8 ..].ptr);
    const h = Half.of(&ms).?;
    try std.testing.expectEqual(@as(u64, 512), h.dstride);
    try std.testing.expectEqual(@as(u64, 16), h.sstride);
    try std.testing.expectEqual(@as(u32, 4), h.fmt);
    ms[2].data += 16; // one expert somewhere else
    try std.testing.expect(Half.of(&ms) == null);
    ms[2].data -= 16;
    ms[1].kind = .bp3;
    try std.testing.expect(Half.of(&ms) == null);
    for (&ms) |*m| m.kind = .tcq4;
    try std.testing.expect(Half.of(&ms) == null);
}
