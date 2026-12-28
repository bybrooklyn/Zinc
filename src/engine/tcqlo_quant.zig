//! Quantizing tool (`zig build tcqlo-quant`): every expert half of a model into the low-rate row trellises
//! (quant/quant_tcqlo.h) at all three rates, on the card, from the Hessians a `zn quant --gptq --measurements` run
//! saved. Settings as `expert-bits` measures with: prior 4096, damp 0.01, min-tokens 8, rotation, down's prior through
//! the expert's own gate_up. Writes each half's relative output error ||(W - Q) X^T||^2 / ||W X^T||^2 and one
//! uniform experts file a rate.
//!
//! tcqlo-quant TENSORS HELD_PREFIX CALIB_PREFIX MEAS_DIR KEY CSV_DIR FILE_DIR HEADER_FROM LAYER_LO LAYER_HI THREADS
//!
//! TENSORS: one line a layer, "gate_up_file offset down_file offset" (BF16 data in the checkpoint). HEADER_FROM: a
//! bitplane experts file of the same model, whose fingerprint, shape and rotation seed the new files take.
//! CSV_DIR/layers/t-NN.csv marks a finished layer (a rerun skips it); CSV_DIR/bits-<rate>t-lLO-HI.csv are rewritten
//! from those after every layer.
const std = @import("std");
const gptq = @import("gptq.zig");
const rot = @import("rot.zig");
const la = @import("linalg.zig");
const xl = @import("xlayout.zig");
const tcqlo = @import("../quant/tcqlo.zig");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;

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
const tries = 2; // quant_tcqlo.c's first two scales of each rate

const rates = [_]tcqlo.Rate{ .b15, .b2, .b25 };
const rate_name = [_][]const u8{ "1.5", "2", "2.5" };
const rate_code = [_]u8{ 0x91, 0x92, 0xA2 };
const kernel_name = [_][*:0]const u8{ "gq_tcqlo15", "gq_tcqlo2", "gq_tcqlo25" };

/// Bytes of one expert half: its tiles and scales.
fn tileLen(r: tcqlo.Rate, rows: usize, d: usize) usize {
    return rows / 8 * (d / G) * r.tileBytes();
}
fn scaleLen(rows: usize, d: usize) usize {
    return rows / 8 * (d / G) * 16;
}
fn layerLen(r: tcqlo.Rate) usize {
    return E * (tileLen(r, 2 * I, H) + scaleLen(2 * I, H) + tileLen(r, H, I) + scaleLen(H, I));
}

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

/// The measurements' file of a layer (gptq_store.zig): a head of 64 bytes, the token counts, the layer's Gram, the
/// prior's sample, then every expert's two Grams, lower triangles packed.
const Meas = struct {
    counts: []align(1) const u64,
    tokens: usize,
    iall: []align(1) const f32,
    sample: []align(1) const f32,
    grams: []align(1) const f32,

    fn tri(n: usize) usize {
        return n * (n + 1) / 2;
    }

    fn parse(m: []const u8) !Meas {
        const head = std.mem.bytesAsSlice(u64, m[0..64]);
        if (!std.mem.eql(u8, m[0..8], "ZGPTQH01") or head[3] != H or head[4] != I or head[5] != E) return error.BadMeasurements;
        const tokens: usize = @intCast(head[6]);
        const ns: usize = @intCast(head[7]);
        var at: usize = 64;
        const counts = std.mem.bytesAsSlice(u64, m[at..][0 .. E * 8]);
        at += E * 8;
        const iall = std.mem.bytesAsSlice(f32, m[at..][0 .. tri(H) * 4]);
        at += tri(H) * 4;
        const sample = std.mem.bytesAsSlice(f32, m[at..][0 .. ns * 4]);
        at += ns * 4;
        if (m.len != at + E * (tri(H) + tri(I)) * 4 + 8) return error.BadMeasurements;
        const grams = std.mem.bytesAsSlice(f32, m[at..][0 .. E * (tri(H) + tri(I)) * 4]);
        return .{ .counts = counts, .tokens = tokens, .iall = iall, .sample = sample, .grams = grams };
    }

    /// The lower triangle of a d x d Gram from its packed form.
    fn unpack(x: []align(1) const f32, d: usize, h: []f32) void {
        var at: usize = 0;
        for (0..d) |i| {
            for (h[i * d ..][0 .. i + 1], x[at..][0 .. i + 1]) |*o, v| o.* = v;
            at += i + 1;
        }
    }

    fn gram(m: Meas, e: usize, k: usize) []align(1) const f32 {
        const at = e * (tri(H) + tri(I)) + if (k == 0) @as(usize, 0) else tri(H);
        return m.grams[at..][0..tri(if (k == 0) H else I)];
    }
};

/// X of one expert: the held walk's rows, or calibration token numbers.
const Rows = struct {
    n: usize = 0,
    held: std.ArrayList([*]const f32) = .empty,
    cal: std.ArrayList(u32) = .empty,
};

/// One thread's stream and buffers on the card.
const Card = struct {
    stream: hal.Stream,
    bufs: [n_bufs]hal.DevPtr = @splat(0),
    lens: [n_bufs]usize = @splat(0),

    const Name = enum { x, gu, y, gram, w, c, t, e, v, codes, scales, prod, dot };
    const n_bufs = @typeInfo(Name).@"enum".field_names.len;

    fn buf(c: *Card, n: Name, bytes: usize) !hal.DevPtr {
        const i = @backingInt(n);
        if (c.lens[i] < bytes) {
            try B.syncStream(c.stream);
            if (c.bufs[i] != 0) B.free(c.bufs[i]);
            c.bufs[i] = 0;
            c.lens[i] = 0;
            c.bufs[i] = try B.alloc(bytes);
            c.lens[i] = bytes;
        }
        return c.bufs[i];
    }

    fn up(c: *Card, n: Name, x: []const u8) !hal.DevPtr {
        const p = try c.buf(n, x.len);
        try B.upload(p, x, c.stream);
        return p;
    }

    fn deinit(c: *Card) void {
        for (c.bufs) |p| if (p != 0) B.free(p);
        B.destroyStream(c.stream);
    }
};

const Kernels = struct { gemm: hal.Func, rowdot: hal.Func, enc: [rates.len]hal.Func };

/// C += A B on the card, C [m x n], k terms; flags: 1 A stored transposed, 2 B stored transposed, 8 C starts at zero.
fn gemm(k_: Kernels, c: *Card, a: hal.DevPtr, b: hal.DevPtr, out: hal.DevPtr, m: usize, n: usize, k: usize, lda: usize, ldb: usize, ldc: usize, flags: u32) !void {
    var pa = a;
    var pb = b;
    var pc = out;
    var um: u32 = @intCast(m);
    var un: u32 = @intCast(n);
    var uk: u32 = @intCast(k);
    var la_: u32 = @intCast(lda);
    var lb: u32 = @intCast(ldb);
    var lc: u32 = @intCast(ldc);
    var alpha: f32 = 1;
    var fl = flags;
    var p = [_]?*anyopaque{ &pa, &pb, &pc, &um, &un, &uk, &la_, &lb, &lc, &alpha, &fl };
    try B.launch(k_.gemm, .{ @intCast((n + 63) / 64), @intCast((m + 63) / 64), 1 }, .{ 256, 1, 1 }, 0, c.stream, &p);
}

/// sum((M G) .* M), M [rows x d] resident at pm, G symmetric at pg.
fn trace(k_: Kernels, c: *Card, pm: hal.DevPtr, pg: hal.DevPtr, rows: usize, d: usize, dots: []f64) !f64 {
    const py = try c.buf(.prod, rows * d * 4);
    const pd = try c.buf(.dot, rows * 8);
    try gemm(k_, c, pm, pg, py, rows, d, d, d, d, d, 8);
    var a = py;
    var b = pm;
    var o = pd;
    var ur: u32 = @intCast(rows);
    var ud: u32 = @intCast(d);
    var p = [_]?*anyopaque{ &a, &b, &o, &ur, &ud };
    try B.launch(k_.rowdot, .{ @intCast((rows + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, c.stream, &p);
    try B.download(std.mem.sliceAsBytes(dots[0..rows]), pd, c.stream);
    try B.syncStream(c.stream);
    var s: f64 = 0;
    for (dots[0..rows]) |v| s += v;
    return s;
}

const Ctx = struct {
    kern: Kernels,
    li: usize,
    meas: Meas,
    rows: []const Rows,
    calx: []const f16, // tokens x H
    xt: []const f32, // the measurements' sampled tokens [H x ns]: down's prior
    avg_gu: []const f32,
    w: [2][]align(1) const u16, // BF16 of the layer
    r: rot.Rot,
    err: []f64, // [E * 2 * rates]
    fds: [rates.len]std.Io.File,
    io: std.Io,
    base: [rates.len]u64, // the layer's place in each file
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(u16) = .init(0),
    plain: std.atomic.Value(usize) = .init(0), // halves rounded without feedback: Hessian not positive definite

    fn work(c: *Ctx) void {
        var card: Card = .{ .stream = B.createStream() };
        defer card.deinit();
        while (c.failed.load(.acquire) == 0) {
            const at = c.next.fetchAdd(1, .monotonic);
            if (at >= E * 2) return;
            c.half(&card, at / 2, at % 2) catch |err| {
                std.debug.print("layer {d} expert {d} half {d}: {s}\n", .{ c.li, at / 2, at % 2, @errorName(err) });
                _ = c.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
                return;
            };
        }
    }

    fn half(c: *Ctx, card: *Card, e: usize, k: usize) !void {
        const g = std.heap.c_allocator;
        const rows: usize = if (k == 0) 2 * I else H;
        const d: usize = if (k == 0) H else I;
        const ng = d / G;
        const rw = &c.rows[e];
        const n = rw.n;

        const w = try g.alloc(f32, rows * d);
        defer g.free(w);
        for (w, c.w[k][e * rows * d ..][0 .. rows * d]) |*o, v| o.* = bf16(v);
        const x = try g.alloc(f32, n * H);
        defer g.free(x);
        if (rw.held.items.len == n and rw.cal.items.len == 0) {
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

        // the Gram of the rows the error is measured on, in the rotated basis
        const xin = if (k == 0) x else blk: {
            // silu(gate) * up of the original gate_up on the unrotated rows
            const y = try g.alloc(f32, n * 2 * I);
            defer g.free(y);
            const px = try card.up(.x, std.mem.sliceAsBytes(x));
            const pg = try card.up(.gu, std.mem.sliceAsBytes(gu));
            const py = try card.buf(.y, n * 2 * I * 4);
            try gemm(c.kern, card, px, pg, py, n, 2 * I, H, H, H, 2 * I, 2 | 8);
            try B.download(std.mem.sliceAsBytes(y), py, card.stream);
            try B.syncStream(card.stream);
            const a = try g.alloc(f32, n * I);
            for (0..n) |t| for (a[t * I ..][0..I], 0..) |*o, i| {
                o.* = silu(y[t * 2 * I + i]) * y[t * 2 * I + I + i];
            };
            break :blk a;
        };
        defer if (k == 1) g.free(xin);
        rot.rotateRows(if (k == 0) c.r.gu else c.r.dn, xin);
        const px = try card.up(.x, std.mem.sliceAsBytes(xin));
        const pgram = try card.buf(.gram, d * d * 4);
        try gemm(c.kern, card, px, px, pgram, d, d, n, d, d, d, 1 | 8);

        // the rounding Hessian, as gptq_layer.quantLayerH builds it
        const count: usize = @intCast(c.meas.counts[e]);
        const h = try g.alloc(f32, d * d);
        defer g.free(h);
        Meas.unpack(c.meas.gram(e, k), d, h);
        const down_avg = if (k == 1) try downAvg(g, gu, c.xt, c.r.dn) else &.{};
        defer g.free(down_avg);
        const avg: []const f32 = if (k == 0) c.avg_gu else down_avg;
        const inv = 1 / @max(@as(f32, @floatFromInt(count)) + prior, 1);
        for (0..d) |i| for (h[i * d ..][0 .. i + 1], avg[i * d ..][0 .. i + 1]) |*v, av| {
            v.* = (v.* + prior * av) * inv;
        };
        rot.rotateRows(if (k == 0) c.r.gu else c.r.dn, w);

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
        if (!done) { // as the big runs: no feedback, weighted by diag(H)
            var mean: f64 = 0;
            for (0..d) |i| mean += h[i * d + i];
            mean /= @floatFromInt(d);
            const iv: f32 = if (mean > 0) @floatCast(1 / mean) else 1;
            for (vjj2, 0..) |*m, i| m.* = @max(h[i * d + i] * iv, 1e-3);
        }

        const pw = try card.up(.w, std.mem.sliceAsBytes(w));
        const pc: hal.DevPtr = if (done) try card.up(.c, std.mem.sliceAsBytes(cm)) else 0;
        const pv = try card.up(.v, std.mem.sliceAsBytes(vjj2));
        const pt = try card.buf(.t, rows * G * 4);
        const pe = try card.buf(.e, rows * d * 4);
        const pk = try card.buf(.codes, rows * d);
        const ps = try card.buf(.scales, rows * ng * 2);
        const block = try g.alloc(f32, rows * G);
        defer g.free(block);
        const codes = try g.alloc(u8, rows * d);
        defer g.free(codes);
        const scales = try g.alloc(u16, rows * ng);
        defer g.free(scales);
        const dots = try g.alloc(f64, rows);
        defer g.free(dots);
        const energy = try trace(c.kern, card, pw, pgram, rows, d, dots);

        for (rates, 0..) |rate, ri| {
            for (0..ng) |gi| {
                const b0 = gi * G;
                for (0..rows) |r| @memcpy(block[r * G ..][0..G], w[r * d + b0 ..][0..G]);
                try B.upload(pt, std.mem.sliceAsBytes(block), card.stream);
                if (done and b0 > 0) try gemm(c.kern, card, pe, pc + b0 * 4, pt, rows, G, b0, d, d, G, 0);
                var a0 = pt;
                var a1 = pw + b0 * 4;
                var a2: hal.DevPtr = if (done) pc + (b0 * d + b0) * 4 else 0;
                var a3 = pv + b0 * 4;
                var a4 = pe + b0 * 4;
                var a5 = pk + b0;
                var a6 = ps + gi * 2;
                var ud: u32 = @intCast(d);
                var ung: u32 = @intCast(ng);
                var ut: u32 = tries;
                var p = [_]?*anyopaque{ &a0, &a1, &a2, &a3, &a4, &a5, &a6, &ud, &ung, &ut };
                try B.launch(c.kern.enc[ri], .{ @intCast(rows), 1, 1 }, .{ 256, 1, 1 }, 0, card.stream, &p);
                try B.syncStream(card.stream); // (block and pt are written again)
            }
            try B.download(codes, pk, card.stream);
            try B.download(std.mem.sliceAsBytes(scales), ps, card.stream);
            const er = try trace(c.kern, card, pe, pgram, rows, d, dots);
            c.err[((e * 2) + k) * rates.len + ri] = er / energy;

            const tb = rate.tileBytes();
            const tiles = try g.alloc(u8, tileLen(rate, rows, d));
            defer g.free(tiles);
            const sb = try g.alloc(u16, scaleLen(rows, d) / 2);
            defer g.free(sb);
            for (0..rows) |r| for (0..ng) |gi| {
                const ti = (r / 8) * ng + gi;
                tcqlo.zinc_tcqlo_pack_row(rate, codes[r * d + gi * G ..].ptr, r % 8, tiles.ptr + ti * tb);
                sb[ti * 8 + r % 8] = scales[r * ng + gi];
            };
            const gt = tileLen(rate, 2 * I, H);
            const gs = scaleLen(2 * I, H);
            const dt = tileLen(rate, H, I);
            const before: u64 = if (k == 0) 0 else E * (gt + gs);
            const tat = c.base[ri] + before + e * (if (k == 0) gt else dt);
            const sat = c.base[ri] + before + E * (if (k == 0) gt else dt) + e * scaleLen(rows, d);
            try c.fds[ri].writePositionalAll(c.io, tiles, tat);
            try c.fds[ri].writePositionalAll(c.io, std.mem.sliceAsBytes(sb), sat);
        }
    }
};

/// down's prior Gram: silu(gate) * up of the sample through the expert's gate_up, rotated (gptq_layer.downAvg).
fn downAvg(g: std.mem.Allocator, gu: []const f32, xt: []const f32, signs: []const f32) ![]f32 {
    const n = xt.len / H;
    const y = try g.alloc(f32, 2 * I * n);
    defer g.free(y);
    @memset(y, 0);
    la.gemm(2 * I, n, H, 1, gu.ptr, H, xt.ptr, n, y.ptr, n);
    const a = try g.alloc(f32, n * I);
    defer g.free(a);
    for (0..n) |t| for (a[t * I ..][0..I], 0..) |*v, i| {
        v.* = silu(y[i * n + t]) * y[(I + i) * n + t];
    };
    rot.rotateRows(signs, a);
    const h = try g.alloc(f32, I * I);
    gptq.gram(a, n, I, y[0 .. I * n], h);
    const inv = 1 / @as(f32, @floatFromInt(n));
    for (h) |*v| v.* *= inv;
    return h;
}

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
    if (argv.len != 12) return error.Usage;
    const tensors = try map(argv[1]);
    const held_prefix = argv[2];
    const calib_prefix = argv[3];
    const meas_dir = argv[4];
    const key = argv[5];
    const csv_dir = argv[6];
    const file_dir = argv[7];
    const lo = try std.fmt.parseInt(usize, argv[9], 10);
    const hi = try std.fmt.parseInt(usize, argv[10], 10);
    const n_threads = try std.fmt.parseInt(usize, argv[11], 10);
    if (!B.init(0)) return error.NoCudaDevice;
    const mod = try B.loadPtx(@embedFile("../gpu/tcqlo_q.ptx"));
    var kern: Kernels = .{ .gemm = try B.getFunc(mod, "gq_gemm"), .rowdot = try B.getFunc(mod, "gq_rowdot"), .enc = undefined };
    for (&kern.enc, kernel_name) |*f, name| f.* = try B.getFunc(mod, name);
    const cwd = std.Io.Dir.cwd();
    var b: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    try cwd.createDirPath(io, try std.fmt.bufPrint(&b, "{s}/layers", .{csv_dir}));
    try cwd.createDirPath(io, file_dir);

    var head: xl.Header = undefined;
    {
        const f = try cwd.openFile(io, argv[8], .{});
        defer f.close(io);
        if (try f.readPositionalAll(io, std.mem.asBytes(&head), 0) != @sizeOf(xl.Header)) return error.BadFile;
        if (!std.mem.eql(u8, &head.magic, "Q4ZB") or head.layers != L or head.experts != E or head.hidden != H or head.inter != I or head.rot != 1) return error.BadFile;
    }
    var fds: [rates.len]std.Io.File = undefined;
    for (&fds, 0..) |*f, ri| {
        f.* = try cwd.createFile(io, try std.fmt.bufPrint(&b, "{s}/tcqlo-{s}.q4zb", .{ file_dir, rate_name[ri] }), .{ .truncate = false });
        var h: xl.Header = .{ .version = 2, .fingerprint = head.fingerprint, .layers = L, .experts = E, .hidden = H, .inter = I, .rot = 1, .rot_seed = head.rot_seed };
        for (0..L) |li| h.kinds[li] = .{ rate_code[ri], rate_code[ri] };
        try f.writePositionalAll(io, std.mem.asBytes(&h), 0);
    }

    const avg_gu = try gpa.alloc(f32, H * H);
    const err = try gpa.alloc(f64, E * 2 * rates.len);

    var lines = std.mem.tokenizeScalar(u8, tensors, '\n');
    for (0..lo) |_| _ = lines.next();
    for (lo..hi) |li| {
        var sp = std.mem.tokenizeScalar(u8, lines.next().?, ' ');
        const part = try std.fmt.allocPrint(gpa, "{s}/layers/t-{d:0>2}.csv", .{ csv_dir, li });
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
        const hmap = try map(try std.fmt.bufPrint(&b2, "{s}/h-{s}-{d}.bin", .{ meas_dir, key, li }));
        const meas = try Meas.parse(hmap);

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
        if (tokens * (H * 2 + K) + 8 != calib.len or tokens != meas.tokens) return error.CalibNotTheMeasurements;
        const calx: []const f16 = @alignCast(std.mem.bytesAsSlice(f16, calib[0 .. tokens * H * 2]));
        const cale = calib[tokens * H * 2 ..][0 .. tokens * K];
        var ncal: [E]usize = @splat(0);
        for (cale) |e| ncal[e] += 1;
        for (rows, 0..) |*r, e| {
            if (ncal[e] != meas.counts[e]) return error.CalibNotTheMeasurements;
            const nh = r.held.items.len;
            if (nh >= min_held or (nh > 0 and nh >= ncal[e])) {
                r.n = nh;
                continue;
            }
            r.held.clearRetainingCapacity();
            if (ncal[e] > 0) {
                for (0..tokens) |t| {
                    for (cale[t * K ..][0..K]) |q| if (q == e) try r.cal.append(gpa, @intCast(t));
                }
            } else {
                var prng = std.Random.DefaultPrng.init(li * E + e);
                for (0..n_layer_sample) |_| try r.cal.append(gpa, @intCast(prng.random().uintLessThan(usize, tokens)));
            }
            r.n = r.cal.items.len;
        }

        Meas.unpack(meas.iall, H, avg_gu);
        const inv: f32 = 1 / @as(f32, @floatFromInt(@max(1, meas.tokens)));
        for (avg_gu) |*v| v.* *= inv;
        const ns = meas.sample.len / H;
        const xt = try gpa.alloc(f32, H * ns);
        defer gpa.free(xt);
        for (0..ns) |t| for (0..H) |i| {
            xt[i * ns + t] = meas.sample[t * H + i];
        };
        const r = try rot.Rot.init(gpa, head.rot_seed, li, H, I);
        defer r.deinit(gpa);
        @memset(err, std.math.nan(f64));
        var ctx: Ctx = .{ .kern = kern, .li = li, .meas = meas, .rows = rows, .calx = calx, .xt = xt, .avg_gu = avg_gu, .w = w, .r = r, .err = err, .fds = fds, .io = io, .base = undefined };
        for (rates, 0..) |rate, ri| ctx.base[ri] = 4096 + li * layerLen(rate);
        const pool = try gpa.alloc(std.Thread, n_threads);
        defer gpa.free(pool);
        for (pool) |*t| t.* = try std.Thread.spawn(.{}, Ctx.work, .{&ctx});
        for (pool) |t| t.join();
        if (ctx.failed.load(.acquire) != 0) return @errorFromInt(ctx.failed.load(.acquire));
        for (fds) |f| try f.sync(io);

        var csv: std.ArrayList(u8) = .empty;
        defer csv.deinit(gpa);
        var bad: usize = 0;
        for (0..E) |e| for ([_][]const u8{ "gate_up", "down" }, 0..) |half, k| for (0..rates.len) |ri| {
            const v = err[((e * 2) + k) * rates.len + ri];
            if (!std.math.isFinite(v)) bad += 1;
            try csv.print(gpa, "{d},{d},{s},{s},{e:.8}\n", .{ li, e, half, rate_name[ri], v });
        };
        const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{part});
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = csv.items });
        try cwd.rename(tmp, cwd, part, io);
        try assemble(gpa, io, csv_dir, lo, hi);
        for (wmaps) |m| unmap(m);
        unmap(held);
        unmap(calib);
        unmap(hmap);
        const secs = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0.nanoseconds)) / 1e9;
        std.debug.print("layer {d}: {d:.1}s; not positive definite {d}; errors that are no number {d}\n", .{ li, secs, ctx.plain.load(.monotonic), bad });
    }
    try assemble(gpa, io, csv_dir, lo, hi);
}

/// One CSV a rate from the finished layers, in the columns of the other tables.
fn assemble(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, lo: usize, hi: usize) !void {
    const cwd = std.Io.Dir.cwd();
    var out: [rates.len]std.ArrayList(u8) = @splat(.empty);
    defer for (&out) |*o| o.deinit(gpa);
    for (&out) |*o| try o.appendSlice(gpa, "layer,expert,half,bits,error\n");
    var b: [4096]u8 = undefined;
    for (lo..hi) |li| {
        const part = cwd.readFileAlloc(io, try std.fmt.bufPrint(&b, "{s}/layers/t-{d:0>2}.csv", .{ dir, li }), gpa, .limited(1 << 26)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(part);
        var rows = std.mem.tokenizeScalar(u8, part, '\n');
        var at: usize = 0;
        while (rows.next()) |row| : (at += 1) try out[at % rates.len].print(gpa, "{s}\n", .{row});
    }
    for (0..rates.len) |ri| {
        const path = try std.fmt.bufPrint(&b, "{s}/bits-{s}t-l{d}-{d}.csv", .{ dir, rate_name[ri], lo, hi });
        const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
        defer gpa.free(tmp);
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = out[ri].items });
        try cwd.rename(tmp, cwd, path, io);
    }
}
