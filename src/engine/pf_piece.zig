//! A prompt's piece on a Mac whose processor reads it: 1,024 tokens, as every piece reads the
//! experts that are not kept again (docs/32: 104 tok/s for 83 with 512 on an M4 with 16 GB). Its
//! scratch is taken off what is free for the experts while the prompt is read.
const std = @import("std");
const builtin = @import("builtin");
const debug_env = @import("debug_env");
const os = @import("../operating_systems/os.zig");
const xpaged = @import("experts/loading/mac/xpaged.zig");

pub const most = 1024;
/// Zinc's slots ask for 512; smaller pieces are on purpose (a slice beside other chats, a test).
const least = 512;
/// The activations of the 512 tokens more (0.37 MB a token) and the copy to give a piece up with.
pub const extra: u64 = 256 << 20;
/// With less to be had than this (free, or file pages macOS can take) the piece stays as asked.
pub const room: u64 = 8 << 30;

fn pick(per: usize, tokens: usize, m: ?os.MacMem, wired: u64) usize {
    if (per < least or per >= most or tokens <= per) return per;
    const mem = m orelse return per;
    return if (mem.pressure == 1 and mem.avail +| wired >= room) most else per;
}

/// The piece for a call of `tokens` whose caller asks `per`; end() when the call is over.
pub fn begin(per: usize, tokens: usize) usize {
    if (std.c.getenv("ZINC_PREFILL_CHUNK") != null) return @import("prompt_processing/pf_cut.zig").pinned(per);
    if (builtin.os.tag != .macos) return per;
    const m = os.macMem();
    const wired = xpaged.wired.load(.monotonic);
    const got = pick(per, tokens, m, wired);
    if (got > per) xpaged.scratch.store(extra, .monotonic);
    if (debug_env.pfProf() and tokens > per) std.debug.print("zn: pieces of {d} for {d} tokens, {d} MB to be had\n", .{ got, tokens, if (m) |x| (x.avail +| wired) >> 20 else 0 });
    return got;
}

pub fn end() void {
    if (builtin.os.tag == .macos) xpaged.scratch.store(0, .monotonic);
}

test "a Mac's piece: 1,024 where the slots ask 512 and there is room, else as asked" {
    const gib = 1 << 30;
    var m = std.mem.zeroes(os.MacMem);
    m.pressure = 1;
    m.avail = 9 * gib;
    try std.testing.expectEqual(@as(usize, 1024), pick(512, 4000, m, 0));
    try std.testing.expectEqual(@as(usize, 512), pick(512, 512, m, 0)); // one piece either way
    try std.testing.expectEqual(@as(usize, 256), pick(256, 4000, m, 0));
    try std.testing.expectEqual(@as(usize, 1024), pick(1024, 4000, m, 0));
    try std.testing.expectEqual(@as(usize, 2048), pick(2048, 4000, m, 0));
    try std.testing.expectEqual(@as(usize, 512), pick(512, 4000, null, 0));
    m.avail = 6 * gib;
    try std.testing.expectEqual(@as(usize, 512), pick(512, 4000, m, 0));
    try std.testing.expectEqual(@as(usize, 1024), pick(512, 4000, m, 2 * gib)); // the GPU's wired file pages
    m.avail = 9 * gib;
    m.pressure = 2;
    try std.testing.expectEqual(@as(usize, 512), pick(512, 4000, m, 0));
}
