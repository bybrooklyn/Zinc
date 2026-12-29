//! A chat's K and V in pinned RAM: the groups a token picks, brought to the card before it attends.
const std = @import("std");
const attn_dev = @import("../attn_dev.zig");
const B = attn_dev.B;
const Ptr = attn_dev.Ptr;
const Layer = attn_dev.Layer;
const AttnDev = attn_dev.AttnDev;

/// Groups this near the end may be written again after a refused guess: never kept.
const young = 16;

const empty: [2 * attn_dev.near_groups + 1]u32 = @splat(~@as(u32, 0)); // a book of nothing

/// Bytes of a group's K (or V) rows.
fn groupBytes(a: *const AttnDev) usize {
    return a.m.gsz * (if (a.i8) a.m.shapeI8(false) else a.m.shape(a.nv4, false)).kvRow();
}

/// Whether the kernels take these shapes.
pub fn fits(m: attn_dev.Dims, row: usize) bool {
    const g = m.gsz * row;
    return m.kb <= 512 and g % 16 == 0 and g <= 4096;
}

/// VRAM a layer's near groups take.
pub fn layerBytes(m: attn_dev.Dims, row: usize) usize {
    return 2 * (attn_dev.near_groups + m.kb + 1) * m.gsz * row + (2 * attn_dev.near_groups + 1) * 4;
}

pub fn make(a: *AttnDev, x: *Layer) !void {
    const n = (attn_dev.near_groups + a.m.kb + 1) * groupBytes(a);
    x.nk = try B.allocFor(.mirror, n);
    x.nv = try B.allocFor(.mirror, n);
    x.book = try B.allocFor(.mirror, (2 * attn_dev.near_groups + 1) * 4);
    if (a.near_at == 0) a.near_at = try a.gpu.allocFor(.mirror, 2 * a.m.kb + 5);
    if (a.near_f[0] == null) a.near_f = .{ try a.gpu.func("k_attn_near"), try a.gpu.func("k_attn_fetch") };
}

/// Nothing is near any more (the rows in RAM changed further back than `young`).
pub fn forget(a: *AttnDev) !void {
    if (!a.far) return;
    try a.gpu.segEnd();
    for (a.layers) |l| if (l) |x| if (x.book != 0) try B.upload(x.book, std.mem.sliceAsBytes(&empty), a.gpu.stream);
}

/// layerWithQuant's attend over RAM: a.sel's groups and the open one come near, then the same kernels run over those.
pub fn attend(a: *AttnDev, x: Layer, proj: Ptr, out: Ptr, quant: bool) !void {
    const m = a.m;
    var se = a.sel;
    var me = a.meta;
    var bk = x.book;
    var at = a.near_at;
    var from = at + m.kb * 4;
    var me2 = from + (m.kb + 1) * 4;
    var c: u32 = @intCast(attn_dev.near_groups);
    var gs: u32 = @intCast(m.gsz);
    var kb: u32 = @intCast(m.kb);
    var yg: u32 = young;
    var p1 = [_]?*anyopaque{ &se, &me, &bk, &at, &from, &me2, &c, &gs, &kb, &yg };
    try a.gpu.launch(a.near_f[0], .{ 1, 1, 1 }, .{ 512, 1, 1 }, 0, &p1);
    var k = x.k;
    var v = x.v;
    var nk = x.nk;
    var nv = x.nv;
    var words: u32 = @intCast(groupBytes(a) / 16);
    var p2 = [_]?*anyopaque{ &k, &v, &nk, &nv, &at, &from, &c, &kb, &words };
    try a.gpu.launch(a.near_f[1], .{ 2 * (kb + 1), 1, 1 }, .{ 256, 1, 1 }, 0, &p2);
    a.sel = at;
    a.meta = me2;
    defer {
        a.sel = se;
        a.meta = me;
    }
    try a.attendWithQuant(nk, nv, proj, out, quant);
}
