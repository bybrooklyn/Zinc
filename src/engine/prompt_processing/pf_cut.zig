//! Where a prompt is cut into chunks. The GDN state moves on in blocks of 64 tokens counted from a
//! chunk's start, and token by token in a chunk of up to 16: the same tokens cut elsewhere sum in
//! another order, and greedy text then depended on the VRAM that was free. Cut only between
//! blocks, and with no last chunk that short, a prompt's state is the same whatever the chunk.
const std = @import("std");

pub const block = 64;
pub const short = @import("../text_generation/one_step/devstep.zig").gdn_seq_max;

/// A piece's tokens where the processor reads: ZINC_PREFILL_CHUNK (which the GPU's prefill takes
/// too, prefill_dev.zig), else the caller's.
pub fn pinned(per: usize) usize {
    const v = std.c.getenv("ZINC_PREFILL_CHUNK") orelse return per;
    return parse(std.mem.span(v), per);
}

fn parse(v: []const u8, per: usize) usize {
    return @max(1, std.fmt.parseInt(usize, v, 10) catch per);
}

test "a pinned piece: a number, else the caller's" {
    try std.testing.expectEqual(@as(usize, 2048), parse("2048", 512));
    try std.testing.expectEqual(@as(usize, 512), parse("x", 512));
    try std.testing.expectEqual(@as(usize, 1), parse("0", 512));
}

/// The next chunk's tokens with `left` to go, `per` at most.
pub fn next(left: usize, per: usize) usize {
    if (left <= per) return left;
    var n = per;
    if (per >= block) {
        n -= per % block;
        if (left - n <= short and n > block) n -= block; // (the last one takes a block more)
    }
    return n;
}

/// ZINC_PF_JOIN=1 (off: not timed): a prompt's last quarter piece or less goes with the piece
/// before it, past a restart point in between, as a piece of its own sweeps the experts again.
pub fn joining() bool {
    const v = std.c.getenv("ZINC_PF_JOIN") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "1");
}

/// The piece's end with `len` tokens of the prompt, `done` read and `end` the cut otherwise.
pub fn joined(len: usize, done: usize, end: usize, per: usize) usize {
    const rest = len - end;
    return if (per >= block and rest <= per / 4 and len - done <= per + per / 4) len else end;
}

test "a short last piece joins the one before, never past a quarter more" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 4161), joined(4161, 3072, 4096, 1024));
    try t.expectEqual(@as(usize, 2048), joined(4161, 1024, 2048, 1024)); // not the last
    try t.expectEqual(@as(usize, 4096), joined(4500, 3072, 4096, 1024)); // the rest is no short one
    try t.expectEqual(@as(usize, 100), joined(1400, 0, 100, 1024)); // too long for one piece
    try t.expectEqual(@as(usize, 8), joined(10, 4, 8, 4));
}

/// The chunk to try when `per` had no VRAM: half, up to whole blocks, so that two still hold a prompt
/// of `per` tokens (a third pass for a few tokens streams the experts once more).
pub fn less(per: usize) usize {
    return if (per >= 2 * block) std.mem.alignForward(usize, (per + 1) / 2, block) else per / 2;
}

test "a prompt's cuts are whole blocks from its start, and its last chunk is no short one" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 1152), less(2212));
    for (2..5000) |per| { // smaller each time, and two of them do
        try t.expect(less(per) < per);
        if (per >= 2 * block) try t.expect(per - next(per, less(per)) <= less(per));
    }
    for ([_]usize{ 128, 768, 1088, 1106, 2048, 4096 }) |per| for ([_]usize{ 65, 129, 1106, 2049, 2064, 2065, 2212, 4097, 4112, 9000 }) |all| {
        var at: usize = 0;
        while (at < all) {
            const n = next(all - at, per);
            try t.expect(n > 0 and n <= per);
            if (at > 0) try t.expect(n > short);
            at += n;
            if (at < all) try t.expectEqual(@as(usize, 0), at % block);
        }
        try t.expectEqual(all, at);
    };
    // chunks a test or a hand made smaller than a block stay as they are
    try t.expectEqual(@as(usize, 5), next(12, 5));
    try t.expectEqual(@as(usize, 32), less(64));
}
