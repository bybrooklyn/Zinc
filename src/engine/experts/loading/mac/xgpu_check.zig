//! ZINC_XGPU_CHECK=N on a Mac with ZINC_XGPU=1: for the first N steps the processor computes each layer's routed
//! experts once more from the same input, and every stage is compared: the choice, its weights, the input as int8,
//! each expert's gate and up, each expert's output, the sum. The GPU's numbers go on, so a difference in one
//! layer is that layer's own. It waits after each layer, so what only goes wrong when the GPU is ahead does not
//! show here: then the text differs from an unchecked run's, and nothing is found below.
const std = @import("std");
const B = @import("../../../hardware/hal.zig").Backend;
const Ptr = @import("../../../hardware/hal.zig").DevPtr;
const State = @import("../../../models/qwen4/state.zig").State;
const moe = @import("../../choosing/moe.zig");
const bpx = @import("../bpx.zig");
const XGpu = @import("xgpu.zig").XGpu;

pub const Stage = enum { choice, weights, input, gate_up, output, sum };
pub const stages = @typeInfo(Stage).@"enum".field_names.len;

/// Steps still to check; tests set it.
pub var left: usize = 0;
var asked = false;
pub var layers: u64 = 0;
pub var wrong: [stages]u64 = @splat(0); // [stage] layers with a difference
var worst: [stages]f32 = @splat(0);
var in_place_wrong: u64 = 0; // experts
var read_wrong: u64 = 0;
var in_place_all: u64 = 0;
var read_all: u64 = 0;
var step: usize = 0;
var said: usize = 0;

pub fn begin() void {
    if (!asked) {
        asked = true;
        if (std.c.getenv("ZINC_XGPU_CHECK")) |v| left = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
    }
}

/// After a step that had layers here.
pub fn end() void {
    if (left == 0) return;
    left -= 1;
    step += 1;
}

pub const Diff = struct { n: usize = 0, at: usize = 0, a: f32 = 0, b: f32 = 0, rel: f32 = 0 };

/// Numbers with other bits: how many, the first, and the largest distance over the largest number of b.
pub fn diff(a: []const f32, b: []const f32) Diff {
    var d: Diff = .{};
    var top: f32 = 0;
    var far: f32 = 0;
    for (a, b, 0..) |x, y, i| {
        top = @max(top, @abs(y));
        if (@as(u32, @bitCast(x)) == @as(u32, @bitCast(y))) continue;
        if (d.n == 0) d = .{ .at = i, .a = x, .b = y };
        d.n += 1;
        far = if (std.math.isFinite(x - y)) @max(far, @abs(x - y)) else std.math.inf(f32);
    }
    d.rel = if (d.n == 0) 0 else far / @max(top, std.math.floatMin(f32));
    return d;
}

fn note(s: Stage, li: usize, what: []const u8, d: Diff, of: usize) void {
    worst[@backingInt(s)] = @max(worst[@backingInt(s)], d.rel);
    if (said >= 40 or @import("builtin").is_test) return;
    said += 1;
    std.debug.print("experts check: step {d}, layer {d}, {s}{s}: {d} of {d} differ, first at {d}: GPU {e} CPU {e}, at most {e} of the largest\n", .{ step, li, @tagName(s), what, d.n, of, d.at, d.a, d.b, d.rel });
}

fn floats(p: Ptr, n: usize) []const f32 {
    return @as([*]const f32, @ptrFromInt(p))[0..n];
}

/// Layer li, just sent: xl is its input and the router's logits, y the GPU's sum.
pub fn layer(x: *XGpu, c: anytype, st: *State, li: usize, m: *const moe.Moe, xl: Ptr, y: Ptr) !void {
    if (left == 0) return;
    try B.syncStream(x.gpu.stream); // (serves what is missing first)
    const H = x.hidden;
    const I = x.inter;
    const in = floats(xl, H + x.experts);
    const bp = m.bp.?;
    const table = @as([*]const u32, @ptrFromInt(x.owned[0]))[0 .. 1 + x.k];
    const list = @as([*]const [4]u64, @ptrFromInt(x.owned[8]))[0 .. 3 * x.k];
    var bad: [stages]bool = @splat(false);
    layers += 1;
    defer for (&wrong, bad) |*w, b| {
        w.* += @intFromBool(b);
    };
    const n = moe.routeSel(c, st, li, in[H..]);
    const sel = st.moe_sel[0..n];
    if (table[0] != n or !std.mem.eql(u32, table[1..][0..@min(n, x.k)], sel)) {
        bad[@backingInt(Stage.choice)] = true;
        if (said < 40 and !@import("builtin").is_test) std.debug.print("experts check: step {d}, layer {d}, choice: GPU {any} CPU {any}\n", .{ step, li, table[1..], sel });
        return; // (nothing after it can be compared)
    }
    const w = diff(floats(x.owned[1], n), st.moe_w[0..n]);
    if (w.n > 0) {
        bad[@backingInt(Stage.weights)] = true;
        note(.weights, li, "", w, n);
    }
    var q: [8192]i8 align(64) = undefined;
    var sum: [8192 / bpx.ag]i32 = undefined;
    var scale: [8192 / bpx.ag]f32 = undefined;
    { // the input, as moe.zig's bpStep makes it
        var v: [8192]f32 align(64) = undefined;
        const g = H / bpx.ag;
        @memcpy(v[0..H], in[0..H]);
        bpx.quantRot(bpx.guSigns(bp), v[0..H], q[0..H], sum[0..g], scale[0..g]);
        const gq = @as([*]const i8, @ptrFromInt(x.owned[6]))[0..H];
        var d = diff(floats(x.owned[7], g), scale[0..g]);
        if (d.n > 0) note(.input, li, " (scales)", d, g);
        if (d.n > 0) bad[@backingInt(Stage.input)] = true;
        d = .{};
        for (gq, q[0..H], 0..) |a, b, i| if (a != b) {
            if (d.n == 0) d = .{ .at = i, .a = @floatFromInt(a), .b = @floatFromInt(b) };
            d.n += 1;
            d.rel = @max(d.rel, @abs(@as(f32, @floatFromInt(a)) - @as(f32, @floatFromInt(b))) / 127);
        };
        if (d.n > 0) note(.input, li, " (int8)", d, H);
        if (d.n > 0) bad[@backingInt(Stage.input)] = true;
    }
    const out = try x.gpa.alloc(f32, H + 2 * I);
    defer x.gpa.free(out);
    const gu = out[H..]; // (moe.zig works on in its own copy)
    moe.runExperts(c, st, m, in[0..H], sel, st.moe_w[0..n], out[0..H]);
    for (sel, 0..) |e, i| {
        const read = list[i][0] == 0; // (not in memory for the GPU: the processor put it into its place)
        (if (read) &read_all else &in_place_all).* += 1;
        bpx.xmat.gemv(&bp.gu[e], &q, &sum, &scale, gu.ptr);
        const g = diff(floats(x.owned[2] + 4 * i * 2 * I, 2 * I), gu);
        const o = diff(floats(x.owned[5] + 4 * i * H, H), st.moe_y[i * H ..][0..H]);
        if (g.n + o.n == 0) continue;
        (if (read) &read_wrong else &in_place_wrong).* += 1;
        var b: [64]u8 = undefined;
        const what = std.fmt.bufPrint(&b, " of expert {d} ({s}, {t}/{t})", .{ e, if (read) "just read" else "in place", bp.gu[e].kind, bp.dn[e].kind }) catch "";
        if (g.n > 0) {
            bad[@backingInt(Stage.gate_up)] = true;
            note(.gate_up, li, what, g, 2 * I);
        }
        if (o.n > 0) {
            bad[@backingInt(Stage.output)] = true;
            note(.output, li, what, o, H);
        }
    }
    const s = diff(floats(y, H), out[0..H]);
    if (s.n > 0) {
        bad[@backingInt(Stage.sum)] = true;
        note(.sum, li, "", s, H);
    }
}

/// Once, when the reply is written.
pub fn report() void {
    if (step == 0) return;
    std.debug.print("experts check: {d} steps, {d} layers; experts in place {d} ({d} wrong), just read {d} ({d} wrong). Layers that differ, and by how much at most:\n", .{ step, layers, in_place_all, in_place_wrong, read_all, read_wrong });
    for (std.enums.values(Stage)) |s| std.debug.print("  {t: <8} {d: >6}  {e}\n", .{ s, wrong[@backingInt(s)], worst[@backingInt(s)] });
}

test "diff counts bits, not values" {
    const d = diff(&.{ 1, -0.0, 3, 4 }, &.{ 1, 0.0, 3, 5 });
    try std.testing.expectEqual(@as(usize, 2), d.n);
    try std.testing.expectEqual(@as(usize, 1), d.at);
    try std.testing.expectEqual(@as(f32, 0.2), d.rel);
    try std.testing.expectEqual(@as(usize, 0), diff(&.{ 1, 2 }, &.{ 1, 2 }).n);
}
