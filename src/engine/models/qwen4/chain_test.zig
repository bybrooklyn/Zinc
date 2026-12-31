//! Chained verify rounds on the wide tiny model, with partial acceptance (1..k kept) and
//! two-branch trees, give the logits of host steps: no drift between rounds.
const std = @import("std");
const testing = std.testing;
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const offload = @import("../../experts/loading/offload.zig");
const model = @import("model.zig");
const verify_dev = @import("../../speculative_decoding/checking/verify_dev.zig");
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const dt = @import("../../text_generation/one_step/determinism_test.zig");

/// The first `n` tokens' logits: device steps (chunk 1) or rounds of `chunk`, all kept.
/// `float`: BF16 experts instead of the quantized ones.
fn run(w: *dt.Wide, pool: *Pool, gpu: ?*Gpu, chunk: usize, n: usize, tree: bool, float: bool) ![]f32 {
    const gpa = testing.allocator;
    const m = &w.model;
    const V = m.cfg.vocab_size;
    var st = try model.State.init(gpa, m);
    st.pool = pool;
    st.bf16_experts = float;
    defer st.deinit();
    const toks = dt.tokens();
    const out = try gpa.alloc(f32, n * V);
    errdefer gpa.free(out);
    if (gpu == null) {
        for (toks[0..n], 0..) |t, i| @memcpy(out[i * V ..][0..V], (try m.step(&st, t, true)).?);
        return out;
    }
    st.pool = pool;
    st.gpu = gpu;
    const d = try model.devstep.Dev.init(gpa, gpu.?, m);
    defer d.deinit();
    try d.push(&st);
    st.dev = d;
    var i: usize = 0;
    var r: usize = 0; // the round, to vary what is kept
    while (i < n) : (r += 1) {
        const k = @min(chunk, n - i);
        const t = toks[i..][0..k];
        if (chunk == 1) {
            @memcpy(out[i * V ..][0..V], (try m.step(&st, t[0], true)).?);
            i += 1;
            continue;
        }
        // keep 1..k tokens, or all in a chain of `chunk` (the rest fed again by the next round)
        const keep = if (n - i == k) k else 1 + (r * 7 + r / 3) % k;
        var buf: [2 * 8 * 320]f32 = undefined;
        if (tree and k >= 2) {
            // a second branch from the same root: one shared token, then others
            var nodes: [16]u32 = undefined;
            @memcpy(nodes[0..k], t);
            nodes[k] = t[0];
            for (nodes[k + 1 .. 2 * k], 0..) |*v, j| v.* = @intCast((i * 31 + j * 17 + 5) % 320);
            const si = r % 2;
            const path = if (si == 0) t else nodes[k .. 2 * k];
            // the branch kept must be the real tokens: branch 1 only up to its shared root
            const kk = if (si == 0) keep else 1;
            try verify_dev.run(m, &st, d, nodes[0 .. 2 * k], &.{ k, k }, buf[0 .. 2 * k * V], null);
            @memcpy(out[i * V ..][0 .. kk * V], buf[si * k * V ..][0 .. kk * V]);
            try verify_dev.keep(m, &st, d, si, path, kk);
            i += kk;
        } else {
            try verify_dev.run(m, &st, d, t, &.{k}, buf[0 .. k * V], null);
            @memcpy(out[i * V ..][0 .. keep * V], buf[0 .. keep * V]);
            try verify_dev.keep(m, &st, d, 0, t, keep);
            i += keep;
        }
    }
    return out;
}

test "chained rounds, cut back and tree, give the logits of steps" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    const V = w.model.cfg.vocab_size;
    const n = 96;
    const cpu = try run(&w, pool, null, 1, n, false, true);
    defer gpa.free(cpu);
    defer gdn_round.snap = null;
    defer model.devstep.gpu_attn = false;
    // Float experts, against the CPU: every row. (Quantized ones are not: where an 8-bit input
    // code of an expert sits on a rounding edge, two GPUs take different codes for the same sum.)
    // Quantized experts, against the same GPU's steps.
    for ([_]bool{ true, false }) |float| for ([_]bool{ false, true }) |ga| {
        model.devstep.gpu_attn = ga;
        const step = try run(&w, pool, gpu, 1, n, false, float);
        defer gpa.free(step);
        if (float) try testing.expectEqual(0, apart(cpu, step, V));
        for ([_]bool{ false, true }) |old| for ([_]usize{ 4, 4, 3, 2 }, [_]bool{ false, true, true, true }) |chunk, tree| {
            if (tree and !ga) continue; // trees need the attention mirror
            if (old and float) continue;
            gdn_round.snap = old;
            defer gdn_round.snap = null;
            const got = try run(&w, pool, gpu, chunk, n, tree, float);
            defer gpa.free(got);
            // The batched rows and the step may round differently, and with quantized experts one
            // other code moves the rows after it: most rows must agree. A lost accepted token or
            // cut would break far more.
            const bad = apart(if (float) cpu else step, got, V);
            const most: usize = if (float) 0 else n / 5;
            try testing.expect(bad <= most);
        };
    };
}

/// Rows with a logit 0.01 or more apart (or not a number).
fn apart(a: []const f32, b: []const f32, V: usize) usize {
    var bad: usize = 0;
    for (0..a.len / V) |row| {
        for (a[row * V ..][0..V], b[row * V ..][0..V]) |x, y| if (!(@abs(x - y) < 0.01)) {
            bad += 1;
            break;
        };
    }
    return bad;
}
