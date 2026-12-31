//! An expert's weights, fitted.
const std = @import("std");
const shutdown = @import("../../../../operating_systems/shutdown.zig");
pub const Model = @import("../../../../engine/models/qwen4/model.zig").Model;
pub const Pool = @import("../../../../engine/hardware/cpu/pool.zig").Pool;
pub const Mat = @import("../../../../engine/hardware/cpu/mat.zig").Mat;
pub const gptq = @import("../gptq.zig");
pub const bpx = @import("../../../../engine/experts/loading/bpx.zig");
const rot = @import("../../../../engine/experts/loading/rot.zig");
const refine = @import("../refine.zig");
pub const Stats = @import("../../../../engine/experts/loading/file/xwrite.zig").Stats;
const gptq_layer = @import("../gptq_layer.zig");
const collecting = @import("collecting.zig");
const packing = @import("packing.zig");
pub const Format = gptq_layer.Format;
const Options = gptq_layer.Options;
pub const Collector = collecting.Collector;
pub const avgGram = collecting.avgGram;
pub const avgRows = collecting.avgRows;
pub const buildH = collecting.buildH;
const Mode = gptq_layer.Mode;
pub const putBpx = packing.putBpx;
pub const bpxAt = packing.bpxAt;
pub const packRows = packing.packRows;
const Target = gptq_layer.Target;
const Totals = gptq_layer.Totals;
const whole = gptq_layer.whole;
pub const StreamH = collecting.StreamH;
const gq = @import("../gptq_gpu.zig");
const isTcq3r = gptq_layer.isTcq3r;
const downAvg = collecting.downAvg;

/// Quantize w [rows x d] from the Hessian hsum (X^T X over n rows); e gets w - q. Falls
/// back to diag-weighted RTN below min_tokens or when H stays indefinite after raising the
/// damping. GPTQ, refine/stune, or diag RTN, from H (lower, blended).
/// Returns in-sample [||W X^T||^2, ||E X^T||^2] via `hsum` (X^T X before blending).
pub fn quantWH(gpa: std.mem.Allocator, fmt: Format, rows: usize, d: usize, w: []const f32, n: usize, avg: ?[]const f32, o: Options, hsum: []const f32, e: []f32, codes: []u8, scales: []f16) ![2]f64 {
    return quantWHOn(null, null, gpa, fmt, rows, d, w, n, avg, o, hsum, e, codes, scales);
}

pub fn quantWHOn(gpu: ?*gq.Slot, bits: ?u8, gpa: std.mem.Allocator, fmt: Format, rows: usize, d: usize, w: []const f32, n: usize, avg: ?[]const f32, o: Options, hsum: []const f32, e: []f32, codes: []u8, scales: []f16) ![2]f64 {
    const h = try gpa.dupe(f32, hsum[0 .. d * d]);
    defer gpa.free(h);
    const p: f32 = if (avg != null) o.prior else 0;
    const inv = 1 / @max(@as(f32, @floatFromInt(n)) + p, 1);
    if (avg) |a| {
        for (h, a) |*v, av| v.* = (v.* + p * av) * inv;
    } else for (h) |*v| v.* *= inv;
    var done = false;
    if (n >= o.min_tokens) {
        const sc = try gpa.alloc(f32, 128 * d + d + rows * fmt.group);
        defer gpa.free(sc);
        const v = sc[128 * d ..][0..d];
        const t = sc[128 * d + d ..];
        const keep_h = o.refine > 0 or o.scale_tune;
        const hc = try gpa.alloc(f32, if (keep_h) d * d else 0);
        defer gpa.free(hc);
        var damp = o.dampFor(n);
        for (0..4) |_| {
            const hb = try gpa.dupe(f32, h);
            defer gpa.free(hb);
            if (keep_h) @memcpy(hc, hb);
            gptq.prepare(hb, d, damp, sc[0 .. 128 * d], v) catch {
                damp *= 10;
                continue;
            };
            {
                _ = try gptq.solveOn(gpu, bits, fmt, rows, d, w, hb, v, e, t, codes, scales);
                if (keep_h) refine.regularize(hc, d, damp);
                if (o.refine > 0) _ = try refine.refine(gpa, fmt, rows, d, w, hc, o.refine, e, codes, scales);
                if (o.scale_tune) _ = try @import("../stune.zig").tune(gpa, fmt, rows, d, hc, codes, scales, e);
                done = true;
                break;
            }
        }
    }
    if (!done) {
        const imp = try gpa.alloc(f32, d);
        defer gpa.free(imp);
        var mean: f64 = 0;
        for (0..d) |i| mean += h[i * d + i];
        mean /= @floatFromInt(d);
        const iv: f32 = if (mean > 0) @floatCast(1 / mean) else 1;
        for (imp, 0..) |*mm, i| mm.* = @max(h[i * d + i] * iv, 1e-3);
        if (bits) |b| gptq.rtnTrellis(b, rows, d, w, imp, e, codes, scales) else gptq.rtn(fmt, rows, d, w, imp, e, codes, scales);
    }
    const hsym = try gpa.alloc(f32, d * d);
    defer gpa.free(hsym);
    if (gpu) |s| {
        @memcpy(hsym, hsum[0 .. d * d]);
        @import("../../../../engine/hardware/cpu/linalg.zig").symmetrize(hsym, d);
        const dots = try gpa.alloc(f64, rows);
        defer gpa.free(dots);
        // refinement changes e after the solve's copy of it
        return s.outErr(rows, d, w, e, hsym, done and o.refine == 0 and !o.scale_tune, dots);
    }
    const ybuf = try gpa.alloc(f32, 64 * d);
    defer gpa.free(ybuf);
    return gptq.outErrH(rows, d, w, e, hsum, hsym, ybuf);
}

/// Quantize w [rows x d] from the inputs x [n x d] (H is built here); GPTAQ when set.
pub fn quantW(gpa: std.mem.Allocator, mode: Mode, fmt: Format, rows: usize, d: usize, w: []const f32, x: []const f32, n: usize, avg: ?[]const f32, o: Options, e: []f32, codes: []u8, scales: []f16) ![2]f64 {
    const h = try gpa.alloc(f32, d * d);
    defer gpa.free(h);
    const xt = try gpa.alloc(f32, d * @max(n, 1));
    defer gpa.free(xt);
    buildH(x, n, d, avg, o.prior, xt, h);
    var done = false;
    if (mode == .gptq and n >= o.min_tokens) {
        const sc = try gpa.alloc(f32, 128 * d + d + rows * fmt.group);
        defer gpa.free(sc);
        const v = sc[128 * d ..][0..d];
        const t = sc[128 * d + d ..];
        // prepare consumes H: refinement keeps a copy
        const keep_h = o.refine > 0 or o.scale_tune;
        const hc = try gpa.alloc(f32, if (keep_h) d * d else 0);
        defer gpa.free(hc);
        var damp = o.dampFor(n);
        for (0..4) |_| {
            if (keep_h) @memcpy(hc, h);
            if (gptq.prepare(h, d, damp, sc[0 .. 128 * d], v)) {
                _ = gptq.solve(fmt, rows, d, w, h, v, e, t, codes, scales);
                if (keep_h) refine.regularize(hc, d, damp);
                if (o.refine > 0) _ = try refine.refine(gpa, fmt, rows, d, w, hc, o.refine, e, codes, scales);
                if (o.scale_tune) _ = try @import("../stune.zig").tune(gpa, fmt, rows, d, hc, codes, scales, e);
                done = true;
                break;
            } else |_| {
                damp *= 10;
                buildH(x, n, d, avg, o.prior, xt, h);
            }
        }
    }
    if (!done) {
        const imp = try gpa.alloc(f32, d);
        defer gpa.free(imp);
        var mean: f64 = 0;
        for (0..d) |i| mean += h[i * d + i];
        mean /= @floatFromInt(d);
        const inv: f32 = if (mean > 0) @floatCast(1 / mean) else 1;
        for (imp, 0..) |*m, i| m.* = @max(h[i * d + i] * inv, 1e-3);
        gptq.rtn(fmt, rows, d, w, imp, e, codes, scales);
    }
    const ybuf = try gpa.alloc(f32, 64 * @max(n, 1));
    defer gpa.free(ybuf);
    return gptq.outErr(rows, d, w, e, xt, n, ybuf);
}

/// One layer's experts from streamed Hessians, into buf. The Grams are already in the
/// rotated basis when o.rot_seed is set (StreamH rotates the rows), so only the
/// weights rotate here; the averages come from those same Grams (`trellis`: down's from
/// downAvg). Modes that need raw rows
/// (whole-expert xtune, GPTAQ, tcq3) take the collector path instead.
pub fn quantLayerH(gpa: std.mem.Allocator, pool: ?*Pool, m: *const Model, li: usize, sh: *StreamH, total: usize, o: Options, target: Target, buf: []u8) !Totals {
    const c = &m.cfg;
    const E = c.num_experts;
    const H = c.hidden_size;
    const I = c.moe_inter;
    const avg_gu = try gpa.alloc(f32, H * H);
    defer gpa.free(avg_gu);
    const inv: f32 = 1 / @as(f32, @floatFromInt(@max(1, total)));
    for (sh.iall, avg_gu) |v, *x| x.* = v * inv;
    const avg_dn = try gpa.alloc(f32, I * I);
    defer gpa.free(avg_dn);
    var slots: usize = 0;
    for (sh.counts) |n| slots += n;
    const invd: f32 = 1 / @as(f32, @floatFromInt(@max(1, slots)));
    @memset(avg_dn, 0);
    for (0..E) |e| {
        const row = sh.hdn[e * I * I ..][0 .. I * I];
        for (row, avg_dn) |v, *x| x.* += v * invd;
    }
    const Job = struct {
        gpa: std.mem.Allocator,
        m: *const Model,
        li: usize,
        sh: *StreamH,
        o: Options,
        target: Target,
        buf: []u8,
        avg: [2][]const f32,
        xt: []const f32, // the sampled tokens [H x n] (`trellis`)
        rot: ?rot.Rot,
        res: []Totals,
        failed: std.atomic.Value(u16) = .init(0),
        fn work(p: *anyopaque, e: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            j.one(e) catch |err| {
                _ = j.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
            };
        }
        fn one(j: *@This(), e: usize) !void {
            try shutdown.check();
            var avg = j.avg;
            defer if (avg[1].ptr != j.avg[1].ptr) j.gpa.free(avg[1]);
            const slot = if (j.sh.gpu) |d| try d.acquire() else null;
            defer if (slot) |sl| j.sh.gpu.?.release(sl);
            const hs = [2][]const f32{ j.sh.hgu[e * j.sh.H * j.sh.H ..][0 .. j.sh.H * j.sh.H], j.sh.hdn[e * j.sh.I * j.sh.I ..][0 .. j.sh.I * j.sh.I] };
            for (0..2) |k| {
                const rows = if (k == 0) 2 * j.sh.I else j.sh.H;
                const d = if (k == 0) j.sh.H else j.sh.I;
                const mat: Mat = if (k == 0) j.m.layers[j.li].moe.gate_up.rowsView(e * rows, rows) else j.m.layers[j.li].moe.down.rowsView(e * rows, rows);
                // per-expert kind, as quantLayer's Job.one: expert 0's
                // grid for every expert would pack garbage into other experts' tiles
                const kind: ?bpx.Kind = switch (j.target) {
                    .bpx => |l| if (k == 0) l.guKind(j.li, e) else l.dnKind(j.li, e),
                    .xfile => null,
                };
                const fmt = if (kind) |kd| kd.format() else j.target.formats(j.li)[k];
                const pc = fmt.paddedCols(d);
                const w = try j.gpa.alloc(f32, 2 * rows * d);
                defer j.gpa.free(w);
                const codes = try j.gpa.alloc(u8, rows * pc);
                defer j.gpa.free(codes);
                const scales = try j.gpa.alloc(f16, rows * pc / fmt.group);
                defer j.gpa.free(scales);
                for (0..rows) |r| mat.row(r, w[r * d ..][0..d]);
                const r3 = kind != null and kind.? == .tcq3r;
                if (k == 0 and (j.o.trellis > 0 or isTcq3r(j.target)) and j.xt.len > 0) avg[1] = try downAvg(j.gpa, w[0 .. rows * d], j.xt, j.xt.len / d, d, j.sh.I, if (j.rot) |r| r.dn else null);
                if (j.rot) |r| rot.rotateRows(if (k == 0) r.gu else r.dn, w[0 .. rows * d]);
                const hsum = hs[k];
                if (j.o.trellis > 0) {
                    const part = j.buf.len / j.o.trellis; // the layer in the 4-bit file, then in the 3-bit one
                    const r = &j.res[e];
                    const stats = if (k == 0) [2]*Stats{ &r.gate_up, &r.gate_up3 } else [2]*Stats{ &r.down, &r.down3 };
                    for (([_]u8{ 24, 3 })[0..j.o.trellis], stats[0..j.o.trellis], 0..) |bits, s, f| {
                        const st = try quantWHOn(slot, bits, j.gpa, fmt, rows, d, w[0 .. rows * d], j.sh.counts[e], avg[k], j.o, hsum, w[rows * d ..], codes, scales);
                        s.* = .{ .energy = st[0], .err = st[1] };
                        putBpx(j.target.bpx, j.li, e, k == 1, codes, scales, j.buf[f * part ..][0..part]);
                    }
                    if (j.sh.counts[e] < j.o.min_tokens) r.rtn = 1;
                    continue;
                }
                const st = try quantWHOn(slot, if (r3) gptq.tcq3r else null, j.gpa, fmt, rows, d, w[0 .. rows * d], j.sh.counts[e], avg[k], j.o, hsum, w[rows * d ..], codes, scales);
                if (k == 0) j.res[e].gate_up = .{ .energy = st[0], .err = st[1] } else j.res[e].down = .{ .energy = st[0], .err = st[1] };
                if (j.sh.counts[e] < j.o.min_tokens) j.res[e].rtn = 1;
                switch (j.target) {
                    .bpx => |l| putBpx(l, j.li, e, k == 1, codes, scales, j.buf),
                    .xfile => |l| {
                        const rb = fmt.rowBytes(d);
                        const off = if (k == 0) e * rows * rb else l.gateUpBytes() + e * rows * rb;
                        packRows(fmt, rows, d, codes, scales, j.buf[off..][0 .. rows * rb]);
                    },
                }
            }
        }
    };
    const res = try gpa.alloc(Totals, E);
    defer gpa.free(res);
    @memset(res, .{});
    const ro: ?rot.Rot = if (o.rot_seed) |s| try rot.Rot.init(gpa, s, li, H, I) else null;
    defer if (ro) |r| r.deinit(gpa);
    const ns = sh.sample.items.len / H;
    const xt = try gpa.alloc(f32, H * ns);
    defer gpa.free(xt);
    for (0..ns) |t| for (0..H) |i| {
        xt[i * ns + t] = sh.sample.items[t * H + i];
    };
    var job: Job = .{ .gpa = gpa, .m = m, .li = li, .sh = sh, .o = o, .target = target, .buf = buf, .avg = .{ avg_gu, avg_dn }, .xt = xt, .rot = ro, .res = res };
    if (pool) |p| p.run(E, &job, Job.work) else for (0..E) |e| Job.work(&job, e);
    if (job.failed.load(.acquire) != 0) return @errorFromInt(job.failed.load(.acquire));
    var tot: Totals = .{};
    for (res) |r| {
        tot.gate_up.add(r.gate_up);
        tot.down.add(r.down);
        tot.gate_up3.add(r.gate_up3);
        tot.down3.add(r.down3);
        tot.rtn += r.rtn;
    }
    return tot;
}

/// /// Quantize layer li's experts into buf (the layer's bytes in the target's layout).
pub fn quantLayer(gpa: std.mem.Allocator, pool: ?*Pool, m: *const Model, li: usize, col: *const Collector, o: Options, target: Target, buf: []u8) !Totals {
    // tcq3 is quantized by its own trellis GPTQ (quantTcq3), not AWQ or AutoRound
    if (whole(o) and target == .bpx) blk: {
        const l = target.bpx;
        for (0..m.cfg.num_experts) |e| {
            if (l.guKind(li, e) == .tcq3 or l.dnKind(li, e) == .tcq3) return error.TcqNeedsGptq;
        }
        break :blk;
    }
    const c = &m.cfg;
    const E = c.num_experts;
    const avg_gu = try avgRows(gpa, pool, col.all.items, c.hidden_size);
    defer gpa.free(avg_gu);
    const parts = try gpa.alloc([]const f32, E);
    defer gpa.free(parts);
    for (parts, col.act) |*p, a| p.* = a.items;
    const avg_dn = try avgGram(gpa, pool, parts[0..E], c.moe_inter);
    defer gpa.free(avg_dn);
    if (whole(o)) @import("../../../../engine/hardware/cpu/linalg.zig").symmetrize(avg_dn, c.moe_inter);
    const Job = struct {
        gpa: std.mem.Allocator,
        m: *const Model,
        li: usize,
        col: *const Collector,
        o: Options,
        target: Target,
        buf: []u8,
        avg: [2][]const f32,
        rot: ?rot.Rot,
        res: []Totals,
        failed: std.atomic.Value(u16) = .init(0),
        fn work(p: *anyopaque, e: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            j.one(e) catch |err| {
                _ = j.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
            };
        }
        fn one(j: *@This(), e: usize) !void {
            try shutdown.check(); // Ctrl+C: the caller drops the partial file
            const cf = &j.m.cfg;
            const hid = cf.hidden_size;
            const I = cf.moe_inter;
            const moe = &j.m.layers[j.li].moe;
            const n = j.col.count(e);
            if (whole(j.o)) return j.wholeExpert(e);
            var xq: ?[]f32 = null; // down's inputs through the quantized gate_up (gptaq)
            defer if (xq) |v| j.gpa.free(v);
            for (0..2) |k| {
                const rows = if (k == 0) 2 * I else hid;
                const d = if (k == 0) hid else I;
                const mat: Mat = if (k == 0) moe.gate_up.rowsView(e * rows, rows) else moe.down.rowsView(e * rows, rows);
                const kind: ?bpx.Kind = switch (j.target) {
                    .bpx => |l| if (k == 0) l.guKind(j.li, e) else l.dnKind(j.li, e),
                    .xfile => null,
                };
                // per-expert formats: the grid follows this expert's kind, not the layer's
                const fmt = if (kind) |kd| kd.format() else j.target.formats(j.li)[k];
                const pc = fmt.paddedCols(d);
                const w = try j.gpa.alloc(f32, 2 * rows * d);
                defer j.gpa.free(w);
                const codes = try j.gpa.alloc(u8, rows * pc);
                defer j.gpa.free(codes);
                const scales = try j.gpa.alloc(f16, rows * pc / fmt.group);
                defer j.gpa.free(scales);
                for (0..rows) |r| mat.row(r, w[r * d ..][0..d]);
                if (j.rot) |ro| rot.rotateRows(if (k == 0) ro.gu else ro.dn, w[0 .. rows * d]);
                const x = if (k == 0) j.col.xs[e].items else j.col.act[e].items;
                const s = if (kind == .tcq3) blk: {
                    const at = bpxAt(j.target.bpx, j.li, e, k == 1, j.buf);
                    break :blk try @import("../gptq_grid.zig").quantTcq3(j.gpa, rows, d, w[0 .. rows * d], x, n, j.avg[k], j.o, w[rows * d ..], at.data, at.scales);
                } else if (k == 1 and xq != null)
                    try @import("../gptaq.zig").quantDown(j.gpa, fmt, rows, d, w[0 .. rows * d], x, xq.?, n, j.avg[k], j.o, w[rows * d ..], codes, scales)
                else
                    try quantW(j.gpa, .gptq, fmt, rows, d, w[0 .. rows * d], x, n, j.avg[k], j.o, w[rows * d ..], codes, scales);
                if (k == 0 and j.o.gptaq and n >= j.o.min_tokens) {
                    xq = try @import("../gptaq.zig").actQ(j.gpa, x, n, hid, I, w[0 .. rows * d], w[rows * d ..]);
                    if (j.rot) |ro| rot.rotateRows(ro.dn, xq.?);
                }
                const st: Stats = .{ .energy = s[0], .err = s[1] };
                if (k == 0) j.res[e].gate_up = st else j.res[e].down = st;
                if (k == 0 and n < j.o.min_tokens and kind != .tcq3) j.res[e].rtn = 1;
                if (kind == .tcq3) continue; // quantTcq3 wrote the tiles
                j.put(e, k, rows, d, codes, scales);
            }
        }
        fn put(j: *@This(), e: usize, k: usize, rows: usize, d: usize, codes: []const u8, scales: []const f16) void {
            switch (j.target) {
                .bpx => |l| putBpx(l, j.li, e, k == 1, codes, scales, j.buf),
                .xfile => |l| {
                    const fmt = j.target.formats(j.li)[k];
                    const rb = fmt.rowBytes(d);
                    const off = if (k == 0) e * rows * rb else l.gateUpBytes() + e * rows * rb;
                    packRows(fmt, rows, d, codes, scales, j.buf[off..][0 .. rows * rb]);
                },
            }
        }
        fn wholeExpert(j: *@This(), e: usize) !void {
            const hid = j.m.cfg.hidden_size;
            const I = j.m.cfg.moe_inter;
            const moe = &j.m.layers[j.li].moe;
            const n = j.col.count(e);
            const w = try j.gpa.alloc(f32, 3 * I * hid);
            defer j.gpa.free(w);
            const gu = moe.gate_up.rowsView(e * 2 * I, 2 * I);
            for (0..2 * I) |r| gu.row(r, w[r * hid ..][0..hid]);
            const dn = moe.down.rowsView(e * hid, hid);
            for (0..hid) |r| dn.row(r, w[2 * I * hid + r * I ..][0..I]);
            const fmts: [2]Format = switch (j.target) {
                .bpx => |l| .{ l.guKind(j.li, e).format(), l.dnKind(j.li, e).format() },
                .xfile => j.target.formats(j.li),
            };
            var out = try @import("../xtune.zig").expert(j.gpa, j.o, .{ .fmts = fmts, .hid = hid, .inter = I, .n = n, .gu = w[0 .. 2 * I * hid], .dn = w[2 * I * hid ..], .x = j.col.xs[e].items, .act = j.col.act[e].items, .avg_gu = j.avg[0], .avg_dn = j.avg[1], .ro = j.rot, .seed = j.li * j.m.cfg.num_experts + e });
            defer out.deinit(j.gpa);
            for (0..2) |k| {
                const rows = if (k == 0) 2 * I else hid;
                const d = if (k == 0) hid else I;
                const x = if (k == 0) j.col.xs[e].items else out.xdn;
                const xt = try j.gpa.alloc(f32, d * @max(n, 1));
                defer j.gpa.free(xt);
                for (0..n) |t| for (0..d) |cc| {
                    xt[cc * n + t] = x[t * d + cc];
                };
                const ybuf = try j.gpa.alloc(f32, 64 * @max(n, 1));
                defer j.gpa.free(ybuf);
                const s = gptq.outErr(rows, d, out.w[k], out.e[k], xt, n, ybuf);
                const st: Stats = .{ .energy = s[0], .err = s[1] };
                if (k == 0) j.res[e].gate_up = st else j.res[e].down = st;
                j.put(e, k, rows, d, out.codes[k], out.scales[k]);
            }
            if (n < j.o.min_tokens) j.res[e].rtn = 1;
        }
    };
    const res = try gpa.alloc(Totals, E);
    defer gpa.free(res);
    @memset(res, .{});
    const ro: ?rot.Rot = if (o.rot_seed) |s| try rot.Rot.init(gpa, s, li, c.hidden_size, c.moe_inter) else null;
    defer if (ro) |r| r.deinit(gpa);
    var job: Job = .{ .gpa = gpa, .m = m, .li = li, .col = col, .o = o, .target = target, .buf = buf, .avg = .{ avg_gu, avg_dn }, .rot = ro, .res = res };
    if (pool) |p| p.run(E, &job, Job.work) else for (0..E) |e| Job.work(&job, e);
    if (job.failed.load(.acquire) != 0) return @errorFromInt(job.failed.load(.acquire));
    var tot: Totals = .{};
    for (res) |r| {
        tot.gate_up.add(r.gate_up);
        tot.down.add(r.down);
        tot.rtn += r.rtn;
    }
    return tot;
}

/// The collected inputs of layer li, rotated in place (x by R1, h by R2), one expert a task.
/// With act false, down's inputs stay as they are (xtune.expert scales them first).
pub fn rotateInputs(gpa: std.mem.Allocator, pool: ?*Pool, col: *Collector, seed: u64, li: usize, act: bool) !void {
    const r = try rot.Rot.init(gpa, seed, li, col.H, col.I);
    defer r.deinit(gpa);
    const Job = struct {
        col: *Collector,
        r: rot.Rot,
        act: bool,
        fn work(p: *anyopaque, e: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            if (e == j.col.xs.len) return rot.rotateRows(j.r.gu, j.col.all.items);
            rot.rotateRows(j.r.gu, j.col.xs[e].items);
            if (j.act) rot.rotateRows(j.r.dn, j.col.act[e].items);
        }
    };
    var job: Job = .{ .col = col, .r = r, .act = act };
    const n = col.xs.len + 1;
    if (pool) |p| p.run(n, &job, Job.work) else for (0..n) |e| Job.work(&job, e);
}
