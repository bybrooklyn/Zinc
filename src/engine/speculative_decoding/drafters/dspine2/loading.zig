//! DSpine2's file on its way to the card.
const std = @import("std");
pub const Mat = @import("../../../hardware/cpu/mat.zig").Mat;
pub const Checkpoint = @import("../../../models/qwen4/checkpoint.zig").Checkpoint;
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const hal = @import("../../../hardware/hal.zig");
pub const Taps = @import("../taps.zig").Taps;
const designs = @import("../dspine2_design.zig");
const diag = @import("../../../hardware/diag.zig");
const mv_spec = @import("../../../hardware/nvidia/mv_spec.zig");
const dspine2 = @import("../dspine2.zig");
const Ptr = dspine2.Ptr;
const H = dspine2.H;
const B = dspine2.B;
const S = dspine2.S;
const layers = dspine2.layers;
const hops = dspine2.hops;
const spine_from = dspine2.spine_from;
const gdn = dspine2.gdn;
const tap_layers = dspine2.tap_layers;
const cand = dspine2.cand;
const core = dspine2.core;
const list = dspine2.list;
const kernel_names = dspine2.kernel_names;
const dice_out = dspine2.dice_out;
const at_dice = dspine2.at_dice;
const DSpine2 = dspine2.DSpine2;
pub const toBf = DSpine2.toBf;

/// The kernels of the first design alone (CUDA's; the second runs on Vulkan too).
fn firstOnly(comptime k: []const u8) bool {
    for ([_][]const u8{ "ds2_lat", "ds2_gate", "ds2_top2", "ds2_softmax", "ds2_spine", "ds2_tail_in", "ds2_tail_attn" }) |x| if (std.mem.eql(u8, x, k)) return true;
    return false;
}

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
    d.q4 = DSpine2.fourBit();
    d.taps.tail = 3;
    d.taps.stay = true;
    inline for (kernel_names) |n| if (!firstOnly(n[1]) or !hal.vulkan()) {
        @field(d.kn, n[0]) = try gpu.func(n[1]);
    };
    try d.ckpt.addFile(io, try std.fs.path.join(d.arena.allocator(), &.{ dir, "model.safetensors" }));
    const was = gpu.weights;
    gpu.weights = .mtp; // the ledger's account for drafters, as the plan counts it
    defer gpu.weights = was;
    d.ring = try hal.Backend.allocHostRing(dice_out * 4);
    d.got = @as([*]f32, @ptrCast(@alignCast(d.ring.host_ptr.?)))[0..dice_out];
    gpu.hand.map(d.ring);
    d.lm = gpu.find(lm_head).?;
    d.lm_rb = @intCast(Gpu.q8gRowBytes(H, 6));
    try d.weights(embed);
    inline for (.{
        .{ "taps", 6 * H },   .{ "bnd", 6 * H },             .{ "ea", H },                .{ "tmp", 5 * H },
        .{ "cat", 3 * H },    .{ "md", H },                  .{ "lat", 6 * 512 },         .{ "c5", 5 * H },
        .{ "cx", 5 * H },     .{ "h", B * H },               .{ "hn", B * H },            .{ "hc", B * H },
        .{ "hq", B * H },     .{ "dyn", B * 512 },           .{ "qi", B * 8192 },         .{ "q", B * 4096 },
        .{ "ki", B * 512 },   .{ "k", B * 512 },             .{ "v", B * 512 },           .{ "ao", B * 4096 },
        .{ "st", B * 32 },    .{ "o", B * H },               .{ "g", B * 6144 },          .{ "u", B * 6144 },
        .{ "gq", B * H },     .{ "gk", B * (2048 + 10304) }, .{ "go", B * 4096 },         .{ "steer", B * H },
        .{ "r", B * H },      .{ "lc", S * core },           .{ "cl", S * 1024 },         .{ "ids", S * 512 },
        .{ "ld", S * 512 },   .{ "ix", S * 8704 },           .{ "pr", S * 8704 },         .{ "cnt", 8 },
        .{ "ep", B * H },     .{ "en", B * 2560 },           .{ "hs", B * 1536 },         .{ "sp", B * 512 },
        .{ "um", B * 512 },   .{ "si", B * 1024 },           .{ "lg", B * lm_head.rows }, .{ "ci", B * cand },
        .{ "tin", 2560 },     .{ "ks", B * H },              .{ "vs", B * H },            .{ "sc", cand },
        .{ "out", dice_out }, .{ "at", at_dice },            .{ "lst", layers * list },   .{ "n_lst", layers },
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

pub fn alloc(d: *DSpine2, n: usize) !Ptr {
    try d.owned.ensureUnusedCapacity(d.gpa, 1);
    const p = try d.gpu.allocFor(.mtp, n);
    d.owned.appendAssumeCapacity(p);
    return p;
}

pub fn name(buf: []u8, comptime f: []const u8, a: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, a) catch unreachable;
}

pub fn floats(d: *DSpine2, n: []const u8) ![]f32 {
    const t = d.ckpt.get(n) orelse return error.MissingTensor;
    return d.ckpt.vecF32(d.arena.allocator(), n, t.shape);
}

/// The tensor as floats in VRAM (add: a constant on each, the RMS weights kept as w - 1).
pub fn vec(d: *DSpine2, n: []const u8, add: f32) !Ptr {
    const v = try d.floats(n);
    for (v) |*x| x.* += add;
    return d.vecOf(v);
}

pub fn vecOf(d: *DSpine2, v: []const f32) !Ptr {
    const p = try d.alloc(v.len);
    try d.gpu.put(p, v);
    try hal.Backend.syncStream(d.gpu.stream);
    return p;
}

/// Bytes in VRAM as they are.
pub fn raw(d: *DSpine2, bytes: []const u8) !Ptr {
    const p = try d.alloc((bytes.len + 3) / 4);
    try hal.Backend.upload(p, bytes, d.gpu.stream);
    try hal.Backend.syncStream(d.gpu.stream);
    return p;
}

pub fn rawOf(d: *DSpine2, n: []const u8) !Ptr {
    return d.raw((d.ckpt.get(n) orelse return error.MissingTensor).data);
}

/// ZINC_DS2_Q4 (measuring): 0 all int8, 1 the corrector's matrices in 4-bit, 2 those and the
/// layers' matrices too. Unset: 2, so fourBit alone decides, as before this knob. Only the
/// widths the 4-bit kernels are built for go 4-bit.
fn q4Level() u8 {
    const v = std.c.getenv("ZINC_DS2_Q4") orelse return 2;
    return std.fmt.parseInt(u8, std.mem.span(v), 10) catch 0;
}

/// The ZINC_DS2_Q4 level a matrix needs: 1 the corrector, 2 the layers, 3 never (bridge, core, ...).
fn tierOf(n: []const u8) u8 {
    if (std.mem.startsWith(u8, n, "tail_corrector.")) return 1;
    if (std.mem.startsWith(u8, n, "layers.")) return 2;
    return 3;
}

fn q4Ok(d: *const DSpine2, tier: u8, cols: usize) bool {
    return d.q4 and tier <= q4Level() and mv_spec.choices(.q4q8, cols).len != 0;
}

/// With fourBit: the layers' and the corrector's matrices of the widths the 4-bit kernels are built
/// for (2048, 4096) as q4g64; all others stay int8. Other drafts than int8 gives (the target checks each).
pub fn four(d: *const DSpine2, n: []const u8, cols: usize) bool {
    return q4Ok(d, tierOf(n), cols);
}

pub fn up(d: *DSpine2, m: Mat, q4: bool) !Mat {
    try d.mats.ensureUnusedCapacity(d.gpa, 1);
    if (q4) try d.gpu.uploadQ4(m) else try d.gpu.uploadQ8(m);
    d.mats.appendAssumeCapacity(m);
    return m;
}

/// Matrices of one input, back to back: neighbours run as one.
pub fn group(d: *DSpine2, ns: []const []const u8) ![]const Mat {
    const ms = try d.arena.allocator().alloc(Mat, ns.len);
    var tier: u8 = 0;
    for (ms, ns) |*m, n| {
        m.* = try d.matOf(n);
        tier = @max(tier, tierOf(n));
    }
    try d.mats.ensureUnusedCapacity(d.gpa, ns.len);
    if (q4Ok(d, tier, ms[0].cols)) try d.gpu.uploadQ4Many(ms) else try d.gpu.uploadQ8Many(ms);
    d.mats.appendSliceAssumeCapacity(ms);
    return ms;
}

pub fn matOf(d: *DSpine2, n: []const u8) !Mat {
    const t = d.ckpt.get(n) orelse return error.MissingTensor;
    return d.ckpt.mat(n, t.shape);
}

pub fn mat(d: *DSpine2, n: []const u8) !Mat {
    const m = try d.matOf(n);
    return d.up(m, d.four(n, m.cols));
}

/// The matrices' rows one after another; scale: each row's factor (one: all rows').
pub fn join(d: *DSpine2, ns: []const []const u8, scale: []const f32) !Mat {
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
    return d.up(.{ .enc = .f32, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(x) }, d.four(ns[0], cols));
}

pub fn weights(d: *DSpine2, embed: Mat) !void {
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
    e.core = try d.up(.{ .enc = .f32, .rows = core, .cols = H, .data = std.mem.sliceAsBytes(cr) }, false);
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
            .all = ms,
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
