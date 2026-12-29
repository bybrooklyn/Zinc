//! Tests of attn_dev.zig.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const Config = @import("../../models/qwen4/config.zig").Config;
const State = @import("../../models/qwen4/state.zig").State;
const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
const attn_dev = @import("attn_dev.zig");
const Dims = attn_dev.Dims;
const require = attn_dev.require;
const vramShort = attn_dev.vramShort;
const Layer = attn_dev.Layer;
const AttnDev = attn_dev.AttnDev;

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
    const need = sh.bytes(2, std.mem.alignForward(usize, 1000 + attn_dev.min_room, 8 * m.gsz));
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, need + attn_dev.vram_keep, 0));
    try std.testing.expect(attn_dev.last_vram_fit == null);
    // the conversation's own mirror counts as room (it is rebuilt in place)
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, attn_dev.vram_keep, need));
    const short = vramShort(&cfg, 2, false, 1000, need / 2 + attn_dev.vram_keep, 0);
    try std.testing.expect(short > 0 and short <= need - need / 2);
    try std.testing.expect(attn_dev.last_vram_fit.? < 1000);
    // NVFP4 rows are smaller: more tokens fit in the same VRAM
    const bf = attn_dev.last_vram_fit.?;
    _ = vramShort(&cfg, 2, true, 1000 * 1000, need / 2 + attn_dev.vram_keep, 0);
    try std.testing.expect(attn_dev.last_vram_fit.? > bf);
}

test "require: only with ZINC_KV_VRAM_ONLY, only when the GPU core was asked for" {
    const was = attn_dev.vram_only;
    defer attn_dev.vram_only = was;
    attn_dev.vram_only = false;
    try require(null, true);
    attn_dev.vram_only = true;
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
    defer attn_dev.last_vram_fit = null;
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
    const need = m.shape(false, false).bytes(2, std.mem.alignForward(usize, 1000 + attn_dev.min_room, 8 * m.gsz));
    // free below vram_keep contributes nothing; the held mirror alone can cover the need
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, attn_dev.vram_keep - 1, need));
    try std.testing.expect(attn_dev.last_vram_fit == null);
    // exactly enough room fits (inclusive); one byte less is a shortfall of one
    try std.testing.expectEqual(@as(usize, 0), vramShort(&cfg, 2, false, 1000, need + attn_dev.vram_keep, 0));
    try std.testing.expectEqual(@as(usize, 1), vramShort(&cfg, 2, false, 1000, need + attn_dev.vram_keep - 1, 0));
    // the tokens that fit: maxTokens at that room, less the room past the context
    try std.testing.expectEqual(m.shape(false, false).maxTokens(2, need - 1) -| attn_dev.min_room, attn_dev.last_vram_fit.?);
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
