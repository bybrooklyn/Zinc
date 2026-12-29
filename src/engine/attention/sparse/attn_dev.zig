//! attn.core for decode on the GPU (default; ZINC_GPU_ATTN=0 turns it off): norms, rope, the KV append, the
//! indexer's top groups and the attention run as five launches a layer, nothing coming back
//! mid-token. The host KV stays authoritative: each step's new rows go down in one copy
//! before the step's last download and land in the host pages after it. The device mirror
//! is rebuilt from the host when it may be stale (push, another state, a rewind, growth).
//! NVFP4 host KV is mirrored as its codes (prep encodes, attend decodes in registers);
//! ZINC_IDX_FP8=1 keeps the mirror's index keys in FP8 (the host's stay f32; opt-in,
//! default off: dominic's Vulkan-by-default change held back pending a KL check,
//! rule +0.005). What does
//! not fit in VRAM: index keys alone for every layer first (the GPU picks the groups, the
//! CPU attends; FP8 keys if f32 do not fit), whole layers in what is left (attn_fit.zig).
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../../hardware/hal.zig");
pub const B = hal.Backend;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
pub const Config = @import("../../models/qwen4/config.zig").Config;
pub const State = @import("../../models/qwen4/state.zig").State;
pub const AttnState = @import("attn.zig").AttnState;
pub const Rows = @import("../../kv_cache/pages.zig").Rows;
pub const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
pub const fit = @import("attn_fit.zig");
const memory = @import("card/memory.zig");
const copying = @import("card/copying.zig");
pub const steps = @import("card/steps.zig");
const rounds = @import("card/rounds.zig");
pub const Ptr = hal.DevPtr;

pub const Dims = struct {
    nh: usize,
    nkv: usize,
    hd: usize,
    rot: usize,
    ih: usize,
    D: usize,
    gsz: usize,
    kb: usize, // budget in groups
    eps: f32,

    pub fn of(c: *const Config) Dims {
        return .{ .nh = c.num_heads, .nkv = c.num_kv_heads, .hd = c.head_dim, .rot = c.rotary_dim, .ih = c.idx_heads, .D = c.idx_head_dim, .gsz = c.idx_group, .kb = c.idx_budget / c.idx_group, .eps = c.rms_norm_eps };
    }

    /// Shapes the kernels handle.
    pub fn ok(m: Dims) bool {
        return m.hd % 32 == 0 and m.hd <= 256 and m.nkv > 0 and m.nh % m.nkv == 0 and m.D <= 1024 and
            m.ih > 0 and m.ih <= 16 and m.scoreSmem() <= 48 << 10 and m.rot % 2 == 0 and
            m.rot <= @min(m.hd, m.D) and m.kb > 0 and m.gsz > 0 and (!hal.vulkan() or (m.ih <= 8 and m.D % 4 == 0));
    }

    /// Shared bytes of k_attn_score: 64 keys, the queries, the heads' dots.
    pub fn scoreSmem(m: Dims) usize {
        return 4 * (64 * (m.D + 1) + m.ih * (m.D + 64));
    }

    /// Metal's k_attn_score reads the keys from memory: only the queries and the heads' dots (32 KiB there).
    fn scoreSmemMetal(m: Dims) usize {
        return 4 * m.ih * (m.D + 64);
    }

    /// k_attn_score's block and dynamic shared bytes: a thread a query and group; Vulkan's a thread a group.
    pub fn scoreBlock(m: Dims) struct { threads: u32, smem: u32 } {
        if (hal.vulkan()) return .{ .threads = 64, .smem = 0 };
        return .{ .threads = @intCast(64 * m.ih), .smem = @intCast(if (hal.metal) m.scoreSmemMetal() else m.scoreSmem()) };
    }

    pub fn kvd(m: Dims) usize {
        return m.nkv * m.hd;
    }

    /// Mirror bytes a token and layer: K and V (BF16) and the group keys.
    pub fn tokBytes(m: Dims) usize {
        return 4 * m.kvd() + 4 * m.D / m.gsz;
    }

    /// Bytes of an NVFP4 head row.
    pub fn rb(m: Dims) usize {
        return nvfp4.rowBytes(m.hd);
    }

    /// Bytes of an int8 head row.
    pub fn rbI8(m: Dims) usize {
        return int8kv.rowBytes(m.hd);
    }

    pub fn shape(m: Dims, nv4: bool, f8: bool) fit.Shape {
        return .{ .nkv = m.nkv, .hd = m.hd, .D = m.D, .gsz = m.gsz, .nv4 = nv4, .i8 = false, .f8 = f8 };
    }

    /// With int8 KV (AttnDev.i8).
    pub fn shapeI8(m: Dims, f8: bool) fit.Shape {
        return .{ .nkv = m.nkv, .hd = m.hd, .D = m.D, .gsz = m.gsz, .nv4 = false, .i8 = true, .f8 = f8 };
    }

    /// u32 words of a layer's staged row: K and V (BF16), the closed group, the tail.
    pub fn stageWords(m: Dims) usize {
        return m.kvd() + 2 * m.D;
    }
};

/// ZINC_KV_VRAM_ONLY=1: decode attention runs on the mirror or not at all. A mirror that
/// cannot hold every attention layer whole is not built in part (no keys-only layers, no
/// layers on the CPU core); serve refuses a request whose mirror would not fit
/// (fitsVram) and ends one whose mirror is lost mid-reply (error.AttentionNotInVram)
/// instead of running its attention on the CPU, which at long contexts is many times
/// slower. The host KV stays authoritative either way.
pub var vram_only = false;

/// vram_only from the environment (serve and chat read it once at start).
pub fn vramOnlyFromEnv() void {
    if (libc.getenv("ZINC_KV_VRAM_ONLY")) |v| vram_only = v[0] != 0 and v[0] != '0';
    if (vram_only) std.debug.print("zn: ZINC_KV_VRAM_ONLY: decode attention on the GPU only; a request whose KV mirror does not fit in VRAM is refused\n", .{});
}

test "vramShort: fits, else the shortfall and the tokens that fit" {
    var cfg: Config = undefined; // the real model's attention shapes
    cfg.num_heads = 16;
    cfg.num_kv_heads = 2;
    cfg.head_dim = 256;
    cfg.rotary_dim = 64;
    cfg.idx_heads = 4;
    cfg.idx_head_dim = 128;
    cfg.idx_group = 4;
    cfg.idx_budget = 2048;
    cfg.rms_norm_eps = 1e-6;
    const m = Dims.of(&cfg);
    try std.testing.expect(m.ok());
    const sh = m.shape(false, false);
    const need = sh.bytes(2, std.mem.alignForward(usize, 1000 + min_room, 8 * m.gsz));
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, need + vram_keep, 0));
    try std.testing.expect(last_vram_fit == null);
    // the conversation's own mirror counts as room (it is rebuilt in place)
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, vram_keep, need));
    const short = vramShort(&cfg, 2, false, 1000, need / 2 + vram_keep, 0);
    try std.testing.expect(short > 0 and short <= need - need / 2);
    try std.testing.expect(last_vram_fit.? < 1000);
    // NVFP4 rows are smaller: more tokens fit in the same VRAM
    const bf = last_vram_fit.?;
    _ = vramShort(&cfg, 2, true, 1000 * 1000, need / 2 + vram_keep, 0);
    try std.testing.expect(last_vram_fit.? > bf);
}

test "require: only with ZINC_KV_VRAM_ONLY, only when the GPU core was asked for" {
    const was = vram_only;
    defer vram_only = was;
    vram_only = false;
    try require(null, true);
    vram_only = true;
    try std.testing.expectError(error.AttentionNotInVram, require(null, true));
    try require(null, false); // ZINC_GPU_ATTN=0: the CPU core is what was asked for
    var a: AttnDev = undefined; // non-null (never read): a mirror exists
    try require(&a, true);
}

test "Dims.ok: each kernel shape limit rejects, the boundaries accept" {
    const base: Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
    try std.testing.expect(base.ok());
    var b = base;
    b.hd = 225; // head_dim not a multiple of 32
    try std.testing.expect(!b.ok());
    b = base;
    b.hd = 288; // a multiple of 32, past the 256 the kernels handle
    try std.testing.expect(!b.ok());
    b = base;
    b.nkv = 0;
    try std.testing.expect(!b.ok());
    b = base;
    b.nh = 15; // heads not a multiple of the KV heads
    try std.testing.expect(!b.ok());
    b = base;
    b.D = 1025;
    try std.testing.expect(!b.ok());
    b = base;
    b.ih = 0;
    try std.testing.expect(!b.ok());
    b = base;
    b.ih = 17;
    try std.testing.expect(!b.ok());
    b = base;
    b.rot = 63; // odd rotary dim
    try std.testing.expect(!b.ok());
    b = base;
    b.rot = 130; // past min(hd, D) = 128
    try std.testing.expect(!b.ok());
    b = base;
    b.kb = 0;
    try std.testing.expect(!b.ok());
    b = base;
    b.gsz = 0;
    try std.testing.expect(!b.ok());
    b = base;
    b.D = 192; // every bound holds, but scoreSmem 53504 > 48K of shared memory
    try std.testing.expect(!b.ok());
    // the edges that do fit
    b = base;
    b.hd = 32;
    b.rot = 32; // rot == hd == min(hd, D)
    try std.testing.expect(b.ok());
    b = base;
    b.ih = 16;
    b.D = 32;
    b.rot = 32; // rot == D; scoreSmem 14592 fits
    try std.testing.expectEqual(!hal.vulkan(), b.ok()); // (Vulkan's k_attn_score takes 8 index queries)
    b.ih = 8;
    try std.testing.expect(b.ok());
    b = base;
    b.D = 160; // scoreSmem 44800, just under the limit
    try std.testing.expect(b.ok());
    // sizes the planner and the staging layout are built from
    try std.testing.expectEqual(@as(usize, 2176), base.tokBytes()); // 4*512 KV + 4*128/4 keys
    try std.testing.expectEqual(@as(usize, 512), base.kvd());
    try std.testing.expectEqual(@as(usize, 768), base.stageWords()); // kvd + 2*D
    try std.testing.expectEqual(nvfp4.rowBytes(256), base.rb());
    try std.testing.expectEqual(int8kv.rowBytes(256), base.rbI8());
    const sh = base.shape(true, true);
    try std.testing.expect(sh.nv4 and sh.f8 and !sh.i8 and sh.nkv == 2 and sh.hd == 256 and sh.D == 128 and sh.gsz == 4);
    const s8 = base.shapeI8(true);
    try std.testing.expect(s8.i8 and s8.f8 and !s8.nv4);
}

test "vramShort edges: no layers or an unsupported shape needs nothing; free under the keep saturates" {
    defer last_vram_fit = null;
    var cfg: Config = undefined;
    cfg.num_heads = 16;
    cfg.num_kv_heads = 2;
    cfg.head_dim = 256;
    cfg.rotary_dim = 64;
    cfg.idx_heads = 4;
    cfg.idx_head_dim = 128;
    cfg.idx_group = 4;
    cfg.idx_budget = 2048;
    cfg.rms_norm_eps = 1e-6;
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 0, false, 100000, 0, 0)); // no attention layers
    var bad = cfg;
    bad.head_dim = 255; // !Dims.ok: the CPU core's problem, never a VRAM refusal
    try std.testing.expectEqual(@as(usize, 0), vramShort(&bad, 2, false, 1000, 0, 0));
    const m = Dims.of(&cfg);
    const need = m.shape(false, false).bytes(2, std.mem.alignForward(usize, 1000 + min_room, 8 * m.gsz));
    // free below vram_keep contributes nothing; the held mirror alone can cover the need
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, vram_keep - 1, need));
    try std.testing.expect(last_vram_fit == null);
    // exactly enough room fits (inclusive); one byte less is a shortfall of one
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, need + vram_keep, 0));
    try std.testing.expectEqual(@as(usize, 1), vramShort(&cfg, 2, false, 1000, need + vram_keep - 1, 0));
    // the tokens that fit: maxTokens at that room, less the room past the context
    try std.testing.expectEqual(m.shape(false, false).maxTokens(2, need - 1) -| min_room, last_vram_fit.?);
}

test "a hand-built mirror: bytes counts whole and keys-only layers, drop and the long grant account" {
    const gpa = std.testing.allocator;
    const layers = try gpa.alloc(?Layer, 4);
    defer gpa.free(layers);
    @memset(layers, null);
    var a: AttnDev = .{ .gpa = gpa, .gpu = undefined, .m = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 }, .layers = layers, .splits = 1, .chunk = 1, .f = undefined, .combine_q = undefined };
    // nothing mirrored: no bytes, and full() holds vacuously over the null layers
    try std.testing.expectEqual(@as(usize, 0), a.bytes());
    try std.testing.expect(a.full());
    a.cap = 4096;
    layers[0] = .{ .on = true };
    layers[1] = .{ .keys = true, .kg = 1024 };
    layers[3] = .{}; // present but on neither core
    const sh = a.m.shape(false, false);
    try std.testing.expect(a.has(0) and !a.keysOn(0));
    try std.testing.expect(!a.has(1) and a.keysOn(1));
    try std.testing.expect(!a.has(2) and !a.keysOn(2) and !a.has(3) and !a.keysOn(3));
    try std.testing.expect(!a.full());
    // one whole layer's bytes plus the other layer's keys alone (scores counted once)
    try std.testing.expectEqual(sh.bytes(1, 4096) + (4096 / 4 * sh.keyRow() + 128 * 4), a.bytes());
    a.nv4 = true;
    const sh4 = a.m.shape(true, false);
    try std.testing.expectEqual(sh4.bytes(1, 4096) + (4096 / 4 * sh4.keyRow() + 128 * 4), a.bytes());
    a.nv4 = false;
    a.i8 = true;
    const shi = a.m.shapeI8(false);
    try std.testing.expectEqual(shi.bytes(1, 4096) + (4096 / 4 * shi.keyRow() + 128 * 4), a.bytes());
    a.i8 = false;
    // the long grant's replace accounting on the shared total
    const before = AttnDev.long_total.load(.monotonic);
    a.setLong(700);
    try std.testing.expectEqual(before + 700, AttnDev.long_total.load(.monotonic));
    a.setLong(200); // replace, not add: the shared total drops by the difference
    try std.testing.expect(a.long_held == 200 and AttnDev.long_total.load(.monotonic) == before + 200);
    a.releaseLong(); // gives it back and drops the mirror
    try std.testing.expect(a.long_held == 0 and AttnDev.long_total.load(.monotonic) == before);
    try std.testing.expect(a.cap == 0 and a.stale and a.bytes() == 0);
    try std.testing.expect(!a.has(0) and !a.keysOn(1) and layers[1].?.kg == 0);
    // releasing with nothing held is a no-op: the mirror is not even dropped
    a.stale = false;
    a.releaseLong();
    try std.testing.expect(!a.stale);
}

test "syncMeta clamps keys-only layers at min(pos, st.pos), and its guards leave the mirror untouched" {
    const gpa = std.testing.allocator;
    var st: State = undefined;
    @memset(std.mem.asBytes(&st), 0);
    var other: State = undefined;
    @memset(std.mem.asBytes(&other), 0);
    const layers = try gpa.alloc(?Layer, 4);
    defer gpa.free(layers);
    @memset(layers, null);
    layers[0] = .{ .keys = true, .kg = 30 };
    layers[1] = .{ .on = true, .kg = 99 };
    layers[2] = .{ .keys = true, .kg = 5 };
    var a: AttnDev = .{ .gpa = gpa, .gpu = undefined, .m = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 }, .layers = layers, .splits = 1, .chunk = 1, .f = undefined, .combine_q = undefined, .st = &st, .pos = 100, .cap = 1000, .stale = false };
    st.pos = 50; // a rewind: from 50, so kg clamps at 50/4 = 12 groups
    try a.syncMeta(&st);
    try std.testing.expect(a.pos == 50);
    try std.testing.expect(layers[0].?.kg == 12 and layers[2].?.kg == 5 and layers[1].?.kg == 99);
    layers[0].?.kg = 20;
    st.pos = 80; // growth: from is a.pos (50), not st.pos, so the clamp is still 12
    try a.syncMeta(&st);
    try std.testing.expect(a.pos == 80 and layers[0].?.kg == 12);
    // stale: nothing moves, whatever the state says
    layers[0].?.kg = 20;
    a.stale = true;
    st.pos = 90;
    try a.syncMeta(&st);
    try std.testing.expect(a.pos == 80 and layers[0].?.kg == 20);
    // no room for the next token: marked stale
    a.stale = false;
    a.cap = 10;
    try a.syncMeta(&st);
    try std.testing.expect(a.stale and a.pos == 80);
    // another state than the mirror's own: marked stale
    a.stale = false;
    a.cap = 1000;
    a.st = &other;
    try a.syncMeta(&st);
    try std.testing.expect(a.stale and a.pos == 80);
}

/// With vram_only: error.AttentionNotInVram when this step's attention has no mirror
/// (`ga` null) though the GPU core was asked for (`wanted`).
pub fn require(ga: ?*const AttnDev, wanted: bool) error{AttentionNotInVram}!void {
    if (vram_only and wanted and ga == null) return error.AttentionNotInVram;
}

/// Tokens the last fitsVram refusal said fit (for the client's message).
pub var last_vram_fit: ?usize = null;

/// VRAM short of a mirror of every attention layer whole for `tokens` tokens (and the
/// room a build adds), given `free` bytes of VRAM plus `held` (this conversation's mirror
/// now, given back when it is rebuilt); 0: it fits. Sets last_vram_fit when short.
pub fn vramShort(cfg: *const Config, layers: usize, nv4: bool, tokens: usize, free: usize, held: usize) usize {
    const m = Dims.of(cfg);
    if (!m.ok() or layers == 0) return 0;
    const f8 = idxFp8AtInit();
    const sh = m.shape(nv4, f8 and m.D % 4 == 0);
    const room_b = (free -| vram_keep) +| held;
    const need = sh.bytes(layers, std.mem.alignForward(usize, tokens + min_room, 8 * m.gsz));
    if (need <= room_b) {
        last_vram_fit = null;
        return 0;
    }
    last_vram_fit = sh.maxTokens(layers, room_b) -| min_room;
    return need - room_b;
}

/// A layer's mirror (K, V rows; group keys; the open group's sum) and its norms; on when
/// mirrored (else its core runs on the CPU).
/// keys: only its index keys mirrored (kg of them current), its core on the CPU (pick).
pub const Layer = struct { k: Ptr = 0, v: Ptr = 0, g: Ptr = 0, tail: Ptr = 0, norms: Ptr = 0, tail0: Ptr = 0, on: bool = false, keys: bool = false, kg: usize = 0 };

/// Tokens of room past the context when the mirror is (re)built (tests shrink it).
pub var min_room: usize = 1024;
/// The most tokens the mirror may hold (placement's plan, counted in BF16 rows): its
/// bytes are the mirror's budget; past it, layers on the CPU core.
pub var max_cap: usize = std.math.maxInt(usize);
/// The plan's VRAM for the mirror (placement.attn_bytes; with --long-reserve the index keys
/// at --ctx too); the larger of this and max_cap's rows is the budget.
pub var plan_grant: usize = 0;
/// GPU and CPU share the RAM (unified): the plan's share is all the mirror gets, however much the
/// GPU says is free.
pub var ram_shared = false;

/// On a Mac the mirror is a second copy of the K/V in the same memory, so it gets half of the `kv`
/// bytes the plan gives a chat (placement_mac.plan); the host's pages are the other half.
pub fn unified(kv: u64) void {
    ram_shared = true;
    plan_grant = @intCast(kv / 2);
    max_cap = @intFromBool(plan_grant > 0); // (counts as rows beside the grant: next to none; 0 is no mirror)
}

/// Past this many tokens the mirror takes long_keys of VRAM on demand (the adaptive
/// planner frees cache for it: xpf.planner) and gives it back when context is short again.
pub var long_from: usize = @import("../../memory_planner/placement.zig").working;
/// What a long context's mirror wants: every layer's f32 index keys at --ctx (keysGrant).
pub var long_keys: usize = 0;
/// VRAM the mirror leaves free (scratch allocated later); the operator's keep instead when
/// set (keepFree: the expert cache leaves that plus its band and the mirror's room).
pub var vram_keep: usize = 256 << 20;
const RowsF = struct {
    prep: hal.Func = null,
    score: hal.Func = null,
    score8: hal.Func = null,
    topk: hal.Func = null,
    attend: hal.Func = null,
    attend4: hal.Func = null,
    combine: hal.Func = null,
};
/// FP8 index keys in the mirror (ZINC_IDX_FP8=1 at init).
pub fn keepFree() usize {
    return @intCast(@import("../../memory_planner/placement.zig").keepSet() orelse vram_keep);
}
/// FP8 index keys in the mirror (opt-in ZINC_IDX_FP8=1 at init; off by default).
pub var idx_fp8 = false;

/// ZINC_IDX_FP8's word at mirror init: =0 forces f32, any other value forces FP8;
/// unset: idx_fp8 (plan's word, off by default: FP8 keys are opt-in, see the header).
pub fn idxFp8AtInit() bool {
    return if (libc.getenv("ZINC_IDX_FP8")) |v| v[0] != '0' else idx_fp8;
}
/// Keys-only layers when whole ones do not fit (ZINC_IDX_KEYS=0 at use: off, those on the CPU).
pub var keys_mode = true;
/// The lazy long grant (needLong): ON when the plan sets it (ZINC_LONG_KEYS=1; a plan with
/// --long-reserve already reserved the keys). Off by default until measured on the real model.
pub var long_on = false;
/// Selections made by pick (tests check the path ran).
pub var picks: usize = 0;
/// The mirror's VRAM budget in place of free - vram_keep (tests).
pub var budget: ?usize = null;
/// Before sizing: make `bytes` free past vram_keep if the expert cache borrowed them
/// (xadapt.mirrorGrant, ZINC_MIRROR_BORROW).
pub var grant: ?*const fn (bytes: u64, keep: u64) void = null;
/// The mirror `zn serve` keeps between requests, at most one: the last conversation's, so its
/// next request sends only the rows that changed. The first VRAM to go when anything asks.
pub var idle: ?*AttnDev = null;
/// Marks of the host rows a mirror copied (Rows.mark): never the same twice.
pub var stamps = std.atomic.Value(u64).init(0);

/// A prompt is copying the kept mirror's rows (prefill_dev): VRAM it asks for comes from the expert
/// cache first (xadapt.give), else the mirror is gone before its rows are read.
pub var lent: bool = false;

/// Free the kept mirror. True if it held VRAM. Never while its stream decodes: attach takes it out of `idle`.
pub fn dropIdle() bool {
    const a = idle orelse return false;
    idle = null;
    if (a.cap == 0) return false;
    B.syncStream(a.gpu.stream) catch {};
    a.dropMirror();
    return true;
}

pub const AttnDev = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    m: Dims,
    layers: []?Layer, // by model layer; null for the others
    cap: usize = 0, // tokens the mirror holds
    not_whole: usize = std.math.maxInt(usize), // from this length on the card has no room for every layer
    meta: Ptr = 0, // [n_tok, -, -, -, cos, sin, cos2, sin2]
    scores: Ptr = 0,
    sel: Ptr = 0,
    q: Ptr = 0,
    part: Ptr = 0,
    stage: Ptr = 0,
    host_meta: []f32 = &.{},
    host_stage: []u32 = &.{},
    ring: hal.HostRing = .{},
    splits: usize,
    chunk: usize,
    // prep, score, topk, attend, combine; prepq, score8, attend4, key8, attend8
    f: [10]hal.Func,
    combine_q: hal.Func,
    nv4: bool = false, // the mirror's K/V are NVFP4 (the host's codec at build)
    i8: bool = false, // the mirror's K/V are int8
    f8: bool = false, // its index keys are FP8
    f8_cfg: bool = false, // asked for (else FP8 only when f32 keys do not fit)
    iqd: Ptr = 0, // a keys-only layer's index queries (pick)
    keys_ok: bool = true, // keys-only layers allowed (batch_dev's mirrors: no)
    long_held: usize = 0, // VRAM taken past long_from (0: none)
    // looked up lazily (null: the kernels above): score2, score2_8, topl, topf
    g2: [4]hal.Func = @splat(null),
    // FlashDecoding-GQA attend (null: per-head f[3/7/9]): bf16, nvfp4, int8
    gqa: [3]hal.Func = @splat(null),
    // Batched speculative-round kernels: prep_n, score_n, topk_n, attend_gqa_n, attend4_gqa_n, attend8_gqa_n, combine_n
    batch_k: [7]hal.Func = @splat(null),
    cs: Ptr = 0, // the two-level top-k's candidates: scores, then indices
    // the groups the last step's or round's rows picked at these model layers, for a drafter that reads the same ones
    watch: []const usize = &.{},
    kept_sel: Ptr = 0, // [watch][keep_rows][kb]
    kept_n: usize = 0, // rows it holds
    keep_f: hal.Func = null,
    row: usize = 0, // the row layerAt runs
    kst: Ptr = 0, // a page of f32 keys on the way to FP8
    stale: bool = true,
    off: bool = false, // building failed (out of VRAM): the CPU core until the next push
    st: ?*const State = null,
    pos: usize = 0, // the position the mirror takes next
    kept: bool = false, // stale only because the host may have moved on (hostMoved): its rows are sound
    stamp: u64 = 0, // the host rows' mark at the last build
    sent: usize = 0, // the token rows a layer the last build sent (tests, ttft)
    /// VRAM this mirror may take (several conversations' mirrors share the budget).
    limit: usize = std.math.maxInt(usize),
    /// Tokens it may hold in place of max_cap (an MTP head's mirror: its own plan).
    own_cap: ?usize = null,
    // a speculative round's tokens: a meta and a staged row set each (made on use)
    rcap: usize = 0,
    metas: Ptr = 0,
    stages: Ptr = 0,
    r_q: Ptr = 0,
    r_sel: Ptr = 0,
    r_part: Ptr = 0,
    r_scores: Ptr = 0,
    r_scores_cap: usize = 0,
    host_metas: []f32 = &.{},
    host_stages: []u32 = &.{},
    rring: hal.HostRing = .{},
    // batched rounds (layerRows, CUDA only): per-row q, selection, scores and partials
    rf: RowsF = .{},
    rows_on: bool = false,
    bcap: usize = 0, // rows rq/rsel/rpart/rscores hold
    rscores_n: usize = 0, // floats a row of rscores holds (cap/gsz at allocation)
    rq: Ptr = 0,
    rsel: Ptr = 0,
    rpart: Ptr = 0,
    rscores: Ptr = 0,

    pub const keep_rows = 16;

    /// Keep the groups each row picks at these model layers from here on (f: ds2_keep).
    pub fn keepPicks(a: *AttnDev, at: []const usize, f: hal.Func) !void {
        if (a.kept_sel != 0) return;
        a.kept_sel = try a.gpu.allocF32(at.len * keep_rows * a.m.kb);
        a.keep_f = f;
        a.watch = at;
    }

    /// Scores a block of the first top-k level (matvec.cu TK_CH).
    pub const tk_ch = 8192;
    /// Groups past which the top-k runs in two levels (one block is ~0.44 ms at 1M).
    pub var two_from: usize = 2 * tk_ch;
    /// Groups from which score2 runs (shorter: the old kernel, 0.009 against 0.018 ms at 8K).
    pub var score2_from: usize = tk_ch;

    /// Long grants held over every mirror (xadapt.reserve).
    pub var long_total: std.atomic.Value(usize) = .init(0);

    /// Long grants taken (tests).
    pub var long_takes: usize = 0;

    /// Layer li's K and V on the card, and how many leading rows (of n) the host still has as the
    /// mirror copied them (rows 0: none to use).
    pub const Prefix = struct { k: Ptr, v: Ptr, rows: usize };

    /// Rows a layer attends at once in a round (half a MB of partials each).
    pub const part_rows = 32;

    // A chat's attention memory on the card: made, grown, given back (card/memory.zig)
    pub const keepSel = memory.keepSel;
    pub const init = memory.init;
    pub const forModel = memory.forModel;
    pub const deinit = memory.deinit;
    pub const free = memory.free;
    pub const hostMoved = memory.hostMoved;
    pub const dropMirror = memory.dropMirror;
    pub const reserve = memory.reserve;
    pub const topBlocks = memory.topBlocks;
    pub const twoLevel = memory.twoLevel;
    pub const ready = memory.ready;
    pub const readyFor = memory.readyFor;
    pub const bytes = memory.bytes;
    pub const needLong = memory.needLong;
    pub const takeLong = memory.takeLong;
    pub const releaseLong = memory.releaseLong;

    // What a chat's memory on the card lacks, sent there (card/copying.zig)
    pub const setLong = copying.setLong;
    pub const keysOn = copying.keysOn;
    pub const has = copying.has;
    pub const full = copying.full;
    pub const kvRows = copying.kvRows;
    pub const build = copying.build;
    pub const keptRows = copying.keptRows;
    pub const soundFor = copying.soundFor;
    pub const prefix = copying.prefix;
    pub const upLayer = copying.upLayer;
    const upRows = copying.upRows;
    pub const upKeys8 = copying.upKeys8;
    pub const upKeys = copying.upKeys;
    pub const pick = copying.pick;
    pub const sync = copying.sync;
    pub const syncMeta = copying.syncMeta;

    // Attention for one written token (card/steps.zig)
    pub const begin = steps.begin;
    pub const keysOff = steps.keysOff;
    pub const setMeta = steps.setMeta;
    pub const layer = steps.layer;
    pub const layerWithQuant = steps.layerWithQuant;
    pub const prep = steps.prep;
    pub const select = steps.select;
    pub const attend = steps.attend;
    pub const attendWithQuant = steps.attendWithQuant;
    pub const send = steps.send;
    pub const land = steps.land;
    pub const metaWords = steps.metaWords;
    pub const freeRows = steps.freeRows;
    pub const freeRound = steps.freeRound;

    // Attention for several rows at once: rounds and chunks (card/rounds.zig)
    pub const loadRows = rounds.loadRows;
    pub const ensureRows = rounds.ensureRows;
    pub const roundBufs = rounds.roundBufs;
    pub const roundBytes = rounds.roundBytes;
    pub const beginRound = rounds.beginRound;
    pub const restartTail = rounds.restartTail;
    pub const landNode = rounds.landNode;
    pub const layerAt = rounds.layerAt;
    pub const layerRows = rounds.layerRows;
    pub const layerRange = rounds.layerRange;
    pub const sendRound = rounds.sendRound;
};
