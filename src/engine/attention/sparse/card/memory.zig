//! A chat's attention memory on the card: made, grown, given back.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
pub const Config = @import("../../../models/qwen4/config.zig").Config;
pub const State = @import("../../../models/qwen4/state.zig").State;
const nvfp4 = @import("../../../kv_cache/nvfp4.zig");
const int8kv = @import("../../../kv_cache/int8kv.zig");
const fit = @import("../attn_fit.zig");
const attn_dev = @import("../attn_dev.zig");
const B = attn_dev.B;
const Ptr = attn_dev.Ptr;
const Dims = attn_dev.Dims;
const Layer = attn_dev.Layer;
const idxFp8AtInit = attn_dev.idxFp8AtInit;
const AttnDev = attn_dev.AttnDev;
const keep_rows = AttnDev.keep_rows;
const tk_ch = AttnDev.tk_ch;

/// Rows t0 .. t0 + n of layer li's picks, before the next layer writes over sel.
pub fn keepSel(a: *AttnDev, li: usize, sel: Ptr, t0: usize, n: usize) !void {
    const k = std.mem.indexOfScalar(usize, a.watch, li) orelse return;
    a.kept_n = 0;
    if (t0 + n > keep_rows) return; // (a long round)
    var s = sel;
    var o = a.kept_sel + (k * keep_rows + t0) * a.m.kb * 4;
    var kb: u32 = @intCast(a.m.kb);
    var p = [_]?*anyopaque{ &s, &o, &kb };
    try a.gpu.launch(a.keep_f, .{ @intCast(n), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    a.kept_n = t0 + n;
}

pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, m: Dims, n_layers: usize) !*AttnDev {
    if (!m.ok()) return error.UnsupportedShape;
    const a = try gpa.create(AttnDev);
    errdefer gpa.destroy(a);
    const vis = m.kb * m.gsz + m.gsz; // most tokens a query sees
    const splits = @min(32, (vis + 63) / 64);
    const f8 = idxFp8AtInit() and m.D % 4 == 0;
    a.* = .{ .gpa = gpa, .gpu = gpu, .m = m, .layers = &.{}, .splits = splits, .chunk = (vis + splits - 1) / splits, .f = undefined, .combine_q = undefined, .f8 = f8, .f8_cfg = f8 };
    errdefer a.free();
    a.layers = try gpa.alloc(?Layer, n_layers);
    @memset(a.layers, null);
    for (&a.f, [_][*:0]const u8{ "k_attn_prep", "k_attn_score", "k_attn_topk", "k_attn_attend", "k_attn_combine", "k_attn_prepq", "k_attn_score8", "k_attn_attend4", "k_attn_key8", "k_attn_attend8" }) |*f, n| f.* = try gpu.func(n);
    a.combine_q = try gpu.func("k_attn_combine_q");
    for (&a.g2, [_][*:0]const u8{ "k_attn_score2", "k_attn_score2_8", "k_attn_topl", "k_attn_topf" }) |*f, n| f.* = gpu.func(n) catch null;
    for (&a.gqa, [_][*:0]const u8{ "k_attn_attend_gqa", "k_attn_attend4_gqa", "k_attn_attend8_gqa" }) |*f, n| f.* = gpu.func(n) catch null;
    for (&a.batch_k, [_][*:0]const u8{ "k_attn_prep_n", "k_attn_score_n", "k_attn_topk_n", "k_attn_attend_gqa_n", "k_attn_attend4_gqa_n", "k_attn_attend8_gqa_n", "k_attn_combine_n" }) |*f, n| f.* = gpu.func(n) catch null;
    a.meta = try gpu.allocFor(.mirror, 4 + 2 * m.rot);
    a.sel = try gpu.allocFor(.mirror, m.kb);
    a.q = try gpu.allocFor(.mirror, m.nh * m.hd);
    a.iqd = try gpu.allocFor(.mirror, m.ih * m.D);
    a.part = try gpu.allocFor(.mirror, m.nh * splits * (m.hd + 2));
    a.stage = try gpu.allocFor(.mirror, n_layers * m.stageWords());
    a.host_meta = try gpa.alloc(f32, 4 + 2 * m.rot);
    const sw = n_layers * m.stageWords();
    if (B.allocHostRing(sw * 4)) |r| {
        a.ring = r;
        a.host_stage = @as([*]u32, @ptrCast(@alignCast(r.host_ptr.?)))[0..sw];
    } else |_| a.host_stage = try gpa.alloc(u32, sw);
    return a;
}

/// For a model's attention layers, their norms uploaded.
pub fn forModel(gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, layers: anytype) !*AttnDev {
    const a = try init(gpa, gpu, Dims.of(c), layers.len);
    errdefer a.deinit();
    const m = a.m;
    for (layers, a.layers) |*l, *dl| {
        const at = l.attn orelse continue;
        dl.* = .{};
        dl.*.?.norms = try gpu.allocFor(.mirror, 2 * m.hd + 2 * m.D);
        for ([_][]const f32{ at.q_norm1p, at.k_norm1p, at.idx_q1p, at.idx_k1p }, [_]usize{ 0, m.hd, 2 * m.hd, 2 * m.hd + m.D }) |v, o| try gpu.put(dl.*.?.norms + o * 4, v);
    }
    return a;
}

pub fn deinit(a: *AttnDev) void {
    if (attn_dev.idle == a) attn_dev.idle = null;
    a.setLong(0);
    a.free();
    a.gpa.destroy(a);
}

pub fn free(a: *AttnDev) void {
    a.dropMirror();
    for (a.layers) |l| if (l) |x| {
        if (x.norms != 0) B.free(x.norms);
        if (x.tail0 != 0) B.free(x.tail0);
    };
    a.gpa.free(a.layers);
    for ([_]Ptr{ a.meta, a.sel, a.q, a.iqd, a.part, a.stage, a.kst, a.cs, a.kept_sel, a.near_at }) |p| if (p != 0) B.free(p);
    a.gpa.free(a.host_meta);
    a.freeRound();
    if (a.ring.host_ptr != null) B.freeHostRing(&a.ring) else a.gpa.free(a.host_stage);
}

/// The host state may have been cut, extended or restored since (a new request): the next
/// build sends the rows past what the host still has as it was. After an error the mirror is
/// unsound and stays so: only a sound one is kept.
pub fn hostMoved(a: *AttnDev) void {
    a.kept = a.kept or !a.stale;
    a.stale = true;
    a.off = false;
}

pub fn dropMirror(a: *AttnDev) void {
    for (a.layers) |*l| if (l.*) |*x| {
        for ([_]*hal.HostRing{ &x.rk, &x.rv }, [_]*Ptr{ &x.k, &x.v }) |h, p| if (h.host_ptr != null) {
            B.freeHostRing(h);
            p.* = 0;
        };
        for ([_]*Ptr{ &x.k, &x.v, &x.g, &x.tail, &x.nk, &x.nv, &x.book }) |p| {
            if (p.* != 0) B.free(p.*);
            p.* = 0;
        }
        x.on = false;
        x.keys = false;
        x.kg = 0;
    };
    if (a.scores != 0) B.free(a.scores);
    if (a.cs != 0) B.free(a.cs);
    a.scores = 0;
    a.cs = 0;
    a.cap = 0;
    a.stale = true;
    a.kept = false;
}

/// Room for cap tokens' scores (the mirror's own buffers are build's).
pub fn reserve(a: *AttnDev, cap: usize) !void {
    // Alloc-before-free, as in Gpu.reserve: scores contents are wipe-on-use,
    // so a refused grow keeps the old buffers usable at the old cap.
    const ng = cap / a.m.gsz;
    const cs_bytes = if (a.g2[2] != null and a.g2[3] != null and ng >= AttnDev.two_from) topBlocks(ng) * a.m.kb * 8 else 0;
    const ns: Ptr = a.gpu.allocFor(.scratch, ng) catch |e| {
        hal.noteGrowFail("attn_dev.reserve", ng * 4, e);
        return e;
    };
    errdefer a.gpu.freeDev(ns);
    var ncs: Ptr = 0;
    if (cs_bytes != 0) {
        ncs = B.allocFor(.scratch, cs_bytes) catch |e| {
            hal.noteGrowFail("attn_dev.reserve", cs_bytes, e);
            return e;
        };
    }
    if (a.scores != 0) B.free(a.scores);
    if (a.cs != 0) B.free(a.cs);
    a.scores = ns;
    a.cs = ncs;
    a.cap = cap;
}

pub fn topBlocks(ng: usize) usize {
    return (ng + tk_ch - 1) / tk_ch;
}

pub fn twoLevel(a: *const AttnDev) bool {
    return a.g2[2] != null and a.g2[3] != null and a.cap / a.m.gsz >= AttnDev.two_from;
}

/// Whether this step can run on the mirror; rebuilds it first when it may be stale.
/// Call before the step's first launch (building syncs the stream).
pub fn ready(a: *AttnDev, st: *const State) bool {
    return a.readyFor(st, 1);
}

/// ready for n tokens from st.pos (a speculative round).
pub fn readyFor(a: *AttnDev, st: *const State, n: usize) bool {
    if (st.kv_f32 or a.off or (a.own_cap orelse attn_dev.max_cap) == 0) return false;
    const nv4 = st.kv_codec == .nvfp4;
    const is_i8 = st.kv_codec == .int8;
    if (nv4 and a.m.hd % nvfp4.blk != 0) return false;
    if (is_i8 and (a.m.hd % int8kv.blk != 0 or a.f[9] == null)) return false;
    if (!a.stale and a.st == st and a.pos == st.pos and st.pos + n <= a.cap and a.nv4 == nv4 and a.i8 == is_i8 and !a.needLong(st.pos + n)) return true;
    a.build(st, n) catch |e| {
        a.dropMirror();
        if (e == error.KvMismatch) return false;
        std.debug.print("gpu attention: {s} at {d} tokens, on the CPU until the next push\n", .{ @errorName(e), st.pos });
        a.off = true;
        return false;
    };
    return true;
}

/// VRAM the mirror's rows take now.
pub fn bytes(a: *const AttnDev) usize {
    var on: usize = 0;
    var ko: usize = 0;
    for (a.layers) |l| if (l) |x| {
        on += @intFromBool(x.on);
        ko += @intFromBool(x.keys);
    };
    var sh = if (a.i8) a.m.shapeI8(a.f8) else a.m.shape(a.nv4, a.f8);
    sh.far = a.far;
    if (a.far) sh.extra = @import("near.zig").layerBytes(a.m, sh.kvRow());
    if (on + ko == 0) return 0;
    return fit.keysBytes(sh, on + ko, a.cap) + on * 2 * a.cap * sh.vramRow();
}

/// Whether n tokens want the long grant the mirror has not taken (and the plan lacks).
pub fn needLong(a: *const AttnDev, n: usize) bool {
    return attn_dev.long_on and n > attn_dev.long_from and a.keys_ok and attn_dev.long_keys > a.long_held and attn_dev.long_keys > attn_dev.plan_grant and a.limit >= attn_dev.long_keys;
}

/// A long context's grant: the adaptive planner frees cache VRAM for long_keys first.
pub fn takeLong(a: *AttnDev) void {
    if (@import("../../../prompt_processing/experts/xpf.zig").planner) |p| _ = p(attn_dev.long_keys, attn_dev.long_keys);
    a.setLong(attn_dev.long_keys);
    AttnDev.long_takes += 1;
}

/// A long conversation ended (retired): its mirror's VRAM back to the planner.
pub fn releaseLong(a: *AttnDev) void {
    if (a.long_held == 0) return;
    a.dropMirror();
    a.setLong(0);
}
