//! DFlash2 block drafter (`gen --dflash DIR`): a small model that drafts a whole block of
//! tokens in one forward pass from the target's hidden states (DFlash, arXiv 2602.06036;
//! DFlash2 adds a grouped conv around each sublayer and a selector over the head's top-k).
//!
//! Ported from llama.cpp (MIT License, Copyright (c) 2023-2026 The ggml authors):
//! src/models/dflash.cpp (build_inject: the context K/V; build_layers: the block),
//! src/models/dflash2.cpp (build_dflash2_conv, build_dflash2_selector) and
//! common/speculative.cpp (common_speculative_impl_draft_dflash2: the block's tokens and the
//! greedy walk over the selector's lattice).
//!
//! The round: the target has consumed positions 0..p-1 and sampled the anchor (position p).
//! Each consumed position's taps (taps.zig: five target layers' inputs, concatenated) went
//! through fc and hidden_norm into every layer's K/V ring (`commit`, at accept). The block
//! [anchor, MASK x (B-1)] at positions p..p+B-1 runs causally over the ring and itself; row s
//! of the final hidden state gives the target lm_head's top-k candidates for position p+s and
//! the selector's gate; the walk picks one candidate a row, each scored given the one before.
//! The drafter's own weights, the K/V rings and the block run on the GPU (int8 weights, or
//! BF16 when the startup plan has room for them); the two codebooks and the walk stay on the
//! host. Without a GPU the same forward runs on the CPU in f32 (the reference the GPU path is
//! tested against).
const debug_env = @import("debug_env");
const std = @import("std");
const mat = @import("../../hardware/cpu/mat.zig");
pub const Mat = mat.Mat;
const Checkpoint = @import("../../models/qwen4/checkpoint.zig").Checkpoint;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const hal = @import("../../hardware/hal.zig");
const Taps = @import("taps.zig").Taps;
const spec = @import("../spec.zig");
const config = @import("dflash/config.zig");
const on_card = @import("dflash/on_card.zig");
const math_zig = @import("dflash/math.zig");
const tiny = @import("dflash/tiny.zig");
pub const Config = config.Config;
pub const parseConfig = config.parseConfig;
pub const max_top_k = config.max_top_k;
pub const max_block = config.max_block;
pub const max_window = config.max_window;
pub const Heads = math_zig.Heads;
pub const walk = math_zig.walk;
pub const rms = math_zig.rms;
pub const rope = math_zig.rope;
pub const conv = math_zig.conv;
pub const topK = math_zig.topK;
const DevSide = on_card.DevSide;
pub const tinyConfig = tiny.tinyConfig;
pub const tinyFile = tiny.tinyFile;
pub const Ptr = hal.DevPtr;

pub const Layer = struct {
    in_norm: []f32,
    post_norm: []f32,
    q_norm: []f32,
    k_norm: []f32,
    q: Mat,
    k: Mat,
    v: Mat,
    o: Mat,
    gate: Mat,
    up: Mat,
    down: Mat,
    conv_a: Mat, // attention_conv.kernel_projection: [dynDim][hidden]
    conv_f: Mat, // mlp_conv.kernel_projection
    base_a: []f32, // attention_conv.base_kernel: [2 sides][conv_k][hidden]
    base_f: []f32,
};

pub const Weights = struct {
    fc: Mat, // [hidden][targets * hidden]
    hidden_norm: []f32,
    norm: []f32,
    layers: []Layer,
    sel: Mat, // candidate_selector.hidden_projection: [rank][hidden]
    prev: Mat, // predecessor_codebook: [vocab][rank]
    next: Mat, // successor_codebook
};

pub fn loadWeights(a: std.mem.Allocator, ck: *const Checkpoint, c: Config) !Weights {
    const H = c.hidden;
    var buf: [128]u8 = undefined;
    const layers = try a.alloc(Layer, c.layers);
    for (layers, 0..) |*l, i| {
        const N = struct {
            fn f(b: []u8, li: usize, s: []const u8) []const u8 {
                return std.fmt.bufPrint(b, "layers.{d}.{s}", .{ li, s }) catch unreachable;
            }
        }.f;
        l.* = .{
            .in_norm = try ck.vecF32(a, N(&buf, i, "input_layernorm.weight"), &.{H}),
            .post_norm = try ck.vecF32(a, N(&buf, i, "post_attention_layernorm.weight"), &.{H}),
            .q_norm = try ck.vecF32(a, N(&buf, i, "self_attn.q_norm.weight"), &.{c.head_dim}),
            .k_norm = try ck.vecF32(a, N(&buf, i, "self_attn.k_norm.weight"), &.{c.head_dim}),
            .q = try ck.mat(N(&buf, i, "self_attn.q_proj.weight"), &.{ c.qDim(), H }),
            .k = try ck.mat(N(&buf, i, "self_attn.k_proj.weight"), &.{ c.kvDim(), H }),
            .v = try ck.mat(N(&buf, i, "self_attn.v_proj.weight"), &.{ c.kvDim(), H }),
            .o = try ck.mat(N(&buf, i, "self_attn.o_proj.weight"), &.{ H, c.qDim() }),
            .gate = try ck.mat(N(&buf, i, "mlp.gate_proj.weight"), &.{ c.inter, H }),
            .up = try ck.mat(N(&buf, i, "mlp.up_proj.weight"), &.{ c.inter, H }),
            .down = try ck.mat(N(&buf, i, "mlp.down_proj.weight"), &.{ H, c.inter }),
            .conv_a = try ck.mat(N(&buf, i, "attention_conv.kernel_projection.weight"), &.{ c.dynDim(), H }),
            .conv_f = try ck.mat(N(&buf, i, "mlp_conv.kernel_projection.weight"), &.{ c.dynDim(), H }),
            .base_a = try ck.vecF32(a, N(&buf, i, "attention_conv.base_kernel"), &.{ 2, c.conv_k, H }),
            .base_f = try ck.vecF32(a, N(&buf, i, "mlp_conv.base_kernel"), &.{ 2, c.conv_k, H }),
        };
    }
    return .{
        .fc = try ck.mat("fc.weight", &.{ H, c.targets.len * H }),
        .hidden_norm = try ck.vecF32(a, "hidden_norm.weight", &.{H}),
        .norm = try ck.vecF32(a, "norm.weight", &.{H}),
        .layers = layers,
        .sel = try ck.mat("candidate_selector.hidden_projection.weight", &.{ c.rank, H }),
        .prev = try ck.mat("candidate_selector.predecessor_codebook", &.{ c.vocab, c.rank }),
        .next = try ck.mat("candidate_selector.successor_codebook", &.{ c.vocab, c.rank }),
    };
}

pub const DFlash = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    ckpt: Checkpoint,
    cfg: Config,
    w: Weights,
    embed: Mat, // the target's
    lm_head: Mat,
    pool: ?*Pool = null,
    bf16: bool = false, // the GPU side's matrices in BF16, not int8 (the startup plan's choice)
    taps: Taps,
    slots: usize, // ring rows per layer: position q at q % slots
    dev: ?*DevSide = null,
    // the CPU forward (no GPU): rings [L][slots][kvd]
    kr: []f32 = &.{},
    vr: []f32 = &.{},
    heads: Heads,
    walk_scratch: []f32,
    // positions: seen holds the target's consumed tokens; the ring has positions lo..len-1
    seen: std.ArrayList(u32) = .empty,
    lo: usize = 0,
    ready: bool = false,
    // spent: proposals, their time, the commits' time
    drafts: u64 = 0,
    draft_ns: u64 = 0,
    commit_ns: u64 = 0,
    dump: ?*Dump = null,

    /// dir holds config.json and model.safetensors. embed and lm_head are the target's.
    pub fn load(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, embed: Mat, lm_head: Mat, target_layers: usize, bf16: bool) !*DFlash {
        const self = try gpa.create(DFlash);
        errdefer gpa.destroy(self);
        self.* = undefined;
        self.gpa = gpa;
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const cfg_path = try std.fs.path.join(a, &.{ dir, "config.json" });
        const json = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(1 << 20));
        self.cfg = try parseConfig(a, json);
        self.ckpt = Checkpoint.init(gpa);
        errdefer self.ckpt.deinit();
        try self.ckpt.addFile(io, try std.fs.path.join(a, &.{ dir, "model.safetensors" }));
        try self.setup(embed, lm_head, target_layers);
        self.bf16 = bf16;
        if (debug_env.dflashDump()) |d| {
            self.dump = try gpa.create(Dump);
            self.dump.?.* = .{ .io = io, .dir = d };
        }
        return self;
    }

    /// From a checkpoint already holding the drafter's tensors (tests).
    pub fn fromCheckpoint(gpa: std.mem.Allocator, cfg_json: []const u8, ck: Checkpoint, embed: Mat, lm_head: Mat, target_layers: usize) !*DFlash {
        const self = try gpa.create(DFlash);
        errdefer gpa.destroy(self);
        self.* = undefined;
        self.gpa = gpa;
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        self.cfg = try parseConfig(self.arena.allocator(), cfg_json);
        self.ckpt = ck;
        try self.setup(embed, lm_head, target_layers);
        return self;
    }

    fn setup(self: *DFlash, embed: Mat, lm_head: Mat, target_layers: usize) !void {
        const a = self.arena.allocator();
        const c = self.cfg;
        if (embed.cols != c.hidden or lm_head.cols != c.hidden or lm_head.rows != c.vocab or embed.rows < c.vocab or c.mask >= c.vocab) return error.DFlashTargetMismatch;
        // a tap is the input of the layer after a target layer: the last layer has none
        for (c.targets) |l| if (l + 1 >= target_layers) return error.DFlashTargetMismatch;
        self.w = try loadWeights(a, &self.ckpt, c);
        self.embed = embed;
        self.lm_head = lm_head;
        self.pool = null;
        self.bf16 = false;
        self.taps = Taps.init(self.gpa, c.targets, c.hidden);
        self.slots = c.window;
        self.dev = null;
        self.kr = &.{};
        self.vr = &.{};
        const B1 = c.block - 1;
        self.heads = .{ .cand = try a.alloc(u32, B1 * c.top_k), .unary = try a.alloc(f32, B1 * c.top_k), .gate = try a.alloc(f32, B1 * c.rank) };
        self.walk_scratch = try a.alloc(f32, 2 * c.rank);
        self.seen = .empty;
        self.lo = 0;
        self.ready = false;
        self.drafts = 0;
        self.draft_ns = 0;
        self.commit_ns = 0;
        self.dump = null;
    }

    pub fn deinit(self: *DFlash) void {
        if (self.dump) |d| {
            d.write() catch {};
            d.deinit(self.gpa);
            self.gpa.destroy(d);
        }
        self.taps.deinit(if (self.dev) |d| d.gpu else null);
        if (self.dev) |d| d.deinit(self);
        self.gpa.free(self.kr);
        self.gpa.free(self.vr);
        self.seen.deinit(self.gpa);
        self.ckpt.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// VRAM the GPU side takes: the int8 (or BF16) matrices, the rings and the buffers.
    pub fn gpuBytes(c: Config, bf16: bool) u64 {
        const H = c.hidden;
        const per_w: u64 = if (bf16) 2 else 1;
        var params: u64 = H * c.targets.len * H + c.rank * H;
        params += c.layers * (2 * c.qDim() * H + 2 * c.kvDim() * H + 3 * c.inter * H + 2 * c.dynDim() * H);
        const rings: u64 = 2 * c.layers * c.window * c.kvDim() * 4;
        const bufs: u64 = (commit_rows * (c.targets.len * H + H + 2 * c.kvDim()) + c.block * (8 * H + c.qDim() + c.inter * 2 + c.dynDim()) + (c.block - 1) * c.vocab) * 4;
        return params * per_w + params / 32 + rings + bufs;
    }

    pub const commit_rows = 512;

    /// Run on the GPU (the target's lm_head must be resident there).
    pub fn useGpu(self: *DFlash, gpu: *Gpu) !void {
        if (gpu.find(self.lm_head) == null) return error.NotResident;
        self.dev = try DevSide.init(self, gpu);
    }

    fn ensureCpuRings(self: *DFlash) !void {
        if (self.kr.len > 0) return;
        const n = self.cfg.layers * self.slots * self.cfg.kvDim();
        self.kr = try self.gpa.alloc(f32, n);
        errdefer {
            self.gpa.free(self.kr);
            self.kr = &.{};
        }
        self.vr = try self.gpa.alloc(f32, n);
    }

    pub fn drafter(self: *DFlash) spec.Drafter {
        return .{ .ctx = self, .propose = propose, .prompt = prompt, .accept = accept, .taps = true };
    }

    /// The prefix is in the target's state: keep what matches (cut back to it), else start
    /// empty at its end (positions with no taps: the drafts see no context before them).
    fn prompt(ctx: *anyopaque, prefix: []const u32, kept: bool) void {
        const self: *DFlash = @ptrCast(@alignCast(ctx));
        const n = prefix.len;
        const len = self.seen.items.len;
        if (kept and self.ready and n <= len and std.mem.eql(u32, prefix, self.seen.items[0..n])) {
            // ring rows of positions < len - slots were overwritten by later ones
            self.lo = @max(self.lo, len -| self.slots);
            if (self.lo < n or n == len) {
                self.lo = @min(self.lo, n);
                self.seen.shrinkRetainingCapacity(n);
                return;
            }
        }
        if (self.dump) |d| d.reset(n);
        self.seen.clearRetainingCapacity();
        self.seen.appendSlice(self.gpa, prefix) catch {
            self.ready = false;
            return;
        };
        self.lo = n;
        self.ready = true;
    }

    /// The tokens' taps (the pass that fed them wrote self.taps; the streams go unread).
    fn accept(ctx: *anyopaque, tokens: []const u32, _: []const f32) void {
        const self: *DFlash = @ptrCast(@alignCast(ctx));
        if (!self.ready or tokens.len == 0) return;
        const rows = self.taps.rows;
        std.debug.assert(rows.len >= tokens.len * self.taps.width());
        const t0 = Gpu.now();
        defer self.commit_ns += Gpu.now() - t0;
        self.seen.ensureUnusedCapacity(self.gpa, tokens.len) catch return self.stop();
        self.commit(rows[0 .. tokens.len * self.taps.width()], tokens.len, self.seen.items.len) catch return self.stop();
        self.seen.appendSliceAssumeCapacity(tokens);
        if (self.dump) |d| d.rows.appendSlice(self.gpa, rows[0 .. tokens.len * self.taps.width()]) catch {};
    }

    fn stop(self: *DFlash) void {
        self.ready = false; // no drafts until the next prompt starts over
    }

    fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *DFlash = @ptrCast(@alignCast(ctx));
        if (!self.ready or out.len == 0 or history.len != self.seen.items.len + 1) return 0;
        const t0 = Gpu.now();
        defer self.draft_ns += Gpu.now() - t0;
        const p = self.seen.items.len;
        const anchor = history[history.len - 1];
        if (anchor >= self.cfg.vocab) return 0;
        self.block(anchor, p) catch return 0;
        self.drafts += 1;
        const n = walk(self.cfg, &self.w, self.heads, anchor, out, self.walk_scratch);
        if (self.dump) |d| d.block(self, anchor, p, out[0..n]) catch {};
        return n;
    }

    /// The context K/V of n positions from pos0 (rows: their taps).
    pub fn commit(self: *DFlash, rows: []const f32, n: usize, pos0: usize) !void {
        if (self.dev) |d| return d.commit(self, rows, n, pos0);
        try self.ensureCpuRings();
        const c = self.cfg;
        const H = c.hidden;
        const kvd = c.kvDim();
        const TW = self.taps.width();
        const g = try self.gpa.alloc(f32, H + 2 * kvd);
        defer self.gpa.free(g);
        for (0..n) |t| {
            const pos = pos0 + t;
            self.mv(self.w.fc, rows[t * TW ..][0..TW], g[0..H]);
            rms(g[0..H], self.w.hidden_norm, c.eps, g[0..H]);
            const k = g[H..][0..kvd];
            const v = g[H + kvd ..][0..kvd];
            for (self.w.layers, 0..) |*l, li| {
                self.mv(l.k, g[0..H], k);
                self.mv(l.v, g[0..H], v);
                for (0..c.kv_heads) |h| {
                    const kh = k[h * c.head_dim ..][0..c.head_dim];
                    rms(kh, l.k_norm, c.eps, kh);
                    rope(kh, pos, c.theta);
                }
                const at = (li * self.slots + pos % self.slots) * kvd;
                @memcpy(self.kr[at..][0..kvd], k);
                @memcpy(self.vr[at..][0..kvd], v);
            }
        }
    }

    fn mv(self: *const DFlash, m: Mat, x: []const f32, y: []f32) void {
        if (self.pool) |p| p.matvec(m, x, y) else mat.matvec(m, x, y);
    }

    /// The block from `anchor` at position p: self.heads.
    pub fn block(self: *DFlash, anchor: u32, p: usize) !void {
        if (self.dev) |d| return d.block(self, anchor, p);
        try self.ensureCpuRings();
        const c = self.cfg;
        const a = self.gpa;
        const B = c.block;
        const H = c.hidden;
        const D = c.dynDim();
        const qd = c.qDim();
        const kvd = c.kvDim();
        const hd = c.head_dim;
        const buf = try a.alloc(f32, B * (4 * H + D + qd + 2 * kvd + qd + 2 * c.inter) + c.vocab);
        defer a.free(buf);
        var at: usize = 0;
        const take = struct {
            fn f(b: []f32, o: *usize, len: usize) []f32 {
                defer o.* += len;
                return b[o.*..][0..len];
            }
        }.f;
        const x = take(buf, &at, B * H);
        const hn = take(buf, &at, B * H);
        const hc = take(buf, &at, B * H);
        const ob = take(buf, &at, B * H);
        const dyn = take(buf, &at, B * D);
        const q = take(buf, &at, B * qd);
        const kb = take(buf, &at, B * kvd);
        const vb = take(buf, &at, B * kvd);
        const ao = take(buf, &at, B * qd);
        const gb = take(buf, &at, B * c.inter);
        const ub = take(buf, &at, B * c.inter);
        const logits = take(buf, &at, c.vocab);
        for (0..B) |r| self.embed.row(if (r == 0) anchor else c.mask, x[r * H ..][0..H]);
        for (self.w.layers, 0..) |*l, li| {
            for (0..B) |r| rms(x[r * H ..][0..H], l.in_norm, c.eps, hn[r * H ..][0..H]);
            for (0..B) |r| self.mv(l.conv_a, hn[r * H ..][0..H], dyn[r * D ..][0..D]);
            conv(c, hn, dyn, l.base_a, 0, hc, false);
            for (0..B) |r| {
                self.mv(l.q, hc[r * H ..][0..H], q[r * qd ..][0..qd]);
                self.mv(l.k, hc[r * H ..][0..H], kb[r * kvd ..][0..kvd]);
                self.mv(l.v, hc[r * H ..][0..H], vb[r * kvd ..][0..kvd]);
                for (0..c.heads) |h| {
                    const v = q[r * qd + h * hd ..][0..hd];
                    rms(v, l.q_norm, c.eps, v);
                    rope(v, p + r, c.theta);
                }
                for (0..c.kv_heads) |h| {
                    const v = kb[r * kvd + h * hd ..][0..hd];
                    rms(v, l.k_norm, c.eps, v);
                    rope(v, p + r, c.theta);
                }
            }
            self.attend(li, p, q, kb, vb, ao);
            for (0..B) |r| self.mv(l.o, ao[r * qd ..][0..qd], ob[r * H ..][0..H]);
            conv(c, ob, dyn, l.base_a, 1, x, true);
            for (0..B) |r| rms(x[r * H ..][0..H], l.post_norm, c.eps, hn[r * H ..][0..H]);
            for (0..B) |r| self.mv(l.conv_f, hn[r * H ..][0..H], dyn[r * D ..][0..D]);
            conv(c, hn, dyn, l.base_f, 0, hc, false);
            for (0..B) |r| {
                self.mv(l.gate, hc[r * H ..][0..H], gb[r * c.inter ..][0..c.inter]);
                self.mv(l.up, hc[r * H ..][0..H], ub[r * c.inter ..][0..c.inter]);
                for (gb[r * c.inter ..][0..c.inter], ub[r * c.inter ..][0..c.inter]) |*g, u| g.* = g.* / (1 + @exp(-g.*)) * u;
                self.mv(l.down, gb[r * c.inter ..][0..c.inter], ob[r * H ..][0..H]);
            }
            conv(c, ob, dyn, l.base_f, 1, x, true);
        }
        for (0..B) |r| rms(x[r * H ..][0..H], self.w.norm, c.eps, hn[r * H ..][0..H]);
        const K = c.top_k;
        var ids: [max_top_k]u32 = undefined;
        for (1..B) |s| {
            const h = hn[s * H ..][0..H];
            self.mv(self.lm_head, h, logits);
            topK(logits, ids[0..K]);
            for (0..K) |k| {
                self.heads.cand[(s - 1) * K + k] = ids[k];
                self.heads.unary[(s - 1) * K + k] = logits[ids[k]];
            }
            self.mv(self.w.sel, h, self.heads.gate[(s - 1) * c.rank ..][0..c.rank]);
        }
    }

    /// The block's attention (CPU): row r over ring positions max(lo, p + r + 1 - window)..p-1
    /// and the block's rows 0..r (all of them if not causal).
    fn attend(self: *const DFlash, li: usize, p: usize, q: []const f32, kb: []const f32, vb: []const f32, out: []f32) void {
        const c = self.cfg;
        const hd = c.head_dim;
        const kvd = c.kvDim();
        const qd = c.qDim();
        const scale = 1.0 / @sqrt(@as(f32, @floatFromInt(hd)));
        const win = if (c.window > 0) c.window else self.slots;
        var sc: [1 << 16]f32 = undefined;
        for (0..c.block) |r| for (0..c.heads) |h| {
            const g = h / (c.heads / c.kv_heads);
            const qv = q[r * qd + h * hd ..][0..hd];
            const c0 = @max(self.lo, (p + r + 1) -| win);
            const nc = p -| c0;
            const nb = if (c.causal) r + 1 else c.block;
            const nk = nc + nb;
            var mx: f32 = -std.math.inf(f32);
            for (0..nk) |j| {
                const k = if (j < nc) self.kr[(li * self.slots + (c0 + j) % self.slots) * kvd + g * hd ..][0..hd] else kb[(j - nc) * kvd + g * hd ..][0..hd];
                var s: f32 = 0;
                for (qv, k) |x, y| s += x * y;
                sc[j] = s * scale;
                mx = @max(mx, sc[j]);
            }
            var sum: f32 = 0;
            for (sc[0..nk]) |*s| {
                s.* = @exp(s.* - mx);
                sum += s.*;
            }
            const o = out[r * qd + h * hd ..][0..hd];
            @memset(o, 0);
            for (0..nk) |j| {
                const v = if (j < nc) self.vr[(li * self.slots + (c0 + j) % self.slots) * kvd + g * hd ..][0..hd] else vb[(j - nc) * kvd + g * hd ..][0..hd];
                for (o, v) |*y, x| y.* += sc[j] / sum * x;
            }
        };
    }
};

/// ZINC_DFLASH_DUMP=DIR (the numeric check against a reference forward): the committed taps
/// (taps.f32, positions from `lo`) and the first blocks' inputs and outputs (blocks.bin, per
/// block u32 p, anchor, lo, drafts; then the drafts [B-1] u32, cand [B-1][K] u32, unary
/// [B-1][K] f32, gate [B-1][rank] f32), written at exit.
const Dump = struct {
    io: std.Io,
    dir: []const u8,
    lo: usize = 0,
    rows: std.ArrayList(f32) = .empty,
    blocks: std.ArrayList(u8) = .empty,
    n: usize = 0,
    const max_blocks = 32;

    fn reset(d: *Dump, lo: usize) void {
        d.lo = lo;
        d.rows.clearRetainingCapacity();
        d.blocks.clearRetainingCapacity();
        d.n = 0;
    }

    pub fn block(d: *Dump, df: *const DFlash, anchor: u32, p: usize, drafts: []const u32) !void {
        if (d.n == max_blocks) return;
        d.n += 1;
        const B1 = df.cfg.block - 1;
        var head: [4]u32 = .{ @intCast(p), anchor, @intCast(df.lo), @intCast(drafts.len) };
        var all: [max_block]u32 = @splat(0);
        @memcpy(all[0..drafts.len], drafts);
        const g = df.gpa;
        try d.blocks.appendSlice(g, std.mem.asBytes(&head));
        try d.blocks.appendSlice(g, std.mem.sliceAsBytes(all[0..B1]));
        try d.blocks.appendSlice(g, std.mem.sliceAsBytes(df.heads.cand));
        try d.blocks.appendSlice(g, std.mem.sliceAsBytes(df.heads.unary));
        try d.blocks.appendSlice(g, std.mem.sliceAsBytes(df.heads.gate));
    }

    fn write(d: *Dump) !void {
        var buf: [4096]u8 = undefined;
        for ([_][]const u8{ "taps.f32", "blocks.bin" }, [_][]const u8{ std.mem.sliceAsBytes(d.rows.items), d.blocks.items }) |name, bytes| {
            const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ d.dir, name });
            try std.Io.Dir.cwd().writeFile(d.io, .{ .sub_path = path, .data = bytes });
        }
    }

    pub fn deinit(d: *Dump, g: std.mem.Allocator) void {
        d.rows.deinit(g);
        d.blocks.deinit(g);
    }
};

// ---- tests: a tiny random drafter over the tiny target ----

test {
    _ = @import("dflash_config_test.zig");
}
