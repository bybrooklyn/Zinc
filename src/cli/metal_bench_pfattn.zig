//! `zn metal-check --pfattn`: the prompt's attention kernel alone (k_pf_attend: no copies, no model), one layer
//! at Qwen4's shape: 16 heads of 256, 2 K/V heads, 2,048 rows chosen of 4,080, 1,024 tokens. A few seconds.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const Gpu = @import("../engine/gpu.zig").Gpu;
const PfAttn = @import("../engine/pf_attn.zig").PfAttn;
const attn = @import("../engine/attn.zig");
const Config = @import("../engine/config.zig").Config;
const os = @import("../sys/os.zig");

pub fn run(a: std.mem.Allocator, out: *std.Io.Writer) !void {
    var c: Config = undefined;
    c.num_heads = 16;
    c.num_kv_heads = 2;
    c.head_dim = 256;
    c.idx_group = 4;
    c.idx_budget = 2048;
    c.idx_head_dim = 128;
    c.rotary_dim = 64;
    c.rms_norm_eps = 1e-6;
    c.layer_kinds = &.{ .linear_attention, .indexed_attention };
    const n: usize = if (B.eager()) 8 else 1024; // (the simulator: only that it all runs)
    const p0 = 4080 - n;
    const kb = 512;
    const qd = 16 * 256;
    hal.mac_gpu = true; // (Gpu.init refuses a Mac's GPU no start has chosen)
    const gpu = try Gpu.init(a, 0);
    defer gpu.deinit();
    var tail: [128]f32 = undefined;
    var as = attn.AttnState.init(&c, &tail);
    defer as.deinit(a);
    var prng = std.Random.DefaultPrng.init(12);
    const r = prng.random();
    var row: [512]u16 = undefined;
    for (0..p0 + n) |t| for ([_]*@TypeOf(as.k){ &as.k, &as.v }) |rows| {
        for (&row) |*v| v.* = @truncate(@as(u32, @bitCast(r.floatNorm(f32))) >> 16); // bf16
        @memcpy(try rows.put(a, t), std.mem.sliceAsBytes(&row));
    };
    const q = try a.alloc(f32, 2 * n * qd);
    defer a.free(q);
    for (q) |*v| v.* = r.floatNorm(f32) * 0.2;
    const sel = try a.alloc(u32, n * kb);
    defer a.free(sel);
    // every token its own half or so of the closed groups, ascending
    for (0..n) |t| {
        const groups = (p0 + t + 1) / 4;
        for (sel[t * kb ..][0..kb], 0..) |*s, i| s.* = @intCast(i * groups / kb);
    }
    const x = (try PfAttn.init(a, gpu, &c, p0 + n, n)) orelse return error.NoRoom;
    defer x.deinit();
    try x.kvUp(1, &as, 0, p0 + n);
    const d = try gpu.allocF32(n * qd);
    defer gpu.freeDev(d);
    B.atWork(true);
    defer B.atWork(false);
    var best: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const t0 = os.monoNs();
        try x.attend(1, p0, n, q[0 .. n * qd], q[n * qd ..], sel, d, 0);
        try B.syncStream(gpu.stream);
        best = @min(best, os.monoNs() - t0);
    }
    // multiply-adds: q.K and w.V, each rows x 16 heads x 256
    var rows: f64 = 0;
    for (0..n) |t| {
        const pos = p0 + t + 1;
        rows += @floatFromInt(@min(pos / 4, @as(usize, kb)) * 4 + pos % 4);
    }
    const g = rows * qd * 2 / @as(f64, @floatFromInt(best));
    try out.print("k_pf_attend: {d} tokens in {d:.0} ms, {d:.0} G multiply-adds a second\nVERDICT k_pf_attend {d:.0} G: {s}\n", .{ n, @as(f64, @floatFromInt(best)) / 1e6, g, g, if (g >= 110) "GO" else "STOP" });
    try out.flush();
}
