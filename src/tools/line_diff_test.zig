//! Never more lines out and in than git has, and for small texts never more than there have to be.
const std = @import("std");
const line_diff = @import("line_diff.zig");
const testing = std.testing;
const io = testing.io;

const Case = struct { name: []const u8, x: []const u8, y: []const u8, n: ?[2]usize = null };

const mail =
    \\"""One mail to each person with a late book."""
    \\
    \\
    \\def remind(store, send):
    \\    for title, loan in store.books.items():
    \\        if store.is_late(title):
    \\
;

pub const cases = [_]Case{
    // (+6 -3 until 2026-12-24)
    .{ .name = "a line before the loop, one in it, two after it", .x = mail ++ "            send(loan[\"to\"], title)\n", .y = "\"\"\"One mail to each person with a late book.\"\"\"\n\n\ndef remind(store, send):\n    late = {}\n    for title, loan in store.books.items():\n        if store.is_late(title):\n            late.setdefault(loan[\"to\"], []).append(title)\n    for who, titles in late.items():\n        send(who, titles)\n", .n = .{ 4, 1 } },
    .{ .name = "a function between two", .x = "fn a() void {\n    x();\n}\n\nfn c() void {\n    z();\n}\n", .y = "fn a() void {\n    x();\n}\n\nfn b() void {\n    y();\n}\n\nfn c() void {\n    z();\n}\n", .n = .{ 4, 0 } },
    .{ .name = "a block in an if", .x = "a\nb\nc\nd\n", .y = "a\nif x:\n    b\n    c\nd\n", .n = .{ 3, 2 } },
    .{ .name = "one name in many lines", .x = "n = 1\nprint(n)\nx = 2\nprint(n + x)\ny = 3\nreturn n\n", .y = "k = 1\nprint(k)\nx = 2\nprint(k + x)\ny = 3\nreturn k\n", .n = .{ 4, 4 } },
    .{ .name = "two functions change places", .x = "def a():\n    return 1\n\ndef b():\n    return 2\n", .y = "def b():\n    return 2\n\ndef a():\n    return 1\n" },
    .{ .name = "an import goes, a line at the end comes", .x = "import os\nimport re\n\nx = 1\ny = 2\nz = 3\n", .y = "import re\n\nx = 1\ny = 2\nz = 3\nprint(z)\n", .n = .{ 1, 1 } },
    .{ .name = "blank lines", .x = "a\n\n\nb\n\nc\n", .y = "a\n\nb\n\n\nc\n", .n = .{ 1, 1 } },
    .{ .name = "all of it anew, with a few lines the same", .x = "{\n  \"a\": 1,\n  \"b\": 2\n}\n", .y = "{\n  \"c\": [\n    3\n  ],\n  \"b\": 2\n}\n", .n = .{ 3, 1 } },
    .{ .name = "one more in a list", .x = "x = [\n    1,\n    2\n]\n", .y = "x = [\n    1,\n    2,\n    3\n]\n", .n = .{ 2, 1 } },
    .{ .name = "an arm of a switch", .x = "switch (x) {\n    .a => {\n        f();\n    },\n    .c => {\n        h();\n    },\n}\n", .y = "switch (x) {\n    .a => {\n        f();\n    },\n    .b => {\n        g();\n    },\n    .c => {\n        h();\n    },\n}\n", .n = .{ 3, 0 } },
    .{ .name = "an else that was empty", .x = "if (a) {\n    b();\n} else {\n}\nreturn;\n", .y = "if (a) {\n    b();\n}\nreturn c;\n", .n = .{ 1, 2 } },
};

/// What git says: lines in, and out.
fn gits(a: std.mem.Allocator, dir: std.Io.Dir, x: []const u8, y: []const u8) !?[2]usize {
    try dir.writeFile(io, .{ .sub_path = "x", .data = x });
    try dir.writeFile(io, .{ .sub_path = "y", .data = y });
    const r = std.process.run(a, io, .{ .argv = &.{ "git", "-c", "diff.algorithm=myers", "diff", "--no-index", "--no-ext-diff", "--numstat", "x", "y" }, .cwd = .{ .dir = dir } }) catch return null;
    if (r.stdout.len == 0) return if (r.stderr.len == 0) .{ 0, 0 } else null;
    var it = std.mem.tokenizeAny(u8, r.stdout, "\t ");
    return .{ try std.fmt.parseInt(usize, it.next().?, 10), try std.fmt.parseInt(usize, it.next().?, 10) };
}

/// The hunks make `y` of `x`, and their counts are those of their lines.
pub fn holds(a: std.mem.Allocator, x: []const u8, y: []const u8, h: line_diff.Hunks) !void {
    var in = std.mem.splitScalar(u8, x, '\n');
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 1; // the next line of x
    var n: [2]usize = .{ 0, 0 };
    for (h.hunks) |s| {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, s, "\n"), '\n');
        const head = it.first();
        const from = try std.fmt.parseInt(usize, head[4..std.mem.indexOfScalar(u8, head, ',').?], 10);
        while (at < from) : (at += 1) try out.print(a, "{s}\n", .{in.next().?});
        while (it.next()) |l| {
            if (l[0] != '+') {
                try testing.expectEqualStrings(in.next().?, l[1..]);
                at += 1;
            }
            if (l[0] != '-') try out.print(a, "{s}\n", .{l[1..]});
            n[0] += @intFromBool(l[0] == '+');
            n[1] += @intFromBool(l[0] == '-');
        }
    }
    while (in.next()) |l| if (in.peek() != null) try out.print(a, "{s}\n", .{l});
    try testing.expectEqualStrings(y, out.items);
    try testing.expectEqual([2]usize{ h.add, h.del }, n);
}

test "line diff: never more lines than git" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    for (cases) |c| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        errdefer std.debug.print("{s}\n", .{c.name});
        const h = try line_diff.hunks(a, c.x, c.y, 3);
        try holds(a, c.x, c.y, h);
        if (c.n) |n| try testing.expectEqual(n, [2]usize{ h.add, h.del });
        const g = try gits(a, t.dir, c.x, c.y) orelse continue; // (there is no git)
        errdefer std.debug.print("git: +{d} -{d}, here: +{d} -{d}\n", .{ g[0], g[1], h.add, h.del });
        try testing.expect(h.add <= g[0] and h.del <= g[1]);
    }
}

test "line diff: a function that comes in begins with its own first line" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h = try line_diff.hunks(a, cases[1].x, cases[1].y, 1);
    try testing.expectEqual(@as(usize, 1), h.hunks.len);
    try testing.expectEqualStrings("@@ -4,2 +4,6 @@\n \n+fn b() void {\n+    y();\n+}\n+\n fn c() void {\n", h.hunks[0]);
    // and one that goes ends with what was behind it
    const out = try line_diff.hunks(a, cases[1].y, cases[1].x, 1);
    try testing.expectEqualStrings("@@ -4,6 +4,2 @@\n \n-fn b() void {\n-    y();\n-}\n-\n fn c() void {\n", out.hunks[0]);
}

test "line diff: large texts with little in common take little time, and the hunks still hold" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rnd: std.Random.DefaultPrng = .init(7);
    const r = rnd.random();
    var x: std.ArrayList(u8) = .empty;
    var y: std.ArrayList(u8) = .empty;
    for (0..8000) |_| { // the same few hundred lines in another order: the hardest there is
        try x.print(a, "line {d}\n", .{r.uintLessThan(usize, 300)});
        try y.print(a, "line {d}\n", .{r.uintLessThan(usize, 300)});
    }
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    const h = try line_diff.hunks(a, x.items, y.items, 3);
    const ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
    errdefer std.debug.print("{d} ms, +{d} -{d}\n", .{ ms, h.add, h.del });
    try testing.expect(ms < 20_000); // (a debug build on a busy computer; a release needs a fraction of a second)
    try holds(a, x.items, y.items, h);
    try testing.expect(h.add < 8000 and h.del < 8000);
}
