//! `zn metal-check --bench`'s attention lines: one layer's decode attention at the real shape
//! (attn_dev.zig's launches), by K/V format and length of the chat, ten layers queued to a wait
//! as a token has them.
const std = @import("std");
const hal = @import("../../../engine/hardware/hal.zig");
const B = hal.Backend;
const os = @import("../../../operating_systems/os.zig");
const at = @import("../../../engine/hardware/apple/metal_check_attn.zig");
const U = at.U;
const m = at.real;

const layers = 10; // a token's attention layers
const rounds = 20;

fn launch(f: hal.Func, grid: [3]u32, block: u32, smem: u32, args: anytype) !void {
    var vals: [args.len]u64 = @splat(0);
    var ptrs: [args.len]?*anyopaque = undefined;
    inline for (0..args.len) |i| {
        const v = args[i];
        @memcpy(std.mem.asBytes(&vals[i])[0..@sizeOf(@TypeOf(v))], std.mem.asBytes(&v));
        ptrs[i] = &vals[i];
    }
    try B.launch(f, grid, .{ block, 1, 1 }, smem, null, &ptrs);
}

/// A buffer of small finite numbers, whatever format reads it.
fn filled(a: std.mem.Allocator, n: usize) !hal.DevPtr {
    const d = try B.alloc(n);
    const v = try a.alloc(u8, n);
    defer a.free(v);
    @memset(v, 0x3c);
    try B.upload(d, v, null);
    return d;
}

fn one(comptime f: at.Fmt, a: std.mem.Allocator, mod: hal.Module, n_tok: usize, out: *std.Io.Writer) !void {
    const qd = m.nh * m.hd;
    const kvd = m.nkv * m.hd;
    const iqo = 2 * qd + 2 * kvd;
    const rb = f.rowBytes(m.hd);
    const ng = n_tok / m.gsz + 8;
    const vis = m.kb * m.gsz + m.gsz;
    const splits = @min(32, (vis + 63) / 64);
    const chunk = (vis + splits - 1) / splits;
    const x = switch (f) {
        .bf16 => "",
        .int8 => "8",
        .nvfp4 => "4",
    };
    const qh: usize = if (f == .bf16) 2 else 4;
    var bufs: [12]hal.DevPtr = @splat(0);
    defer for (bufs) |b| if (b != 0) B.free(b);
    const sizes = [_]usize{ (iqo + (m.ih + 1) * m.D) * 4, qd * 4, (n_tok + 8) * m.nkv * rb, (n_tok + 8) * m.nkv * rb, ng * m.D * 4, m.D * 4, (kvd + 2 * m.D) * 4, (4 + 2 * m.rot) * 4, (2 * m.hd + 2 * m.D) * 4, ng * 4, m.kb * 4, m.nh * splits * (m.hd + 2) * 4 };
    for (&bufs, sizes) |*b, n| b.* = try filled(a, n);
    const proj, const q, const K, const V, const keys, const tail, const stage, const meta, const norms, const scores, const sel, const part = bufs;
    const o = try filled(a, qd * 5 + qd / 64 * 4); // the output, its int8 copy, the scales
    defer B.free(o);
    try B.upload(meta, std.mem.asBytes(&U(n_tok)), null);
    const prep = try B.getFunc(mod, if (f == .bf16) "k_attn_prep" else "k_attn_prepq");
    const score = try B.getFunc(mod, "k_attn_score");
    const topk = try B.getFunc(mod, "k_attn_topk");
    const attend = try B.getFunc(mod, "k_attn_attend" ++ x ++ "_gqa");
    const combine = try B.getFunc(mod, "k_attn_combine_q");
    const flags: u32 = if (f == .nvfp4) 1 else 4;
    const rbs = if (f == .bf16) .{} else .{U(rb)};
    const inv: f32 = 1.0 / @sqrt(@as(f32, m.D));
    const scale: f32 = 1.0 / @sqrt(@as(f32, m.hd));
    var us: [4]f64 = undefined; // prep; score and top-k; attend and combine; the layer
    for (&us, 0..) |*t, part_| {
        var best: f64 = std.math.inf(f64);
        for (0..rounds) |_| {
            const t0 = os.monoNs();
            for (0..layers) |_| {
                if (part_ == 0 or part_ == 3) try launch(prep, .{ U(m.nh + m.nkv + m.ih + 1), 1, 1 }, 256, 0, .{ proj, q, K, V, keys, tail, stage, meta, norms, U(m.nh), U(m.nkv), U(m.hd), U(m.rot), U(m.ih), U(m.D), U(m.gsz), m.eps } ++ (if (f == .bf16) .{} else .{ U(rb), flags }));
                if (part_ == 1 or part_ == 3) {
                    try launch(score, .{ U((ng + 63) / 64), 1, 1 }, U(64 * m.ih), U(4 * m.ih * (m.D + 64)), .{ keys, proj + iqo * 4, meta, scores, U(m.ih), U(m.D), U(m.gsz), U(m.kb), inv });
                    try launch(topk, .{ 1, 1, 1 }, 1024, 0, .{ scores, meta, sel, U(m.gsz), U(m.kb) });
                }
                if (part_ == 2 or part_ == 3) {
                    try launch(attend, .{ U(m.nh / qh), U(splits), 1 }, 128, 0, .{ q, K, V, sel, meta, part, U(m.nh), U(m.nkv), U(m.hd), U(m.gsz), U(m.kb), U(chunk), scale } ++ rbs);
                    try launch(combine, .{ U(m.nh), 1, 1 }, U(m.hd), 0, .{ part, proj, o, U(splits), U(m.hd), o + qd * 4, o + qd * 5 });
                }
            }
            try B.syncStream(null);
            best = @min(best, @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e3 / layers);
        }
        t.* = best;
    }
    try out.print("  attention, {s: <5} {d: >5} tokens: {d:.0} us a layer (rows {d:.0}, groups {d:.0}, attend {d:.0}), {d:.1} ms a token\n", .{ @tagName(f), n_tok, us[3], us[0], us[1], us[2], us[3] * layers / 1e3 });
    try out.flush();
}

pub fn run(a: std.mem.Allocator, mod: hal.Module, out: *std.Io.Writer) !void {
    inline for (.{ at.Fmt.bf16, at.Fmt.int8, at.Fmt.nvfp4 }) |f| {
        for ([_]usize{ 512, 2048, 8192, 32768 }) |n| try one(f, a, mod, n, out);
    }
}
