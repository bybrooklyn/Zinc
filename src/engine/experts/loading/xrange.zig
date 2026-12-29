//! The one block of RAM a set of experts lies in, for a page-lock. Page-locked, the card keeps
//! the pages the block had then: memory of others between the experts, freed and handed out
//! again, would still be copied from its old pages. So a block with such a page is none.
const std = @import("std");

/// The pages from the first span to the last, if every one of them holds a byte of some span;
/// null if one does not (or there is no RAM to look). Spans may repeat: experts share copies.
/// `beside`: experts nobody asks to lock, which may lie between the others all the same.
pub fn block(gpa: std.mem.Allocator, spans: []const []const u8, beside: []const []const u8) ?[]const u8 {
    const pg = std.heap.pageSize();
    var lo: usize = std.math.maxInt(usize);
    var hi: usize = 0;
    var most: usize = 0; // pages the spans could touch, each apart from the others
    for (spans) |s| if (s.len > 0) {
        lo = @min(lo, @intFromPtr(s.ptr));
        hi = @max(hi, @intFromPtr(s.ptr) + s.len);
        most += s.len / pg + 2;
    };
    for (beside) |s| most += s.len / pg + 2;
    if (hi <= lo) return null;
    lo = std.mem.alignBackward(usize, lo, pg);
    hi = std.mem.alignForward(usize, hi, pg);
    const n = (hi - lo) / pg;
    if (n > most) return null;
    var held = std.DynamicBitSetUnmanaged.initEmpty(gpa, n) catch return null;
    defer held.deinit(gpa);
    for ([_][]const []const u8{ spans, beside }) |set| for (set) |s| {
        const a = @max(lo, @intFromPtr(s.ptr));
        const b = @min(hi, @intFromPtr(s.ptr) + s.len);
        if (a < b) held.setRangeValue(.{ .start = (a - lo) / pg, .end = (b - 1 - lo) / pg + 1 }, true);
    };
    return if (held.count() == n) @as([*]const u8, @ptrFromInt(lo))[0 .. hi - lo] else null;
}

test "experts' block: pages of others between them make it none, however often a copy is shared" {
    const a = std.testing.allocator;
    const pg = std.heap.pageSize();
    const m = try a.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), 8 * pg);
    defer a.free(m);
    const at = std.mem.alignForward(usize, @intFromPtr(m.ptr), pg) - @intFromPtr(m.ptr);
    const p = m[at..][0 .. 6 * pg];
    // side by side, a gap shorter than a page: one block, whole pages
    const near = block(a, &.{ p[10..pg], p[pg + 100 .. 3 * pg], p[3 * pg ..][0..5] }, &.{}).?;
    try std.testing.expectEqual(@intFromPtr(p.ptr), @intFromPtr(near.ptr));
    try std.testing.expectEqual(4 * pg, near.len);
    // two copies with a page of something else between, each used by many experts
    var many: [64][]const u8 = undefined;
    for (&many, 0..) |*s, i| s.* = if (i % 2 == 0) p[0 .. 2 * pg] else p[3 * pg ..][0 .. 2 * pg];
    try std.testing.expect(block(a, &many, &.{}) == null);
    try std.testing.expect(block(a, &.{}, &many) == null);
    // unless that page is an expert's too; one behind the last does not make the block longer
    try std.testing.expectEqual(5 * pg, block(a, &many, &.{ p[2 * pg ..][0..9], p[5 * pg ..] }).?.len);
}
