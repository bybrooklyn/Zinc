//! GPTQ experts: a teacher-forced layer-major walk collects each expert's inputs, then
//! every expert of the layer is quantized with its own Hessians (gate_up from the MoE
//! input, down from silu(gate) * up of the original weights), one expert per pool task.
//! H = (X^T X + prior * layer average) / (n + prior), damped by damp * mean(diag).
const std = @import("std");
const shutdown = @import("../../../operating_systems/shutdown.zig");
pub const Model = @import("../../../engine/models/qwen4/model.zig").Model;
const State = @import("../../../engine/models/qwen4/state.zig").State;
pub const Pool = @import("../../../engine/hardware/cpu/pool.zig").Pool;
pub const Mat = @import("../../../engine/hardware/cpu/mat.zig").Mat;
pub const qmat = @import("../formats/qmat.zig");
pub const Format = qmat.Format;
pub const gptq = @import("gptq.zig");
const gq = @import("gptq_gpu.zig");
const wc = @import("gptq_cache.zig");
const gs = @import("gptq_store.zig");
pub const bpx = @import("../../../engine/experts/loading/bpx.zig");
pub const rot = @import("../../../engine/experts/loading/rot.zig");
pub const refine = @import("refine.zig");
pub const xfile = @import("../../../engine/experts/loading/file/xfile.zig");
const Walk = @import("../../../engine/prompt_processing/walk.zig").Walk;
pub const Stats = @import("../../../engine/experts/loading/file/xwrite.zig").Stats;

pub const trellis_ok = gptq.trellis_ok;

pub const Options = struct {
    damp: f32 = 0.01,
    /// More damping for experts with few tokens: damp * (1 + damp_tokens / n) (0: the same for all).
    damp_tokens: f32 = 0,
    /// Pseudo-tokens of the layer-average Hessian mixed into each expert's.
    prior: f32 = 64,
    /// Experts with fewer tokens get imatrix RTN (diag(H) importance).
    min_tokens: usize = 8,
    window: usize = 2048,
    chunk: usize = 1024,
    /// Drop each layer's source pages when done (mmapped checkpoints only).
    release: bool = false,
    /// Bitplane only: rotate every expert's inputs (rot.zig). Weights become W R^T and the
    /// collected inputs R x, so the Hessians are R H R^T.
    rot_seed: ?u64 = null,
    /// Passes of rounding refinement after GPTQ (refine.zig); 0: off.
    refine: u8 = 0,
    /// Then refit each row's scales jointly with the codes fixed (stune.zig).
    scale_tune: bool = false,
    /// down from the quantized gate_up's activations with original targets (gptaq.zig).
    gptaq: bool = false,
    /// AWQ input scaling of down, folded into the up rows (awq.zig).
    awq: bool = false,
    /// Rounding: GPTQ or AutoRound (xtune.zig), its iterations and tokens a step.
    round: @import("xtune.zig").Round = .gptq,
    iters: u16 = 200,
    batch: u16 = 256,
    /// Keep at most this many tokens an expert (spread evenly over its own; 0: all). With a calibration
    /// text several times longer, rare experts get more samples while common ones stay
    /// capped: expert-balanced calibration at the cost of a longer walk.
    cap: usize = 0,
    /// Also measure every format's held-out error per layer (xerr.zig) into this table,
    /// over this many experts a layer.
    errors: ?*@import("../measuring/xerr.zig").Table = null,
    err_samples: usize = 32,
    /// Write the experts (off: only the error table).
    write: bool = true,
    /// Quantize only layers [first, last): one chunk of a longer build, resumed into the
    /// same file. The walk still runs the layers before them (they feed the later ones).
    /// The header is not written: the caller writes it once its record lists every layer.
    layers: ?[2]usize = null,
    /// The GPU-resident trunk for the walk (walk_dev.zig), or null: the CPU.
    dev: ?*@import("../../../engine/text_generation/one_step/devstep.zig").Dev = null,
    /// Streamed Hessians (no per-expert activations held) and a resumable layer
    /// checkpoint under this directory (null: none). See fill.
    stream_dir: ?[]const u8 = null,
    /// Streamed runs: keep the walk's captured rows here and skip the walk when they are
    /// all there (gptq_cache.zig).
    walk_cache: ?[]const u8 = null,
    /// Streamed runs: each layer's Grams are kept here and read back in later runs (gptq_store.zig).
    measurements: ?[]const u8 = null,
    /// Only record (measurements or walk_cache): nothing is quantized.
    record_only: bool = false,
    /// Test (streamed, q8s for all): every expert on the 4-bit trellis, stored as q8s codes (1),
    /// and from the same Hessians a second file on the 3-bit one (2). The second goes to the
    /// sink from offset fileBytes on, each layer before the first file's. 0: off.
    trellis: u8 = 0,

    pub fn dampFor(o: Options, n: usize) f32 {
        return o.damp * (1 + o.damp_tokens / @as(f32, @floatFromInt(@max(n, 1))));
    }
};

pub const Mode = enum { gptq, rtn };

// (streamed Hessians are below, appended before quantLayer)

/// A tcq3r run: streamed like --trellis, rounded by its encoder, down's prior through the expert's own gate_up.
pub fn isTcq3r(target: Target) bool {
    return target == .bpx and target.bpx.plan.has(.tcq3r, target.bpx.layers);
}

/// Where the experts go: the bitplane file or a qmat experts file.
pub const Target = union(enum) {
    bpx: bpx.Layout,
    xfile: xfile.Layout,

    pub fn formats(t: Target, li: usize) [2]Format {
        return switch (t) {
            .bpx => |l| .{ l.guKind(li, 0).format(), l.dnKind(li, 0).format() },
            .xfile => |l| .{ l.gate_up, l.down },
        };
    }
    fn layerBytes(t: Target, li: usize) usize {
        return switch (t) {
            .bpx => |l| l.layerBytes(li),
            .xfile => |l| l.gateUpBytes() + l.downBytes(),
        };
    }
    fn fileBytes(t: Target) usize {
        return switch (t) {
            inline else => |l| l.fileBytes(),
        };
    }
    fn maxLayerBytes(t: Target) usize {
        return switch (t) {
            .bpx => |l| l.maxLayerBytes(),
            .xfile => |l| l.gateUpBytes() + l.downBytes(),
        };
    }
    pub fn layerOffset(t: Target, li: usize) usize {
        return switch (t) {
            inline else => |l| l.layerOffset(li),
        };
    }
};

pub const Totals = struct {
    gate_up: Stats = .{},
    down: Stats = .{},
    /// The 3-bit file's (Options.trellis).
    gate_up3: Stats = .{},
    down3: Stats = .{},
    rtn: usize = 0,
    /// Nanoseconds in the walk and in quantizing (fill only).
    walk_ns: u64 = 0,
    quant_ns: u64 = 0,
};
const now = @import("../../../engine/hardware/gpu.zig").Gpu.now;
const collecting = @import("gptq_layer/collecting.zig");
const fitting = @import("gptq_layer/fitting.zig");
const packing = @import("gptq_layer/packing.zig");
const resuming = @import("gptq_layer/resuming.zig");
pub const Collector = collecting.Collector;
pub const avgGram = collecting.avgGram;
pub const avgRows = collecting.avgRows;
pub const buildH = collecting.buildH;
pub const quantWH = fitting.quantWH;
pub const quantWHOn = fitting.quantWHOn;
pub const downAvg = collecting.downAvg;
const down_sample = collecting.down_sample;
pub const quantW = fitting.quantW;
pub const packBpx = packing.packBpx;
pub const putBpx = packing.putBpx;
pub const bpxAt = packing.bpxAt;
pub const packRows = packing.packRows;
pub const StreamH = collecting.StreamH;
pub const quantLayerH = fitting.quantLayerH;
pub const quantLayer = fitting.quantLayer;
pub const rotateInputs = fitting.rotateInputs;
pub const header_max = packing.header_max;
pub const tableFits = packing.tableFits;
pub const header = packing.header;
pub const putHeader = packing.putHeader;
pub const ckptSeedForTest = resuming.ckptSeedForTest;
pub const ckptSeed = resuming.ckptSeed;
const layerCkpt = resuming.layerCkpt;
const putCkpt = resuming.putCkpt;

/// Whether experts go through xtune.expert, which takes down's inputs unrotated.
pub fn whole(o: Options) bool {
    return o.awq or o.round != .gptq;
}

/// Walk ids through the model (teacher-forced) and write every layer's GPTQ experts to
/// sink (`put(offset, bytes)`), then the header: only a run without `layers`, which writes
/// the whole file. st must run bf16 experts.
/// With `stream_dir` (GPTQ, no gptaq/whole/tcq3/errors, no `layers`): Hessians stream in
/// 256-row flushes and the walk streams spill to disk past 65536 tokens, so peak RAM does
/// not grow with the token count; each finished layer is checkpointed under stream_dir
/// and a rerun resumes after the last one. A `layers` chunk runs the in-memory walk, but
/// with `trellis` the streamed one, without checkpoints (the caller keeps the finished layers).
pub fn fill(gpa: std.mem.Allocator, pool: ?*Pool, m: *const Model, st: *State, ids: []const u32, o: Options, target: Target, sink: anytype, log: ?*std.Io.Writer) !Totals {
    if (!tableFits(target)) return error.KindTableTooLarge;
    const r3 = isTcq3r(target);
    const streamed = o.stream_dir != null and (o.layers == null or o.trellis > 0 or r3 or o.record_only) and o.write and o.errors == null and !whole(o) and !o.gptaq;
    if (streamed and target == .bpx and target.bpx.plan.trellis(m.cfg.numLayers(), m.cfg.num_experts)) return error.TcqNeedsCollector;
    if (o.trellis > 0) {
        if (o.trellis > 2 or !streamed or !gptq.trellis_ok or o.refine > 0 or o.scale_tune or target != .bpx) return error.BadTrellisRun;
        for (0..m.layers.len) |li| for (0..m.cfg.num_experts) |e| {
            if (target.bpx.guKind(li, e) != .q8s or target.bpx.dnKind(li, e) != .q8s) return error.BadTrellisRun;
        };
    }
    if (r3) { // both matrices of every expert, and only through the streamed path
        if (!streamed or !gptq.trellis_ok or o.refine > 0 or o.scale_tune) return error.BadTcq3rRun;
        for (0..m.layers.len) |li| for (0..m.cfg.num_experts) |e| {
            if (target.bpx.guKind(li, e) != .tcq3r or target.bpx.dnKind(li, e) != .tcq3r) return error.BadTcq3rRun;
        };
    }
    if (streamed) return fillStreamed(gpa, pool, m, st, ids, o, target, sink, log);
    var walk = try Walk.init(gpa, m, st, ids, o.window, o.chunk);
    defer walk.deinit();
    walk.dev = o.dev;
    var col = try Collector.init(gpa, m, &walk.base);
    defer col.deinit();
    const buf = try gpa.alloc(u8, target.maxLayerBytes());
    defer gpa.free(buf);
    var tot: Totals = .{};
    const saved = st.collect;
    defer st.collect = saved;
    const lo = if (o.layers) |r| r[0] else 0;
    const hi = if (o.layers) |r| r[1] else m.layers.len;
    if (lo > hi or hi > m.layers.len) return error.BadLayerRange;
    // nothing of this chunk is left: no walk, and no header (the caller writes it)
    for (0..if (lo == hi) 0 else hi) |li| {
        try shutdown.check();
        const mine = li >= lo;
        if (mine) st.collect = col.hook();
        const t0 = now();
        try walk.layer(li);
        const t1 = now();
        if (!mine) continue;
        tot.walk_ns += t1 - t0;
        defer tot.quant_ns += now() - t1;
        st.collect = null;
        if (col.failed) return error.OutOfMemory;
        // routed counts BEFORE capTo truncates them (the error table's
        // per-expert counts are traffic, not the capped sample size)
        var pre_counts: ?[]usize = null;
        defer if (pre_counts) |v| gpa.free(v);
        if (o.errors != null and o.cap > 0) {
            pre_counts = try gpa.alloc(usize, col.xs.len);
            for (pre_counts.?, 0..) |*n, e| n.* = col.count(e);
        }
        if (o.cap > 0) col.capTo(o.cap);
        if (o.rot_seed) |s| try rotateInputs(gpa, pool, &col, s, li, !whole(o));
        if (o.errors) |t| {
            try @import("../measuring/xerr.zig").layer(gpa, pool, m, li, &col, o, o.err_samples, &t.rows[li], t);
            if (pre_counts) |pc| if (t.per_expert) |pe| for (0..m.cfg.num_experts) |e| {
                pe[li * m.cfg.num_experts + e].count = pc[e];
            };
        }
        const lb = buf[0..target.layerBytes(li)];
        const lt = if (o.write) try quantLayer(gpa, pool, m, li, &col, o, target, lb) else Totals{};
        col.clear();
        if (o.write) try sink.put(target.layerOffset(li), lb);
        tot.gate_up.add(lt.gate_up);
        tot.down.add(lt.down);
        tot.rtn += lt.rtn;
        if (o.release) {
            m.layers[li].moe.gate_up.dontNeed();
            m.layers[li].moe.down.dontNeed();
        }
        if (log) |w| {
            if (o.errors) |t| try logErrs(w, li, &t.rows[li]);
            if (o.write) try w.print("layer {d}/{d}: relative output error on the calibration tokens: gate_up {e:.6}, down {e:.6}\n", .{ li + 1, m.layers.len, lt.gate_up.rel(), lt.down.rel() });
            if (lt.rtn > 0) try w.print("  {d} experts under {d} tokens: imatrix rounding\n", .{ lt.rtn, o.min_tokens });
            try w.flush();
        }
    }
    if (o.write and o.layers == null) try putHeader(sink, o, target, xfile.fingerprint(m), gpa);
    return tot;
}

fn fillStreamed(gpa: std.mem.Allocator, pool: ?*Pool, m: *const Model, st: *State, ids: []const u32, o: Options, target: Target, sink: anytype, log: ?*std.Io.Writer) !Totals {
    const lo, const hi = o.layers orelse .{ 0, m.layers.len };
    if (lo > hi or hi > m.layers.len) return error.BadLayerRange;
    if (o.layers != null and lo == hi) return .{};
    const io = st.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, o.stream_dir.?);
    var cache: ?wc.Cache = if (o.walk_cache) |dir| try wc.Cache.init(gpa, io, dir, m, ids, &.{ o.window, o.chunk, @intFromBool(o.dev != null) }) else null;
    defer if (cache) |*c| c.deinit();
    const cached = if (cache) |*c| c.has(m.layers.len) else false;
    var store: ?gs.Store = if (o.measurements) |dir| try .init(gpa, io, dir, m, ids, &.{ o.window, o.chunk, @intFromBool(o.dev != null), o.cap, o.rot_seed orelse 0 }) else null;
    // A run without the card only reads them: take those a walk on the card recorded. (The key names the walk's device.)
    if (store != null and o.dev == null and !o.record_only and lo < hi and !store.?.has(lo)) {
        const card: gs.Store = try .init(gpa, io, o.measurements.?, m, ids, &.{ o.window, o.chunk, 1, o.cap, o.rot_seed orelse 0 });
        if (card.has(lo)) store = card;
    }
    var stored = store != null;
    for (lo..hi) |l| stored = stored and store.?.has(l);
    if (stored and o.record_only) return .{};
    if (store) |*s| if (o.record_only) try s.saveIds(ids);
    if (store != null and !stored and !o.record_only) return error.MeasurementsMissing; // another text, model or setting: never a silent second walk
    // spill under the stream dir (with the checkpoints), never TMPDIR/RAM-disk
    var walk: ?Walk = if (cached or stored) null else try Walk.initCap(gpa, m, st, ids, o.window, o.chunk, 65536, o.stream_dir.?);
    defer if (walk) |*w| w.deinit();
    if (walk) |*w| w.dev = o.dev;
    if (cached) if (log) |w| {
        try w.writeAll("zn quant: every layer's inputs are in the walk cache: no walk\n");
        try w.flush();
    };
    var sh = try StreamH.init(gpa, m, o.cap);
    defer sh.deinit();
    sh.pool = pool;
    const gpu = if (st.gpu != null) gq.Dev.init(gpa) else null;
    defer if (gpu) |g| g.deinit();
    sh.gpu = gpu;
    // the walk's routed experts on the card too, when a layer of them fits
    const xb = m.layers[0].moe.gate_up.data.len + m.layers[0].moe.down.data.len;
    var fwd: ?gq.Experts = if (walk != null and gpu != null) gq.Experts.init(gpa, gpu.?, xb) else null;
    defer if (fwd) |*x| x.deinit();
    st.xfwd = if (fwd) |*x| x else null;
    defer st.xfwd = null;
    if (walk != null) if (log) |w| {
        try w.print("zn quant: the walk's experts run on the {s}\n", .{if (fwd != null) "GPU" else "CPU"});
        try w.flush();
    };
    if (o.trellis > 0 or isTcq3r(target) or store != null) sh.sample_every = (ids.len + down_sample - 1) / down_sample;
    const files: usize = @max(o.trellis, 1);
    const buf = try gpa.alloc(u8, files * target.maxLayerBytes());
    defer gpa.free(buf);
    var tot: Totals = .{};
    const saved = st.collect;
    defer st.collect = saved;
    const seed = ckptSeed(m, ids, o, target);
    var li: usize = 0;
    // resume: walk checkpointed layers with collect off (their streams must advance),
    // applying their bytes to sink; the first missing layer starts fresh collection.
    while (li < m.layers.len) : (li += 1) {
        if (o.layers != null) {
            if (li == lo) break; // the caller has the layers before it
        } else {
            const lb = try layerCkpt(gpa, io, o.stream_dir.?, li, seed, files * target.layerBytes(li));
            if (lb == null) break;
            defer gpa.free(lb.?);
            try putLayer(sink, o, target, li, lb.?);
        }
        st.collect = null;
        if (walk) |*wk| {
            // a resumed layer is walked anyway: record it too
            if (cache) |*c| {
                c.inner = null;
                st.collect = c.hook();
            }
            try wk.layer(li);
            if (cache) |*c| try c.save(li);
        }
        if (log) |w| {
            try w.print("layer {d}/{d}: {s}\n", .{ li + 1, m.layers.len, if (o.layers == null) "resumed from checkpoint" else "walked only" });
            try w.flush();
        }
    }
    for (li..hi) |l| {
        try shutdown.check();
        sh.clear();
        var rr: ?rot.Rot = null;
        if (o.rot_seed) |s| {
            rr = try rot.Rot.init(gpa, s, l, sh.H, sh.I);
            sh.rot_gu = rr.?.gu;
            sh.rot_dn = rr.?.dn;
        } else {
            sh.rot_gu = null;
            sh.rot_dn = null;
        }
        defer if (rr) |r| r.deinit(gpa);
        const t0 = now();
        if (o.record_only and store == null) { // the held-out rows
            if (walk) |*wk| {
                cache.?.inner = null;
                st.collect = cache.?.hook();
                try wk.layer(l);
                st.collect = null;
                try cache.?.save(l);
            }
            continue;
        }
        const have = if (store) |*s| s.has(l) else false;
        if (have) {
            st.collect = null;
            if (walk) |*wk| try wk.layer(l);
            if (o.record_only) continue;
            try store.?.load(l, &sh);
        } else if (walk) |*wk| {
            st.collect = sh.hook();
            if (cache) |*c| {
                c.inner = st.collect;
                st.collect = c.hook();
            }
            var rows: ?gs.Rows = if (store) |*s| try .init(s, l, m, st.collect.?) else null;
            defer if (rows) |*r| r.deinit();
            if (rows) |*r| st.collect = r.hook();
            try wk.layer(l);
            st.collect = null;
            if (rows) |*r| try r.finish(l);
            if (cache) |*c| try c.save(l);
        } else try cache.?.replay(l, sh.hook());
        const t1 = now();
        tot.walk_ns += t1 - t0;
        defer tot.quant_ns += now() - t1;
        st.collect = null;
        if (sh.failed) return error.OutOfMemory;
        try sh.flushAll();
        if (store) |*s| {
            if (!have) try s.save(l, &sh);
            if (log) |w| {
                try w.print("layer {d}: measurements {s}, {d} tokens, {d:.1}s\n", .{ l + 1, if (have) "loaded" else "saved", sh.iall_n, @as(f64, @floatFromInt(now() - t0)) / 1e9 });
                try w.flush();
            }
        }
        if (o.record_only) continue;
        const lb = buf[0 .. files * target.layerBytes(l)];
        @memset(lb, 0);
        const lt = try quantLayerH(gpa, pool, m, l, &sh, ids.len, o, target, lb);
        try putLayer(sink, o, target, l, lb);
        if (o.layers == null) try putCkpt(io, o.stream_dir.?, l, seed, lb);
        tot.gate_up.add(lt.gate_up);
        tot.down.add(lt.down);
        tot.gate_up3.add(lt.gate_up3);
        tot.down3.add(lt.down3);
        tot.rtn += lt.rtn;
        if (o.release) {
            m.layers[l].moe.gate_up.dontNeed();
            m.layers[l].moe.down.dontNeed();
        }
        if (log) |w| {
            try w.print("layer {d}/{d}: relative output error on the calibration tokens: gate_up {e:.6}, down {e:.6}\n", .{ l + 1, m.layers.len, lt.gate_up.rel(), lt.down.rel() });
            if (o.trellis == 2) try w.print("  3-bit file: gate_up {e:.3}, down {e:.3}\n", .{ lt.gate_up3.rel(), lt.down3.rel() });
            if (lt.rtn > 0) try w.print("  {d} experts under {d} tokens: imatrix rounding\n", .{ lt.rtn, o.min_tokens });
            try w.flush();
        }
    }
    if (o.layers != null) return tot; // the caller writes the header
    if (o.trellis == 2) {
        var hbuf: [header_max]u8 = undefined;
        try sink.put(target.fileBytes(), header(o, target, xfile.fingerprint(m), &hbuf));
    }
    try putHeader(sink, o, target, xfile.fingerprint(m), gpa);
    return tot;
}

/// A finished layer's bytes (the 3-bit file's half first, so the last put ends the layer).
fn putLayer(sink: anytype, o: Options, target: Target, li: usize, lb: []const u8) !void {
    const n = target.layerBytes(li);
    if (o.trellis == 2) try sink.put(target.fileBytes() + target.layerOffset(li), lb[n..]);
    try sink.put(target.layerOffset(li), lb[0..n]);
}

fn logErrs(w: *std.Io.Writer, li: usize, r: *const @import("../measuring/xerr.zig").Row) !void {
    try w.print("layer {d} held-out GPTQ error ({d} tokens) gate_up", .{ li + 1, r.held_tokens });
    for (bpx.Kind.measured, r.gate_up) |k, e| try w.print(" {s} {e:.3}", .{ @tagName(k), e });
    try w.writeAll(", down");
    for (bpx.Kind.measured, r.down) |k, e| try w.print(" {s} {e:.3}", .{ @tagName(k), e });
    try w.writeAll("\n");
}
