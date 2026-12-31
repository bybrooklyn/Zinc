//! Tests of attn.zig.
const std = @import("std");
const Config = @import("../../models/qwen4/config.zig").Config;
const mat = @import("../../hardware/cpu/mat.zig");
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
const attn = @import("attn.zig");
const f32ToBf16 = attn.f32ToBf16;
const Rows = attn.Rows;
const Paged = attn.Paged;
const Plain = attn.Plain;
const Nv4 = attn.Nv4;
const attend = attn.attend;

const matvec = mat.matvec;

test "attend: a KV head's query heads at once give head-by-head bits, real shape" {
    const gpa = std.testing.allocator;
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_group = 4;
    const n_tok = 203;
    const kvd = 2 * 256;
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    var kp: Rows = .init(kvd * 2);
    defer kp.deinit(gpa);
    var vp: Rows = .init(kvd * 2);
    defer vp.deinit(gpa);
    var row: [kvd]u16 = undefined;
    for (0..n_tok) |t| for ([_]*Rows{ &kp, &vp }) |rows| {
        for (&row) |*v| v.* = f32ToBf16(r.floatNorm(f32));
        @memcpy(try rows.put(gpa, t), std.mem.sliceAsBytes(&row));
    };
    var q: [16 * 256]f32 = undefined;
    for (&q) |*v| v.* = r.floatNorm(f32);
    var sel: [30]u32 = undefined;
    for (&sel, 0..) |*s, i| s.* = @intCast(i + r.uintLessThan(u32, 20));
    const n_vis = sel.len * 4 + 3;
    var w: [16 * n_vis]f32 = undefined;
    var want: [16 * 256]f32 = undefined;
    var got: [16 * 256]f32 = undefined;
    const kv = Paged(u16, .bf16).of(&kp, &vp, 2, 256);
    defer attn.no_group = null;
    attn.no_group = true;
    attend(Paged(u16, .bf16), kv, &c, null, &sel, n_tok, 200, &q, &w, n_vis, &want);
    attn.no_group = false;
    attend(Paged(u16, .bf16), kv, &c, null, &sel, n_tok, 200, &q, &w, n_vis, &got);
    try std.testing.expectEqualSlices(f32, &want, &got);
}

test "attend: pooled decode groups by KV head (bf16/int8/nvfp4), bits unchanged" {
    const gpa = std.testing.allocator;
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_group = 4;
    const n_tok = 1023; // past 256: pooled decode
    const tail = 1020;
    const n_vis = 40 * 4 + 3;
    const pool = try Pool.create(gpa, std.testing.io, 4);
    defer pool.destroy();
    defer attn.no_group = null;
    var prng = std.Random.DefaultPrng.init(23);
    const r = prng.random();
    var q: [16 * 256]f32 = undefined;
    for (&q) |*v| v.* = r.floatNorm(f32);
    var sel: [40]u32 = undefined;
    for (&sel, 0..) |*s, i| s.* = @intCast(i * 3 + r.uintLessThan(u32, 3));
    var w: [16 * n_vis]f32 = undefined;
    var want: [16 * 256]f32 = undefined;
    var got: [16 * 256]f32 = undefined;
    inline for ([_]struct { T: type, codec: @import("../../models/qwen4/state.zig").KvCodec }{ .{ .T = u16, .codec = .bf16 }, .{ .T = u8, .codec = .nvfp4 }, .{ .T = u8, .codec = .int8 } }) |cfg| {
        const rb = switch (cfg.codec) {
            .bf16 => 2 * 256 * 2,
            .nvfp4 => 2 * nvfp4.rowBytes(256),
            .int8 => 2 * int8kv.rowBytes(256),
        };
        var kp: Rows = .init(rb);
        defer kp.deinit(gpa);
        var vp: Rows = .init(rb);
        defer vp.deinit(gpa);
        var x: [256]f32 = undefined;
        for (0..n_tok) |t| for ([_]*Rows{ &kp, &vp }) |rows| {
            const dst = try rows.put(gpa, t);
            if (cfg.codec == .bf16) {
                for (std.mem.bytesAsSlice(u16, dst)) |*v| v.* = f32ToBf16(r.floatNorm(f32));
            } else {
                for (0..2) |h| {
                    for (&x) |*v| v.* = r.floatNorm(f32);
                    const row = dst[h * (rb / 2) ..][0 .. rb / 2];
                    if (cfg.codec == .nvfp4) {
                        nvfp4.encodeRow(&x, row);
                    } else {
                        int8kv.encodeRow(&x, row);
                    }
                }
            }
        };
        const kv = Paged(cfg.T, cfg.codec).of(&kp, &vp, 2, 256);
        for ([_]?*Pool{ pool, null }) |pl| {
            attn.no_group = true;
            attn.grouped_rows.store(0, .monotonic);
            attend(Paged(cfg.T, cfg.codec), kv, &c, pl, &sel, n_tok, tail, &q, &w, n_vis, &want);
            try std.testing.expectEqual(@as(u64, 0), attn.grouped_rows.load(.monotonic));
            attn.no_group = false;
            attn.grouped_rows.store(0, .monotonic);
            attend(Paged(cfg.T, cfg.codec), kv, &c, pl, &sel, n_tok, tail, &q, &w, n_vis, &got);
            try std.testing.expectEqualSlices(f32, &want, &got);
            // 4 threads: 2 chunks of 4 of a KV head's 8 query heads, 2 KV heads = 4 tasks
            // (unpooled: one a KV head), each decoding every visible K and V row once;
            // int8 goes head by head
            const tasks: u64 = if (cfg.codec == .int8) 0 else if (pl != null) 4 else 2;
            try std.testing.expectEqual(tasks * n_vis * 2, attn.grouped_rows.load(.monotonic));
        }
    }
}

test "attend: paged rows give the contiguous layout's output, pooled or not" {
    const gpa = std.testing.allocator;
    const nh = 4;
    const nkv = 2;
    const hd = 32;
    const n_tok = 299; // past 256: heads go to the pool; a 3-token open tail
    var c: Config = undefined;
    c.num_heads = nh;
    c.num_kv_heads = nkv;
    c.head_dim = hd;
    c.idx_group = 4;
    const pool = try Pool.create(gpa, std.testing.io, 3);
    defer pool.destroy();
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var q: [nh * hd]f32 = undefined;
    for (&q) |*v| v.* = r.floatNorm(f32);
    var sel: [20]u32 = undefined;
    for (&sel, 0..) |*s, i| s.* = @intCast(i * 3 + r.uintLessThan(u32, 3));
    const n_vis = sel.len * 4 + 3;
    var w: [nh * n_vis]f32 = undefined;
    var want: [nh * hd]f32 = undefined;
    var got: [nh * hd]f32 = undefined;

    inline for (.{ u16, f32, u8 }) |T| {
        const rb = if (T == u8) nkv * nvfp4.rowBytes(hd) else nkv * hd * @sizeOf(T);
        const kc = try gpa.alloc(u8, n_tok * rb);
        defer gpa.free(kc);
        const vc = try gpa.alloc(u8, n_tok * rb);
        defer gpa.free(vc);
        for ([_][]u8{ kc, vc }) |buf| switch (T) {
            u8 => for (0..n_tok * nkv) |i| {
                var x: [hd]f32 = undefined;
                for (&x) |*v| v.* = r.floatNorm(f32);
                nvfp4.encodeRow(&x, buf[i * (rb / nkv) ..][0 .. rb / nkv]);
            },
            u16 => for (std.mem.bytesAsSlice(u16, buf)) |*v| {
                v.* = f32ToBf16(r.floatNorm(f32));
            },
            else => for (std.mem.bytesAsSlice(f32, buf)) |*v| {
                v.* = r.floatNorm(f32);
            },
        };
        var kp: Rows = .{ .row_bytes = rb, .shift = 3 };
        defer kp.deinit(gpa);
        var vp: Rows = .{ .row_bytes = rb, .shift = 3 };
        defer vp.deinit(gpa);
        for (0..n_tok) |t| {
            @memcpy(try kp.put(gpa, t), kc[t * rb ..][0..rb]);
            @memcpy(try vp.put(gpa, t), vc[t * rb ..][0..rb]);
        }
        for ([_]?*Pool{ null, pool }) |pl| {
            if (T == u8) {
                attend(Nv4, .{ .K = kc, .V = vc, .stride = rb, .rb = rb / nkv }, &c, pl, &sel, n_tok, 296, &q, &w, n_vis, &want);
            } else {
                const K: []const T = @alignCast(std.mem.bytesAsSlice(T, kc));
                const V: []const T = @alignCast(std.mem.bytesAsSlice(T, vc));
                attend(Plain(T), .{ .K = K, .V = V, .kv_dim = nkv * hd, .hd = hd }, &c, pl, &sel, n_tok, 296, &q, &w, n_vis, &want);
            }
            attend(Paged(T, if (T == u8) .nvfp4 else .bf16), .of(&kp, &vp, nkv, hd), &c, pl, &sel, n_tok, 296, &q, &w, n_vis, &got);
            try std.testing.expectEqualSlices(f32, &want, &got);
        }
    }
}
