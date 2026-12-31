//! ZINC_ATTN_QUAD: four heads against each decoded K row give one head's bits. ZINC_ATTN_BENCH=1 also times both.
const std = @import("std");
const attn = @import("attention/sparse/attn.zig");
const nvfp4 = @import("kv_cache/nvfp4.zig");
const Config = @import("models/qwen4/config.zig").Config;
const os = @import("../operating_systems/os.zig");

test "attention four heads a row: the bits of one head a row" {
    const gpa = std.testing.allocator;
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_group = 4;
    c.idx_budget = 2048;
    c.idx_head_dim = 128;
    const bench = std.c.getenv("ZINC_ATTN_BENCH") != null;
    const n_tok: usize = if (bench) 4080 else 300;
    const kb: usize = if (bench) 512 else 40;
    const toks: usize = if (bench) 16 else 3;
    var tail: [128]f32 = undefined;
    var as = attn.AttnState.init(&c, &tail);
    defer as.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    const rb = nvfp4.rowBytes(256);
    var f: [512]f32 = undefined;
    for (0..n_tok) |t| for ([_]*@TypeOf(as.k){ &as.k, &as.v }, [_]*@TypeOf(as.k){ &as.k4, &as.v4 }) |rows, rows4| {
        for (&f) |*v| v.* = r.floatNorm(f32);
        for (std.mem.bytesAsSlice(u16, try rows.put(gpa, t)), f) |*d, v| d.* = @truncate(@as(u32, @bitCast(v)) >> 16);
        const o = try rows4.put(gpa, t);
        for (0..2) |h| nvfp4.encodeRow(f[h * 256 ..][0..256], o[h * rb ..][0..rb]);
    };
    const n_vis = kb * 4 + n_tok % 4;
    const sel = try gpa.alloc(u32, kb);
    defer gpa.free(sel);
    for (sel, 0..) |*s, i| s.* = @intCast(i * (n_tok / 4) / kb);
    const q = try gpa.alloc(f32, 16 * 256);
    defer gpa.free(q);
    for (q) |*v| v.* = r.floatNorm(f32) * 0.2;
    const w = try gpa.alloc(f32, 16 * n_vis);
    defer gpa.free(w);
    var out: [2][16 * 256]f32 = undefined;
    defer attn.quad = null;
    inline for (.{ attn.Paged(u16, .bf16), attn.Paged(u8, .nvfp4) }, .{ "bf16", "nvfp4" }) |R, name| {
        const kv: R = if (R == attn.Paged(u16, .bf16)) .of(&as.k, &as.v, 2, 256) else .of(&as.k4, &as.v4, 2, 256);
        var ns: [2]u64 = @splat(std.math.maxInt(u64));
        for (0..if (bench) 6 else 1) |_| for (0..2) |way| {
            attn.quad = way == 1;
            const t0 = os.monoNs();
            for (0..toks) |_| attn.attend(R, kv, &c, null, sel, n_tok, n_tok / 4 * 4, q, w, n_vis, &out[way]);
            ns[way] = @min(ns[way], os.monoNs() - t0);
        };
        try std.testing.expectEqualSlices(u32, @ptrCast(&out[0]), @ptrCast(&out[1]));
        if (bench) {
            const macs: f64 = @floatFromInt(n_vis * 16 * 256 * 2 * toks);
            std.debug.print("attend {s}, one thread: one head a row {d:.1} G/s, four {d:.1} G/s\n", .{ name, macs / @as(f64, @floatFromInt(ns[0])), macs / @as(f64, @floatFromInt(ns[1])) });
        }
    }
}
