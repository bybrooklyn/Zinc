//! The quality gate: a run against a saved baseline of the same suite and manifest. The
//! paired sign test on the items that flipped decides (record.compare): both runs had the
//! same items, so a few points show there that the two intervals, printed too, hide.
const std = @import("std");
const rec = @import("record.zig");

pub const Outcome = enum { ok, regressed, incomparable };

pub fn compare(a: std.mem.Allocator, cur: rec.Record, base: rec.Record, out: *std.Io.Writer) !Outcome {
    if (!std.mem.eql(u8, cur.suite, base.suite) or !std.mem.eql(u8, cur.data, base.data) or !std.mem.eql(u8, cur.config, base.config) or cur.score_v != base.score_v) {
        try out.print("gate: the baseline is another suite, manifest, config or scoring ({s} {s} vs {s} {s}): not compared\n", .{ base.suite, base.data, cur.suite, cur.data });
        return .incomparable;
    }
    try out.print("gate: against the baseline from {s} (commit {s})\n", .{ base.model, base.commit });
    for (cur.cats) |c| {
        const b = for (base.cats) |x| {
            if (std.mem.eql(u8, x.name, c.name)) break x;
        } else continue;
        if (c.n == 0 or b.n == 0) continue;
        try out.print("  {s:<15} {d:>5.1}% (baseline {d:.1}%, its interval [{d:.1}, {d:.1}])\n", .{ c.name, 100 * c.rate(), 100 * b.rate(), 100 * b.lo, 100 * b.hi });
    }
    return if (try rec.compare(a, cur, &.{base}, out)) .regressed else .ok;
}

/// One line: each suite's accuracy and interval, then overall.
pub fn line(r: rec.Record, out: *std.Io.Writer) !void {
    try out.print("zn eval {s}:", .{r.suite});
    for (r.cats) |c| {
        if (c.skipped.len > 0) {
            try out.print(" {s} skipped;", .{c.name});
            continue;
        }
        try out.print(" {s} {d:.1}% [{d:.1},{d:.1}] n{d};", .{ c.name, 100 * c.rate(), 100 * c.lo, 100 * c.hi, c.n });
    }
    try out.print(" {s}\n", .{if (r.valid) "valid" else "INVALID"});
}

const t = std.testing;

test "gate: a few points lost on the same items regress, though inside the baseline's interval; noise does not; another manifest is not compared" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: std.Io.Writer.Allocating = .init(a);
    const ids = try a.alloc([]const u8, 300);
    for (ids, 0..) |*id, i| id.* = try std.fmt.allocPrint(a, "gsm8k/{d}", .{i});
    const base = try result(a, ids.len, ids[0..60]);
    // 12 more fail and none is won back: 4 points, the interval is 4.8 wide on that side
    const worse = try result(a, ids.len, ids[0..72]);
    try t.expect(worse.cats[0].rate() > base.cats[0].lo);
    try t.expectEqual(Outcome.regressed, try compare(a, worse, base, &w.writer));
    try t.expect(std.mem.indexOf(u8, w.written(), "REGRESSION") != null);
    // as many flips each way: ok, and how much that can hide is said
    w.clearRetainingCapacity();
    try t.expectEqual(Outcome.ok, try compare(a, try result(a, ids.len, ids[12..72]), base, &w.writer));
    try t.expect(std.mem.indexOf(u8, w.written(), "REGRESSION") == null);
    try t.expect(std.mem.indexOf(u8, w.written(), "may hide a loss of up to 2.8 points") != null);
    var other = base;
    other.data = "m2";
    try t.expectEqual(Outcome.incomparable, try compare(a, other, base, &w.writer));
    other = base;
    other.score_v += 1;
    try t.expectEqual(Outcome.incomparable, try compare(a, other, base, &w.writer));
    w.clearRetainingCapacity();
    try line(base, &w.writer);
    try t.expectEqualStrings("zn eval quick: gsm8k 80.0% [75.1,84.1] n300; overall 80.0% [75.1,84.1] n300; valid\n", w.written());
}

fn result(a: std.mem.Allocator, n: usize, fail: []const []const u8) !rec.Record {
    const i = @import("stats.zig").wilson(n - fail.len, n);
    const c: rec.Cat = .{ .name = "gsm8k", .n = n, .pass = n - fail.len, .lo = i[0], .hi = i[1], .fail = fail };
    return .{ .suite = "quick", .data = "m1", .cats = try a.dupe(rec.Cat, &.{ c, @import("bench.zig").overall(&.{c}) }) };
}
