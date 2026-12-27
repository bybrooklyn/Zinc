//! DSpine2 block drafter (`gen` and `serve` `--dflash DIR` on a checkpoint with a dspine2_config): five layers that
//! read the target's own attention KV (layers 23, 27, 31, 35, 39) and GDN states (34 and 38) and draft
//! seven tokens in one pass, then a small corrector that picks them one by one. Tencent published two designs
//! under this name (dspine2_design.zig); both run here, on the same layers.
//!
//! After Tencent's sglang_dspine (Apache License 2.0, Copyright Tencent): bind_target_vocab_and_pack
//! and forward_draft_step in models/qwen4_dspine2.py; the kernels are in gpu/dspine2.cuh.
//!
//! The target has consumed positions 0..p-1 and sampled the anchor (position p). The pass reads the KV
//! mirror's rows below p (past 2048 tokens the ones the target's own attention picked at p-1, and the last
//! 512), the GDN states after p-1 and the taps of the last three positions (taps.zig); nothing is kept
//! between proposals. CUDA and Vulkan (the second design only there); the weights are int8 in VRAM, the
//! target's embedding table a page-locked host copy the kernels read single rows of.
const std = @import("std");
const Mat = @import("mat.zig").Mat;
const Checkpoint = @import("checkpoint.zig").Checkpoint;
const Gpu = @import("gpu.zig").Gpu;
const hal = @import("../gpu/hal.zig");
const Taps = @import("taps.zig").Taps;
const Dev = @import("devstep.zig").Dev;
const AttnDev = @import("attn_dev.zig").AttnDev;
const State = @import("state.zig").State;
const KvCodec = @import("state.zig").KvCodec;
const spec = @import("spec.zig");
const sampler = @import("../tok/sampler.zig");
const designs = @import("dspine2_design.zig");
const diag = @import("diag.zig");
const mv_spec = @import("mv_spec.zig");
const Ptr = hal.DevPtr;

const H = 2048;
const B = 7;
const S = B - 1; // rows that predict an embedding for the row after them
const layers = 5;
const hops = layers - 1; // bridges, at most: one after each layer but the last
const spine_from = 3; // the second design's two are inside this layer and the next
const qsa = [layers]usize{ 23, 27, 31, 35, 39 }; // the target layers whose KV a layer reads
const gdn = [layers]?usize{ null, null, 34, 34, 38 }; // and whose GDN state (the first of them read only)
/// Taps: the inputs of layers 20, 24, 28, 32, 36 (the auxiliary states), of GDN layers 34 and 38, and
/// the final mix (the last layer's id).
const tap_layers = [_]usize{ 19, 23, 27, 31, 35, 33, 37, 39 };
const cand = 1024; // tokens a row the corrector scores
const core = 8192; // tokens the bridge always scores
const max_ctx = 2048; // target positions a layer reads
const list = 2052; // ... at most, a tail that starts at a group too (dspine2.cuh DS2_LIST)
const eps: f32 = 1e-6;
const theta: f32 = 1e7;
const mix_min: f32 = 1e-4; // bridge probabilities under this are left out of the predicted embedding

pub fn is(config_json: []const u8) bool {
    return std.mem.indexOf(u8, config_json, "\"dspine2_config\"") != null;
}

const Layer = struct {
    in_norm: Ptr,
    post_norm: Ptr,
    conv_a: Mat,
    conv_f: Mat,
    base_a: Ptr,
    base_f: Ptr,
    q: Mat,
    k: Mat,
    v: Mat,
    o: Mat,
    q_norm: Ptr,
    q_scale: Ptr,
    k_norm: Ptr,
    sink: Ptr,
    ad_down: Mat,
    ad_up: Mat,
    gate: Mat,
    up: Mat,
    down: Mat,
    ctx: Mat,
    g: ?Reader = null,
};

const Reader = struct {
    wy: bool,
    q: Mat,
    kvzab: []const Mat, // [10304]: k, v, z, a, b (read only: z alone)
    bnd: []const Mat, // the projections of the target's last three inputs: q (, k, v)
    conv: Ptr,
    dt: Ptr = 0,
    alog: Ptr = 0,
    norm: Ptr,
    out: Mat, // (second design: times the gate, which is a constant a row)
    gate: ?Gate = null,
};

/// The first design's GDN gate: from the state and what the attention's sinks took.
const Gate = struct { h_down: Mat, s_down: Ptr, s_bias: Ptr, up: Mat, base: Ptr };

const Hop = struct {
    read_norm: Ptr,
    gate: Mat,
    down: Mat,
    up: Mat,
    beta: f32,
    emb_norm: Ptr,
    state_norm: Ptr,
    hn: Mat,
    en: Mat,
    write: Mat,
    write_scale: f32,
    x: ?struct { router: Mat, gate_bias: Ptr, rec_bias: Ptr, steer: Mat } = null, // the first design's
};

const Kernels = struct {
    rms: hal.Func,
    rms_q: hal.Func,
    conv: hal.Func,
    mul: hal.Func,
    silu: hal.Func,
    axpy: hal.Func,
    ctx: hal.Func,
    slots: hal.Func,
    qk: hal.Func,
    kv: hal.Func,
    keep: hal.Func,
    pick: hal.Func,
    attn_part: hal.Func,
    attn_fin: hal.Func,
    gdn: hal.Func,
    lat: hal.Func,
    gate: hal.Func,
    top2: hal.Func,
    gather: hal.Func,
    softmax: hal.Func,
    embmix: hal.Func,
    spine: hal.Func,
    writeback: hal.Func,
    topk: hal.Func,
    tail_in: hal.Func,
    tail_attn: hal.Func,
    argmax: hal.Func,
    top16: hal.Func,
    hear: hal.Func,
    tail_e: hal.Func,
    dice: hal.Func,
};
const kernel_names = .{ .{ "rms_q", "k_group_rms_q" }, .{ "rms", "k_group_rms" }, .{ "conv", "k_df_conv" }, .{ "mul", "k_silu_mul" }, .{ "silu", "ds2_silu" }, .{ "axpy", "ds2_axpy" }, .{ "ctx", "ds2_ctx" }, .{ "slots", "ds2_slots" }, .{ "qk", "ds2_qk" }, .{ "kv", "ds2_kv" }, .{ "keep", "ds2_keep" }, .{ "pick", "ds2_pick" }, .{ "attn_part", "ds2_attn_part" }, .{ "attn_fin", "ds2_attn_fin" }, .{ "gdn", "ds2_gdn" }, .{ "lat", "ds2_lat" }, .{ "gate", "ds2_gate" }, .{ "top2", "ds2_top2" }, .{ "gather", "ds2_gather" }, .{ "softmax", "ds2_softmax" }, .{ "embmix", "ds2_embmix" }, .{ "spine", "ds2_spine" }, .{ "writeback", "ds2_writeback" }, .{ "topk", "ds2_topk" }, .{ "tail_in", "ds2_tail_in" }, .{ "tail_attn", "ds2_tail_attn" }, .{ "argmax", "ds2_argmax" }, .{ "dice", "ds2_dice" }, .{ "top16", "ds2_top16" }, .{ "hear", "ds2_hear" }, .{ "tail_e", "ds2_tail_e" } };

/// The kernels of the first design alone (CUDA's; the second runs on Vulkan too).
fn firstOnly(comptime name: []const u8) bool {
    for ([_][]const u8{ "ds2_lat", "ds2_gate", "ds2_top2", "ds2_softmax", "ds2_spine", "ds2_tail_in", "ds2_tail_attn" }) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// What a pass reads of the target (all in VRAM but the token).
const early = 3; // tokens before a look at their probabilities
/// The graphs of a pass that draws its guesses (ds2_dice in place of ds2_argmax), this far past the
/// other's banks.
const dice_bank = 200;
/// A drawing pass's numbers in b.out (ds2_dice): the usual 2B + 2, a count of q's candidates a row,
/// then the candidates.
const dice_head = 2 * B + 2;
const dice_rows = dice_head + B;
const dice_out = dice_rows + 2 * B * cand;
/// b.at: the pass's four numbers, then ds2_dice's (1 / temperature, top_k, top_p, two a row's random).
const at_dice = 4 + 3 + 2 * B;
// Ids past `common` are other scripts and the special tokens (`special` .. + 127): nearly none of
// English text or code (0.1%). recent: tokens without one before they are left out.
const common = 96000;
const special = 247960;
const recent = 256;

/// Acceptance by position before the first round, as measured on edits, tools and code.
pub const prior = [_]f64{ 0.84, 0.82, 0.83, 0.88, 0.9, 0.9, 0.92 };

pub const Input = struct {
    anchor: u32,
    pos: usize, // the anchor's
    taps: Ptr, // [6][H]: the five auxiliary states and the final mix at pos - 1
    bnd: [2]Ptr, // [3][H]: the inputs of layers 34 and 38 at pos - 3 .. pos - 1
    nb: usize, // how many of the three exist (the last ones)
    k: [layers]Ptr, // [position][2][256] in codec
    v: [layers]Ptr,
    state: [2]Ptr, // the GDN states of layers 34 and 38 after pos - 1
    codec: KvCodec = .bf16, // k's and v's
    picks: Ptr = 0, // the groups the target's attention picked at the last round's rows (AttnDev.kept_sel)
    row: ?u32 = null, // pos - 1's, if they hold it
};

pub const DSpine2 = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    ckpt: Checkpoint,
    gpu: *Gpu,
    design: designs.Design,
    kn: Kernels,
    taps: Taps,
    st: ?*State = null, // the target's, set once it exists
    dev: ?*Dev = null, // its device step, when the State does not name it (the server's)
    base: ?*DSpine2 = null, // a view: base's weights and scratch, a conversation of its own
    bank: usize = @import("round_dev.zig").draft_bank,
    mats: std.ArrayList(Mat) = .empty, // resident, to forget at the end
    owned: std.ArrayList(Ptr) = .empty,
    table: hal.HostRing = .{}, // the embedding table
    core_emb: Ptr = 0,
    lm: Ptr = 0, // the target's lm_head rows (int8, a scale per 64)
    lm_rb: u32 = 0,
    lm_head: Mat,
    l: [layers]Layer = undefined,
    hop: [hops]Hop = undefined,
    e: struct { aux_norm: Ptr, aux_down: Mat, aux_up: Mat, m_e: Ptr, m_h: Ptr, eh: Mat, s_e: Ptr, s_h: Ptr, s_down: Mat, s_up: Ptr, slot: Ptr, ctx: Mat, ctx_norm: Ptr, probs: Ptr, core: Mat, toks: Ptr = 0, novel: Ptr = 0, norm: Ptr } = undefined,
    t: struct { h_norm: Ptr, e_norm: Ptr, gu: Mat, down: Mat, x: ?TailX = null } = undefined,
    b: Bufs = undefined,
    nb: usize = 0, // the target's last positions in b.bnd (at most three)
    seen: std.ArrayList(u32) = .empty,
    ready: bool = false,
    conf: [B]f32 = undefined,
    n_conf: usize = 0,
    dice: spec.Dice = .{},
    got: [dice_out]f32 = undefined, // a drawing pass's download
    q_ids: [B][cand]u32 = undefined, // each draw's q (dice.drawn points here)
    q_w: [B][cand]f32 = undefined,
    min_p: f32 = 0.35, // the chance that all the `early` tokens hold, to go on
    drafts: u64 = 0,
    draft_ns: u64 = 0,
    look: ?spec.Lookup = null, // drafts when the target's keys are not all on the card
    looked: bool = false, // the last draft was its
    row: ?u32 = null, // the last token's in the round that took it
    misses: u32 = 0, // rounds in a row without input; at 8 it says so (one alone is a chat just resumed)

    /// The first design's tail: a correction from the bridge before it, attention over its own tokens after it.
    const TailX = struct { l_norm: Ptr, i_norm: Ptr, s_norm: Ptr, i_down: Mat, i_up: Mat, p_norm: Ptr, qkv: Mat, o: Mat };
    const Bufs = struct { zero: Ptr, at: Ptr, lst: Ptr, n_lst: Ptr, taps: Ptr, bnd: Ptr, ea: Ptr, tmp: Ptr, cat: Ptr, md: Ptr, lat: Ptr, c5: Ptr, cx: Ptr, h: Ptr, hn: Ptr, hc: Ptr, hq: Ptr, dyn: Ptr, qi: Ptr, q: Ptr, ki: Ptr, k: Ptr, v: Ptr, ao: Ptr, st: Ptr, o: Ptr, g: Ptr, u: Ptr, gq: Ptr, gk: Ptr, gb: [3]Ptr, go: Ptr, steer: Ptr, r: Ptr, lc: Ptr, cl: Ptr, ids: Ptr, ld: Ptr, ix: Ptr, pr: Ptr, cnt: Ptr, ep: Ptr, en: Ptr, hs: Ptr, sp: Ptr, um: Ptr, si: Ptr, lg: Ptr, ci: Ptr, tin: Ptr, ks: Ptr, vs: Ptr, sc: Ptr, out: Ptr, wk: Ptr, wv: Ptr, pa: Ptr, pst: Ptr };

    pub fn load(io: std.Io, gpa: std.mem.Allocator, gpu: *Gpu, dir: []const u8, embed: Mat, lm_head: Mat, target_layers: usize) !*DSpine2 {
        if (embed.cols != H or lm_head.cols != H or target_layers != 40 or embed.rows < lm_head.rows) return error.DFlashTargetMismatch;
        if (!(gpu.residentQ8(lm_head) orelse return error.NotResident)) return error.UnsupportedDFlash; // (ds2_gather reads int8 rows)
        const design = d: {
            const path = try std.fs.path.join(gpa, &.{ dir, "config.json" });
            defer gpa.free(path);
            const json = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
            defer gpa.free(json);
            break :d try designs.of(gpa, json);
        };
        if (hal.vulkan() and design == .clusters) {
            diag.set("this DSpine2 is Tencent's first design, which runs on NVIDIA only", .{});
            return error.UnsupportedDFlash;
        }
        const d = try gpa.create(DSpine2);
        d.* = .{ .gpa = gpa, .arena = .init(gpa), .ckpt = Checkpoint.init(gpa), .gpu = gpu, .design = design, .kn = undefined, .taps = Taps.init(gpa, &tap_layers, H), .lm_head = lm_head };
        errdefer d.deinit();
        d.taps.tail = 3;
        d.taps.stay = true;
        inline for (kernel_names) |n| if (!(comptime firstOnly(n[1])) or !hal.vulkan()) {
            @field(d.kn, n[0]) = try gpu.func(n[1]);
        };
        try d.ckpt.addFile(io, try std.fs.path.join(d.arena.allocator(), &.{ dir, "model.safetensors" }));
        const was = gpu.weights;
        gpu.weights = .mtp; // the ledger's account for drafters, as the plan counts it
        defer gpu.weights = was;
        d.lm = gpu.find(lm_head).?;
        d.lm_rb = @intCast(Gpu.q8gRowBytes(H, 6));
        try d.weights(embed);
        inline for (.{
            .{ "taps", 6 * H },   .{ "bnd", 6 * H },    .{ "ea", H },                .{ "tmp", 5 * H },
            .{ "cat", 3 * H },    .{ "md", H },         .{ "lat", 6 * 512 },         .{ "c5", 5 * H },
            .{ "cx", 5 * H },     .{ "h", B * H },      .{ "hn", B * H },            .{ "hc", B * H },
            .{ "hq", B * H },     .{ "dyn", B * 512 },  .{ "qi", B * 8192 },         .{ "q", B * 4096 },
            .{ "ki", B * 512 },   .{ "k", B * 512 },    .{ "v", B * 512 },           .{ "ao", B * 4096 },
            .{ "st", B * 32 },    .{ "o", B * H },      .{ "g", B * 6144 },          .{ "u", B * 6144 },
            .{ "gq", B * H },     .{ "gk", B * 10304 }, .{ "go", B * 4096 },         .{ "steer", B * H },
            .{ "r", B * H },      .{ "lc", S * core },  .{ "cl", S * 1024 },         .{ "ids", S * 512 },
            .{ "ld", S * 512 },   .{ "ix", S * 8704 },  .{ "pr", S * 8704 },         .{ "cnt", 8 },
            .{ "ep", B * H },     .{ "en", B * 2560 },  .{ "hs", B * 1536 },         .{ "sp", B * 512 },
            .{ "um", B * 512 },   .{ "si", B * 1024 },  .{ "lg", B * lm_head.rows }, .{ "ci", B * cand },
            .{ "tin", 2560 },     .{ "ks", B * H },     .{ "vs", B * H },            .{ "sc", cand },
            .{ "out", dice_out }, .{ "at", at_dice },   .{ "lst", layers * list },   .{ "n_lst", layers },
            .{ "wk", list * 256 },   .{ "wv", list * 256 }, // K and V unpacked to bf16, a layer at a time
            .{ "zero", H },          .{ "pa", 33 * B * 4096 },
            .{ "pst", 33 * B * 32 },
        }) |x| @field(d.b, x[0]) = try d.alloc(x[1]);
        for (&d.b.gb, [_]usize{ H, 4 * H, 4 * H }) |*p, n| p.* = try d.alloc(3 * n);
        return d;
    }

    /// A drafter for another conversation, number i, on d's weights (d outlives it).
    pub fn view(d: *DSpine2, i: usize) !*DSpine2 {
        const v = try d.gpa.create(DSpine2);
        v.* = d.*;
        v.base = d;
        v.bank = d.bank + 2 * (i + 1);
        v.taps = Taps.init(d.gpa, &tap_layers, H);
        v.taps.tail = d.taps.tail;
        v.taps.stay = d.taps.stay;
        v.owned = .empty;
        v.mats = .empty;
        v.seen = .empty;
        v.nb = 0;
        v.ready = false;
        v.n_conf = 0;
        v.dice = .{};
        v.st = null;
        v.look = null;
        v.row = null;
        v.misses = 0;
        errdefer v.deinit();
        v.b.taps = try v.alloc(6 * H);
        v.b.bnd = try v.alloc(6 * H);
        return v;
    }

    pub fn deinit(d: *DSpine2) void {
        if (d.look) |*l| l.deinit();
        if (d.base != null) {
            d.taps.deinit(d.gpu);
            for (d.owned.items) |p| d.gpu.freeDev(p);
            d.owned.deinit(d.gpa);
            d.seen.deinit(d.gpa);
            return d.gpa.destroy(d);
        }
        d.gpu.segEnd() catch {};
        d.taps.deinit(d.gpu);
        for (d.mats.items) |m| d.gpu.drop(m);
        d.mats.deinit(d.gpa);
        for (d.owned.items) |p| d.gpu.freeDev(p);
        d.owned.deinit(d.gpa);
        if (d.table.host_ptr != null) hal.Backend.freeHostRing(&d.table);
        d.seen.deinit(d.gpa);
        d.ckpt.deinit();
        d.arena.deinit();
        d.gpa.destroy(d);
    }

    /// VRAM a checkpoint takes: its matrices in int8, the rest and the buffers (~70 MB of logits, KV rows).
    pub fn gpuBytes(file: u64) u64 {
        return file / 2 + file / 60 + 84 * 1024 * 1024;
    }

    fn alloc(d: *DSpine2, n: usize) !Ptr {
        try d.owned.ensureUnusedCapacity(d.gpa, 1);
        const p = try d.gpu.allocFor(.mtp, n);
        d.owned.appendAssumeCapacity(p);
        return p;
    }

    // ---- weights ----

    fn name(buf: []u8, comptime f: []const u8, a: anytype) []const u8 {
        return std.fmt.bufPrint(buf, f, a) catch unreachable;
    }

    fn floats(d: *DSpine2, n: []const u8) ![]f32 {
        const t = d.ckpt.get(n) orelse return error.MissingTensor;
        return d.ckpt.vecF32(d.arena.allocator(), n, t.shape);
    }

    /// The tensor as floats in VRAM (add: a constant on each, the RMS weights kept as w - 1).
    fn vec(d: *DSpine2, n: []const u8, add: f32) !Ptr {
        const v = try d.floats(n);
        for (v) |*x| x.* += add;
        return d.vecOf(v);
    }

    fn vecOf(d: *DSpine2, v: []const f32) !Ptr {
        const p = try d.alloc(v.len);
        try d.gpu.put(p, v);
        try hal.Backend.syncStream(d.gpu.stream);
        return p;
    }

    /// Bytes in VRAM as they are.
    fn raw(d: *DSpine2, bytes: []const u8) !Ptr {
        const p = try d.alloc((bytes.len + 3) / 4);
        try hal.Backend.upload(p, bytes, d.gpu.stream);
        try hal.Backend.syncStream(d.gpu.stream);
        return p;
    }

    fn rawOf(d: *DSpine2, n: []const u8) !Ptr {
        return d.raw((d.ckpt.get(n) orelse return error.MissingTensor).data);
    }

    /// ZINC_DS2_Q4 (measuring): 0 all int8, 1 the corrector's matrices in 4-bit, 2 those and the
    /// layers' matrices too. Only the widths the 4-bit kernels are built for go 4-bit.
    fn q4Level() u8 {
        const v = std.c.getenv("ZINC_DS2_Q4") orelse return 0;
        return std.fmt.parseInt(u8, std.mem.span(v), 10) catch 0;
    }

    /// The ZINC_DS2_Q4 level a matrix needs: 1 the corrector, 2 the layers, 3 never (bridge, core, ...).
    fn tierOf(n: []const u8) u8 {
        if (std.mem.startsWith(u8, n, "tail_corrector.")) return 1;
        if (std.mem.startsWith(u8, n, "layers.")) return 2;
        return 3;
    }

    fn q4Ok(tier: u8, cols: usize) bool {
        return tier <= q4Level() and mv_spec.choices(.q4q8, cols).len != 0;
    }

    fn up(d: *DSpine2, m: Mat, tier: u8) !Mat {
        try d.mats.ensureUnusedCapacity(d.gpa, 1);
        if (q4Ok(tier, m.cols)) try d.gpu.uploadQ4(m) else try d.gpu.uploadQ8(m);
        d.mats.appendAssumeCapacity(m);
        return m;
    }

    /// Matrices of one input, back to back: neighbours run as one.
    fn group(d: *DSpine2, ns: []const []const u8) ![]const Mat {
        const ms = try d.arena.allocator().alloc(Mat, ns.len);
        var tier: u8 = 0;
        for (ms, ns) |*m, n| {
            m.* = try d.matOf(n);
            tier = @max(tier, tierOf(n));
        }
        try d.mats.ensureUnusedCapacity(d.gpa, ns.len);
        if (q4Ok(tier, ms[0].cols)) try d.gpu.uploadQ4Many(ms) else try d.gpu.uploadQ8Many(ms);
        d.mats.appendSliceAssumeCapacity(ms);
        return ms;
    }

    fn matOf(d: *DSpine2, n: []const u8) !Mat {
        const t = d.ckpt.get(n) orelse return error.MissingTensor;
        return d.ckpt.mat(n, t.shape);
    }

    fn mat(d: *DSpine2, n: []const u8) !Mat {
        return d.up(try d.matOf(n), tierOf(n));
    }

    /// The matrices' rows one after another; scale: each row's factor (one: all rows').
    fn join(d: *DSpine2, ns: []const []const u8, scale: []const f32) !Mat {
        var rows: usize = 0;
        for (ns) |n| rows += (try d.matOf(n)).rows;
        const cols = (try d.matOf(ns[0])).cols;
        const x = try d.arena.allocator().alloc(f32, rows * cols);
        var w: usize = 0;
        for (ns) |n| {
            const m = try d.matOf(n);
            if (m.cols != cols) return error.UnsupportedDFlash;
            for (0..m.rows) |r| {
                m.row(r, x[w * cols ..][0..cols]);
                if (scale.len > 0) for (x[w * cols ..][0..cols]) |*v| {
                    v.* *= scale[if (scale.len == 1) 0 else w];
                };
                w += 1;
            }
        }
        return d.up(.{ .enc = .f32, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(x) }, if (ns.len > 0) tierOf(ns[0]) else 3);
    }

    fn weights(d: *DSpine2, embed: Mat) !void {
        const a = d.arena.allocator();
        var nb: [8][96]u8 = undefined;
        const vocab = d.lm_head.rows;
        const first = d.design == .clusters;
        // the embedding table, page-locked
        d.table = try hal.Backend.allocHostRing(vocab * H * 2);
        const tb: [*]u8 = @ptrCast(d.table.host_ptr.?);
        if (embed.enc == .bf16) @memcpy(tb[0 .. vocab * H * 2], embed.data[0 .. vocab * H * 2]) else {
            const x = try a.alloc(f32, H);
            for (0..vocab) |r| {
                embed.row(r, x);
                toBf(x, tb[r * H * 2 ..][0 .. H * 2]);
            }
        }
        // entry
        const e = &d.e;
        const an = try a.alloc(f32, 5 * H);
        for (0..5) |i| @memcpy(an[i * H ..][0..H], try d.floats(name(&nb[0], "aux_fusion.norms.{d}.weight", .{i})));
        e.aux_norm = try d.vecOf(an);
        e.aux_down = try d.mat("aux_fusion.down.weight");
        e.aux_up = try d.mat("aux_fusion.up.weight");
        e.m_e = try d.vec("mtp_slot0.enorm.weight", 0);
        e.m_h = try d.vec("mtp_slot0.hnorm.weight", 0);
        e.eh = try d.join(&.{"mtp_slot0.eh_proj.weight"}, try d.floats("mtp_slot0.gate"));
        e.s_e = try d.vec("slot_init.enorm.weight", 0);
        e.s_h = try d.vec("slot_init.hnorm.weight", 0);
        e.s_down = try d.mat("slot_init.down.weight");
        e.s_up = try d.rawOf("slot_init.up");
        e.slot = try d.vec("slot_init.slot_embed", 0);
        e.ctx = try d.mat("context_proj.weight");
        e.ctx_norm = try d.vec("context_norm.weight", 0);
        const pr = try d.floats("layer_fusion_weights");
        for (0..layers) |i| {
            const w = pr[i * 6 ..][0..6];
            const m = std.mem.max(f32, w);
            var s: f32 = 0;
            for (w) |*v| {
                v.* = @exp(v.* - m);
                s += v.*;
            }
            for (w) |*v| v.* /= s;
        }
        e.probs = try d.vecOf(pr);
        e.norm = try d.vec("norm.weight", 0);
        // the bridge's word lists: the core tokens' head rows and embeddings
        const ids = d.ckpt.get("bridge.core_ids") orelse return error.MissingTensor;
        if (ids.data.len != core * 8) return error.UnsupportedDFlash;
        const cr = try a.alloc(f32, core * H);
        const ce = try a.alloc(u8, core * H * 2);
        for (0..core) |i| {
            const id = std.mem.readInt(u64, ids.data[i * 8 ..][0..8], .little);
            if (id >= vocab) return error.DFlashTargetMismatch;
            d.lm_head.row(id, cr[i * H ..][0..H]);
            @memcpy(ce[i * H * 2 ..][0 .. H * 2], tb[id * H * 2 ..][0 .. H * 2]);
        }
        e.core = try d.up(.{ .enc = .f32, .rows = core, .cols = H, .data = std.mem.sliceAsBytes(cr) }, 3);
        d.core_emb = try d.raw(ce);
        if (first) {
            const ct = (d.ckpt.get("bridge.cluster_token_ids") orelse return error.MissingTensor).data;
            if (ct.len != 1024 * 256 * 4) return error.UnsupportedDFlash;
            for (0..1024 * 256) |i| if (std.mem.readInt(i32, ct[i * 4 ..][0..4], .little) >= vocab) return error.DFlashTargetMismatch; // (-1: no token)
            e.toks = try d.raw(ct);
            e.novel = try d.rawOf("bridge.cluster_is_novel");
        }
        // the layers
        for (&d.l, 0..) |*l, i| {
            const N = struct {
                fn f(b: *[96]u8, li: usize, s: []const u8) []const u8 {
                    return std.fmt.bufPrint(b, "layers.{d}.{s}", .{ li, s }) catch unreachable;
                }
            }.f;
            const qkv = try d.group(&.{ N(&nb[0], i, "qsa_reader.q_proj.weight"), N(&nb[1], i, "qsa_reader.k_proj.weight"), N(&nb[2], i, "qsa_reader.v_proj.weight") });
            const gu = try d.group(&.{ N(&nb[0], i, "mlp.gate_proj.weight"), N(&nb[1], i, "mlp.up_proj.weight") });
            l.* = .{
                .in_norm = try d.vec(N(&nb[0], i, "input_layernorm.weight"), 0),
                .post_norm = try d.vec(N(&nb[0], i, "post_attention_layernorm.weight"), 0),
                .conv_a = try d.mat(N(&nb[0], i, "attn_conv.kernel_projection.weight")),
                .conv_f = try d.mat(N(&nb[0], i, "mlp_conv.kernel_projection.weight")),
                .base_a = try d.vec(N(&nb[0], i, "attn_conv.base_kernel"), 0),
                .base_f = try d.vec(N(&nb[0], i, "mlp_conv.base_kernel"), 0),
                .q = qkv[0],
                .k = qkv[1],
                .v = qkv[2],
                .o = try d.mat(N(&nb[0], i, "qsa_reader.o_proj.weight")),
                .q_norm = try d.vec(N(&nb[0], i, "qsa_reader.q_norm.weight"), 1),
                .q_scale = try d.vec(N(&nb[0], i, "qsa_reader.q_scale"), 1),
                .k_norm = try d.vec(N(&nb[0], i, "qsa_reader.k_norm.weight"), 1),
                .sink = try d.vec(N(&nb[0], i, "qsa_reader.sink_logits"), 0),
                .ad_down = try d.mat(N(&nb[0], i, "qsa_reader.o_adapt_down.weight")),
                .ad_up = try d.mat(N(&nb[0], i, "qsa_reader.o_adapt_up.weight")),
                .gate = gu[0],
                .up = gu[1],
                .down = try d.mat(N(&nb[0], i, "mlp.down_proj.weight")),
                .ctx = try d.join(&.{N(&nb[0], i, "ctx_inject_proj.weight")}, try d.floats(N(&nb[1], i, "ctx_inject_gate"))),
            };
            if (gdn[i] == null) continue;
            const wy = i > 2;
            const names = [_][]const u8{ N(&nb[0], i, "gdn_reader.q_proj.weight"), N(&nb[1], i, "gdn_reader.kv_proj.weight"), N(&nb[2], i, "gdn_reader.in_proj_z.weight"), N(&nb[3], i, "gdn_reader.in_proj_a.weight"), N(&nb[4], i, "gdn_reader.in_proj_b.weight") };
            const ms = try d.group(if (wy) &names else &.{ names[0], names[2] });
            const cq = (d.ckpt.get(N(&nb[5], i, "gdn_reader.conv_q_weight")) orelse return error.MissingTensor).data;
            const base = N(&nb[6], i, "clsm_gate.base_scale");
            const out = N(&nb[7], i, "gdn_reader.out_proj.weight");
            l.g = .{
                .wy = wy,
                .q = ms[0],
                .kvzab = ms[1..],
                .bnd = ms[0..if (wy) 2 else 1],
                .conv = if (wy) try d.raw(try std.mem.concat(a, u8, &.{ cq, (d.ckpt.get(N(&nb[5], i, "gdn_reader.conv_kv_weight")) orelse return error.MissingTensor).data })) else try d.raw(cq),
                .norm = try d.vec(N(&nb[5], i, "gdn_reader.norm.weight"), 0),
                .out = if (first) try d.mat(out) else try d.join(&.{out}, try d.floats(base)),
            };
            if (first) l.g.?.gate = .{
                .h_down = try d.mat(N(&nb[5], i, "clsm_gate.h_down.weight")),
                .s_down = try d.vec(N(&nb[5], i, "clsm_gate.s_down.weight"), 0),
                .s_bias = try d.vec(N(&nb[5], i, "clsm_gate.s_down.bias"), 0),
                .up = try d.mat(N(&nb[5], i, "clsm_gate.gate_up.weight")),
                .base = try d.vec(base, 0),
            };
            if (wy) {
                l.g.?.dt = try d.vec(N(&nb[5], i, "gdn_reader.dt_bias"), 0);
                l.g.?.alog = try d.vec(N(&nb[5], i, "gdn_reader.A_log"), 0);
            }
        }
        // the bridge
        const temp = try d.floats("bridge.raw_inv_temp");
        const ws = try d.floats("bridge.write_scales");
        const rs = try d.floats("bridge.read_res_scales");
        const n_hop: usize = if (first) hops else layers - spine_from;
        for ([_][]const f32{ temp, ws, rs }) |v| if (v.len != n_hop) return error.UnsupportedDFlash;
        const hear: [2]Mat = if (first) undefined else .{ try d.mat("bridge.pfx_q.weight"), try d.join(&.{ "bridge.pfx_k.weight", "bridge.pfx_v.weight" }, &.{}) };
        for (d.hop[0..n_hop], 0..) |*h, i| {
            const gd = try d.group(&.{ name(&nb[0], "bridge.read_gate.{d}.weight", .{i}), name(&nb[1], "bridge.read_down.{d}.weight", .{i}) });
            h.* = .{
                .read_norm = try d.vec(name(&nb[0], "bridge.read_norms.{d}.weight", .{i}), 0),
                .gate = gd[0],
                .down = gd[1],
                .up = try d.join(&.{name(&nb[0], "bridge.read_up.{d}.weight", .{i})}, rs[i..][0..1]),
                .beta = 0.5 + 11.5 / (1 + @exp(-temp[i])),
                .emb_norm = try d.vec(name(&nb[0], "bridge.emb_norms.{d}.weight", .{i}), 0),
                .state_norm = try d.vec(name(&nb[0], "bridge.state_norms.{d}.weight", .{i}), 0),
                .hn = if (first) try d.join(&.{ "bridge.pfx_q.weight", "bridge.gate_q.weight", name(&nb[0], "bridge.ctx_mods.{d}.weight", .{i}) }, &.{}) else hear[0],
                .en = if (first) try d.join(&.{ "bridge.pfx_k.weight", "bridge.pfx_v.weight", "bridge.adj_v.weight", "bridge.gate_e.weight", name(&nb[0], "bridge.steer_e_projs.{d}.weight", .{i}) }, &.{}) else hear[1],
                .write = try d.mat(name(&nb[0], "bridge.write_projs.{d}.weight", .{i})),
                .write_scale = ws[i],
            };
            if (first) h.x = .{
                .router = try d.mat(name(&nb[0], "bridge.cluster_routers.{d}.weight", .{i})),
                .gate_bias = try d.vecOf((try d.floats("bridge.gate_biases"))[i * 512 ..][0..512]),
                .rec_bias = try d.vecOf((try d.floats("bridge.rec_gate_biases"))[(i -| 1) * 512 ..][0..512]),
                .steer = try d.join(&.{name(&nb[0], "bridge.steer_out_projs.{d}.weight", .{i})}, (try d.floats("bridge.steer_scales"))[i..][0..1]),
            };
        }
        // the corrector
        d.t = .{
            .h_norm = try d.vec("tail_corrector.h_norm.weight", 0),
            .e_norm = try d.vec("tail_corrector.embed_norm.weight", 0),
            .gu = try d.join(&.{ "tail_corrector.gate_proj.weight", "tail_corrector.up_proj.weight" }, &.{}),
            .down = try d.mat("tail_corrector.down_proj.weight"),
        };
        if (d.t.gu.rows != 2 * d.t.down.cols or d.t.gu.rows > B * 6144) return error.UnsupportedDFlash; // (b.g holds it)
        if (first) d.t.x = .{
            .l_norm = try d.vec("tail_corrector.lm_norm.weight", 0),
            .i_norm = try d.vec("bridge.innov_norm.weight", 0),
            .s_norm = try d.vec("bridge.spine_norm.weight", 0),
            .i_down = try d.mat("bridge.innov_down.weight"),
            .i_up = try d.mat("bridge.innov_up.weight"),
            .p_norm = try d.vec("tail_corrector.pfx_norm.weight", 0),
            .qkv = try d.join(&.{ "tail_corrector.pfx_q.weight", "tail_corrector.pfx_k.weight", "tail_corrector.pfx_v.weight" }, &.{}),
            .o = try d.mat("tail_corrector.pfx_o.weight"),
        };
    }

    fn toBf(x: []const f32, out: []u8) void {
        for (x, 0..) |v, i| std.mem.writeInt(u16, out[2 * i ..][0..2], @import("../pack/safetensors.zig").f32ToBf16(v), .little);
    }

    // ---- the pass ----

    fn go(d: *DSpine2, f: hal.Func, grid: [3]u32, block: u32, args: anytype) !void {
        var vals: [args.len][8]u8 align(8) = undefined;
        var p: [args.len]?*anyopaque = undefined;
        inline for (args, 0..) |a, i| {
            var v = a;
            const bytes = std.mem.asBytes(&v);
            @memcpy(vals[i][0..bytes.len], bytes);
            p[i] = &vals[i];
        }
        try d.gpu.launch(f, grid, .{ block, 1, 1 }, 0, &p);
    }

    fn flat(n: usize) [3]u32 {
        return .{ @intCast((n + 255) / 256), 1, 1 };
    }

    fn at(p: Ptr, floats_in: usize) Ptr {
        return p + 4 * floats_in;
    }

    /// out = x / rms(x) * w for rows of `width` (w repeats every `wmod` rows).
    fn norm(d: *DSpine2, x: Ptr, w: Ptr, out: Ptr, rows: usize, width: usize, wmod: usize) !void {
        try d.go(d.kn.rms, .{ @intCast(rows), 1, 1 }, 1024, .{ x, w, out, @as(u32, @intCast(width)), eps, @as(u32, @intCast(wmod)) });
    }

    /// norm for rows of H whose next multiply reads them: their int8 copy in the same launch.
    fn normQ(d: *DSpine2, x: Ptr, w: Ptr, out: Ptr, rows: usize) !void {
        const q = (try d.gpu.rowsQ(out, H, rows)) orelse return d.norm(x, w, out, rows, H, 1);
        try d.go(d.kn.rms_q, .{ @intCast(rows), 1, 1 }, 1024, .{ x, w, out, q.xq, q.xs, @as(u32, H), eps, @as(u32, 1), @as(u32, 1) });
    }

    fn silu(d: *DSpine2, x: Ptr, n: usize) !void {
        try d.go(d.kn.silu, flat(n), 256, .{ x, @as(u32, @intCast(n)) });
    }

    fn axpy(d: *DSpine2, x: Ptr, y: Ptr, out: Ptr, k: f32, n: usize) !void {
        try d.go(d.kn.axpy, flat(n), 256, .{ x, y, out, k, @as(u32, @intCast(n)) });
    }

    /// g = silu(g) * u
    fn mul(d: *DSpine2, g: Ptr, u: Ptr, n: usize) !void {
        try d.go(d.kn.mul, flat(n), 256, .{ g, u, @as(u32, @intCast(n)) });
    }

    fn conv(d: *DSpine2, x: Ptr, base: Ptr, side: u32, out: Ptr, add: bool) !void {
        const u = struct {
            fn f(v: u32) u32 {
                return v;
            }
        }.f;
        try d.go(d.kn.conv, flat(B * H), 256, .{ x, d.b.dyn, base, out, u(H), u(16), u(2), u(B), u(B), side, u(512), @as(u32, @intFromBool(add)) });
    }

    /// Tokens for positions pos + 1 .. (seven, or `early` when they are unlikely to hold) and each
    /// one's probability among its candidates; how many. wide: every token is a candidate, else
    /// the first `common` and the special ones.
    pub fn draft(d: *DSpine2, in: Input, wide: bool, out: *[B]u32, conf: *[B]f32) !usize {
        const gpu = d.gpu;
        gpu.segEnd() catch {};
        const ask = d.dice.ask;
        d.dice.made = 0;
        gpu.stepBeginAt(d.bank + @intFromBool(wide) + if (ask != null) @as(usize, dice_bank) else 0); // one graph: what changes a call is in at and out
        errdefer gpu.segAbort();
        const b = &d.b;
        const e = &d.e;
        // entry: the anchor's embedding, the auxiliary states fused into the final one
        const x = try d.gpa.alloc(f32, H);
        defer d.gpa.free(x);
        const row: [*]const u16 = @ptrCast(@alignCast(d.table.host_ptr.?));
        for (x, 0..) |*v, i| v.* = @bitCast(@as(u32, row[@as(usize, in.anchor) * H + i]) << 16);
        try gpu.put(b.ea, x);
        try gpu.put(b.ep, x);
        const pos: u32 = @intCast(in.pos);
        var nums: [at_dice]f32 = undefined;
        nums[0..4].* = .{ @bitCast(pos -| max_ctx), @bitCast(pos), @bitCast(in.row orelse 0), @bitCast(@as(u32, @intFromBool(in.row != null))) };
        var q_most: usize = 0; // candidates a row's q has at most
        if (ask) |a| { // the draws' random numbers go up with the pass's own
            q_most = if (a.params.top_k == 0) cand else @min(a.params.top_k, cand);
            nums[4..7].* = .{ sampler.ownInvT(a.params), @bitCast(a.params.top_k), a.params.top_p };
            for (0..B) |i| {
                const r = a.rnd.int(u64);
                nums[7 + 2 * i ..][0..2].* = .{ @bitCast(@as(u32, @truncate(r))), @bitCast(@as(u32, @intCast(r >> 32))) };
            }
        }
        try gpu.put(b.at, nums[0..if (ask != null) at_dice else 4]);
        try gpu.put(b.out, &.{@bitCast(in.anchor)});
        try d.go(d.kn.pick, .{ layers, 1, 1 }, 512, .{ in.picks, b.at, @as(u32, max_ctx / 4), @as(u32, AttnDev.keep_rows), b.lst, b.n_lst });
        const hp = at(in.taps, 5 * H);
        try d.norm(in.taps, e.aux_norm, b.tmp, 5, H, 5);
        try gpu.mmDev(e.aux_down, 1, b.tmp, b.lat);
        try d.silu(b.lat, 512);
        try gpu.mmDev(e.aux_up, 1, b.lat, b.md);
        try d.axpy(hp, b.md, b.o, 1, H);
        try d.norm(b.ea, e.m_e, b.cat, 1, H, 1);
        try d.norm(b.o, e.m_h, at(b.cat, H), 1, H, 1);
        try gpu.mmDev(e.eh, 1, b.cat, b.md);
        try d.norm(b.ea, e.s_e, b.cat, 1, H, 1);
        try d.norm(b.o, e.s_h, at(b.cat, H), 1, H, 1);
        try gpu.mmDev(e.s_down, 1, b.cat, b.lat);
        try d.silu(b.lat, 6 * 512);
        // the context each layer adds
        try gpu.mmDev(e.ctx, 1, in.taps, b.o);
        try d.go(d.kn.ctx, flat(5 * H), 256, .{ in.taps, b.o, e.probs, b.c5 });
        try d.norm(b.c5, e.ctx_norm, b.c5, 5, H, 1);
        for (&d.l, 0..) |*l, i| try gpu.mmDev(l.ctx, 1, at(b.c5, i * H), at(b.cx, i * H));
        try d.go(d.kn.slots, .{ H / 256, B, 1 }, 256, .{ b.ea, b.md, b.lat, e.s_up, e.slot, b.cx, b.h });
        // the GDN readers' projections of the target's last inputs
        for (d.l[2..], b.gb, [_]usize{ 0, 0, 1 }) |*l, p, w| try gpu.mmDevMany(l.g.?.bnd, 3, in.bnd[w], p);
        for (0..layers) |i| {
            try d.layer(in, i);
            if (i == hops) break;
            const next = at(b.cx, (i + 1) * H);
            if (d.design == .clusters) try d.bridge(i, next) else try d.writeback(b.o, next, 0);
        }
        // the head's best tokens a row, then the corrector one token at a time
        try d.normQ(b.h, e.norm, b.hn, B);
        if (d.t.x == null) try d.norm(b.hn, d.t.h_norm, b.hq, B, H, 1); // the state half of what tail reads, every row
        var head = d.lm_head;
        if (!wide) {
            head.rows = common;
            head.data = head.data[0 .. common * head.rowBytes()];
        }
        const V: u32 = @intCast(head.rows);
        try gpu.mmDev(head, B, b.hn, b.lg);
        try d.go(d.kn.topk, .{ B, 1, 1 }, 1024, .{ b.lg, V, @as(u32, cand), @as(f32, 32), b.ci, @as(i32, if (wide) 0 else special) });
        // one download, as ever: a drawing pass's is longer by q's candidates
        const got = d.got[0..if (ask != null) dice_rows + 2 * B * q_most else dice_head];
        for (0..early) |s| try d.tail(s);
        try gpu.get(got, b.out);
        var p: f32 = 1;
        for (got[1 + B ..][0..early]) |c| p *= c;
        const n: usize = if (p < d.min_p) early else B;
        if (n > early) {
            for (early..B) |s| try d.tail(s);
            try gpu.get(got, b.out);
        }
        for (out, conf, 0..) |*o, *c, i| {
            o.* = @bitCast(got[1 + i]);
            c.* = got[1 + B + i];
        }
        if (ask != null) {
            for (0..n) |i| {
                const k = @min(@as(u32, @bitCast(got[dice_head + i])), q_most);
                for (d.q_ids[i][0..k], d.q_w[i][0..k], 0..) |*id, *w, j| {
                    const c = got[dice_rows + 2 * B * j + 2 * i ..];
                    id.* = @bitCast(c[0]);
                    w.* = c[1];
                }
                d.dice.drawn[i] = if (k == 0) null else .{ .x = out[i], .ids = d.q_ids[i][0..k], .w = d.q_w[i][0..k] };
            }
            d.dice.made = n;
        }
        return n;
    }

    fn layer(d: *DSpine2, in: Input, i: usize) !void {
        const gpu = d.gpu;
        const b = &d.b;
        const l = &d.l[i];
        try d.normQ(b.h, l.in_norm, b.hn, B);
        try gpu.mmDev(l.conv_a, B, b.hn, b.dyn);
        try d.conv(b.hn, l.base_a, 0, b.hc, false);
        // the first design's bridge steers the queries whole and the block's own keys and values by half
        const steer = d.design == .clusters and i > 0;
        const qx = if (steer) b.hq else b.hc;
        if (steer) {
            try d.axpy(b.hc, b.steer, b.hq, 1, B * H);
            try d.axpy(b.hc, b.steer, b.o, 0.5, B * H);
            try gpu.mmDev(l.q, B, b.hq, b.qi);
            try gpu.mmDevEach(&.{ l.k, l.v }, B, b.o, &.{ b.ki, b.v });
        } else try gpu.mmDevEach(&.{ l.q, l.k, l.v }, B, b.hc, &.{ b.qi, b.ki, b.v });
        try d.go(d.kn.qk, .{ 18, B, 1 }, 256, .{ b.qi, b.ki, l.q_norm, l.q_scale, l.k_norm, b.q, b.k, b.at, @as(f32, @log(theta)) });
        const cut = in.codec != .bf16;
        const lst = at(b.lst, i * list);
        const n = at(b.n_lst, i);
        if (cut) try d.go(d.kn.kv, .{ list, 2, 1 }, 256, .{ in.k[i], in.v[i], b.wk, b.wv, lst, n, @as(u32, @intFromBool(in.codec == .int8)) });
        try d.go(d.kn.attn_part, .{ 33, 2, B }, 256, .{ b.q, b.k, b.v, if (cut) b.wk else in.k[i], if (cut) b.wv else in.v[i], b.pa, b.pst, if (cut) @as(Ptr, 0) else lst, n });
        try d.go(d.kn.attn_fin, .{ 16, B, 1 }, 256, .{ b.pa, b.pst, l.sink, b.qi, b.ao, b.st });
        try gpu.mmDev(l.o, B, b.ao, b.o);
        try gpu.mmDev(l.ad_down, B, b.o, b.lat);
        try d.silu(b.lat, B * 256);
        try gpu.mmDev(l.ad_up, B, b.lat, b.r);
        try d.axpy(b.o, b.r, b.o, 1, B * H);
        if (l.g) |*g| {
            try gpu.mmDev(g.q, B, qx, b.gq);
            try gpu.mmDevMany(g.kvzab, B, b.hc, b.gk);
            const w: usize = if (i == 4) 1 else 0;
            const z = if (g.wy) at(b.gk, 6144) else b.gk;
            const zs: u32 = if (g.wy) 10304 else 4096;
            const bs: u32 = if (g.wy) 8192 else 2048;
            try d.go(d.kn.gdn, .{ 32, 1, 1 }, 128, .{ in.state[w], b.gq, b.gk, z, zs, b.gb[i - 2], bs, @as(u32, @intCast(in.nb)), g.conv, g.dt, g.alog, g.norm, b.go, @as(u32, @intFromBool(g.wy)) });
            try gpu.mmDev(g.out, B, b.go, b.r);
            if (g.gate) |*x| {
                try gpu.mmDev(x.h_down, B, b.hc, b.lat);
                try d.go(d.kn.lat, .{ B, 1, 1 }, 128, .{ b.lat, b.st, x.s_down, x.s_bias });
                try gpu.mmDev(x.up, B, b.lat, b.hq);
                try d.go(d.kn.gate, flat(B * H), 256, .{ b.o, b.r, b.hq, x.base });
            } else try d.axpy(b.o, b.r, b.o, 1, B * H);
        }
        try d.conv(b.o, l.base_a, 1, b.h, true);
        if (d.design == .spine and i >= spine_from) try d.bridge(i - spine_from, b.zero);
        try d.normQ(b.h, l.post_norm, b.hn, B);
        try gpu.mmDev(l.conv_f, B, b.hn, b.dyn);
        try d.conv(b.hn, l.base_f, 0, b.hc, false);
        try gpu.mmDevEach(&.{ l.gate, l.up }, B, b.hc, &.{ b.g, b.u });
        try d.mul(b.g, b.u, B * 6144);
        try gpu.mmDev(l.down, B, b.g, b.o);
        try d.conv(b.o, l.base_f, 1, b.h, true);
    }

    /// Bridge i: each row's likely token as a soft embedding, passed on to the rows after it. ctx: what every row gets too.
    fn bridge(d: *DSpine2, i: usize, ctx: Ptr) !void {
        const gpu = d.gpu;
        const b = &d.b;
        const h = &d.hop[i];
        try d.normQ(b.h, h.read_norm, b.hn, S);
        try gpu.mmDevEach(&.{ h.gate, h.down }, S, b.hn, &.{ b.g, b.u });
        try d.mul(b.g, b.u, S * 384);
        try gpu.mmDev(h.up, S, b.g, b.r);
        try d.axpy(b.hn, b.r, b.hn, 1, S * H);
        if (h.x) |*x| {
            try gpu.mmDevEach(&.{ d.e.core, x.router }, S, b.hn, &.{ b.lc, b.cl });
            try d.go(d.kn.top2, .{ S, 1, 1 }, 256, .{ b.cl, d.e.toks, d.e.novel, b.ids });
            try d.go(d.kn.gather, .{ 512 / 8, S, 1 }, 256, .{ b.hn, @as(Ptr, 0), b.ids, d.lm, d.lm_rb, b.ld, @as(u32, 512) });
            try d.go(d.kn.softmax, .{ S, 1, 1 }, 512, .{ b.lc, b.ld, b.ids, h.beta, mix_min, b.ix, b.pr, b.cnt });
        } else {
            try gpu.mmDev(d.e.core, S, b.hn, b.lc);
            try d.go(d.kn.top16, .{ S, 1, 1 }, 256, .{ b.lc, h.beta, b.ix, b.pr, b.cnt });
        }
        try d.go(d.kn.embmix, .{ S, 1, 1 }, 1024, .{ b.ix, b.pr, b.cnt, d.core_emb, d.table.dev_ptr, at(b.ep, H) });
        try d.normQ(b.ep, h.emb_norm, b.hn, B);
        try gpu.mmDev(h.en, B, b.hn, b.en);
        try d.normQ(b.h, h.state_norm, b.hn, B);
        try gpu.mmDev(h.hn, B, b.hn, b.hs);
        if (h.x) |*x|
            try d.go(d.kn.spine, .{ B, 1, 1 }, 512, .{ b.hs, b.en, b.sp, x.gate_bias, x.rec_bias, b.um, b.si, @as(u32, @intFromBool(i > 0)) })
        else
            try d.go(d.kn.hear, .{ B, 1, 1 }, 512, .{ b.hs, b.en, b.um });
        try gpu.mmDev(h.write, B, b.um, b.o);
        try d.writeback(b.o, ctx, h.write_scale);
        if (h.x) |*x| try gpu.mmDev(x.steer, B, b.si, b.steer);
    }

    /// Every row of h += its RMS * scale * p + ctx.
    fn writeback(d: *DSpine2, p: Ptr, ctx: Ptr, scale: f32) !void {
        try d.go(d.kn.writeback, .{ B, 1, 1 }, 512, .{ d.b.h, p, ctx, scale });
    }

    /// Token s: row s's state corrected by the token before it, its candidates scored again.
    fn tail(d: *DSpine2, s: usize) !void {
        const gpu = d.gpu;
        const b = &d.b;
        const t = &d.t;
        const tok = at(b.out, s);
        const row = at(b.hn, s * H);
        const ff = t.gu.rows / 2;
        if (t.x) |*x| {
            try d.go(d.kn.tail_in, .{ 1, 1, 1 }, 512, .{ tok, at(b.ep, s * H), at(b.sp, s * 512), d.table.dev_ptr, d.lm, d.lm_rb, t.e_norm, x.l_norm, x.i_norm, x.s_norm, b.cat, b.tin });
            try gpu.mmDev(x.i_down, 1, b.tin, b.lat);
            try d.silu(b.lat, 384);
            try gpu.mmDev(x.i_up, 1, b.lat, b.o);
            try d.axpy(row, b.o, b.o, 1, H);
            try d.norm(b.o, t.h_norm, b.cat, 1, H, 1);
        } else try d.go(d.kn.tail_e, .{ 1, 1, 1 }, 512, .{ tok, at(b.hq, s * H), d.table.dev_ptr, t.e_norm, b.cat });
        try gpu.mmDev(t.gu, 1, b.cat, b.g);
        try d.mul(b.g, at(b.g, ff), ff);
        try gpu.mmDev(t.down, 1, b.g, b.r);
        if (t.x) |*x| {
            try d.axpy(b.o, b.r, b.o, 1, H);
            try d.norm(b.o, x.p_norm, b.r, 1, H, 1);
            try gpu.mmDev(x.qkv, 1, b.r, b.g);
            try d.go(d.kn.tail_attn, .{ 16, 1, 1 }, 128, .{ b.g, b.ks, b.vs, b.u, @as(u32, @intCast(s)) });
            try gpu.mmDev(x.o, 1, b.u, b.r);
        }
        const ids = at(b.ci, s * cand);
        try d.go(d.kn.gather, .{ cand / 8, 1, 1 }, 256, .{ if (t.x != null) b.o else row, b.r, ids, d.lm, d.lm_rb, b.sc, @as(u32, cand) });
        // a request that samples: the token is drawn on the card, where row s + 1 reads it
        if (d.dice.ask != null)
            try d.go(d.kn.dice, .{ 1, 1, 1 }, cand, .{ b.sc, ids, at(b.at, 4), b.out, @as(u32, @intCast(s)) })
        else
            try d.go(d.kn.argmax, .{ 1, 1, 1 }, 256, .{ b.sc, ids, @as(u32, cand), at(b.out, s + 1), at(b.out, 1 + B + s) });
    }

    // ---- the drafter ----

    pub fn drafter(d: *DSpine2) spec.Drafter {
        return .{ .ctx = d, .propose = propose, .prompt = prompt, .accept = accept, .observe = observe, .taps = true, .tail = 1, .confidence = confidence, .dice = &d.dice, .long = true };
    }

    fn prompt(ctx: *anyopaque, prefix: []const u32, kept: bool) void {
        const d: *DSpine2 = @ptrCast(@alignCast(ctx));
        d.row = null;
        if (d.look) |*l| { // (it compares the tokens itself)
            const o = l.specOptions().drafter;
            o.prompt.?(o.ctx, prefix, true);
        }
        if (kept and d.ready and std.mem.eql(u32, prefix, d.seen.items)) return;
        // the taps of a prefix's last positions are gone: drafts start again with the next tokens
        d.nb = 0;
        d.seen.clearRetainingCapacity();
        d.ready = true;
        d.seen.appendSlice(d.gpa, prefix) catch {
            d.ready = false;
        };
    }

    fn accept(ctx: *anyopaque, tokens: []const u32, _: []const f32) void {
        const d: *DSpine2 = @ptrCast(@alignCast(ctx));
        if (!d.ready or tokens.len == 0) return;
        d.row = @intCast(tokens.len - 1);
        d.seen.appendSlice(d.gpa, tokens) catch {
            d.ready = false;
            return;
        };
        d.take(tokens.len) catch {
            d.ready = false;
        };
    }

    /// The target's states at the last of n new tokens, into the buffers draft reads.
    fn take(d: *DSpine2, tokens: usize) !void {
        const n: usize = @min(3, tokens);
        const t = &d.taps;
        const W = t.width();
        for (0..2) |w| {
            const q = at(d.b.bnd, 3 * w * H);
            for (n..3) |j| try d.gpu.copy(at(q, (j - n) * H), at(q, j * H), H);
            if (t.on_dev) try d.gpu.copy(at(q, (3 - n) * H), t.devRow(5 + w, tokens - n), n * H) else for (0..n) |j|
                try d.gpu.put(at(q, (3 - n + j) * H), t.rows[(tokens - n + j - t.first) * W + (5 + w) * H ..][0..H]);
        }
        for ([_]usize{ 0, 1, 2, 3, 4, 7 }, 0..) |k, i| {
            const to = at(d.b.taps, i * H);
            if (t.on_dev) try d.gpu.copy(to, t.devRow(k, tokens - 1), H) else try d.gpu.put(to, t.rows[(tokens - 1 - t.first) * W + k * H ..][0..H]);
        }
        d.nb = @min(3, d.nb + n);
    }

    fn confidence(ctx: *anyopaque, out: []f32) usize {
        const d: *DSpine2 = @ptrCast(@alignCast(ctx));
        const n = @min(out.len, d.n_conf);
        @memcpy(out[0..n], d.conf[0..n]);
        return n;
    }

    /// Prompt lookup's draft, for a round DSpine2 has no input for.
    pub fn lookup(d: *DSpine2, history: []const u32, out: []u32) usize {
        d.n_conf = 0;
        d.dice.made = 0;
        if (d.look == null) d.look = spec.Lookup.init(d.gpa, B, .{}) catch return 0;
        const o = d.look.?.specOptions().drafter;
        d.looked = true;
        return o.propose(o.ctx, history, out);
    }

    fn observe(ctx: *anyopaque, accepted: usize, drafted: usize) void {
        const d: *DSpine2 = @ptrCast(@alignCast(ctx));
        if (!d.looked) return;
        const o = d.look.?.specOptions().drafter;
        o.observe.?(o.ctx, accepted, drafted);
    }

    fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const d: *DSpine2 = @ptrCast(@alignCast(ctx));
        d.n_conf = 0;
        d.dice.made = 0;
        d.looked = false;
        if (out.len == 0) return 0;
        if (!d.ready or d.nb == 0 or history.len != d.seen.items.len + 1) return d.lookup(history, out);
        const t0 = Gpu.now();
        defer d.draft_ns += Gpu.now() - t0;
        var got: [B]u32 = undefined;
        const in = (d.input(history[history.len - 1]) catch null) orelse {
            d.misses +|= 1;
            if (d.misses == 8) std.debug.print("zn: DSpine2 cannot read this chat's keys on the card ({d} tokens): prompt lookup drafts instead\n", .{history.len});
            return d.lookup(history, out);
        };
        d.misses = 0;
        const wide = for (history[history.len -| recent..]) |t| {
            if (t >= common and t < special) break true;
        } else false;
        const made = d.draft(in, wide, &got, &d.conf) catch |e| {
            std.debug.print("zn: DSpine2 stops drafting: {s}\n", .{@errorName(e)});
            d.ready = false;
            return 0;
        };
        d.drafts += 1;
        const n = @min(out.len, made);
        @memcpy(out[0..n], got[0..n]);
        d.n_conf = n;
        return n;
    }

    /// The target's state as it stands (null: a layer's KV or a GDN state is not in VRAM).
    fn input(d: *DSpine2, anchor: u32) !?Input {
        const st = d.st orelse return null;
        const dev = d.dev orelse st.dev orelse return null;
        const a = dev.ad orelse return null;
        if (anchor >= d.lm_head.rows or st.pos != d.seen.items.len) return null;
        if (a.pos != st.pos) try a.sync(st);
        if (a.stale or a.pos != st.pos) return null;
        var in: Input = .{ .anchor = anchor, .pos = st.pos, .taps = d.b.taps, .bnd = .{ d.b.bnd, at(d.b.bnd, 3 * H) }, .nb = d.nb, .k = undefined, .v = undefined, .state = undefined, .codec = if (a.i8) .int8 else if (a.nv4) .nvfp4 else .bf16 };
        for (qsa, &in.k, &in.v) |li, *k, *v| {
            const x = a.layers[li] orelse return null;
            if (!x.on) return null;
            k.* = x.k;
            v.* = x.v;
        }
        for ([_]usize{ 34, 38 }, &in.state) |li, *s| s.* = (dev.gdn[li] orelse return null).s;
        if (a.m.kb == max_ctx / 4) a.keepPicks(&qsa, d.kn.keep) catch {}; // (from the next round on)
        in.picks = a.kept_sel;
        if (d.row) |r| if (r < a.kept_n) {
            in.row = r;
        };
        return in;
    }
};
