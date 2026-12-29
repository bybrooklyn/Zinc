//! Where the weights and caches go, decided once from free VRAM, free RAM and the model's
//! sizes. VRAM, in order: the int8 trunk, the MTP head's matrices and mirror (asked for:
//! they take mirror tokens), the GPU attention mirror for 16K tokens, the head's routed
//! experts when asked for (one resident layer, ~0.4 GiB, before the mirror's rest, but
//! only after a minimum expert cache is reserved beside the 16K: below that they stay
//! on the host), the mirror for the rest of the working context, the trunk's upgrade (bf16 > tiered > int8; real-model
//! KL vs bf16 ~0.001 / 0.0167 / 0.027), then the experts: the cache up to cache_first slots
//! a layer, past that whole layers resident. RAM: the experts' copy, the session slots, the PLE cache.
//! The adaptive runtime (xadapt: a budget as VRAM frees) may grow 1-7 slots a layer in
//! 64 MB grains (Want.adaptive); the startup plan and every other caller keep min_slots
//! in 256 MB steps. That exception is unmeasured on the real model (`zn bench xcache`).
//! --ctx is a cap, not a reservation: everything is sized for min(ctx, working).
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;

pub const Tier = enum { int8, tiered, bf16 };
pub const MiB = 1 << 20;
pub const GiB = 1 << 30;

/// VRAM kept free for the desktop and scratch (above offload's 512 MB upload reserve).
pub const headroom: u64 = 700 * MiB;
/// RAM kept free for the rest of the system.
pub const ram_margin: u64 = 4 * GiB;
/// Free RAM the experts' copy leaves. Smaller than ram_margin: file-mapped experts in use
/// take the same RAM as page cache, and the copy drops the file's cached pages as it goes.
pub const copy_margin: u64 = 2 * GiB;
/// Fewer expert-cache slots a layer than this serve too little to pay (3-4 measured no
/// speedup with the old LRU, docs/21; `zn bench xcache` puts 8 at ~20% of expert uses).
/// The adaptive runtime alone (Want.adaptive) may use 1-7: it grows from 0 as VRAM frees
/// and shrinks again in one poll, so a few slots beat none while VRAM is transiently low.
/// Unmeasured on the real model: `zn bench xcache` should price 1-7 slots before any default changes.
pub const min_slots = 8;
/// Slots a layer the cache fills before whole layers go resident: a layer's last experts
/// serve little (docs/09: the busiest 25% take 81% of a document's choices), while a
/// resident layer also skips its CPU handoff.
pub const cache_first = 96;

/// Whole resident layers for `slots` expert slots of VRAM (the rest is the cache).
pub fn residentFor(slots: u64, layers: usize, experts: usize, first: usize) usize {
    if (slots >= layers * experts) return layers;
    const cf = @min(first, experts - 1);
    if (slots <= cf * layers) return 0;
    return @intCast(@min(layers, (slots - cf * layers) / (experts - cf)));
}
/// Context the attention mirror gets before the trunk goes above int8.
pub const mirror_first = 16384;
/// Context the plan sizes for when --ctx is larger: longer conversations put mirror layers
/// on the CPU (attn_fit) and their KV grows in pages as it goes. The mirror itself is
/// sized for `need` (gen) or the working context, and grown on demand in attn_dev.
pub const working = 32768;

pub const Sizes = struct {
    trunk: [3]u64, // VRAM by Tier
    mirror_tok: u64, // attention mirror bytes a token, all attention layers
    mirror_tok_i8: u64 = 0, // the same in int8 KV (0: sizes as bf16)
    mirror_tok_nv4: u64 = 0, // the same in nvfp4 KV (0: sizes as bf16)
    mirror_align: usize = 8, // the mirror's capacity rounds up to this many tokens
    mtp_dense: u64, // the MTP head's int8 matrices
    mtp_tok: u64, // its one-layer mirror a token
    mtp_tok_i8: u64 = 0, // the same in int8 KV (0: the head's mirror stays bf16)
    mtp_tok_nv4: u64 = 0, // the same in nvfp4 KV (0: the head's mirror stays bf16)
    mtp_experts: u64 = 0, // its routed experts as one resident layer (mtp_x.zig)
    slot: u64, // an expert in the VRAM cache
    layers: usize,
    experts: usize,
    experts_file: u64,
    conv_tok: u64, // a conversation's RAM a token (KV)
    conv_fixed: u64, // and its recurrent state (twice)
    keys_tok: u64 = 0, // every attention layer's f32 index keys (and scores) a token
    gather: u64 = 0, // prefill's gathered K/V, VRAM (and as much pageable RAM staging)
};

/// Past the working context the mirror wants every layer's index keys at --ctx (docs/35:
/// keys-only layers): taken from the experts' share when a conversation gets there
/// (attn_dev's lazy grant), or at startup with --long-reserve.
pub fn keysGrant(z: Sizes, ctx: usize) u64 {
    return (@as(u64, ctx) +| 2048) *| z.keys_tok; // saturates: a config's ctx may be anything
}

/// Qwen4-35B-A3B from real-model runs: trunk 4.31 GiB bf16 / 3.46 tiered / 2.21 int8;
/// 10 attention layers of 2 KV heads x 256 (BF16) plus index keys (128 dims a 4-token
/// group, assumed); 40 layers x 256 experts of 1,359,872 B in VRAM (BP3/Q4 tiles); 12.97 GiB of
/// bitplane experts; ~60 MiB of GDN state.
pub const qwen4: Sizes = .{
    .trunk = .{ 2263 * MiB, 3543 * MiB, 4413 * MiB },
    .mirror_tok = 10 * (2048 + 128),
    .mirror_tok_i8 = 10 * (1152 + 128),
    .mirror_tok_nv4 = 10 * (640 + 128),
    .mirror_align = 32,
    .mtp_dense = 70 * MiB + 66 * MiB, // + the 32K draft vocabulary's lm_head rows
    .mtp_tok = 2048 + 128,
    .mtp_tok_i8 = 1152 + 128,
    .mtp_tok_nv4 = 640 + 128,
    .mtp_experts = 256 * 1_622_016,
    .slot = 1_359_872,
    .layers = 40,
    .experts = 256,
    .experts_file = 13281 * MiB,
    .conv_tok = 10 * 2048,
    .conv_fixed = 120 * MiB,
    .keys_tok = 10 * 128 + 1,
    .gather = 512 * MiB,
};

pub const Want = struct {
    ctx: usize = 1 << 20,
    sessions: usize = 1,
    mtp: bool = false,
    mtp_auto: bool = false, // nobody asked for the head: planned only with its experts in VRAM too
    dflash: u64 = 0, // the DFlash2 drafter's int8 VRAM (gen --dflash; 0: none)
    dflash_bf16: u64 = 0, // the same drafter in BF16 (0: unavailable or disabled)
    gpu_attn: bool = true,
    trunk: enum { auto, bf16, q8 } = .auto, // ZINC_GPU_WEIGHTS
    xcache_mb: ?u64 = null, // ZINC_XCACHE_MB pins it
    xres_layers: ?usize = null, // ZINC_XRES_LAYERS pins it
    experts_ram: ?bool = null, // ZINC_EXPERTS_RAM
    ple: u64 = 0, // what the PLE cache would hold (0: none)
    need: ?usize = null, // the context this run can reach (gen): the mirror past it goes to experts
    long_reserve: bool = false, // --long-reserve / ZINC_LONG_RESERVE=1: keys and gather at startup
    kv: enum { bf16, nvfp4, int8 } = .bf16, // the KV codec the mirror is sized for (--kv)
    mirror_ctx: ?usize = null, // ZINC_MIRROR_CTX: tokens the plan reserves for the mirror (it grows past them)
    borrow: bool = false, // the cache may hold the mirror's unbuilt room (xadapt.borrow)
    lends: bool = false, // serve, whose adapter takes that room back: borrow unless ZINC_MIRROR_BORROW=0 (CUDA; the others are not measured)
    slots_only: bool = false, // no whole layers unless all of them fit (serve with trellis experts, whose slots start full: +13 to 24% tok/s)
    adaptive: bool = false, // xadapt's runtime budgets: 1-7 slots a layer, 64 MB grains (never the startup plan)
    keep: ?u64 = null, // VRAM left free for other programs (keepSet): planned as if taken
    xcache_max: ?u64 = null, // most VRAM the routed experts hold, slots and resident layers (cacheMax)

    pub fn fromEnv(w: Want) Want {
        var o = w;
        if (o.keep == null) o.keep = envMiB("ZINC_VRAM_KEEP_MB");
        if (o.xcache_max == null) o.xcache_max = envMiB("ZINC_XCACHE_MAX_MB") orelse shared_max;
        if (env("ZINC_GPU_WEIGHTS")) |v| o.trunk = if (std.mem.eql(u8, v, "bf16")) .bf16 else if (std.mem.eql(u8, v, "q8")) .q8 else .auto else if (@import("../text_generation/many_chats/exact.zig").on()) o.trunk = .q8;
        if (env("ZINC_XCACHE_MB")) |v| o.xcache_mb = std.fmt.parseInt(u64, v, 10) catch o.xcache_mb;
        if (env("ZINC_XRES_LAYERS")) |v| o.xres_layers = std.fmt.parseInt(usize, v, 10) catch o.xres_layers;
        if (env("ZINC_EXPERTS_RAM")) |v| o.experts_ram = !std.mem.eql(u8, v, "0");
        if (env("ZINC_GPU_ATTN")) |v| o.gpu_attn = !std.mem.eql(u8, v, "0");
        if (env("ZINC_LONG_RESERVE")) |v| o.long_reserve = !std.mem.eql(u8, v, "0");
        if (env("ZINC_MIRROR_BORROW")) |v| o.borrow = !std.mem.eql(u8, v, "0") else if (o.lends and lendsHere()) o.borrow = true;
        if (env("ZINC_MIRROR_CTX")) |v| o.mirror_ctx = std.fmt.parseInt(usize, v, 10) catch null;
        if (env("ZINC_KV")) |s| {
            if (std.mem.eql(u8, s, "int8")) o.kv = .int8 else if (std.mem.eql(u8, s, "nvfp4")) o.kv = .nvfp4;
        }
        return o;
    }
};

/// CUDA: the one with every kernel (mirror lending, int8 K/V).
pub fn lendsHere() bool {
    const hal = @import("../hardware/hal.zig");
    return !hal.metal and !hal.hip and !hal.vulkan();
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return if (libc.getenv(name)) |v| std.mem.span(v) else null;
}

/// A size in MiB ("3072"; "3G" too), bytes; null if unset or unreadable.
fn envMiB(name: [*:0]const u8) ?u64 {
    return parseSize(env(name) orelse return null);
}

/// VRAM the operator keeps free for other programs (issue 74), null: unset. serve resolves
/// --vram-keep, ZINC_VRAM_KEEP_MB and config.json's vram_keep_mib into want.keep; other
/// commands read the environment. Set, it is the runtime margin (xadapt.keepFor) and
/// everything sized at start plans around it as if another program held it.
pub fn keepSet() ?u64 {
    return want.keep orelse envMiB("ZINC_VRAM_KEEP_MB");
}

/// keepSet, 0 when unset: what start-time sizing takes off free VRAM.
pub fn keepBytes() u64 {
    return keepSet() orelse 0;
}

/// Free VRAM past keepBytes, used by prefill and decode planners alike.
pub fn avail(gpu: *const @import("../hardware/gpu.zig").Gpu) u64 {
    return gpu.freeVram() -| keepBytes();
}

/// On a Mac the card's memory is the computer's own: a cache of experts there would be a second copy
/// of file pages, and one macOS cannot drop (placement_mac.zig). None, unless asked for.
const shared_max: ?u64 = if (@import("builtin").os.tag.isDarwin()) 0 else null;

/// Most VRAM the routed experts may hold, the cache's slots and resident layers together
/// (--expert-cache-max, ZINC_XCACHE_MAX_MB, config's expert_cache_max_mib), null: no cap.
pub fn cacheMax() ?u64 {
    return want.xcache_max orelse envMiB("ZINC_XCACHE_MAX_MB") orelse shared_max;
}

pub const Plan = struct {
    vram: ?u64 = null, // free at planning; null: no GPU
    keep: u64 = 0, // of it, left for other programs (Want.keep)
    xcache_max: ?u64 = null, // the experts' VRAM cap (Want.xcache_max)
    ram: ?u64 = null, // null: unknown
    tier: Tier = .int8,
    trunk_bytes: u64 = 0,
    trunk_fits: bool = true,
    attn_cap: usize = 0, // tokens the mirror may hold
    attn_bytes: u64 = 0,
    attn_full: bool = false, // covers the working context
    gather_bytes: u64 = 0, // prefill's gathered K/V past the working context
    ctx: usize = 0, // the cap (--ctx)
    mtp_bytes: u64 = 0, // the head's matrices and mirror, and its experts if mtp_x
    mtp_x: bool = false, // the head's experts in VRAM (drafts never wait on the CPU)
    dflash_bytes: u64 = 0, // the DFlash2 drafter's (0: none, or no room)
    dflash_bf16: bool = false, // its weights in BF16 (else int8)
    dflash_bf16_kept_int8: bool = false, // BF16 fit, but would have left no experts in VRAM
    mtp_cap: usize = 0, // tokens the head's mirror holds (its own, not attn_cap)
    xres_layers: usize = 0, // layers with every expert in VRAM (no CPU experts)
    xres_bytes: u64 = 0,
    xcache_mb: u64 = 0,
    xcache_slots: usize = 0, // a layer
    xcache_total: usize = 0, // every layer's slots (xcache_slots x rest)
    xcache_pinned: bool = false,
    experts_ram: bool = false,
    session_bytes: u64 = 0,
    ple_bytes: u64 = 0,
    experts_tier: u64 = 0, // not all in RAM: bytes of the hottest experts kept (xtier.zig)
    experts_bytes: u64 = 0, // the experts file
};

/// The mirror's capacity once it holds `n` tokens (attn_dev's growth rule).
pub fn mirrorCap(n: usize, al: usize) usize {
    return std.mem.alignForward(usize, n + @max(1024, n / 4), al);
}

pub fn plan(z: Sizes, free_vram: ?u64, free_ram: ?u64, w: Want) Plan {
    var p: Plan = .{ .vram = free_vram, .ram = free_ram, .ctx = w.ctx };
    if (free_vram) |v| vram(&p, z, v, w);
    if (w.mtp and w.mtp_auto and !p.mtp_x) {
        // (on the host its experts cost more than the drafts give, and its matrices hold cache room)
        var o = w;
        o.mtp = false;
        return plan(z, free_vram, free_ram, o);
    }
    if (free_ram) |r| ram(&p, z, r, w);
    return p;
}

fn vram(p: *Plan, z: Sizes, free_vram: u64, w: Want) void {
    // the operator's keep is planned as if another program held it (zn started second)
    p.keep = w.keep orelse 0;
    p.xcache_max = w.xcache_max;
    const v = free_vram -| p.keep;
    // the mirror for the first 16K tokens comes before the trunk's upgrade (CPU attention
    // at 8K measured 37 tok/s against 50 on the GPU), the rest of the context after it.
    // The mirror is sized in the session's KV codec (--kv int8: fewer bytes a token).
    const mtok: u64 = switch (w.kv) {
        .int8 => if (z.mirror_tok_i8 > 0) z.mirror_tok_i8 else z.mirror_tok,
        .nvfp4 => if (z.mirror_tok_nv4 > 0) z.mirror_tok_nv4 else z.mirror_tok,
        .bf16 => z.mirror_tok,
    };
    const mirror = w.gpu_attn and mtok > 0;
    const ctx = @min(w.ctx, working);
    const first: u64 = if (mirror) mirrorCap(@min(ctx, mirror_first), z.mirror_align) * mtok else 0;
    const fits = struct {
        fn f(trunk: u64, more: u64, free: u64) bool {
            return trunk + headroom + more <= free;
        }
    }.f;
    p.tier = switch (w.trunk) {
        .bf16 => .bf16,
        .q8 => if (fits(z.trunk[1], first, v)) .tiered else .int8,
        .auto => .int8,
    };
    p.trunk_bytes = z.trunk[@backingInt(p.tier)];
    p.trunk_fits = p.trunk_bytes + headroom <= v;
    var left = v -| (p.trunk_bytes + headroom);
    // the MTP head's matrices and mirror before the main mirror, even short of 16K tokens:
    // drafting on the host measured 9.12 ms a draft on 8 GB (half a plain step)
    const mtp_tok: u64 = switch (w.kv) {
        .int8 => if (z.mtp_tok_i8 > 0) z.mtp_tok_i8 else z.mtp_tok,
        .nvfp4 => if (z.mtp_tok_nv4 > 0) z.mtp_tok_nv4 else z.mtp_tok,
        .bf16 => z.mtp_tok,
    };
    const mtp_m: u64 = z.mtp_dense + mirrorCap(ctx, z.mirror_align) * mtp_tok;
    if (w.mtp and mtp_m <= left) {
        p.mtp_bytes = mtp_m;
        p.mtp_cap = mirrorCap(ctx, z.mirror_align);
        left -= mtp_m;
    }
    if (mirror) {
        // The head's experts (when the MTP head is asked for) come before the mirror's
        // rest, but never at the cost of the expert cache's floor: on 8 GB that floor
        // is most of what main left the cache, so the experts stay on host there until
        // a real-model measurement says the draft saving beats the cache. They fit
        // when, beside the mirror's first 16K, `floor` bytes remain for the cache
        // (min_slots a layer, rounded up to split's 256 MB step; 0 when pinned smaller).
        // The mirror's rest likewise stops at the floor (past the first 16K): with the
        // head asked for, split still gets its minimum cache on 8 GB; the mirror cap
        // then falls short of mirrorCap(working) but stays past the working tokens.
        const first_m = first;
        const step: u64 = 256 * MiB; // split's cache step
        const floor: u64 = if (w.xcache_mb) |mb| @min(mb * MiB, step) else blk: {
            const need = @as(u64, min_slots) * z.slot * z.layers;
            break :blk if (need == 0) 0 else (std.math.divCeil(u64, need, step) catch 1) * step;
        };
        if (w.mtp and p.mtp_bytes > 0 and z.mtp_experts > 0 and z.mtp_experts <= left -| first_m -| floor) {
            p.mtp_bytes += z.mtp_experts;
            p.mtp_x = true;
            left -= z.mtp_experts;
        }
        const full = mirrorCap(@min(ctx, w.need orelse ctx), z.mirror_align);
        const mroom = if (w.mtp and p.mtp_bytes > 0 and !w.borrow and w.need == null) @max(left -| floor, @min(left, first_m)) else left;
        p.attn_cap = @min(full, std.mem.alignBackward(usize, @intCast(mroom / mtok), z.mirror_align));
        p.attn_full = p.attn_cap == full;
        p.attn_bytes = p.attn_cap * mtok;
        // borrowing (xadapt): the cache may hold the mirror's unbuilt room, so only
        // `need` tokens are reserved; past them the mirror takes its room back.
        // Its first 16K of mirror comes first: if the head's experts fit beside
        // that alone (and the cache floor), they were taken above.
        if ((w.borrow or w.mirror_ctx != null) and w.need == null) {
            const keep = mirrorCap(@min(ctx, w.mirror_ctx orelse mirror_first), z.mirror_align) * mtok;
            const room = @min(p.attn_bytes, keep);
            left -= room;
            p.attn_bytes = room;
        } else {
            left -= p.attn_bytes;
        }
    } else if (p.mtp_bytes > 0 and z.mtp_experts > 0 and z.mtp_experts <= left) {
        p.mtp_bytes += z.mtp_experts;
        p.mtp_x = true;
        left -= z.mtp_experts;
    }
    if (w.dflash_bf16 > 0 and w.dflash_bf16 <= left) {
        // BF16 only spends what is left after the trunk, mirror and MTP head; if it
        // would leave no experts in VRAM (cache slot or resident layer) where int8 keeps
        // some, int8 wins.
        const bf = split(z, left - w.dflash_bf16, w);
        const int8 = if (w.dflash > 0 and w.dflash <= left) split(z, left - w.dflash, w) else null;
        if (int8) |i| {
            if ((i.slots > 0 or i.layers > 0) and bf.slots == 0 and bf.layers == 0) p.dflash_bf16_kept_int8 = true;
        }
        if (!p.dflash_bf16_kept_int8) {
            p.dflash_bytes = w.dflash_bf16;
            p.dflash_bf16 = true;
            left -= w.dflash_bf16;
        }
    }
    if (p.dflash_bytes == 0 and w.dflash > 0 and w.dflash <= left) {
        p.dflash_bytes = w.dflash;
        left -= w.dflash;
    }
    // with --long-reserve, a longer cap's index keys and gathered K/V before the experts
    // (else taken when a conversation passes the working context: attn_dev, pf_attn)
    if (mirror and w.ctx > working and w.long_reserve) {
        const k = @min(left + p.attn_bytes, keysGrant(z, w.ctx)) -| p.attn_bytes;
        p.attn_bytes += k;
        p.gather_bytes = @min(left - k, z.gather);
        left -= k + p.gather_bytes;
    }
    var wc = w; // the cap bounds pinned layers and a pinned cache too (as devstep builds them)
    if (w.xcache_max) |c| {
        const per = z.slot * z.experts;
        if (w.xres_layers) |n| wc.xres_layers = if (per == 0) n else @min(n, c / per);
        if (w.xcache_mb) |mb| wc.xcache_mb = @min(mb, (c -| (wc.xres_layers orelse 0) * per) / MiB);
    }
    const e = split(z, @min(left, w.xcache_max orelse left), wc);
    p.xres_layers = e.layers;
    p.xres_bytes = e.layers * z.slot * z.experts;
    p.xcache_mb = e.cache_mb;
    p.xcache_slots = e.slots;
    p.xcache_pinned = w.xcache_mb != null;
    p.xcache_total = e.slots * (z.layers -| e.layers);
}

pub const Split = struct { layers: usize = 0, cache_mb: u64 = 0, slots: usize = 0 };

/// `left` bytes between resident layers and the cache's slots (the startup plan, and
/// xadapt.zig as VRAM comes and goes): the cache first (the busiest experts of every
/// layer), whole layers past cache_first.
pub fn split(z: Sizes, left_: u64, w: Want) Split {
    var left = left_;
    var r: Split = .{};
    const per = z.slot * z.experts;
    var auto_res = if (per == 0 or w.xcache_mb != null) 0 else @min(left / per, residentFor(left / @max(1, z.slot), z.layers, z.experts, cache_first));
    if (w.slots_only and auto_res < z.layers) auto_res = 0;
    // (cache-first is residentFor's job: layers only past cache_first slots a layer;
    // a second guard here was a no-op for >96-expert models, so it is gone.)
    // the cache goes in 256 MB steps: a layer back to it while that leaves it under cache_first a layer
    while (auto_res > 0 and auto_res < z.layers) : (auto_res -= 1) {
        const rest = z.layers - auto_res;
        const mb = @min(left - auto_res * per, z.slot * rest * z.experts) / MiB / 256 * 256;
        if (mb * MiB / z.slot / rest >= @min(cache_first, z.experts - 1)) break;
    }
    r.layers = @min(z.layers, w.xres_layers orelse auto_res);
    left -|= r.layers * per;
    if (w.xcache_mb) |mb| {
        r.cache_mb = mb;
    } else {
        const rest = z.layers - r.layers;
        // adaptive only: fine grains first (64 MB steps, down to a single slot a layer, so a
        // freeing of a few hundred MB grows some slots), then 256 MB steps past cache_first.
        // every other path: 256 MB steps and min_slots (main's measurement above).
        var mb: u64 = @min(left, z.slot * rest * z.experts) / MiB;
        const grain: u64 = if (w.adaptive and mb * MiB / @max(1, z.slot) / @max(1, rest) <= cache_first) 64 else 256;
        mb = mb / grain * grain;
        const slots = if (z.slot == 0 or rest == 0) 0 else mb * MiB / z.slot / rest;
        r.cache_mb = if (slots >= min_slots) mb else if (w.adaptive and slots >= 1 and r.layers == 0) mb else 0;
        // too little for a cache: whole layers, if one fits
        if (r.cache_mb == 0 and r.layers == 0 and w.xres_layers == null and per > 0) r.layers = @min(z.layers, left / per);
    }
    if (z.slot > 0 and z.layers > r.layers) r.slots = @intCast(@min(z.experts, r.cache_mb * MiB / z.slot / (z.layers - r.layers)));
    return r;
}

fn ram(p: *Plan, z: Sizes, r: u64, w: Want) void {
    p.experts_ram = w.experts_ram orelse (z.experts_file > 0 and z.experts_file + copy_margin <= r + ram_slack);
    const one = @min(w.ctx, working) * z.conv_tok + z.conv_fixed;
    p.experts_bytes = z.experts_file;
    if (!p.experts_ram and w.experts_ram == null) p.experts_tier = @import("../experts/loading/small_ram/xtier_plan.zig").tierBytes(z.experts_file, r, one);
    const left = r -| ram_margin -| (if (p.experts_ram) z.experts_file else p.experts_tier);
    // half the spare RAM, at least one working conversation, at most n of --ctx
    const most = (@as(u64, w.ctx) *| z.conv_tok +| z.conv_fixed) *| @max(1, w.sessions); // saturates (huge ctx)
    p.session_bytes = std.math.clamp(left / 2, one, @max(one, most));
    p.ple_bytes = @min(w.ple, left -| p.session_bytes);
}

/// The one startup line.
pub fn format(p: Plan, out: *std.Io.Writer) !void {
    try out.writeAll("zn: plan:");
    if (p.vram) |v| {
        try out.print(" VRAM {d:.1} GiB free", .{gib(v)});
        if (p.keep > 0) try out.print(" ({d} MiB of it kept for other programs)", .{p.keep / MiB});
        try out.print(": trunk {t} {d:.2} GiB{s}", .{ p.tier, gib(p.trunk_bytes), if (p.trunk_fits) "" else if (p.keep > 0) " (does not all fit beside what is kept free)" else " (does not all fit)" });
        if (p.attn_cap == 0) try out.writeAll(", attention on the CPU") else try out.print(", attention mirror {d}K tokens {d:.2} GiB{s}", .{ p.attn_cap / 1024, gib(p.attn_bytes), if (p.attn_full) "" else " (short of the working context)" });
        if (p.attn_cap > 0 and p.ctx > p.attn_cap) try out.print(" (longer: index keys alone for more layers, up to {d}K; {d:.2} GiB reserved)", .{ p.ctx / 1024, gib(p.attn_bytes + p.gather_bytes) });
        if (p.mtp_bytes > 0) try out.print(", MTP {d:.2} GiB{s}", .{ gib(p.mtp_bytes), if (p.mtp_x) " (its experts too)" else " (its experts on the host)" });
        if (p.dflash_bytes > 0) {
            try out.print(", DFlash2 drafter {d:.2} GiB ({s})", .{ gib(p.dflash_bytes), if (p.dflash_bf16) "BF16" else "int8" });
            if (p.dflash_bf16_kept_int8) try out.writeAll(" (BF16 would leave no experts in VRAM)");
        }
        if (p.xres_layers > 0) try out.print(", experts of {d} layer{s} resident {d:.2} GiB", .{ p.xres_layers, if (p.xres_layers == 1) "" else "s", gib(p.xres_bytes) });
        if (p.xcache_mb == 0) try out.writeAll(", no expert cache (0 slots/layer)") else try out.print(", expert cache {d} MB ({d} slots/layer, {d} total){s}", .{ p.xcache_mb, p.xcache_slots, p.xcache_total, if (p.xcache_pinned) " pinned" else "" });
        if (p.xcache_max) |m| try out.print(" (experts at most {d} MiB of VRAM)", .{m / MiB});
        try out.writeAll(";");
    }
    if (p.ram) |r| {
        try out.print(" RAM {d:.1} GiB free: experts {s}", .{ gib(r), if (p.experts_ram) "in RAM" else "file-mapped" });
        if (p.experts_tier > 0) try @import("../experts/loading/small_ram/xtier_plan.zig").formatTier(p.experts_tier, p.experts_bytes, out);
        try out.print(", sessions {d:.2} GiB", .{gib(p.session_bytes)});
        if (p.ple_bytes > 0) try out.print(", PLE cache {d:.2} GiB", .{gib(p.ple_bytes)});
    }
    try out.writeAll("\n");
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / GiB;
}

/// The plan's figures beside what is held, in the ledger's table (mem.zig).
pub fn planned(p: Plan) @import("mem.zig").Planned {
    const v = p.vram != null;
    const r = p.ram != null;
    return .{
        .trunk = if (v) p.trunk_bytes else null,
        .mtp = if (v and p.mtp_bytes + p.dflash_bytes > 0) p.mtp_bytes + p.dflash_bytes else null,
        .mirror = if (v) p.attn_bytes else null,
        .experts_vram = if (v) p.xcache_mb * MiB + p.xres_bytes else null,
        .experts_ram = if (!r) null else if (p.experts_ram) p.experts_bytes else p.experts_tier,
        .ple = if (r) p.ple_bytes else null,
        .conversations = if (r) p.session_bytes else null,
    };
}

// Live state: the startup plan and what the engine's hooks read.
pub var current: ?Plan = null;
/// Startup knobs set by serve/gen before loading.
pub var want: Want = .{};
/// Free RAM before the experts were attached (load.zig records it).
pub var ram_free: ?u64 = null;
/// Swap the experts' copy may push cold pages of other programs to: min(SwapFree,
/// MemTotal/8) (load.zig). The copy itself can be swapped under extreme pressure.
pub var ram_slack: u64 = 0;
/// Bytes of the attached experts file (load.zig).
pub var experts_file: u64 = 0;
/// The MTP head's (or DFlash2 drafter's) VRAM until it is uploaded (the cache must leave it room).
pub var mtp_pending: u64 = 0;
/// VRAM the MTP head waits for to take its experts back (xadapt's plans: the cache does not
/// grow into it; mtp_x.room has it give back what it can cover at once).
pub var mtp_want: std.atomic.Value(u64) = .init(0);

/// "12G", "512M", "4096" (MiB) to bytes.
pub fn parseSize(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const unit: f64 = switch (s[s.len - 1]) {
        'G', 'g' => GiB,
        'M', 'm' => MiB,
        else => 0,
    };
    const num = if (unit == 0) s else s[0 .. s.len - 1];
    const f = std.fmt.parseFloat(f64, num) catch return null;
    const bytes = f * (if (unit == 0) MiB else unit);
    // (written so that NaN fails too; the whole range of u64 fits, not just 2^50 of the unit)
    if (!(f >= 0 and bytes < 0x1p64)) return null;
    return @intFromFloat(bytes);
}

/// Said at startup, in /health and /zinc/stats when the experts are only file-mapped.
pub const not_resident = "zn: WARNING: experts not resident (not locked, no cgroup floor, no RAM copy): the first token after idle will be slow (seconds); `zn doctor` shows the options";

test {
    _ = @import("placement_test.zig");
}
