//! Tests of placement.zig.
const std = @import("std");
const placement = @import("placement.zig");
const Tier = placement.Tier;
const MiB = placement.MiB;
const GiB = placement.GiB;
const headroom = placement.headroom;
const cache_first = placement.cache_first;
const residentFor = placement.residentFor;
const mirror_first = placement.mirror_first;
const Sizes = placement.Sizes;
const keysGrant = placement.keysGrant;
const qwen4 = placement.qwen4;
const Plan = placement.Plan;
const mirrorCap = placement.mirrorCap;
const plan = placement.plan;
const split = placement.split;
const format = placement.format;
const parseSize = placement.parseSize;

const t = std.testing;

// The two machines' free figures are assumptions: an 8 GB 3070 Ti less ~3.5 GB of
// desktop and the CUDA context; a 16 GB 4070 Ti Super less ~1.2 GiB.
const owner_vram = 4400 * MiB;

const collab_vram = 14848 * MiB;

test "owner: int8 trunk, the whole mirror, a small expert cache; experts copied" {
    const p = plan(qwen4, owner_vram, 20 * GiB, .{ .sessions = 3, .ctx = 32768 });
    // tiered (3.46 GiB) leaves no room for 16K tokens of mirror: int8 keeps attention on the GPU
    try t.expectEqual(Tier.int8, p.tier);
    try t.expect(p.attn_full);
    // asked for q8, with a context of 4K: tiered fits beside its mirror
    const s = plan(qwen4, owner_vram, null, .{ .ctx = 4096, .trunk = .q8 });
    try t.expect(s.tier == .tiered and s.attn_full);
    try t.expect(p.xcache_mb == 512 and p.xcache_slots == 9 and p.xres_layers == 0);
    try t.expect(p.experts_ram);
    const one = 32768 * qwen4.conv_tok + qwen4.conv_fixed;
    try t.expect(p.session_bytes > one and p.session_bytes < 3 * one); // half the spare RAM
    // a busy day: 12 GiB free and no swap, the experts stay file-mapped
    try t.expect(!plan(qwen4, owner_vram, 12 * GiB, .{}).experts_ram);
    // the 1M cap with --long-reserve: every layer's index keys (1.25 GiB) take the cache's room
    const l = plan(qwen4, owner_vram, 20 * GiB, .{ .sessions = 3, .long_reserve = true });
    try t.expect(l.tier == .int8 and l.attn_cap == p.attn_cap and l.attn_bytes >= keysGrant(qwen4, 1 << 20));
    try t.expect(l.xcache_mb == 0 and l.xres_layers == 0);
}

test "experts copy: 12 GiB free on a 30 GiB box with swap still copies" {
    defer placement.ram_slack = 0;
    placement.ram_slack = @min(30 * GiB, 30 * GiB / 8); // SwapFree, MemTotal/8
    try t.expect(plan(qwen4, owner_vram, 12 * GiB, .{}).experts_ram);
    try t.expect(!plan(qwen4, owner_vram, 10 * GiB, .{}).experts_ram);
    placement.ram_slack = 0;
    try t.expect(plan(qwen4, owner_vram, 15 * GiB, .{}).experts_ram); // 12.97 + 2 GiB
}

test "a head nobody asked for is planned whole or not at all" {
    const room = plan(qwen4, 5700 * MiB, null, .{ .ctx = 32768, .mtp = true, .mtp_auto = true });
    try t.expect(room.mtp_x);
    const none = plan(qwen4, owner_vram, null, .{ .ctx = 32768, .mtp = true, .mtp_auto = true });
    const off = plan(qwen4, owner_vram, null, .{ .ctx = 32768 });
    try t.expect(!none.mtp_x and none.mtp_bytes == 0);
    try t.expectEqual(off.xcache_slots, none.xcache_slots);
    try t.expectEqual(off.attn_cap, none.attn_cap);
}

test "collaborator: int8 trunk, full mirror, MTP, ~25 layers resident and a cache" {
    const p = plan(qwen4, collab_vram, 55 * GiB, .{ .ctx = 32768, .sessions = 3, .mtp = true, .ple = 19 * GiB });
    try t.expectEqual(Tier.int8, p.tier);
    try t.expect(p.attn_full and p.mtp_bytes > 0 and p.mtp_x); // the head's experts too
    // 8 GB: the head's experts do NOT fit beside the mirror's first 16K once
    // the cache floor (min_slots a layer, 8 x 40 x 1.36 MB ~ 415 MB -> 512 MB) is kept:
    // is most of what main left the cache (512 MB without --mtp), so the experts stay
    // on the host there and the mirror's rest stops at the cache floor: main's cache
    // stands (512 MB, 9 slots), the mirror cap falls short of its full size but stays
    // past the 32K working tokens. Only past that floor do they preempt the rest.
    const o = plan(qwen4, owner_vram, null, .{ .ctx = 32768, .mtp = true });
    try t.expect(!o.mtp_x);
    try t.expect(o.mtp_bytes > 0 and o.attn_cap >= 32768 and !o.attn_full);
    try t.expect(o.xcache_mb == 512 and o.xcache_slots == 9 and o.xres_layers == 0);
    // with room past the floor they are taken (collaborator above; and the runner card)
    try t.expect(plan(qwen4, 5700 * MiB, null, .{ .ctx = 32768, .mtp = true }).mtp_x);
    // ... and with no 16K of mirror beside them, they stay on the host (said in the line)
    const s0 = plan(qwen4, 3400 * MiB, null, .{ .ctx = 32768, .mtp = true });
    try t.expect(!s0.mtp_x and s0.mtp_bytes > 0 and s0.attn_cap > 8192 and s0.attn_cap < mirror_first);
    // the runner's 8 GB card (5.7 GiB free, the bf16 trunk): the head first, the mirror
    // after it (here still past 16K tokens), the trunk stays bf16
    const r = plan(qwen4, 5700 * MiB, null, .{ .ctx = 32768, .mtp = true });
    try t.expect(r.mtp_bytes > 0 and r.attn_cap >= mirror_first); // (main's int8 default: the trunk is int8 here)
    // less: the head before the mirror's 16K, the trunk not lowered for it
    const s = s0; // (int8 trunk on main: a smaller card)
    try t.expect(s.tier == .int8 and s.mtp_bytes > 0 and s.attn_cap > 8192 and s.attn_cap < mirror_first);
    try t.expect(s.mtp_cap == mirrorCap(32768, qwen4.mirror_align)); // its mirror: the working context
    try t.expectEqual(s.tier, plan(qwen4, 3400 * MiB, null, .{ .ctx = 32768 }).tier);
    // past cache_first slots a layer, whole layers (332 MiB of BP3/Q4 tiles) go resident
    try t.expect(p.xres_layers >= 23 and p.xres_layers <= 27 and p.xcache_slots + 8 >= cache_first); // (256 MB steps)
    const used = p.trunk_bytes + headroom + p.attn_bytes + p.mtp_bytes + p.xres_bytes + p.xcache_mb * MiB;
    try t.expect(used <= collab_vram);
    // with resident layers off, the cache takes it: several GB (the old 3072 MB cap gave 49)
    const q = plan(qwen4, collab_vram, null, .{ .ctx = 32768, .mtp = true, .xres_layers = 0 });
    try t.expect(q.xcache_mb >= 8 * 1024 and q.xcache_mb % 256 == 0);
    try t.expect(q.xcache_slots > 128 and q.xcache_slots < 256);
    try t.expect(p.experts_ram and p.session_bytes == 3 * (32768 * qwen4.conv_tok + qwen4.conv_fixed));
    try t.expectEqual(@as(u64, 19 * GiB), p.ple_bytes);
    // at 1M: the keys and the gathered K/V first, fewer resident layers
    const l = plan(qwen4, collab_vram, 55 * GiB, .{ .sessions = 3, .mtp = true, .long_reserve = true });
    try t.expect(l.attn_bytes == keysGrant(qwen4, 1 << 20) and l.gather_bytes == qwen4.gather);
    try t.expect(l.xres_layers < p.xres_layers and l.attn_bytes + l.gather_bytes + l.trunk_bytes + headroom + l.mtp_bytes + l.xres_bytes + l.xcache_mb * MiB <= collab_vram);
}

test "overrides: forced trunk, pinned cache, CPU attention, no GPU" {
    const f = plan(qwen4, owner_vram, null, .{ .trunk = .bf16, .xcache_mb = 512, .gpu_attn = false });
    try t.expect(f.tier == .bf16 and !f.trunk_fits and f.attn_cap == 0 and f.xcache_mb == 512 and f.xcache_pinned);
    try t.expectEqual(Tier.tiered, plan(qwen4, collab_vram, null, .{ .trunk = .q8 }).tier);
    try t.expectEqual(Tier.int8, plan(qwen4, 3 * GiB, null, .{}).tier);
    const c = plan(qwen4, null, 50 * GiB, .{});
    try t.expect(c.vram == null and c.experts_ram);
    // resident layers and the cache never take the trunk's or the mirror's room
    const big = plan(qwen4, 24 * GiB, null, .{ .ctx = 1 << 18 });
    try t.expect(big.tier == .int8 and big.attn_full and big.xres_layers == 40);
    const mid = plan(qwen4, 16 * GiB, null, .{});
    try t.expect(mid.xres_layers > 20 and mid.xres_layers < 40 and mid.xcache_slots >= cache_first);
    try t.expectEqual(@as(usize, 40), plan(qwen4, 48 * GiB, null, .{}).xres_layers);
    try t.expectEqual(@as(usize, 0), plan(qwen4, owner_vram, null, .{}).xres_layers); // the cache first
    try t.expectEqual(@as(usize, 0), f.xres_layers); // a pinned cache: none unless asked
}

test "a 1M cap plans what a 32K one does; --long-reserve takes keys and gathered K/V from the experts" {
    for ([_]?u64{ owner_vram, collab_vram, null }) |v| for ([_]u64{ 20 * GiB, 55 * GiB }) |r| {
        const a = plan(qwen4, v, r, .{ .ctx = 32768, .sessions = 3, .mtp = true });
        var b = plan(qwen4, v, r, .{ .sessions = 3, .mtp = true });
        try t.expectEqual(@as(usize, 1 << 20), b.ctx);
        try t.expect(b.session_bytes >= a.session_bytes and b.session_bytes <= r);
        b.ctx = a.ctx;
        b.session_bytes = a.session_bytes;
        try t.expectEqual(a, b); // the VRAM plan to the byte
        const c = plan(qwen4, v, r, .{ .sessions = 3, .mtp = true, .long_reserve = true });
        try t.expect(c.tier == a.tier and c.attn_cap == a.attn_cap and c.mtp_bytes == a.mtp_bytes);
        try t.expect(c.xres_bytes + c.xcache_mb * MiB <= a.xres_bytes + a.xcache_mb * MiB);
        if (v != null) try t.expect(c.attn_bytes > a.attn_bytes);
    };
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(plan(qwen4, owner_vram, null, .{}), &w);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "up to 1024K") != null);
}

test "a run that needs 4K tokens: the same int8 trunk, the mirror's room to the cache" {
    const a = plan(qwen4, owner_vram, null, .{});
    const b = plan(qwen4, owner_vram, null, .{ .need = 4096 });
    try t.expect(b.tier == a.tier and b.attn_full and b.attn_cap < a.attn_cap);
    try t.expect(a.xcache_mb == 512 and b.xcache_mb == 1280);
}

test "too little VRAM for 8 slots a layer: a resident layer instead, as before" {
    const p = plan(qwen4, 4250 * MiB, null, .{ .ctx = 32768 });
    try t.expect(p.xcache_mb == 0 and p.xres_layers == 1);
}

test "adaptive only: a few hundred MB freed grows a few slots, not nothing (owner incident)" {
    // the adaptive want (xadapt's runtime budgets) may use 1-7 slots a layer in 64 MB
    // grains; every other path keeps min_slots above (measured: 3-4 gave no speedup)
    const p = plan(qwen4, 4250 * MiB, null, .{ .ctx = 32768, .adaptive = true });
    try t.expect(p.xcache_mb == 384 and p.xcache_slots == 7 and p.xres_layers == 0);
    const s = split(qwen4, 320 * MiB, .{ .adaptive = true });
    try t.expect(s.cache_mb >= 256 and s.cache_mb <= 320 and s.slots >= 1);
    try t.expectEqual(@as(usize, 0), split(qwen4, 320 * MiB, .{}).slots);
    try t.expectEqual(@as(usize, 0), split(qwen4, 32 * MiB, .{ .adaptive = true }).slots);
    // past cache_first the 256 MB steps return
    const big = split(qwen4, 8192 * MiB, .{ .adaptive = true });
    try t.expect(big.cache_mb % 256 == 0 or big.layers > 0);
    // cache first at tiny budgets: no resident layer starves the cache (xadapt on the
    // tiny model: 320 MiB of budget must give slots, not whole layers)
    const tiny: Sizes = .{ .trunk = .{ 0, 0, 0 }, .mirror_tok = 0, .mtp_dense = 0, .mtp_tok = 0, .slot = 1359872, .layers = 40, .experts = 256, .experts_file = 0, .conv_tok = 0, .conv_fixed = 0 };
    const ts = split(tiny, 320 * MiB, .{ .adaptive = true });
    try t.expect(ts.slots > 0 and ts.layers == 0);
}

test "resident layers only past cache_first slots a layer" {
    try t.expectEqual(@as(usize, 0), residentFor(40 * 96, 40, 256, 96));
    try t.expectEqual(@as(usize, 1), residentFor(40 * 96 + 160, 40, 256, 96));
    try t.expectEqual(@as(usize, 40), residentFor(40 * 256, 40, 256, 96));
    try t.expectEqual(@as(usize, 39), residentFor(40 * 256 - 1, 40, 256, 96));
}

test "mirror capacity follows attn_dev's growth; sizes parse" {
    try t.expectEqual(@as(usize, 32768 + 8192), mirrorCap(32768, 32));
    try t.expectEqual(@as(usize, 1032), mirrorCap(1, 8));
    try t.expectEqual(@as(?u64, 12 * GiB), parseSize("12G"));
    try t.expectEqual(@as(?u64, 512 * MiB), parseSize("512M"));
    try t.expectEqual(@as(?u64, 4096 * MiB), parseSize("4096"));
    try t.expectEqual(@as(?u64, null), parseSize("x"));
}

test "parseSize refuses what does not fit in u64 bytes (and NaN) instead of converting it" {
    try t.expectEqual(@as(?u64, null), parseSize("nan"));
    try t.expectEqual(@as(?u64, null), parseSize("-1G"));
    try t.expectEqual(@as(?u64, null), parseSize("inf"));
    try t.expectEqual(@as(?u64, null), parseSize("20000000000G")); // 2e10 GiB = 2.1e19 bytes
    try t.expectEqual(@as(?u64, null), parseSize("20000000000000")); // 2e13 MiB
    try t.expectEqual(@as(?u64, null), parseSize("17179869184G")); // 2^34 GiB = 2^64 bytes
    try t.expectEqual(@as(?u64, ((1 << 34) - 1) * GiB), parseSize("17179869183G"));
}

test "DFlash2 drafter: BF16 where both fit, int8 where only it fits; int8 alone plans as before" {
    const q8 = 420 * MiB;
    const bf = 790 * MiB;
    // int8 only (ZINC_DFLASH_BF16=0): main's plan for this ask
    const o = plan(qwen4, collab_vram, null, .{ .ctx = 32768, .dflash = q8 });
    try t.expect(o.tier == .int8 and o.attn_cap == 40960 and o.mtp_bytes == 0 and o.dflash_bytes == q8 and !o.dflash_bf16);
    try t.expect(o.xres_layers == 26 and o.xcache_mb == 1792 and o.xcache_slots == 98);
    // both fit: BF16, its bytes exactly, the experts give up what it takes past int8
    const b = plan(qwen4, collab_vram, null, .{ .ctx = 32768, .dflash = q8, .dflash_bf16 = bf });
    try t.expect(b.dflash_bf16 and !b.dflash_bf16_kept_int8 and b.dflash_bytes == bf);
    try t.expect(b.tier == o.tier and b.attn_cap == o.attn_cap and b.mtp_bytes == o.mtp_bytes);
    try t.expect(b.xres_layers == 24 and b.xcache_mb == 2048 and b.xcache_slots == 98);
    // with MTP too: the head and the mirror keep their bytes, BF16 only spends what is left
    const m8 = plan(qwen4, collab_vram, null, .{ .ctx = 32768, .mtp = true, .dflash = q8 });
    const mb = plan(qwen4, collab_vram, null, .{ .ctx = 32768, .mtp = true, .dflash = q8, .dflash_bf16 = bf });
    try t.expect(mb.dflash_bf16 and mb.mtp_bytes == m8.mtp_bytes and mb.mtp_x == m8.mtp_x and mb.attn_cap == m8.attn_cap and mb.tier == m8.tier);
    // only int8 fits
    const s = plan(qwen4, owner_vram, null, .{ .ctx = 32768, .dflash = q8, .dflash_bf16 = bf });
    try t.expect(!s.dflash_bf16 and !s.dflash_bf16_kept_int8 and s.dflash_bytes == q8);
    // BF16 fits, but would take the cache's last slots (or the one resident layer): int8
    const k = plan(qwen4, 4900 * MiB, null, .{ .ctx = 32768, .dflash = q8, .dflash_bf16 = bf });
    try t.expect(!k.dflash_bf16 and k.dflash_bf16_kept_int8 and k.dflash_bytes == q8 and k.xcache_slots == 9);
    const l = plan(qwen4, 4700 * MiB, null, .{ .ctx = 32768, .dflash = q8, .dflash_bf16 = bf });
    try t.expect(!l.dflash_bf16 and l.dflash_bf16_kept_int8 and l.xres_layers == 1);
    // forced BF16 (no int8 on offer) takes it anyway, and none if it does not fit
    try t.expect(plan(qwen4, 4900 * MiB, null, .{ .ctx = 32768, .dflash_bf16 = bf }).dflash_bf16);
    try t.expectEqual(@as(u64, 0), plan(qwen4, owner_vram, null, .{ .ctx = 32768, .dflash_bf16 = bf }).dflash_bytes);
    for ([_]Plan{ o, b, k }, [_][]const u8{ "DFlash2 drafter 0.41 GiB (int8)", "DFlash2 drafter 0.77 GiB (BF16)", "(int8) (BF16 would leave no experts in VRAM)" }) |p, line| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try format(p, &w);
        try t.expect(std.mem.indexOf(u8, w.buffered(), line) != null);
    }
}

test "int8 kv mirror: the freed VRAM goes to xcache slots" {
    // the 8 GB card's quantities, worked in the test's own numbers below
    const a = plan(qwen4, owner_vram, null, .{});
    const b = plan(qwen4, owner_vram, null, .{ .kv = .int8 });
    try t.expect(b.attn_cap == a.attn_cap and b.attn_full);
    try t.expect(b.attn_bytes < a.attn_bytes);
    try t.expect(b.xcache_mb >= a.xcache_mb and b.xcache_slots > a.xcache_slots);
    try t.expect(b.xcache_total > a.xcache_total);
    const freed = a.attn_bytes - b.attn_bytes;
    // about 0.30 GiB at the 40K-token working mirror, ~180 slots of 1.36 MB
    try t.expect(freed > 250 * MiB and freed < 400 * MiB);
    std.debug.print("8GB plan: bf16 mirror {d} MiB slots/layer {d} ({d} total), int8 mirror {d} MiB slots/layer {d} ({d} total), freed {d} MiB\n", .{ a.attn_bytes / MiB, a.xcache_slots, a.xcache_total, b.attn_bytes / MiB, b.xcache_slots, b.xcache_total, freed / MiB });
    // borrowing: only the first 16K of mirror is reserved; the rest goes to the cache
    const c = plan(qwen4, owner_vram, null, .{ .borrow = true });
    try t.expect(c.xcache_slots > a.xcache_slots and c.attn_cap == a.attn_cap);
    const d = plan(qwen4, owner_vram, null, .{ .kv = .int8, .borrow = true });
    try t.expect(d.xcache_slots >= c.xcache_slots and d.xcache_total > c.xcache_total);
    // ZINC_MIRROR_CTX: that many tokens reserved, the ceiling unchanged
    const m = plan(qwen4, owner_vram, null, .{ .mirror_ctx = 8192 });
    try t.expect(m.attn_cap == a.attn_cap and m.attn_bytes == mirrorCap(8192, qwen4.mirror_align) * qwen4.mirror_tok and m.xcache_slots > a.xcache_slots);
    // need (gen): only what the run can reach is reserved, as before
    const e = plan(qwen4, owner_vram, null, .{ .need = 4096 });
    try t.expect(e.xcache_mb == 1280 and e.xcache_slots > a.xcache_slots);
    // nvfp4 kv mirror frees even more VRAM for expert cache slots
    const f = plan(qwen4, owner_vram, null, .{ .kv = .nvfp4 });
    try t.expect(f.attn_cap == a.attn_cap and f.attn_full);
    try t.expect(f.attn_bytes < b.attn_bytes);
    try t.expect(f.xcache_slots > b.xcache_slots);
}

test "the line names every decision" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(plan(qwen4, collab_vram, 55 * GiB, .{ .mtp = true }), &w);
    const s = w.buffered();
    for ([_][]const u8{ "trunk int8", "attention mirror 40K", "MTP", "layers resident", "expert cache", "experts in RAM", "sessions" }) |k| try t.expect(std.mem.indexOf(u8, s, k) != null);
}

test {
    _ = @import("placement_keep_test.zig");
}

test "a context near 2^64 plans without overflow (a hand-edited config.json)" {
    for ([_]usize{ 1 << 44, 1 << 62, std.math.maxInt(usize) }) |ctx| {
        const p = plan(qwen4, owner_vram, 20 * GiB, .{ .ctx = ctx, .sessions = 3, .long_reserve = true });
        try t.expect(p.session_bytes <= 20 * GiB);
    }
}
