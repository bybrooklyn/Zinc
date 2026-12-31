//! The bitplane experts file (Q4ZB): a 4 KiB header, then per layer all gate_up planes, all
//! gate_up scales, all down data, all down scales. Each layer may have its own formats
//! (version 2 lists them); version 1 is gate_up BP3 and down Q4 everywhere. Version 3 is
//! version 2 with tcq3 layers, and their codebook in the header. Version 4 adds per-expert
//! formats: a [layers][experts][2]u8 kind table between header and data (kinds[] then holds
//! expert 0's formats, for the checks that only read the header).
const std = @import("std");
const Kind = @import("../xmat.zig").Kind;
const tcq = @import("../../../../model_files/quantization/formats/tcq.zig");

const G = 128;
pub const max_layers = 256;
pub const max_experts = 1024;
/// The kernels' and quantizer's stack buffers: down's rows (512 tiles), expertTokens' inter.
pub const max_hidden = 4096;
pub const max_inter = 1024;

/// Each layer's gate_up and down formats, optionally per expert.
pub const Plan = struct {
    gu: [max_layers]Kind = @splat(.bp3),
    dn: [max_layers]Kind = @splat(.q4),
    /// Per-expert formats ([layers*experts], layer-major) when the kv file splits experts
    /// within a layer; empty for a per-layer plan. Arena-owned; the header's table is its copy.
    gu_e: []const Kind = &.{},
    dn_e: []const Kind = &.{},

    pub fn perExpert(p: *const Plan) bool {
        return p.gu_e.len > 0;
    }

    pub fn uniform(gu: Kind, dn: Kind) Plan {
        return .{ .gu = @splat(gu), .dn = @splat(dn) };
    }
    /// One expert's formats (per-expert table when present, else the layer's).
    pub fn guKindE(p: *const Plan, li: usize, e: usize, experts: usize) Kind {
        return if (p.perExpert()) p.gu_e[li * experts + e] else p.gu[li];
    }
    pub fn dnKindE(p: *const Plan, li: usize, e: usize, experts: usize) Kind {
        return if (p.perExpert()) p.dn_e[li * experts + e] else p.dn[li];
    }
    /// Gate_up BP3 and down Q4 in every layer (and expert): a version 1 file.
    pub fn legacy(p: *const Plan, layers: usize) bool {
        for (p.gu[0..layers], p.dn[0..layers]) |g, d| if (g != .bp3 or d != .q4) return false;
        if (p.perExpert()) for (p.gu_e, p.dn_e) |g, d| if (g != .bp3 or d != .q4) return false;
        return true;
    }
    /// Some matrix of the first `layers` layers (or of an expert) has format k.
    pub fn has(p: *const Plan, k: Kind, layers: usize) bool {
        for (p.gu[0..layers], p.dn[0..layers]) |g, d| if (g == k or d == k) return true;
        for (p.gu_e, p.dn_e) |g, d| if (g == k or d == k) return true;
        return false;
    }
    /// Some layer (or expert) is tcq3: a version 3 file, or 4 with per-expert formats.
    pub fn trellis(p: *const Plan, layers: usize, experts: usize) bool {
        for (p.gu[0..layers], p.dn[0..layers]) |g, d| if (g == .tcq3 or d == .tcq3) return true;
        if (p.perExpert()) for (p.gu_e, p.dn_e) |g, d| if (g == .tcq3 or d == .tcq3) return true;
        _ = experts;
        return false;
    }
};

pub const Header = extern struct {
    magic: [4]u8 = "Q4ZB".*,
    version: u32 = 1,
    fingerprint: u64,
    layers: u32,
    experts: u32,
    hidden: u32,
    inter: u32,
    rot: u32 = 0, // 1: Hadamard-rotated inputs (rot.zig), signs from rot_seed
    _r: u32 = 0,
    rot_seed: u64 = 0,
    kinds: [max_layers][2]u8 = @splat(.{ 0, 0 }), // version 2-3: each layer's gate_up, down Kind.code
    tcq_table: [128]u8 = @splat(0), // version 3: the tcq3 codebook + 128 (the kernels' table)
    _pad: [4096 - 48 - 2 * max_layers - 128]u8 = @splat(0),

    pub fn make(fp: u64, l: Layout, seed: ?u64) Header {
        var h: Header = .{ .fingerprint = fp, .layers = @intCast(l.layers), .experts = @intCast(l.experts), .hidden = @intCast(l.hidden), .inter = @intCast(l.inter), .rot = @intFromBool(seed != null), .rot_seed = seed orelse 0 };
        if (l.plan.legacy(l.layers) and !l.plan.perExpert()) return h;
        h.version = 2;
        for (0..l.layers) |li| h.kinds[li] = .{ l.guKind(li, 0).code(), l.dnKind(li, 0).code() };
        if (l.plan.trellis(l.layers, l.experts)) {
            h.version = 3;
            for (&h.tcq_table, tcq.cb7) |*t, c| t.* = @intCast(@as(i16, c) + 128);
        }
        if (l.plan.perExpert()) h.version = 4; // the table after the header decides
        return h;
    }

    /// A version 4 plan from its table ([layers][experts][2]u8 header codes); the layer
    /// entry must name expert 0. `a` owns the returned slices.
    pub fn planFromTable(h: *const Header, a: std.mem.Allocator, table: []const u8, layers: usize, experts: usize) ?Plan {
        @setRuntimeSafety(true);
        if (h.version != 4 or h.layers != layers or table.len != layers * experts * 2) return null;
        var p: Plan = .{};
        var owned = true; // the caller takes them only with the plan
        const gu = a.alloc(Kind, layers * experts) catch return null;
        defer if (owned) a.free(gu);
        const dn = a.alloc(Kind, layers * experts) catch return null;
        defer if (owned) a.free(dn);
        p.gu_e = gu;
        p.dn_e = dn;
        for (0..layers) |li| for (0..experts) |e| {
            const i = (li * experts + e) * 2;
            gu[li * experts + e] = Kind.ofCode(table[i]) orelse return null;
            dn[li * experts + e] = Kind.ofCode(table[i + 1]) orelse return null;
            if (e == 0) {
                if (h.kinds[li][0] != table[i] or h.kinds[li][1] != table[i + 1]) return null;
                p.gu[li] = gu[li * experts];
                p.dn[li] = dn[li * experts];
            }
        };
        const has_tcq = p.trellis(layers, experts);
        const has_table = std.mem.indexOfNone(u8, &h.tcq_table, &.{0}) != null;
        if (has_tcq != has_table) return null;
        owned = false;
        return p;
    }

    /// The kind table for the file [layers][experts][2]u8 (expert 0's entry is kinds[]).
    pub fn writeKindTable(l: Layout, out: []u8) void {
        for (0..l.layers) |li| for (0..l.experts) |e| {
            const i = (li * l.experts + e) * 2;
            out[i] = l.guKind(li, e).code();
            out[i + 1] = l.dnKind(li, e).code();
        };
    }

    /// The formats it records, or null if this build cannot read them. Version 4's table
    /// is not in the header, so plan() refuses it: planFromTable reads it.
    pub fn plan(h: *const Header) ?Plan {
        @setRuntimeSafety(true);
        var p: Plan = .{};
        if (h.layers > max_layers) return null;
        if (h.version != 3 and h.version != 4 and std.mem.indexOfNone(u8, &h.tcq_table, &.{0}) != null) return null;
        for (h.kinds, 0..) |k, li| {
            const used = (h.version == 2 or h.version == 3 or h.version == 4) and li < h.layers;
            if (!used) {
                if (k[0] != 0 or k[1] != 0) return null;
                continue;
            }
            p.gu[li] = Kind.ofCode(k[0]) orelse return null;
            p.dn[li] = Kind.ofCode(k[1]) orelse return null;
        }
        if (h.version == 4) return null;
        if (h.version == 3) return if (p.trellis(h.layers, 0)) p else null;
        // version 4's table is not in the header: planFromTable reads it
        return if ((h.version == 1 or h.version == 2) and !p.trellis(h.layers, 0)) p else null;
    }
};

pub const Layout = struct {
    layers: usize,
    experts: usize,
    hidden: usize,
    inter: usize,
    plan: Plan = .{},

    pub fn forModel(m: anytype) Layout {
        const c = &m.cfg;
        return .{ .layers = c.numLayers(), .experts = c.num_experts, .hidden = c.hidden_size, .inter = c.moe_inter };
    }
    pub fn ok(l: Layout) bool {
        return l.hidden % G == 0 and l.inter % G == 0 and l.layers <= max_layers and
            l.hidden <= max_hidden and l.inter <= max_inter;
    }
    pub fn guKind(l: Layout, li: usize, e: usize) Kind {
        return l.plan.guKindE(li, e, l.experts);
    }
    pub fn dnKind(l: Layout, li: usize, e: usize) Kind {
        return l.plan.dnKindE(li, e, l.experts);
    }
    pub fn guTiles(l: Layout) usize {
        return 2 * l.inter / 8;
    }
    pub fn dnTiles(l: Layout) usize {
        return l.hidden / 8;
    }
    /// Expert 0's per-expert tile bytes (the simple paths' slices; per-expert plans size
    /// every expert exactly, see guExp/dnExp).
    pub fn guPlanes(l: Layout, li: usize) usize {
        return l.guExp(li, 0);
    }
    pub fn guScales(l: Layout) usize { // f16 count per expert
        return l.guTiles() * (l.hidden / G) * 8;
    }
    pub fn guExp(l: Layout, li: usize, e: usize) usize {
        return l.guTiles() * (l.hidden / G) * l.guKind(li, e).tileBytes();
    }
    pub fn dnExp(l: Layout, li: usize, e: usize) usize {
        return l.dnTiles() * (l.inter / G) * l.dnKind(li, e).tileBytes();
    }
    pub fn dnData(l: Layout, li: usize) usize {
        return l.dnExp(li, 0);
    }
    pub fn dnScales(l: Layout) usize {
        return l.dnTiles() * (l.inter / G) * 8;
    }
    pub fn layerBytes(l: Layout, li: usize) usize {
        var n: usize = 0;
        for (0..l.experts) |e| n += l.guExp(li, e) + 2 * l.guScales() + l.dnExp(li, e) + 2 * l.dnScales();
        return n;
    }
    pub fn maxLayerBytes(l: Layout) usize {
        var m: usize = 0;
        for (0..l.layers) |li| m = @max(m, l.layerBytes(li));
        return m;
    }
    /// Version 4's per-expert kind table, between the header and layer 0, padded to 4 KiB
    /// (a whole page, so layer 0 stays 4 KiB-aligned however many experts).
    pub fn kindTableBytes(l: Layout) usize {
        if (!l.plan.perExpert()) return 0;
        const n = l.layers * l.experts * 2;
        return (n + 4095) / 4096 * 4096;
    }
    pub fn layerOffset(l: Layout, li: usize) usize {
        var at: usize = @sizeOf(Header) + l.kindTableBytes();
        if (!l.plan.perExpert()) {
            // O(1) when every layer has the same stride (uniform plan, the
            // common case); mixed per-layer plans still sum the prefix.
            var uni = true;
            if (li > 1) {
                for (1..li) |k| {
                    if (l.plan.gu[k] != l.plan.gu[0] or l.plan.dn[k] != l.plan.dn[0]) {
                        uni = false;
                        break;
                    }
                }
            }
            if (uni) return at + li * l.layerBytes(0);
        }
        for (0..li) |k| at += l.layerBytes(k);
        return at;
    }
    pub fn fileBytes(l: Layout) usize {
        return l.layerOffset(l.layers);
    }
    fn tilesBefore(l: Layout, li: usize, e: usize, down: bool) usize {
        if (!l.plan.perExpert()) return e * (if (down) l.dnExp(li, 0) else l.guExp(li, 0));
        var n: usize = 0;
        for (0..e) |k| n += if (down) l.dnExp(li, k) else l.guExp(li, k);
        return n;
    }
    fn tilesAll(l: Layout, li: usize, down: bool) usize {
        return l.tilesBefore(li, l.experts, down);
    }
    pub fn guPlanesAt(l: Layout, li: usize, e: usize) usize {
        return l.layerOffset(li) + l.tilesBefore(li, e, false);
    }
    pub fn guScalesAt(l: Layout, li: usize, e: usize) usize {
        return l.layerOffset(li) + l.tilesAll(li, false) + e * 2 * l.guScales();
    }
    pub fn dnDataAt(l: Layout, li: usize, e: usize) usize {
        return l.layerOffset(li) + l.tilesAll(li, false) + l.experts * 2 * l.guScales() + l.tilesBefore(li, e, true);
    }
    pub fn dnScalesAt(l: Layout, li: usize, e: usize) usize {
        return l.layerOffset(li) + l.tilesAll(li, false) + l.experts * 2 * l.guScales() + l.tilesAll(li, true) + e * 2 * l.dnScales();
    }
};

test "ok refuses shapes past the stack buffers" {
    const l: Layout = .{ .layers = 1, .experts = 1, .hidden = 2048, .inter = 512 };
    try std.testing.expect(l.ok());
    var w = l;
    w.hidden = 8192;
    try std.testing.expect(!w.ok());
    w = l;
    w.inter = 2048;
    try std.testing.expect(!w.ok());
}

test "a legacy plan writes a version 1 header; others list their formats and read back" {
    const l: Layout = .{ .layers = 3, .experts = 2, .hidden = 256, .inter = 128 };
    const h1 = Header.make(7, l, null);
    try std.testing.expectEqual(@as(u32, 1), h1.version);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&h1.kinds), 0));
    var m = l;
    m.plan.gu[1] = .bp2;
    m.plan.dn[2] = .q8;
    const h2 = Header.make(7, m, null);
    try std.testing.expectEqual(@as(u32, 2), h2.version);
    const p = h2.plan().?;
    try std.testing.expectEqual(Kind.bp2, p.gu[1]);
    try std.testing.expectEqual(Kind.q8, p.dn[2]);
    try std.testing.expectEqual(Kind.bp3, p.gu[0]);
    try std.testing.expect(m.fileBytes() != l.fileBytes());
    var bad = h2;
    bad.kinds[1][0] = 5;
    try std.testing.expect(bad.plan() == null);
    bad = h1;
    bad.kinds[0][0] = 3; // v1 lists nothing
    try std.testing.expect(bad.plan() == null);
}

test "tcq3r keeps the version 2 header, its code and BP3's tile size" {
    const l: Layout = .{ .layers = 2, .experts = 2, .hidden = 256, .inter = 128 };
    var m = l;
    m.plan = .uniform(Kind.parse("tcq3r").?, .tcq3r);
    const h = Header.make(7, m, null);
    try std.testing.expectEqual(@as(u32, 2), h.version);
    try std.testing.expectEqual([2]u8{ 0x93, 0x93 }, h.kinds[1]);
    try std.testing.expectEqual(Kind.tcq3r, h.plan().?.dn[1]);
    try std.testing.expectEqual(@as(usize, 384), Kind.tcq3r.tileBytes());
    var p = l;
    p.plan = .uniform(.bp3, .bp3);
    try std.testing.expectEqual(p.fileBytes(), m.fileBytes());
}

test "a plan with tcq3 writes a version 3 header with the codebook; v1/v2 must not carry one" {
    const l: Layout = .{ .layers = 3, .experts = 2, .hidden = 256, .inter = 128 };
    var m = l;
    m.plan.gu[1] = .tcq3;
    const h = Header.make(7, m, null);
    try std.testing.expectEqual(@as(u32, 3), h.version);
    try std.testing.expectEqual(Kind.tcq3, h.plan().?.gu[1]);
    try std.testing.expectEqual(Kind.bp3, h.plan().?.gu[0]);
    for (h.tcq_table, tcq.cb7) |t, c| try std.testing.expectEqual(@as(i16, c) + 128, @as(i16, t));
    try std.testing.expectEqual(m.fileBytes(), l.fileBytes()); // tcq3 tiles are BP3's size
    var bad = h;
    bad.version = 2; // tcq3 needs version 3
    try std.testing.expect(bad.plan() == null);
    var v2 = l;
    v2.plan.dn[0] = .q8;
    var h2 = Header.make(7, v2, null);
    try std.testing.expect(h2.plan() != null);
    try std.testing.expect(std.mem.allEqual(u8, &h2.tcq_table, 0));
    h2.tcq_table[5] = 1;
    try std.testing.expect(h2.plan() == null);
    var v3 = Header.make(7, v2, null);
    v3.version = 3; // version 3 without a tcq3 layer
    try std.testing.expect(v3.plan() == null);
}

test "version 4: the kind table round-trips every expert's formats, bad tables refuse" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const layers = 2;
    const experts = 3;
    var gu_e: [layers * experts]Kind = .{ .bp3, .bp2, .q8, .tcq3, .bp3, .q4 };
    var dn_e: [layers * experts]Kind = .{ .q4, .bp3, .q8, .bp2, .tcq3, .q4 };
    var l: Layout = .{ .layers = layers, .experts = experts, .hidden = 256, .inter = 128 };
    l.plan.gu_e = &gu_e;
    l.plan.dn_e = &dn_e;
    for (0..layers) |li| {
        l.plan.gu[li] = gu_e[li * experts];
        l.plan.dn[li] = dn_e[li * experts];
    }
    const h = Header.make(7, l, 42);
    try std.testing.expectEqual(@as(u32, 4), h.version);
    try std.testing.expectEqual(@as(u32, 1), h.rot);
    try std.testing.expectEqual(@as(u64, 42), h.rot_seed);
    try std.testing.expect(h.plan() == null); // v4's table is not in the header
    for (0..layers) |li| { // kinds[] names expert 0
        try std.testing.expectEqual(gu_e[li * experts].code(), h.kinds[li][0]);
        try std.testing.expectEqual(dn_e[li * experts].code(), h.kinds[li][1]);
    }
    try std.testing.expect(std.mem.indexOfNone(u8, &h.tcq_table, &.{0}) != null); // tcq3 somewhere: codebook carried
    const table = try a.alloc(u8, layers * experts * 2);
    defer a.free(table);
    Header.writeKindTable(l, table);
    for (0..layers) |li| {
        for (0..experts) |e| {
            try std.testing.expectEqual(gu_e[li * experts + e].code(), table[(li * experts + e) * 2]);
            try std.testing.expectEqual(dn_e[li * experts + e].code(), table[(li * experts + e) * 2 + 1]);
        }
    }
    const p = Header.planFromTable(&h, aa, table, layers, experts).?;
    try std.testing.expectEqualSlices(Kind, &gu_e, p.gu_e);
    try std.testing.expectEqualSlices(Kind, &dn_e, p.dn_e);
    for (0..layers) |li| {
        try std.testing.expectEqual(gu_e[li * experts], p.gu[li]);
        try std.testing.expectEqual(dn_e[li * experts], p.dn[li]);
        try std.testing.expectEqual(gu_e[li * experts + 1], p.guKindE(li, 1, experts));
        try std.testing.expectEqual(dn_e[li * experts + 2], p.dnKindE(li, 2, experts));
    }
    // refusals (the testing allocator watches these: nothing may leak on the way out)
    try std.testing.expect(Header.planFromTable(&h, a, table, layers + 1, experts) == null);
    try std.testing.expect(Header.planFromTable(&h, a, table[0 .. table.len - 1], layers, experts) == null);
    var hv = h;
    hv.version = 3;
    try std.testing.expect(Header.planFromTable(&hv, a, table, layers, experts) == null);
    var bad1 = try a.dupe(u8, table);
    defer a.free(bad1);
    bad1[2] = 5; // a code this build does not know
    try std.testing.expect(Header.planFromTable(&h, a, bad1, layers, experts) == null);
    var bad2 = try a.dupe(u8, table);
    defer a.free(bad2);
    bad2[0] = Kind.bp2.code(); // expert 0 disagrees with kinds[]
    try std.testing.expect(Header.planFromTable(&h, a, bad2, layers, experts) == null);
    // tcq3 in the table needs the header's codebook, and vice versa
    var gu0: [layers * experts]Kind = @splat(.bp3);
    var dn0: [layers * experts]Kind = @splat(.q4);
    var plain = l;
    plain.plan.gu_e = &gu0;
    plain.plan.dn_e = &dn0;
    for (0..layers) |li| {
        plain.plan.gu[li] = .bp3;
        plain.plan.dn[li] = .q4;
    }
    const hp = Header.make(7, plain, null);
    try std.testing.expectEqual(@as(u32, 4), hp.version);
    try std.testing.expect(std.mem.allEqual(u8, &hp.tcq_table, 0));
    const plain_table = try a.alloc(u8, layers * experts * 2);
    defer a.free(plain_table);
    Header.writeKindTable(plain, plain_table);
    try std.testing.expect(Header.planFromTable(&hp, a, table, layers, experts) == null);
    try std.testing.expect(Header.planFromTable(&h, a, plain_table, layers, experts) == null);
    const pp = Header.planFromTable(&hp, aa, plain_table, layers, experts).?;
    try std.testing.expectEqualSlices(Kind, &gu0, pp.gu_e);
    // out of memory on either allocation: null, and the first slice is not leaked
    var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expect(Header.planFromTable(&h, fa.allocator(), table, layers, experts) == null);
    fa = .init(a, .{ .fail_index = 1 });
    try std.testing.expect(Header.planFromTable(&h, fa.allocator(), table, layers, experts) == null);
}
