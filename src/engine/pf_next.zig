//! A long prompt's piece asks for the next layer's experts while this layer is computed, so the
//! drive has a whole layer's time, not only the other half of its own. On by default on macOS,
//! where it was measured (docs/32); ZINC_PF_NEXT=0 or 1 decides. Reads only: no bit changes. No
//! buffer of its own: the pages lie in the window (xpaged.zig).
const std = @import("std");
const bpx = @import("experts/loading/bpx.zig");
const xtier = @import("experts/loading/small_ram/xtier.zig");
const os = @import("../operating_systems/os.zig");

const mac = @import("builtin").os.tag == .macos;

/// Tests set it.
pub var forced: ?bool = null;
var env: ?bool = null;

fn on() bool {
    if (forced) |f| return f;
    if (env == null) env = if (std.c.getenv("ZINC_PF_NEXT")) |v| v[0] != '0' else mac;
    return env.?;
}

/// Before the experts of the layer under `l` run, on `n` tokens with k experts each.
pub fn ask(l: bpx.Layer, n: usize, k: usize) void {
    if (!on() or n * k < 8 * l.gu.len) return;
    const t = xtier.filePages() orelse return;
    const li = t.layerOf(l) orelse return;
    const ne = t.layers[0].gu.len;
    var b: u64 = 0;
    for (t.expert_bytes[li * ne ..][0..ne]) |x| b += x;
    // two layers have to fit in what a sweep leaves of the window, or one gives the other back
    if (2 * b > @atomicLoad(u64, &t.paged.?.cap, .monotonic) / 4 * 3) return;
    if (os.macMem()) |m| if (m.pressure != 1) return; // (memory is short: no reads before their time)
    t.soon(l);
}
