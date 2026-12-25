//! The next layer's experts, guessed from what this layer's get: the next layer's own router on this
//! input. Where most experts come from the drive (xahead.zig), their reads can then run while this
//! layer and the next one's attention half are computed, not after the next routing. A wrong guess
//! costs a read, never a bit. ZINC_XGUESS=N: the N best of them are read ahead (0, the default: off,
//! until it is measured to win).
const std = @import("std");
const State = @import("state.zig").State;
const Layer = @import("model.zig").Layer;
const xtier = @import("xtier.zig");
const math = @import("math.zig");

pub var n: ?usize = null; // (tests set it)

fn best() usize {
    if (n == null) n = if (std.c.getenv("ZINC_XGUESS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0 else 0;
    return @min(n.?, 32);
}

/// x goes into layer li's experts now; `next` is layer li + 1.
pub fn next(st: *const State, l: *const Layer, x: []const f32) void {
    const t = xtier.current orelse return;
    const a = t.ahead orelse return;
    const k = best();
    const bp = l.moe.bp orelse return;
    const ne = bp.gu.len;
    if (k == 0 or ne > 1024 or k > ne) return;
    const li = t.layerOf(bp) orelse return;
    var logits: [1024]f32 = undefined;
    st.matvec(l.moe.router, x, logits[0..ne]);
    var sel: [32]u32 = undefined;
    math.selectTopK(logits[0..ne], sel[0..k]);
    for (sel[0..k]) |*e| e.* += @intCast(li * ne);
    a.guess(sel[0..k]);
}
