//! Measuring only: GPTQ settings and calibration texts compared on tokens that no setting saw.
//! ZINC_GPTQ_SWEEP="A,B LAYERS": tokens [0, A) are public text, [A, B) the model's own answers,
//! the rest is held out; LAYERS a comma list. No file is written.
const std = @import("std");
const gl = @import("gptq_layer.zig");
const gptq = @import("gptq.zig");
const gq = @import("gptq_gpu.zig");
const la = @import("linalg.zig");
const rot = @import("rot.zig");
const Model = @import("model.zig").Model;
const Pool = @import("pool.zig").Pool;

const every = 5; // each fifth expert
const V = struct { name: []const u8, prior: f32 = 4096, damp: f32 = 0.01, a: f32 = 1, b: f32 = 1, plain: bool = false };
const vs = [_]V{
    .{ .name = "simple rounding (today's file)", .plain = true },
    .{ .name = "prior 4096, damp 0.01 (planned)" },
    .{ .name = "prior 0", .prior = 0 },
    .{ .name = "prior 512", .prior = 512 },
    .{ .name = "prior 16384", .prior = 16384 },
    .{ .name = "prior 65536", .prior = 65536 },
    .{ .name = "damp 0.002", .damp = 0.002 },
    .{ .name = "damp 0.05", .damp = 0.05 },
    .{ .name = "damp 0.2", .damp = 0.2 },
    .{ .name = "public text only", .b = 0 },
    .{ .name = "Qwen's answers only", .a = 0 },
    .{ .name = "Qwen's answers x3", .b = 3 },
};
const bins = 4; // experts by calibration tokens: under 1K, 4K, 16K, more
const Res = struct { en: [2]f64 = .{ 0, 0 }, er: [vs.len][2]f64 = @splat(.{ 0, 0 }) };

pub const Sweep = struct {
    gpa: std.mem.Allocator,
    parts: [3]gl.StreamH,
    ends: [3]usize,
    layers: []const u8,
    sh: *gl.StreamH,

    pub fn init(gpa: std.mem.Allocator, m: *const Model, sh: *gl.StreamH, n: usize) !?Sweep {
        const spec = std.mem.span(@import("../sys/pc.zig").c.getenv("ZINC_GPTQ_SWEEP") orelse return null);
        var it = std.mem.splitScalar(u8, spec, ' ');
        var ab = std.mem.splitScalar(u8, it.next().?, ',');
        const a = try std.fmt.parseInt(usize, ab.next().?, 10);
        const b = try std.fmt.parseInt(usize, ab.next().?, 10);
        if (a >= b or b >= n) return error.BadSweep;
        var s: Sweep = .{ .gpa = gpa, .parts = undefined, .ends = .{ a, b, n }, .layers = it.next() orelse return error.BadSweep, .sh = sh };
        for (&s.parts) |*p| {
            p.* = try gl.StreamH.init(gpa, m, 0);
            p.pool = sh.pool;
            p.gpu = sh.gpu;
            p.sample_every = sh.sample_every;
            p.hold_max /= 2;
        }
        sh.k = m.cfg.top_k;
        return s;
    }

    pub fn deinit(s: *Sweep) void {
        s.sh.parts = &.{};
        for (&s.parts) |*p| p.deinit();
    }

    pub fn wants(s: *const Sweep, l: usize) bool {
        var it = std.mem.splitScalar(u8, s.layers, ',');
        while (it.next()) |x| if ((std.fmt.parseInt(usize, x, 10) catch return false) == l) return true;
        return false;
    }

    pub fn clear(s: *Sweep) void {
        for (&s.parts) |*p| p.clear();
        s.sh.parts = &s.parts;
        s.sh.ends = &s.ends;
        s.sh.seen = 0;
    }

    pub fn turnBy(s: *Sweep, r: ?rot.Rot) void {
        for (&s.parts) |*p| {
            p.rot_gu = if (r) |x| x.gu else null;
            p.rot_dn = if (r) |x| x.dn else null;
        }
    }

    pub fn run(s: *Sweep, pool: ?*Pool, m: *const Model, li: usize, o: gl.Options, target: gl.Target, r: ?rot.Rot, out: *std.Io.Writer) !void {
        for (&s.parts) |*p| {
            if (p.failed) return error.OutOfMemory;
            try p.flushAll();
        }
        const H = s.sh.H;
        const ns = (s.parts[0].sample.items.len + s.parts[1].sample.items.len) / H;
        const xt = try s.gpa.alloc(f32, H * ns);
        defer s.gpa.free(xt);
        const n0 = s.parts[0].sample.items.len / H;
        for (0..ns) |t| for (0..H) |i| {
            xt[i * ns + t] = if (t < n0) s.parts[0].sample.items[t * H + i] else s.parts[1].sample.items[(t - n0) * H + i];
        };
        const E = m.cfg.num_experts;
        const res = try s.gpa.alloc(Res, E);
        defer s.gpa.free(res);
        @memset(res, .{});
        var j: Job = .{ .s = s, .m = m, .li = li, .o = o, .target = target, .r = r, .xt = xt, .res = res };
        if (pool) |p| p.run((E + every - 1) / every, &j, Job.work) else for (0..(E + every - 1) / every) |i| Job.work(&j, i);
        if (j.failed.load(.acquire) != 0) return @errorFromInt(j.failed.load(.acquire));
        for (0..bins + 1) |b| {
            var sum: Res = .{};
            var cnt: usize = 0;
            for (res, 0..) |x, e| {
                if (e % every != 0 or (b < bins and binOf(s.parts[0].counts[e] + s.parts[1].counts[e]) != b)) continue;
                cnt += 1;
                for (0..2) |k| {
                    sum.en[k] += x.en[k];
                    for (0..vs.len) |v| sum.er[v][k] += x.er[v][k];
                }
            }
            for (vs, 0..) |v, i| try out.print("sweep layer {d} bin {d} experts {d} | {s} | gate_up {e:.4} down {e:.4}\n", .{ li, b, cnt, v.name, sum.er[i][0] / @max(sum.en[0], 1e-30), sum.er[i][1] / @max(sum.en[1], 1e-30) });
        }
        try out.flush();
    }
};

fn binOf(n: usize) usize {
    return if (n < 1024) 0 else if (n < 4096) 1 else if (n < 16384) 2 else 3;
}

const Job = struct {
    s: *Sweep,
    m: *const Model,
    li: usize,
    o: gl.Options,
    target: gl.Target,
    r: ?rot.Rot,
    xt: []const f32,
    res: []Res,
    failed: std.atomic.Value(u16) = .init(0),

    fn work(p: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        j.one(i * every) catch |err| {
            _ = j.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
        };
    }

    fn one(j: *Job, e: usize) !void {
        const g = j.s.gpa;
        const p = &j.s.parts;
        const H = p[0].H;
        const I = p[0].I;
        const slot: ?*gq.Slot = if (p[0].gpu) |d| try d.acquire() else null;
        defer if (slot) |x| p[0].gpu.?.release(x);
        var dn_avg: []f32 = &.{};
        defer g.free(dn_avg);
        for (0..2) |k| {
            const rows = if (k == 0) 2 * I else H;
            const d = if (k == 0) H else I;
            const moe = &j.m.layers[j.li].moe;
            const mat = if (k == 0) moe.gate_up.rowsView(e * rows, rows) else moe.down.rowsView(e * rows, rows);
            const fmt = j.target.bpx.dnKind(j.li, e).format();
            const pc = fmt.paddedCols(d);
            const w = try g.alloc(f32, 2 * rows * d);
            defer g.free(w);
            const codes = try g.alloc(u8, rows * pc);
            defer g.free(codes);
            const scales = try g.alloc(f16, rows * pc / fmt.group);
            defer g.free(scales);
            for (0..rows) |r| mat.row(r, w[r * d ..][0..d]);
            if (k == 0) dn_avg = try gl.downAvg(g, w[0 .. rows * d], j.xt, j.xt.len / d, d, I, if (j.r) |r| r.dn else null);
            if (j.r) |r| rot.rotateRows(if (k == 0) r.gu else r.dn, w[0 .. rows * d]);
            var hs: [3][]const f32 = undefined;
            for (&hs, p) |*h, *q| h.* = (if (k == 0) q.hgu else q.hdn)[e * d * d ..][0 .. d * d];
            const h = try g.alloc(f32, d * d);
            defer g.free(h);
            const av = try g.alloc(f32, d * d);
            defer g.free(av);
            const sym = try g.alloc(f32, d * d);
            defer g.free(sym);
            const buf = try g.alloc(f32, 64 * d);
            defer g.free(buf);
            const one_ = try g.alloc(f32, d);
            defer g.free(one_);
            @memset(one_, 1);
            const er = w[rows * d ..];
            for (vs, 0..) |v, i| {
                if (v.plain) gptq.rtnTrellis(4, rows, d, w[0 .. rows * d], one_, er, codes, scales) else {
                    for (h, hs[0], hs[1]) |*x, a, b| x.* = v.a * a + v.b * b;
                    const n: usize = @intFromFloat(v.a * @as(f32, @floatFromInt(p[0].counts[e])) + v.b * @as(f32, @floatFromInt(p[1].counts[e])));
                    const tot = v.a * @as(f32, @floatFromInt(p[0].iall_n)) + v.b * @as(f32, @floatFromInt(p[1].iall_n));
                    if (k == 0) {
                        for (av, p[0].iall, p[1].iall) |*x, a, b| x.* = (v.a * a + v.b * b) / tot;
                    } else @memcpy(av, dn_avg);
                    var o = j.o;
                    o.prior = v.prior;
                    o.damp = v.damp;
                    _ = try gl.quantWHOn(slot, 4, g, fmt, rows, d, w[0 .. rows * d], n, av, o, h, er, codes, scales);
                }
                const x = gptq.outErrH(rows, d, w[0 .. rows * d], er, hs[2], sym, buf);
                j.res[e].en[k] = x[0];
                j.res[e].er[i][k] = x[1];
            }
        }
    }
};
