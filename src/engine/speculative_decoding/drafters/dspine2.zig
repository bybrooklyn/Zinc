//! DSpine2 block drafter (`gen` and `serve` `--dflash DIR` on a checkpoint with a dspine2_config): five layers that
//! read the target's own attention KV (layers 23, 27, 31, 35, 39) and GDN states (34 and 38) and draft
//! seven tokens in one pass, then a small corrector that picks them one by one. Tencent published two designs
//! under this name (dspine2_design.zig); both run here, on the same layers.
//!
//! After Tencent's sglang_dspine (Apache License 2.0, Copyright Tencent): bind_target_vocab_and_pack
//! and forward_draft_step in models/qwen4_dspine2.py; the kernels are in engine/hardware/nvidia/kernels/dspine2.cuh.
//!
//! The target has consumed positions 0..p-1 and sampled the anchor (position p). The pass reads the KV
//! mirror's rows below p (past 2048 tokens the ones the target's own attention picked at p-1, and the last
//! 512), the GDN states after p-1 and the taps of the last three positions (taps.zig); nothing is kept
//! between proposals. CUDA and Vulkan (the second design only there); the weights are int8 in VRAM, the
//! target's embedding table a page-locked host copy the kernels read single rows of.
const std = @import("std");
pub const Mat = @import("../../hardware/cpu/mat.zig").Mat;
pub const Checkpoint = @import("../../models/qwen4/checkpoint.zig").Checkpoint;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const hal = @import("../../hardware/hal.zig");
pub const Taps = @import("taps.zig").Taps;
const Dev = @import("../../text_generation/one_step/devstep.zig").Dev;
pub const AttnDev = @import("../../attention/sparse/attn_dev.zig").AttnDev;
const State = @import("../../models/qwen4/state.zig").State;
const KvCodec = @import("../../models/qwen4/state.zig").KvCodec;
const spec = @import("../spec.zig");
const mv_spec = @import("../../hardware/nvidia/mv_spec.zig");
const sampler = @import("../../text_generation/choosing_words/sampler.zig");
const designs = @import("dspine2_design.zig");
const loading = @import("dspine2/loading.zig");
const steps = @import("dspine2/steps.zig");
const drafting = @import("dspine2/drafting.zig");
const chat = @import("dspine2/chat.zig");
pub const Ptr = hal.DevPtr;

pub const H = 2048;
pub const B = 7;
pub const S = B - 1; // rows that predict an embedding for the row after them
pub const layers = 5;
pub const hops = layers - 1; // bridges, at most: one after each layer but the last
pub const spine_from = 3; // the second design's two are inside this layer and the next
pub const qsa = [layers]usize{ 23, 27, 31, 35, 39 }; // the target layers whose KV a layer reads
pub const gdn = [layers]?usize{ null, null, 34, 34, 38 }; // and whose GDN state (the first of them read only)
/// Taps: the inputs of layers 20, 24, 28, 32, 36 (the auxiliary states), of GDN layers 34 and 38, and
/// the final mix (the last layer's id).
pub const tap_layers = [_]usize{ 19, 23, 27, 31, 35, 33, 37, 39 };
pub const cand = 1024; // tokens a row the corrector scores
pub const core = 8192; // tokens the bridge always scores
pub const max_ctx = 2048; // target positions a layer reads
pub const list = 2052; // ... at most, a tail that starts at a group too (dspine2.cuh DS2_LIST)
pub const eps: f32 = 1e-6;
pub const theta: f32 = 1e7;
pub const mix_min: f32 = 1e-4; // bridge probabilities under this are left out of the predicted embedding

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
    all: []const Mat, // q and kvzab: one upload, q first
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
    mul_q: hal.Func,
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
    mv5: hal.Func,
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
pub const kernel_names = .{ .{ "rms_q", "k_group_rms_q" }, .{ "rms", "k_group_rms" }, .{ "conv", "k_df_conv" }, .{ "mul", "k_silu_mul" }, .{ "mul_q", "k_silu_mul_q" }, .{ "silu", "ds2_silu" }, .{ "axpy", "ds2_axpy" }, .{ "ctx", "ds2_ctx" }, .{ "slots", "ds2_slots" }, .{ "qk", "ds2_qk" }, .{ "kv", "ds2_kv" }, .{ "keep", "ds2_keep" }, .{ "pick", "ds2_pick" }, .{ "attn_part", "ds2_attn_part" }, .{ "attn_fin", "ds2_attn_fin" }, .{ "gdn", "ds2_gdn" }, .{ "lat", "ds2_lat" }, .{ "gate", "ds2_gate" }, .{ "top2", "ds2_top2" }, .{ "gather", "ds2_gather" }, .{ "softmax", "ds2_softmax" }, .{ "embmix", "ds2_embmix" }, .{ "spine", "ds2_spine" }, .{ "mv5", "ds2_mv5" }, .{ "writeback", "ds2_writeback" }, .{ "topk", "ds2_topk" }, .{ "tail_in", "ds2_tail_in" }, .{ "tail_attn", "ds2_tail_attn" }, .{ "argmax", "ds2_argmax" }, .{ "dice", "ds2_dice" }, .{ "top16", "ds2_top16" }, .{ "hear", "ds2_hear" }, .{ "tail_e", "ds2_tail_e" } };

/// The kernels of the first design alone (CUDA's; the second runs on Vulkan too).
fn firstOnly(comptime name: []const u8) bool {
    for ([_][]const u8{ "ds2_lat", "ds2_gate", "ds2_top2", "ds2_softmax", "ds2_spine", "ds2_tail_in", "ds2_tail_attn" }) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// What a pass reads of the target (all in VRAM but the token).
pub const early = 3; // tokens before a look at their probabilities
/// The graphs of a pass that draws its guesses (ds2_dice in place of ds2_argmax), this far past the
/// other's banks.
pub const dice_bank = 200;
/// A drawing pass's numbers in b.out (ds2_dice): the usual 2B + 2, a count of q's candidates a row,
/// then the candidates.
pub const dice_head = 2 * B + 2;
pub const dice_rows = dice_head + B;
pub const dice_out = dice_rows + 2 * B * cand;
/// b.at: the pass's four numbers, then ds2_dice's (1 / temperature, top_k, top_p, two a row's random).
pub const at_dice = 4 + 3 + 2 * B;
// Ids past `common` are other scripts and the special tokens (`special` .. + 127): nearly none of
// English text or code (0.1%). recent: tokens without one before they are left out.
pub const common = 96000;
pub const special = 247960;
pub const recent = 256;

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
    model: ?*const @import("../../models/qwen4/model.zig").Model = null, // and its model: n-gram rows are read while the pass runs
    dev: ?*Dev = null, // its device step, when the State does not name it (the server's)
    base: ?*DSpine2 = null, // a view: base's weights and scratch, a conversation of its own
    bank: usize = @import("../checking/round_dev.zig").draft_bank,
    mats: std.ArrayList(Mat) = .empty, // resident, to forget at the end
    owned: std.ArrayList(Ptr) = .empty,
    table: hal.HostRing = .{}, // the embedding table
    core_emb: Ptr = 0,
    lm: Ptr = 0, // the target's lm_head rows (int8, a scale per 64)
    lm_rb: u32 = 0,
    lm_head: Mat,
    q4: bool = false, // (fourBit)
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
    got: []f32 = &.{}, // the pass's download: page-locked and mapped, so a kernel writes it (handoff.zig)
    ring: hal.HostRing = .{}, // got's memory (the base's)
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
        if (d.ring.host_ptr != null) {
            d.gpu.hand.unmap(d.ring);
            hal.Backend.freeHostRing(&d.ring);
        }
        d.seen.deinit(d.gpa);
        d.ckpt.deinit();
        d.arena.deinit();
        d.gpa.destroy(d);
    }

    /// The layers' matrices in 4-bit: under CUDA unless ZINC_DS2_4BIT=0. Elsewhere it is not tried yet: only with ZINC_DS2_4BIT=1.
    /// (0.5% fewer tokens a round than int8, each round 0.4 ms shorter, 204 MB less.)
    pub fn fourBit() bool {
        if (std.c.getenv("ZINC_DS2_4BIT")) |v| return std.mem.eql(u8, std.mem.span(v), "1");
        return !hal.metal and !hal.hip and hal.api == .cuda;
    }

    /// VRAM a checkpoint takes: its matrices in int8 (or most in 4-bit), the rest and the buffers (~70 MB of logits, KV rows).
    pub fn gpuBytes(file: u64) u64 {
        const int8 = file / 2 + file / 60 + 84 * 1024 * 1024;
        return if (fourBit()) int8 - file / 100 * 19 else int8;
    }

    // ---- weights ----

    // ---- the pass ----

    // ---- the drafter ----

    pub fn drafter(d: *DSpine2) spec.Drafter {
        return .{ .ctx = d, .propose = propose, .prompt = prompt, .accept = accept, .observe = observe, .taps = true, .tail = 1, .confidence = confidence, .dice = &d.dice, .long = true };
    }

    // DSpine2's file on its way to the card (dspine2/loading.zig)
    pub const load = loading.load;
    pub const view = loading.view;
    pub const alloc = loading.alloc;
    const name = loading.name;
    pub const floats = loading.floats;
    pub const vec = loading.vec;
    pub const vecOf = loading.vecOf;
    pub const raw = loading.raw;
    pub const rawOf = loading.rawOf;
    pub const four = loading.four;
    pub const up = loading.up;
    pub const group = loading.group;
    pub const matOf = loading.matOf;
    pub const mat = loading.mat;
    pub const join = loading.join;
    pub const weights = loading.weights;

    // DSpine2's kernels, one call each (dspine2/steps.zig)
    pub const toBf = steps.toBf;
    pub const go = steps.go;
    pub const flat = steps.flat;
    pub const at = steps.at;
    pub const norm = steps.norm;
    pub const normQ = steps.normQ;
    pub const silu = steps.silu;
    pub const axpy = steps.axpy;
    pub const mul = steps.mul;
    pub const mulRows = steps.mulRows;
    pub const conv = steps.conv;

    // A draft: from the last word to the next few (dspine2/drafting.zig)
    pub const draft = drafting.draft;
    pub const readAhead = drafting.readAhead;
    pub const contexts = drafting.contexts;
    pub const layer = drafting.layer;
    pub const bridge = drafting.bridge;
    pub const writeback = drafting.writeback;
    pub const tail = drafting.tail;

    // The drafter as a chat uses it: prompt, accepted words, proposals (dspine2/chat.zig)
    pub const prompt = chat.prompt;
    const accept = chat.accept;
    pub const take = chat.take;
    const confidence = chat.confidence;
    pub const lookup = chat.lookup;
    pub const observe = chat.observe;
    pub const propose = chat.propose;
    pub const input = chat.input;
};
