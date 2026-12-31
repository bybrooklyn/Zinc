//! Measuring tool (`zig build expert-bits`): every expert half's relative output error
//! ||(W - Q) X^T||^2 / ||W X^T||^2 after rounding it on the card at several sizes, from the Hessians a
//! `zn quant --gptq --measurements` run saved. No expert file is made. Rounding settings are the 3-bit run's:
//! prior 4096, damp 0.01, min-tokens 8, rotation, down's prior through the expert's own gate_up.
//!
//! expert_bits TENSORS HELD_PREFIX CALIB_PREFIX MEAS_DIR KEY OUT_DIR LAYER_LO LAYER_HI SIZES STRIDE
//!
//! TENSORS: one line a layer, "gate_up_file offset down_file offset" (BF16 data in the checkpoint).
//! SIZES: of 1.5,2,5,6,8,12 (plain grids, scales per 128 weights) and 3,4 (tcq3r, tcq4 with two tries).
//! X of an expert, the rows its error is measured on: its held rows if it has at least 64 (or at least as many
//! as in calibration); else its calibration rows; else 2048 rows drawn from the layer's calibration tokens.
//! X of down is silu(gate) * up of the original gate_up on the same rows.
//! OUT_DIR/layers/<sizes>-NN.csv holds a finished layer (a rerun skips it); OUT_DIR/bits-<size>-lLO-HI.csv are
//! rewritten from those after every layer.
const std = @import("std");
const gptq = @import("../fitting/gptq.zig");
const gq = @import("../fitting/gptq_gpu.zig");
const gl = @import("../fitting/gptq_layer.zig");
const gs = @import("../fitting/gptq_store.zig");
const rot = @import("../../../engine/experts/loading/rot.zig");
const la = @import("../../../engine/hardware/cpu/linalg.zig");
const hal = @import("../../../engine/hardware/hal.zig");

const L = 40;
const E = 256;
const H = 2048;
const I = 512;
const K = 8;
const G = 128;
const min_held = 64;
const n_layer_sample = 2048;
const prior = 4096;
const damp0 = 0.01;
const min_tokens = 8;
const threads = 12; // each holds a stream and buffers on the card: 16 came near a 16 GB card's end

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn lseek(fd: c_int, off: i64, whence: c_int) i64;
extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;

fn map(path: []const u8) ![]align(4096) const u8 {
    var b: [4096]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&b, "{s}", .{path}, 0);
    const fd = open(z.ptr, 0); // read only
    if (fd < 0) {
        std.debug.print("cannot open {s}\n", .{path});
        return error.Open;
    }
    defer _ = close(fd);
    const len: usize = @intCast(lseek(fd, 0, 2));
    const p = mmap(null, len, 1, 1, fd, 0) orelse return error.Map; // PROT_READ, MAP_SHARED
    if (@intFromPtr(p) == std.math.maxInt(usize)) return error.Map;
    return @as([*]align(4096) const u8, @ptrCast(@alignCast(p)))[0..len];
}

fn unmap(m: []align(4096) const u8) void {
    _ = munmap(@ptrCast(@constCast(m.ptr)), m.len);
}

const Size = struct {
    name: []const u8,
    levels: u32 = 0, // 0: a trellis
    trellis: u8 = 0,
};
const all_sizes = [_]Size{
    .{ .name = "1.5", .levels = 3 },
    .{ .name = "2", .levels = 4 },
    .{ .name = "3", .trellis = gptq.tcq3r },
    .{ .name = "4", .trellis = 24 },
    .{ .name = "5", .levels = 32 },
    .{ .name = "6", .levels = 64 },
    .{ .name = "8", .levels = 256 },
    .{ .name = "12", .levels = 4096 },
};

/// X of one expert: the held walk's rows, or calibration token numbers.
const Rows = struct {
    n: usize = 0,
    basis: enum { held, calibration, layer } = .held,
    held: std.ArrayList([*]const f32) = .empty,
    cal: std.ArrayList(u32) = .empty,
};

const Ctx = struct {
    dev: *gq.Dev,
    li: usize,
    sh: *gl.StreamH,
    rows: []const Rows,
    calx: []const f16, // tokens x H
    xt: []const f32, // the measurements' sampled tokens [H x ns]: down's prior
    avg_gu: []const f32,
    w: [2][]align(1) const u16, // BF16 of the layer
    r: rot.Rot,
    sizes: []const Size,
    stride: usize,
    err: []f64, // [E * 2 * sizes]
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(u16) = .init(0),
    plain: std.atomic.Value(usize) = .init(0), // halves rounded without feedback: Hessian not positive definite

    fn work(c: *Ctx) void {
        const slot = c.dev.acquire() catch |err| return c.fail(err);
        defer c.dev.release(slot);
        while (c.failed.load(.acquire) == 0) {
            const at = c.next.fetchAdd(1, .monotonic);
            const e = at / 2 * c.stride;
            if (e >= E) return;
            c.half(slot, e, at % 2) catch |err| {
                std.debug.print("layer {d} expert {d} half {d}: {s}\n", .{ c.li, e, at % 2, @errorName(err) });
                return c.fail(err);
            };
        }
    }

    fn fail(c: *Ctx, err: anyerror) void {
        _ = c.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
    }

    fn half(c: *Ctx, slot: *gq.Slot, e: usize, k: usize) !void {
        const g = std.heap.c_allocator;
        const rows: usize = if (k == 0) 2 * I else H;
        const d: usize = if (k == 0) H else I;
        const rw = &c.rows[e];
        const n = rw.n;

        const w = try g.alloc(f32, rows * d);
        defer g.free(w);
        for (w, c.w[k][e * rows * d ..][0 .. rows * d]) |*o, v| o.* = bf16(v);
        const x = try g.alloc(f32, n * H);
        defer g.free(x);
        if (rw.basis == .held) {
            for (rw.held.items, 0..) |p, t| @memcpy(x[t * H ..][0..H], p[0..H]);
        } else for (rw.cal.items, 0..) |tok, t| {
            for (x[t * H ..][0..H], c.calx[@as(usize, tok) * H ..][0..H]) |*o, v| o.* = v;
        }

        // down also needs the original gate_up: for its rows and its prior
        const gu = try g.alloc(f32, if (k == 1) 2 * I * H else 0);
        defer g.free(gu);
        if (k == 1) for (gu, c.w[0][e * 2 * I * H ..][0 .. 2 * I * H]) |*o, v| {
            o.* = bf16(v);
        };

        // the Gram of the rows, in the rotated basis
        const eval = try g.alloc(f32, d * d);
        defer g.free(eval);
        @memset(eval, 0);
        if (k == 0) {
            rot.rotateRows(c.r.gu, x);
            try slot.gram(x, n, d, eval);
        } else {
            // silu(gate) * up of the original gate_up on the unrotated rows
            const xt = try g.alloc(f32, H * n);
            defer g.free(xt);
            for (0..n) |t| for (0..H) |i| {
                xt[i * n + t] = x[t * H + i];
            };
            const y = try g.alloc(f32, 2 * I * n);
            defer g.free(y);
            @memset(y, 0);
            la.gemm(2 * I, n, H, 1, gu.ptr, H, xt.ptr, n, y.ptr, n);
            const a = try g.alloc(f32, n * I);
            defer g.free(a);
            for (0..n) |t| for (a[t * I ..][0..I], 0..) |*o, i| {
                o.* = silu(y[i * n + t]) * y[(I + i) * n + t];
            };
            rot.rotateRows(c.r.dn, a);
            try slot.gram(a, n, d, eval);
        }
        la.symmetrize(eval, d);

        // the rounding Hessian, as gptq_layer.quantLayerH / quantWHOn build it
        const count = c.sh.counts[e];
        const down_avg: []f32 = if (k == 1) try gl.downAvg(g, gu, c.xt, c.xt.len / H, H, I, c.r.dn) else &.{};
        defer g.free(down_avg);
        const avg: []const f32 = if (k == 0) c.avg_gu else down_avg;
        rot.rotateRows(if (k == 0) c.r.gu else c.r.dn, w);
        const h = try g.dupe(f32, if (k == 0) c.sh.hgu[e * H * H ..][0 .. H * H] else c.sh.hdn[e * I * I ..][0 .. I * I]);
        defer g.free(h);
        const inv = 1 / @max(@as(f32, @floatFromInt(count)) + prior, 1);
        for (h, avg) |*v, av| v.* = (v.* + prior * av) * inv;

        // factored once for every size
        const sc = try g.alloc(f32, 128 * d + d);
        defer g.free(sc);
        const vjj2 = sc[128 * d ..][0..d];
        const cm = try g.alloc(f32, d * d);
        defer g.free(cm);
        var done = false;
        if (count >= min_tokens) {
            var damp: f32 = damp0;
            for (0..4) |_| {
                @memcpy(cm, h);
                gptq.prepare(cm, d, damp, sc[0 .. 128 * d], vjj2) catch {
                    damp *= 10;
                    continue;
                };
                done = true;
                break;
            }
            if (!done) _ = c.plain.fetchAdd(1, .monotonic);
        }
        if (!done) { // as the big run: round to nearest, weighted by diag(H)
            var mean: f64 = 0;
            for (0..d) |i| mean += h[i * d + i];
            mean /= @floatFromInt(d);
            const iv: f32 = if (mean > 0) @floatCast(1 / mean) else 1;
            for (vjj2, 0..) |*m, i| m.* = @max(h[i * d + i] * iv, 1e-3);
            @memcpy(cm, h); // not read by plain rounding
        }

        const dots = try g.alloc(f64, rows);
        defer g.free(dots);
        const codes = try g.alloc(u8, rows * d);
        defer g.free(codes);
        const scales = try g.alloc(f16, rows * d / G);
        defer g.free(scales);
        for (c.sizes, 0..) |s, i| {
            const out = &c.err[((e * 2) + k) * c.sizes.len + i];
            if (s.levels > 0) {
                out.* = if (done) try slot.gridErr(s.levels, rows, d, w, cm, vjj2, eval, dots) else try slot.plainErr(s.levels, rows, d, w, cm, vjj2, eval, dots);
                continue;
            }
            const r = if (done) blk: {
                if (s.trellis == gptq.tcq3r) try slot.solveTrellis3r(5, rows, d, w, cm, vjj2, codes, scales) else try slot.solveTrellis4(s.trellis / 10, rows, d, w, cm, vjj2, codes, scales);
                break :blk try slot.outErr(rows, d, w, &.{}, eval, true, dots);
            } else blk: {
                const er = try g.alloc(f32, rows * d);
                defer g.free(er);
                gptq.rtnTrellis(s.trellis, rows, d, w, vjj2, er, codes, scales);
                break :blk try slot.outErr(rows, d, w, er, eval, false, dots);
            };
            out.* = r[1] / r[0];
        }
    }
};

fn bf16(v: u16) f32 {
    return @bitCast(@as(u32, v) << 16);
}

fn silu(x: f32) f32 {
    return x / (1 + @exp(-x));
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    var args_it = init.minimal.args.iterate();
    var args: std.ArrayList([]const u8) = .empty;
    while (args_it.next()) |a| try args.append(gpa, a);
    const argv = args.items;
    if (argv.len != 11) return error.Usage;
    const tensors = try map(argv[1]);
    const held_prefix = argv[2];
    const calib_prefix = argv[3];
    const meas_dir = argv[4];
    const key = try std.fmt.parseInt(u64, argv[5], 16);
    const out_dir = argv[6];
    const lo = try std.fmt.parseInt(usize, argv[7], 10);
    const hi = try std.fmt.parseInt(usize, argv[8], 10);
    var sizes: std.ArrayList(Size) = .empty;
    var names = std.mem.splitScalar(u8, argv[9], ',');
    while (names.next()) |name| {
        for (all_sizes) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                try sizes.append(gpa, s);
                break;
            }
        } else return error.UnknownSize;
    }
    const stride = try std.fmt.parseInt(usize, argv[10], 10);
    if (!hal.Backend.init(0)) return error.NoCudaDevice;
    const dev = gq.Dev.init(gpa) orelse return error.NoCudaDevice;
    defer dev.deinit();
    const store: gs.Store = .{ .gpa = gpa, .io = io, .dir = meas_dir, .key = key };
    const cwd = std.Io.Dir.cwd();
    var b: [4096]u8 = undefined;
    try cwd.createDirPath(io, try std.fmt.bufPrint(&b, "{s}/layers", .{out_dir}));
    const tag = try std.fmt.allocPrint(gpa, "{s}-s{d}", .{ argv[9], stride });

    var sh: gl.StreamH = .{ .gpa = gpa, .H = H, .I = I, .E = E, .counts = try gpa.alloc(usize, E), .hgu = try gpa.alloc(f32, E * H * H), .hdn = try gpa.alloc(f32, E * I * I), .iall = try gpa.alloc(f32, H * H), .bp = &.{}, .ba = &.{}, .every = &.{}, .skip = &.{} };
    @memset(sh.hgu, 0);
    @memset(sh.hdn, 0);
    @memset(sh.iall, 0);
    const avg_gu = try gpa.alloc(f32, H * H);
    const err = try gpa.alloc(f64, E * 2 * sizes.items.len);

    var lines = std.mem.tokenizeScalar(u8, tensors, '\n');
    for (0..lo) |_| _ = lines.next();
    for (lo..hi) |li| {
        var sp = std.mem.tokenizeScalar(u8, lines.next().?, ' ');
        const part = try std.fmt.allocPrint(gpa, "{s}/layers/{s}-{d:0>2}.csv", .{ out_dir, tag, li });
        if (cwd.access(io, part, .{})) |_| continue else |_| {}
        const t0 = std.Io.Timestamp.now(io, .awake);
        var w: [2][]align(1) const u16 = undefined;
        var wmaps: [2][]align(4096) const u8 = undefined;
        for (0..2) |k| {
            wmaps[k] = try map(sp.next().?);
            const off = try std.fmt.parseInt(usize, sp.next().?, 10);
            w[k] = std.mem.bytesAsSlice(u16, wmaps[k][off..][0 .. E * 2 * I * H * 2]);
        }
        const held = try map(try std.fmt.bufPrint(&b, "{s}-{d}.bin", .{ held_prefix, li }));
        const calib = try map(try std.fmt.bufPrint(&b, "{s}-{d}.bin", .{ calib_prefix, li }));
        try store.load(li, &sh);
        const t_load = secs(io, t0);

        const rows = try gpa.alloc(Rows, E);
        @memset(rows, .{});
        defer {
            for (rows) |*r| {
                r.held.deinit(gpa);
                r.cal.deinit(gpa);
            }
            gpa.free(rows);
        }
        { // the held walk: {tag, expert, n}, then tokens' n x H, or an expert's n slots and n x I
            const words = std.mem.bytesAsSlice(u32, held);
            var at: usize = 0;
            var x: [*]const f32 = undefined;
            while (at < words.len) {
                const kind = words[at];
                const e = words[at + 1];
                const n: usize = words[at + 2];
                at += 3;
                if (kind == 0) {
                    x = @ptrCast(words.ptr + at);
                    at += n * H;
                } else {
                    for (words[at..][0..n]) |slot| try rows[e].held.append(gpa, x + slot / K * H);
                    at += n * (1 + I);
                }
            }
            if (at != words.len) return error.BadWalk;
        }
        const tokens = (calib.len - 8) / (H * 2 + K);
        if (tokens * (H * 2 + K) + 8 != calib.len) return error.BadCalib;
        if (tokens != sh.iall_n) return error.CalibNotTheMeasurements;
        const calx: []const f16 = @alignCast(std.mem.bytesAsSlice(f16, calib[0 .. tokens * H * 2]));
        const cale = calib[tokens * H * 2 ..][0 .. tokens * K];
        var ncal: [E]usize = @splat(0);
        for (cale) |e| ncal[e] += 1;
        for (rows, 0..) |*r, e| {
            if (ncal[e] != sh.counts[e]) return error.CalibNotTheMeasurements;
            const nh = r.held.items.len;
            if (nh >= min_held or (nh > 0 and nh >= ncal[e])) {
                r.basis = .held;
                r.n = nh;
            } else if (ncal[e] > 0) {
                r.basis = .calibration;
                for (0..tokens) |t| {
                    for (cale[t * K ..][0..K]) |q| if (q == e) try r.cal.append(gpa, @intCast(t));
                }
                r.n = r.cal.items.len;
            } else {
                r.basis = .layer;
                var prng = std.Random.DefaultPrng.init(li * E + e);
                for (0..n_layer_sample) |_| try r.cal.append(gpa, @intCast(prng.random().uintLessThan(usize, tokens)));
                r.n = n_layer_sample;
            }
        }

        const inv: f32 = 1 / @as(f32, @floatFromInt(@max(1, sh.iall_n)));
        for (sh.iall, avg_gu) |v, *x| x.* = v * inv;
        const ns = sh.sample.items.len / H;
        const xt = try gpa.alloc(f32, H * ns);
        defer gpa.free(xt);
        for (0..ns) |t| for (0..H) |i| {
            xt[i * ns + t] = sh.sample.items[t * H + i];
        };
        const r = try rot.Rot.init(gpa, rot.default_seed, li, H, I);
        defer r.deinit(gpa);
        @memset(err, std.math.nan(f64));
        var ctx: Ctx = .{ .dev = dev, .li = li, .sh = &sh, .rows = rows, .calx = calx, .xt = xt, .avg_gu = avg_gu, .w = w, .r = r, .sizes = sizes.items, .stride = stride, .err = err };
        var pool: [threads]std.Thread = undefined;
        for (&pool) |*t| t.* = try std.Thread.spawn(.{}, Ctx.work, .{&ctx});
        for (pool) |t| t.join();
        if (ctx.failed.load(.acquire) != 0) return @errorFromInt(ctx.failed.load(.acquire));

        var csv: std.ArrayList(u8) = .empty;
        defer csv.deinit(gpa);
        var bad: usize = 0;
        var few: usize = 0;
        var e: usize = 0;
        while (e < E) : (e += stride) {
            if (sh.counts[e] < min_tokens) few += 1;
            for ([_][]const u8{ "gate_up", "down" }, 0..) |half, k| for (sizes.items, 0..) |s, i| {
                const v = err[((e * 2) + k) * sizes.items.len + i];
                if (!std.math.isFinite(v)) bad += 1;
                // then, for the checks: the rows' kind and count, and the calibration tokens
                try csv.print(gpa, "{d},{d},{s},{s},{e:.8},{s},{d},{d}\n", .{ li, e, half, s.name, v, @tagName(rows[e].basis), rows[e].n, sh.counts[e] });
            };
        }
        const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{part});
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = csv.items });
        try cwd.rename(tmp, cwd, part, io);
        try assemble(gpa, io, out_dir, tag, lo, hi, sizes.items);
        for (wmaps) |m| unmap(m);
        unmap(held);
        unmap(calib);
        std.debug.print("layer {d}: {d:.1}s (load {d:.1}s); under {d} calibration tokens {d}; not positive definite {d}; errors that are no number {d}\n", .{ li, secs(io, t0), t_load, min_tokens, few, ctx.plain.load(.monotonic), bad });
    }
    try assemble(gpa, io, out_dir, tag, lo, hi, sizes.items);
}

fn secs(io: std.Io, t0: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0.nanoseconds)) / 1e9;
}

/// One CSV a size from the finished layers.
fn assemble(gpa: std.mem.Allocator, io: std.Io, out_dir: []const u8, tag: []const u8, lo: usize, hi: usize, sizes: []const Size) !void {
    const cwd = std.Io.Dir.cwd();
    var out: [all_sizes.len]std.ArrayList(u8) = @splat(.empty);
    defer for (&out) |*o| o.deinit(gpa);
    for (sizes, 0..) |_, i| try out[i].appendSlice(gpa, "layer,expert,half,bits,error\n");
    var b: [4096]u8 = undefined;
    for (lo..hi) |li| {
        const part = cwd.readFileAlloc(io, try std.fmt.bufPrint(&b, "{s}/layers/{s}-{d:0>2}.csv", .{ out_dir, tag, li }), gpa, .limited(1 << 26)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(part);
        var rows = std.mem.tokenizeScalar(u8, part, '\n');
        var at: usize = 0;
        while (rows.next()) |row| : (at += 1) {
            var end: usize = 0;
            for (0..5) |_| end = std.mem.indexOfScalarPos(u8, row, end, ',').? + 1;
            try out[at % sizes.len].print(gpa, "{s}\n", .{row[0 .. end - 1]});
        }
    }
    for (sizes, 0..) |s, i| {
        const path = try std.fmt.bufPrint(&b, "{s}/bits-{s}-l{d}-{d}.csv", .{ out_dir, s.name, lo, hi });
        const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
        defer gpa.free(tmp);
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = out[i].items });
        try cwd.rename(tmp, cwd, path, io);
    }
}
