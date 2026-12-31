//! The processor's int8 trunk beside a Mac's GPU (or -Dmetal-sim), on the matrices a package has: the big ones int8
//! with int8 inputs, the gates and hyper connections as stored. Both do the same arithmetic but for the order of sums,
//! a ten millionth. That stays so until it takes an input of a matrix over a half: then it is a whole step of 127
//! apart, the numbers jump, and they do on one processor whose state was moved by a millionth just as well.
const std = @import("std");
const testing = std.testing;
const hal = @import("hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Mat = @import("cpu/mat.zig").Mat;
const mat = @import("cpu/mat.zig");
const mz = @import("../models/qwen4/model.zig");
const trunk8 = @import("cpu/trunk8.zig");
const state = @import("../models/qwen4/state.zig");
const dt = @import("../text_generation/one_step/determinism_test.zig");

/// The matrices a package keeps as int8 rows.
pub fn pack(a: std.mem.Allocator, m: *mz.Model) !void {
    for (@constCast(m.layers)) |*l| {
        if (l.gdn) |*g| for ([_]*Mat{ &g.qkv, &g.z, &g.out }) |x| try rows(a, x);
        if (l.attn) |*t| for ([_]*Mat{ &t.q, &t.k, &t.v, &t.o, &t.idx }) |x| try rows(a, x);
        for ([_]*Mat{ &l.moe.sh_gate, &l.moe.sh_up, &l.moe.sh_down }) |x| try rows(a, x);
    }
    try rows(a, &m.lm_head);
}
fn rows(a: std.mem.Allocator, m: *Mat) !void {
    if (m.cols % 64 != 0 or m.enc == .q8r64) return;
    var hold: ?[]u8 = null;
    const b = try @import("trunk_cache.zig").q8Rows(a, null, &.{m.*}, 6, mat.q8RowBytes(m.cols), &hold);
    m.* = .{ .enc = .q8r64, .rows = m.rows, .cols = m.cols, .data = b };
}

test "Metal: the int8 trunk on the GPU and on the processor are apart as one moved by a millionth" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const oracle: trunk8.Kernels = .{ .dot = trunk8.plain };
    trunk8.forced = @as(?*const trunk8.Kernels, &oracle);
    defer trunk8.forced = null;
    const least = trunk8.min_size;
    trunk8.min_size = 0;
    defer trunk8.min_size = least;
    const alone = state.par_threshold;
    state.par_threshold = 0; // (the pool is where the int8 kernels are)
    defer state.par_threshold = alone;
    const pool = try @import("cpu/pool.zig").Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    dt.Wide.real_heads = true;
    defer dt.Wide.real_heads = false;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    try pack(arena.allocator(), m);
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try mz.offload.upload(gpu, m, .{ .q8 = false, .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, m);
    defer dev.deinit();
    var cpu = try mz.State.init(gpa, m);
    defer cpu.deinit();
    cpu.pool = pool;
    var st = try mz.State.init(gpa, m);
    defer st.deinit();
    st.gpu = gpu;
    try dev.push(&st);
    st.dev = dev;
    defer st.dev = null;
    // the processor against itself, a state moved by a millionth: what the order of sums does to it
    var near = try mz.State.init(gpa, m);
    defer near.deinit();
    near.pool = pool;
    var worst: [2]f32 = @splat(0);
    for (0..40) |i| {
        const id: u32 = @intCast((i * 37 + 11) % m.cfg.vocab_size);
        const c = (try m.step(&cpu, id, true)).?;
        const g = apart(c, (try m.step(&st, id, true)).?);
        const n = apart(c, (try m.step(&near, id, true)).?);
        for (near.layers) |*l| if (l.gdn) |*x| for (x.s) |*v| {
            v.* *= 1 + 1e-6;
        };
        worst = .{ @max(worst[0], g), @max(worst[1], n) };
        // the first numbers are the same but for sums; later ones no further apart than the nudge takes them
        if (i < 4) try testing.expect(g < 1e-6) else try testing.expect(g < 1e-5 + 4 * worst[1]);
    }
    try testing.expect(!gpu.failed);
}

fn apart(a: []const f32, b: []const f32) f32 {
    var big: f32 = 0;
    var off: f32 = 0;
    for (a, b) |x, y| {
        big = @max(big, @abs(x));
        off = @max(off, @abs(x - y));
    }
    return off / big;
}
