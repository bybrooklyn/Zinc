//! The precision each per-token matrix gets in VRAM when the trunk goes up as int8.
const std = @import("std");
const testing = std.testing;
const libc = @import("../sys/pc.zig").c;
const Model = @import("model.zig").Model;
const Checkpoint = @import("model.zig").Checkpoint;
const trunk_file = @import("trunk_file.zig");
const Mat = @import("mat.zig").Mat;
const Hyper = @import("hyper.zig").Hyper;
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const descr = @import("descr.zig");
const mv_spec = @import("mv_spec.zig");

/// router stays last (offload.n_classes).
pub const Class = enum { lm_head, mixer, hyper_down, hyper_up, hyper_inj, gdn_ab, gdn_qkv, gdn_z, gdn_out, attn, shared, ple, router };

/// q8: int8, a scale per 64, int8 activations. fine: int8, a scale per 2^fineGl(), float
/// activations. bf16: as stored.
pub const Prec = enum { q8, fine, bf16 };

/// Defaults of ZINC_GPU_EXACT and ZINC_GPU_FINE ("none" for neither). The model amplifies
/// errors in the GDN gates and the hyper-connections (real-model KL): the GDN a/b
/// gates and the HC mixer stay bf16 (they go up raw, so no trunk packing applies to them). The
/// hyper-connection down/up/inject matrices (335M of the 346M bf16 parameters) are int8:
/// +5.8% MTP speed, KL +0.0013, 128K needle recall unchanged. ZINC_GPU_EXACT=hyper,gdn_ab,mixer
/// restores them to bf16.
pub const default_exact = "gdn_ab,mixer";
pub const default_fine = "none";
/// When VRAM allows (gpu_opt.setup decides): all hyper and GDN matrices and the mixer bf16, a
/// superset of default_exact (it adds the GDN qkv/z/out); with the int8 trunk this brought the
/// KL vs bf16 from ~0.027 to ~0.0015 on the real model for +1.25 GiB.
pub const roomy_exact = "hyper,gdn,mixer";
pub var auto_exact: []const u8 = default_exact;

pub fn of(model: *const Model, m: Mat) Prec {
    const c = classOf(model, m) orelse return .q8;
    if (c == .router) return .bf16; // decides which experts run (docs/01 D7)
    if (inList(env("ZINC_GPU_EXACT", auto_exact), c)) return .bf16;
    if (inList(env("ZINC_GPU_FINE", default_fine), c)) return .fine;
    return .q8;
}

/// The classes `of` serves in bf16 / per-32 int8: the env's lists, else `default` / the default.
pub fn exactList(default: []const u8) []const u8 {
    return env("ZINC_GPU_EXACT", default);
}
pub fn fineList() []const u8 {
    return env("ZINC_GPU_FINE", default_fine);
}

/// log2 of the fine group: ZINC_GPU_FINE_GROUP=16|32|64, default 32.
pub fn fineGl() u8 {
    const v = std.mem.span(libc.getenv("ZINC_GPU_FINE_GROUP") orelse return 5);
    return if (std.mem.eql(u8, v, "16")) 4 else if (std.mem.eql(u8, v, "64")) 6 else 5;
}

fn env(name: [*:0]const u8, default: []const u8) []const u8 {
    return if (libc.getenv(name)) |v| std.mem.span(v) else default;
}

/// `list` names classes, or the groups hyper, gdn and gdn_rest (qkv, z, out).
pub fn inList(list: []const u8, c: Class) bool {
    const t = @tagName(c);
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |x| {
        if (std.mem.eql(u8, x, t)) return true;
        if (std.mem.eql(u8, x, "hyper") and std.mem.startsWith(u8, t, "hyper_")) return true;
        if (std.mem.eql(u8, x, "gdn") and std.mem.startsWith(u8, t, "gdn_")) return true;
        if (std.mem.eql(u8, x, "gdn_rest") and (c == .gdn_qkv or c == .gdn_z or c == .gdn_out)) return true;
    }
    return false;
}

pub fn classOf(model: *const Model, m: Mat) ?Class {
    const p = m.data.ptr;
    if (p == model.lm_head.data.ptr) return .lm_head;
    if (p == model.mixer.down.data.ptr or p == model.mixer.up.data.ptr) return .mixer;
    for (model.layers) |*l| {
        for ([_]*const Hyper{ &l.attn_hc, &l.mlp_hc }) |h| {
            if (p == h.down.data.ptr) return .hyper_down;
            if (p == h.up.data.ptr) return .hyper_up;
            if (h.inject) |j| if (p == j.data.ptr) return .hyper_inj;
        }
        if (l.gdn) |g| {
            if (p == g.a.data.ptr or p == g.b.data.ptr) return .gdn_ab;
            if (p == g.qkv.data.ptr) return .gdn_qkv;
            if (p == g.z.data.ptr) return .gdn_z;
            if (p == g.out.data.ptr) return .gdn_out;
        }
        if (l.attn) |a| for ([_]Mat{ a.q, a.k, a.v, a.o, a.idx }) |x| if (p == x.data.ptr) return .attn;
        const mo = l.moe;
        if (p == mo.router.data.ptr or p == mo.sh_scale.data.ptr) return .router;
        for ([_]Mat{ mo.sh_gate, mo.sh_up, mo.sh_down }) |x| if (p == x.data.ptr) return .shared;
        if (l.ple) |q| if (p == q.key.data.ptr or p == q.value.data.ptr) return .ple;
    }
    return null;
}

/// ZINC_TRUNK_Q6=1 / ZINC_TRUNK_Q4=1 and usable: set once by gpu_opt.setup, before the plan.
/// With `mix` they say which packings occur (trunk_q4: some class is 4-bit, trunk_q6: some 6-bit).
pub var trunk_q6 = false;
pub var trunk_q4 = false;

/// What decides the GPU trunk's numbers, for the saved-state key: the packed-trunk flags, the
/// mix, the Q4_KEEP classes, the quantizer's version and the precision env switches. (auto_exact,
/// set from free VRAM, is left out: a key that moved with other programs' VRAM would drop states.)
pub fn tag() u64 {
    var h = std.hash.Wyhash.init(0x7a1c);
    h.update(&.{ @intFromBool(trunk_q4), @intFromBool(trunk_q6), @intFromBool(trunkQ4HypOn()), fineGl(), quant_version });
    if (head2) h.update("head2");
    if (trunk_file.on()) h.update(std.mem.asBytes(&trunk_file.id));
    h.update(std.mem.asBytes(&mixTag()));
    for ([_][*:0]const u8{ "ZINC_GPU_WEIGHTS", "ZINC_GPU_EXACT", "ZINC_GPU_FINE", "ZINC_GPU_ACT8", "ZINC_TRUNK_Q4_KEEP" }) |n| {
        h.update(std.mem.span(libc.getenv(n) orelse "\x00unset"));
        h.update("\x00");
    }
    return h.final();
}

/// Bump when the q4g/q6g quantizers change: saved states made from rows of the old rounding differ.
/// 1: max/7 and max/31 rounding (before the scale search); 2: the scale search (q4_quant.zig).
pub const quant_version: u8 = 2;

/// ZINC_HEAD2=1 and usable (gpu_opt.setup): the lm_head goes up in 4 bits; head2.zig puts its best words right.
pub var head2 = false;

pub const n_classes = std.enums.values(Class).len;
pub const class_names = "lm_head, mixer, hyper_down, hyper_up, hyper_inj, gdn_ab, gdn_qkv, gdn_z, gdn_out, attn, shared, ple";

/// ZINC_TRUNK_MIX, parsed by gpu_opt.setup: bits (4, 6 or 8) per class, set once before the plan.
/// Null: the ZINC_TRUNK_Q4 / ZINC_TRUNK_Q6 presets decide (packBits).
pub var mix: ?[n_classes]u8 = null;

/// "attn=8,gdn=6,lm_head=6": bits per class or group (inList names), a later entry over an
/// earlier; classes not named stay 8.
pub fn parseMix(s: []const u8) error{BadMix}![n_classes]u8 {
    var t: [n_classes]u8 = @splat(8);
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse return error.BadMix;
        const bits: u8 = if (std.mem.eql(u8, e[eq + 1 ..], "4")) 4 else if (std.mem.eql(u8, e[eq + 1 ..], "6")) 6 else if (std.mem.eql(u8, e[eq + 1 ..], "8")) 8 else return error.BadMix;
        var any = false;
        for (std.enums.values(Class)) |c| if (inList(e[0..eq], c)) {
            t[@backingInt(c)] = bits;
            any = true;
        };
        if (!any) return error.BadMix;
    }
    return t;
}

/// The mix for the saved-state key (0 without one): a different mix is a different trunk.
pub fn mixTag() u64 {
    const t = mix orelse return 0;
    return std.hash.Wyhash.hash(0x6d1c, &t);
}

/// Hyper-connections, GDN gates and mixer.up: never 4-bit (they amplify errors), 6-bit or int8.
fn sensitive(model: *const Model, m: Mat, c: Class) bool {
    return c == .hyper_down or c == .hyper_up or c == .hyper_inj or c == .gdn_ab or m.data.ptr == model.mixer.up.data.ptr;
}

/// The one rule: bits per weight (4, 6 or 8 = int8) `m` is stored with in a packed trunk, by
/// class. The plan, the upload, the sizes and the kernel dispatch all follow it (packFor).
/// Without a mix: ZINC_TRUNK_Q4 packs all 4-bit but the sensitive ones (int8, or 6 with
/// ZINC_TRUNK_Q4_HYP=1) and the ZINC_TRUNK_Q4_KEEP classes (int8); ZINC_TRUNK_Q6 packs all 6-bit.
pub fn packBits(model: *const Model, m: Mat) u8 {
    if (!Gpu.q8Ok(m)) return 8;
    const c = classOf(model, m) orelse return 8;
    if (c == .router) return 8;
    if (c == .lm_head and head2) return 4;
    if (trunk_file.on()) return if (trunk_file.rowsOf(m) != null) 6 else 8;
    var b: u8 = 8;
    if (mix) |t| {
        b = t[@backingInt(c)];
        if (b == 4 and sensitive(model, m, c)) b = 8;
    } else if (trunk_q4) {
        b = if (inList(env("ZINC_TRUNK_Q4_KEEP", ""), c)) 8 else if (sensitive(model, m, c)) (if (trunkQ4HypOn()) @as(u8, 6) else 8) else 4;
    } else if (trunk_q6) b = 6;
    return b;
}

/// The packing `m` goes up with: its bits, if its model has the kernels (q4Role, q6Role).
pub fn packFor(model: *const Model, m: Mat) Pack {
    return switch (packBits(model, m)) {
        4 => if (q4Role(model, m)) .q4 else .q8,
        6 => if (q6Role(model, m)) .q6 else .q8,
        else => .q8,
    };
}

/// Whether `m`, were it stored as int8 per 64, could go up as q6 (Gpu.uploadQ6Many): its
/// model has the specialized kernels (so every one-row matvec on it has an mvs_q6q8 kernel for
/// its width) and no fused kernel reads it as int8 (q6Excluded). Whether it does is packBits'.
pub fn q6Role(model: *const Model, m: Mat) bool {
    if (!Gpu.q8Ok(m)) return false;
    if (!q6_test_any and (mv_spec.choices(.q6q8, m.cols).len == 0 or descr.match(&model.cfg) == null)) return false;
    return !q6Excluded(model, m);
}

/// Whether `m`, were it stored as int8 per 64, could go up as 4-bit q4g64 (Gpu.uploadQ4Many).
/// Excludes precision-sensitive hyper-connections, GDN gates, routers, and fused int8 matrices.
pub fn q4Role(model: *const Model, m: Mat) bool {
    if (!Gpu.q8Ok(m)) return false;
    if (!q6_test_any and (mv_spec.choices(.q4q8, m.cols).len == 0 or descr.match(&model.cfg) == null)) return false;
    return !q4Excluded(model, m);
}

/// Tests: the tiny model has no descriptor and no model widths; q6Role skips those two checks.
pub var q6_test_any = false;

/// Whether ZINC_TRUNK_Q4=1 also packs hyper/gdn_ab/mixer.up as q6 (opt-in via ZINC_TRUNK_Q4_HYP=1;
/// default off keeps hyper/GDN gates at q8 to preserve 32K multi-hop recall).
pub fn trunkQ4HypOn() bool {
    return if (libc.getenv("ZINC_TRUNK_Q4_HYP")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
}

/// Matrices excluded from 6-bit trunk: routers (bf16) and those outside the plan's classes.
pub fn q6Excluded(model: *const Model, m: Mat) bool {
    const c = classOf(model, m) orelse return true;
    return c == .router;
}

/// Matrices excluded from 4-bit trunk: precision-sensitive hyper-connections, gdn_ab, and routers,
/// and without a mix the classes named in ZINC_TRUNK_Q4_KEEP (inList names; default none).
pub fn q4Excluded(model: *const Model, m: Mat) bool {
    if (q6Excluded(model, m)) return true;
    const c = classOf(model, m) orelse return true;
    if (mix == null and inList(env("ZINC_TRUNK_Q4_KEEP", ""), c)) return true; // sweeps: these classes stay int8 (a mix says it itself)
    return sensitive(model, m, c);
}

/// VRAM bytes of `m` as int8 per 64, fine int8 and bf16. With trunk_q6/q4, `q8` is its packed
/// size where it goes up packed (offload.kindOf), so the plan sees the VRAM that frees.
pub const Sizes = struct { q8: u64 = 0, fine: u64 = 0, bf16: u64 = 0 };

pub fn sizes(m: Mat) Sizes {
    return sizesFor(m, false);
}

pub fn sizesFor(m: Mat, q6: bool) Sizes {
    return sizesForPack(m, if (q6) .q6 else .q8);
}

pub const Pack = enum { q8, q6, q4 };

pub fn sizesForPack(m: Mat, pack: Pack) Sizes {
    if (!Gpu.q8Ok(m)) return .{ .q8 = m.data.len, .fine = m.data.len, .bf16 = m.data.len };
    const rb = switch (pack) {
        .q8 => Gpu.q8RowBytes(m.cols),
        .q6 => gpu_mod.q6gRowBytes(m.cols, 64),
        .q4 => gpu_mod.q4gRowBytes(m.cols, 64),
    };
    return .{ .q8 = m.rows * rb, .fine = m.rows * Gpu.q8gRowBytes(m.cols, fineGl()), .bf16 = m.rows * m.cols * 2 };
}

test "class lists: names, groups and none" {
    try std.testing.expect(inList("gdn", .gdn_ab) and inList("gdn_rest", .gdn_z) and !inList("gdn_rest", .gdn_ab));
    try std.testing.expect(inList("attn,hyper", .hyper_inj) and !inList("none", .hyper_up) and !inList("", .attn));
    try std.testing.expect(inList(default_exact, .gdn_ab) and inList(default_exact, .mixer) and !inList(default_exact, .hyper_inj) and !inList(default_exact, .hyper_down) and !inList(default_exact, .gdn_qkv) and !inList(default_exact, .attn) and inList(roomy_exact, .gdn_out) and !inList(default_fine, .hyper_down));
}

const setenv = @import("../sys/pc.zig").setenv;
const unsetenv = struct {
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
}.unsetenv;

/// An env var saved for a test: set/unset freely, restore on scope exit.
const EnvGuard = struct {
    name: [*:0]const u8,
    saved: ?[:0]u8,
    fn init(name: [*:0]const u8) !EnvGuard {
        return .{ .name = name, .saved = if (libc.getenv(name)) |v| try testing.allocator.dupeSentinel(u8, std.mem.span(v), 0) else null };
    }
    fn set(self: *const EnvGuard, v: [:0]const u8) void {
        _ = setenv(self.name, v.ptr, 1);
    }
    fn unset(self: *const EnvGuard) void {
        _ = unsetenv(self.name);
    }
    fn restore(self: *const EnvGuard) void {
        if (self.saved) |s| {
            _ = setenv(self.name, s.ptr, 1);
            testing.allocator.free(s);
        } else _ = unsetenv(self.name);
    }
};

test "class lists: every class matches its name only, groups cover their families" {
    for (@typeInfo(Class).@"enum".field_names) |name| {
        const c = std.meta.stringToEnum(Class, name).?;
        try testing.expect(inList(name, c) and std.mem.eql(u8, @tagName(c), name));
        try testing.expect(!inList("none", c) and !inList("", c) and !inList(",", c));
    }
    try testing.expect(inList("hyper", .hyper_down) and inList("hyper", .hyper_up) and inList("hyper", .hyper_inj));
    try testing.expect(!inList("hyper", .mixer) and !inList("hyper", .gdn_ab) and !inList("hyper", .lm_head));
    try testing.expect(inList("gdn", .gdn_ab) and inList("gdn", .gdn_qkv) and inList("gdn", .gdn_z) and inList("gdn", .gdn_out));
    try testing.expect(!inList("gdn", .attn) and !inList("gdn", .hyper_down));
    try testing.expect(inList("gdn_rest", .gdn_qkv) and inList("gdn_rest", .gdn_z) and inList("gdn_rest", .gdn_out));
    // no prefix, case or space tolerance; empty items are skipped
    try testing.expect(!inList("hyp", .hyper_down) and !inList("hyper_downx", .hyper_down));
    try testing.expect(!inList("HYPER", .hyper_down) and !inList(" hyper", .hyper_down) and !inList("hyper ", .hyper_down));
    try testing.expect(inList("attn,,gdn_ab,", .attn) and inList("attn,,gdn_ab,", .gdn_ab));
    try testing.expect(inList(roomy_exact, .hyper_inj) and inList(roomy_exact, .gdn_z));
    try testing.expect(!inList(roomy_exact, .attn) and !inList(roomy_exact, .router) and !inList(roomy_exact, .lm_head));
}

test "fineGl: 16/32/64 map to 4/5/6, anything else is 5" {
    var g = try EnvGuard.init("ZINC_GPU_FINE_GROUP");
    defer g.restore();
    g.unset();
    try testing.expectEqual(@as(u8, 5), fineGl());
    for ([_]struct { [:0]const u8, u8 }{ .{ "16", 4 }, .{ "32", 5 }, .{ "64", 6 } }) |case| {
        g.set(case[0]);
        try testing.expectEqual(case[1], fineGl());
    }
    for ([_][:0]const u8{ "0", "5", "128", "16 ", " 16", "" }) |v| {
        g.set(v);
        try testing.expectEqual(@as(u8, 5), fineGl());
    }
}

test "sizesForPack: q8/q6/q4/fine/bf16 row geometry, non-q8 and empty" {
    var g = try EnvGuard.init("ZINC_GPU_FINE_GROUP");
    defer g.restore();
    g.unset();
    const data = try testing.allocator.alloc(u8, 3 * 512);
    defer testing.allocator.free(data);
    const m: Mat = .{ .enc = .bf16, .rows = 3, .cols = 256, .data = data };
    // per row: q8 272, q6 208, q4 144, fine (gl 5) 272, bf16 512
    const z8 = sizesForPack(m, .q8);
    try testing.expectEqual(@as(u64, 3 * 272), z8.q8);
    try testing.expectEqual(@as(u64, 3 * 272), z8.fine);
    try testing.expectEqual(@as(u64, 3 * 512), z8.bf16);
    try testing.expectEqual(@as(u64, 3 * 208), sizesForPack(m, .q6).q8);
    try testing.expectEqual(@as(u64, 3 * 144), sizesForPack(m, .q4).q8);
    // the pack only changes the packed field; fine and bf16 stay
    try testing.expectEqual(z8.fine, sizesForPack(m, .q6).fine);
    try testing.expectEqual(z8.bf16, sizesForPack(m, .q4).bf16);
    g.set("16"); // fine group 16: per row 256 + 2*16 scales, aligned 288
    try testing.expectEqual(@as(u64, 3 * 288), sizesForPack(m, .q8).fine);
    g.unset();
    try testing.expectEqual(z8, sizes(m));
    try testing.expectEqual(sizesForPack(m, .q6), sizesFor(m, true));
    try testing.expectEqual(z8, sizesFor(m, false));
    // not whole 64-weight groups: no packing, every size is the stored length
    const bad: Mat = .{ .enc = .bf16, .rows = 2, .cols = 48, .data = data[0..192] };
    for ([_]Pack{ .q8, .q6, .q4 }) |p| {
        const z = sizesForPack(bad, p);
        try testing.expect(z.q8 == 192 and z.fine == 192 and z.bf16 == 192);
    }
    // empty in either dimension sizes to zero (cols 0 is whole groups)
    try testing.expectEqual(Sizes{}, sizesForPack(.{ .enc = .bf16, .rows = 0, .cols = 256, .data = &.{} }, .q4));
    try testing.expectEqual(Sizes{}, sizesForPack(.{ .enc = .bf16, .rows = 3, .cols = 0, .data = &.{} }, .q6));
}

test "classOf names every tiny trunk matrix; of: router bf16, exact beats fine, env beats auto_exact" {
    var ge = try EnvGuard.init("ZINC_GPU_EXACT");
    defer ge.restore();
    var gf = try EnvGuard.init("ZINC_GPU_FINE");
    defer gf.restore();
    var ckpt = Checkpoint.init(testing.allocator);
    defer ckpt.deinit();
    try ckpt.addSafetensors(@import("testdata.zig").model);
    var model = try Model.init(testing.allocator, &ckpt, @import("testdata.zig").config);
    defer model.deinit();
    ge.unset();
    gf.unset();
    const save_auto = auto_exact;
    defer auto_exact = save_auto;
    auto_exact = default_exact;
    ge.set("hyper,gdn");
    gf.set("attn");
    const L = model.layers;
    var saw_attn = false;
    var saw_gdn = false;
    var saw_ple = false;
    for (L) |*l| {
        try testing.expectEqual(Class.lm_head, classOf(&model, model.lm_head).?);
        try testing.expectEqual(Class.mixer, classOf(&model, model.mixer.down).?);
        try testing.expectEqual(Class.mixer, classOf(&model, model.mixer.up).?);
        for ([_]*const Hyper{ &l.attn_hc, &l.mlp_hc }) |h| {
            try testing.expectEqual(Class.hyper_down, classOf(&model, h.down).?);
            try testing.expectEqual(Class.hyper_up, classOf(&model, h.up).?);
            if (h.inject) |j| try testing.expectEqual(Class.hyper_inj, classOf(&model, j).?);
        }
        if (l.gdn) |g| {
            saw_gdn = true;
            try testing.expectEqual(Class.gdn_ab, classOf(&model, g.a).?);
            try testing.expectEqual(Class.gdn_ab, classOf(&model, g.b).?);
            try testing.expectEqual(Class.gdn_qkv, classOf(&model, g.qkv).?);
            try testing.expectEqual(Class.gdn_z, classOf(&model, g.z).?);
            try testing.expectEqual(Class.gdn_out, classOf(&model, g.out).?);
        }
        if (l.attn) |x| {
            saw_attn = true;
            for ([_]Mat{ x.q, x.k, x.v, x.o, x.idx }) |m|
                try testing.expectEqual(Class.attn, classOf(&model, m).?);
        }
        try testing.expectEqual(Class.router, classOf(&model, l.moe.router).?);
        try testing.expectEqual(Class.router, classOf(&model, l.moe.sh_scale).?);
        for ([_]Mat{ l.moe.sh_gate, l.moe.sh_up, l.moe.sh_down }) |m|
            try testing.expectEqual(Class.shared, classOf(&model, m).?);
        if (l.ple) |q| {
            saw_ple = true;
            try testing.expectEqual(Class.ple, classOf(&model, q.key).?);
            try testing.expectEqual(Class.ple, classOf(&model, q.value).?);
        }
    }
    try testing.expect(saw_attn and saw_gdn and saw_ple);
    try testing.expect(classOf(&model, model.embed) == null);
    // the first match wins: a matrix whose data is another's is the other's class
    const alias: Mat = .{ .enc = .bf16, .rows = 1, .cols = 1, .data = model.lm_head.data[0..2] };
    try testing.expectEqual(Class.lm_head, classOf(&model, alias).?);
    // of: router is always bf16 (even named fine, even named exact), exact beats fine
    try testing.expectEqual(Prec.bf16, of(&model, L[0].moe.router));
    gf.set("router");
    try testing.expectEqual(Prec.bf16, of(&model, L[0].moe.router));
    gf.set("attn");
    var found = false;
    for (L) |*l| if (l.attn) |x| {
        found = true;
        try testing.expectEqual(Prec.fine, of(&model, x.q));
    };
    try testing.expect(found);
    try testing.expectEqual(Prec.bf16, of(&model, L[0].attn_hc.down)); // hyper exact
    try testing.expectEqual(Prec.q8, of(&model, model.mixer.up)); // the hyper group does not cover mixer
    if (L[0].gdn) |g| try testing.expectEqual(Prec.bf16, of(&model, g.qkv));
    try testing.expectEqual(Prec.q8, of(&model, L[0].moe.sh_gate)); // named by neither list
    try testing.expectEqual(Prec.q8, of(&model, model.lm_head));
    gf.set("hyper_down"); // exact (hyper) still wins over fine naming the same class
    try testing.expectEqual(Prec.bf16, of(&model, L[0].attn_hc.down));
    // env beats auto_exact; unset env falls back to auto_exact; fine env beats its default
    ge.unset();
    auto_exact = roomy_exact;
    try testing.expectEqual(Prec.bf16, of(&model, L[0].attn_hc.down));
    ge.set("none");
    gf.unset(); // (fine was still naming hyper_down above)
    try testing.expectEqual(Prec.q8, of(&model, L[0].attn_hc.down));
    ge.set("");
    gf.unset();
    try testing.expectEqual(Prec.q8, of(&model, L[0].attn_hc.down));
    auto_exact = default_exact;
    gf.set("hyper_down");
    try testing.expectEqual(Prec.fine, of(&model, L[0].attn_hc.down));
}

test "q6/q4 roles: routers and sensitive matrices out, q8-unable and unknown out" {
    var ckpt = Checkpoint.init(testing.allocator);
    defer ckpt.deinit();
    try ckpt.addSafetensors(@import("testdata.zig").model);
    var model = try Model.init(testing.allocator, &ckpt, @import("testdata.zig").config);
    defer model.deinit();
    const was_any = q6_test_any;
    defer q6_test_any = was_any;
    q6_test_any = true; // (the tiny model has no descriptor)
    // excluded from q6: routers only (and unknown matrices); q4 also drops the sensitive set
    try testing.expect(q6Excluded(&model, model.layers[0].moe.router));
    try testing.expect(q6Excluded(&model, model.layers[0].moe.sh_scale));
    try testing.expect(q6Excluded(&model, model.embed));
    try testing.expect(!q6Excluded(&model, model.layers[0].attn_hc.up));
    try testing.expect(!q6Excluded(&model, model.mixer.up));
    try testing.expect(!q6Excluded(&model, model.lm_head));
    try testing.expect(q4Excluded(&model, model.layers[0].moe.router));
    try testing.expect(q4Excluded(&model, model.embed));
    try testing.expect(q4Excluded(&model, model.layers[0].attn_hc.down));
    try testing.expect(q4Excluded(&model, model.layers[0].attn_hc.up));
    try testing.expect(q4Excluded(&model, model.layers[0].mlp_hc.up));
    try testing.expect(q4Excluded(&model, model.mixer.up));
    if (model.layers[0].gdn) |g| try testing.expect(q4Excluded(&model, g.a));
    if (model.layers[0].gdn) |g| try testing.expect(!q4Excluded(&model, g.qkv));
    try testing.expect(!q4Excluded(&model, model.lm_head));
    try testing.expect(!q4Excluded(&model, model.layers[0].moe.sh_gate));
    // roles are the q8 gate minus the exclusions (tiny widths: q8Ok decides)
    try testing.expectEqual(Gpu.q8Ok(model.layers[0].moe.sh_down), !q4Excluded(&model, model.layers[0].moe.sh_down) and q4Role(&model, model.layers[0].moe.sh_down));
    try testing.expectEqual(Gpu.q8Ok(model.lm_head), q6Role(&model, model.lm_head));
    try testing.expect(!q6Role(&model, model.layers[0].moe.router) and !q4Role(&model, model.layers[0].moe.router));
    const odd: Mat = .{ .enc = .bf16, .rows = 1, .cols = 48, .data = model.lm_head.data[0..96] };
    try testing.expect(!Gpu.q8Ok(odd) and !q6Role(&model, odd) and !q4Role(&model, odd));
}

test "gpu_prec: the two-step head and the trunk file are off until asked for" {
    const debug_env = @import("debug_env");
    if (libc.getenv("ZINC_HEAD2") == null) try testing.expect(!debug_env.head2());
    if (libc.getenv("ZINC_TRUNK_FILE") == null) try testing.expect(debug_env.trunkFile() == null and !trunk_file.on());
}
