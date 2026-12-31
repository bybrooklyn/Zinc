//! The pattern matcher against a slow one that works on the same tree by sets of places.
const std = @import("std");
const parse = @import("pattern_parse.zig");
const pattern = @import("pattern.zig");
const Node = parse.Node;
const testing = std.testing;

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// The places where a match of `n` can end, when it starts at any of the places in `from` (bit i: byte i).
fn ends(n: *const Node, t: []const u8, from: u64, fold: bool) u64 {
    var out: u64 = 0;
    switch (n.*) {
        .empty => return from,
        .byte => |b| for (0..t.len) |i| if (from >> @intCast(i) & 1 == 1 and (t[i] == b or (fold and std.ascii.toLower(t[i]) == std.ascii.toLower(b)))) {
            out |= @as(u64, 1) << @intCast(i + 1);
        },
        .set => |s| for (0..t.len) |i| if (from >> @intCast(i) & 1 == 1 and s.isSet(t[i])) {
            out |= @as(u64, 1) << @intCast(i + 1);
        },
        .cat => |l| {
            out = from;
            for (l) |x| out = ends(x, t, out, fold);
        },
        .alt => |l| for (l) |x| {
            out |= ends(x, t, from, fold);
        },
        .assert => |k| for (0..t.len + 1) |i| if (from >> @intCast(i) & 1 == 1) {
            const b = i > 0 and word(t[i - 1]);
            const a = i < t.len and word(t[i]);
            const ok = switch (k) {
                .bol => i == 0,
                .eol => i == t.len,
                .word => a != b,
                .nonword => a == b,
            };
            if (ok) out |= @as(u64, 1) << @intCast(i);
        },
        .rep => |r| {
            var cur = from;
            for (0..r.min) |_| cur = ends(r.sub, t, cur, fold);
            out = cur;
            var k: u32 = r.min;
            while (k < r.max and k < 40) : (k += 1) {
                const nx = ends(r.sub, t, cur, fold) | out;
                if (nx == out) break;
                out = nx;
                cur = ends(r.sub, t, cur, fold);
            }
        },
    }
    return out;
}

fn slow(n: *const Node, t: []const u8, fold: bool) bool {
    for (0..t.len + 1) |s| if (ends(n, t, @as(u64, 1) << @intCast(s), fold) != 0) return true;
    return false;
}

const atoms = [_][]const u8{ "a", "b", "c", "a", "b", ".", "[ab]", "[^a]", "\\w", "\\b", "^", "$", " ", "_", "\\W", "[a-b]", "\\d", "A" };
const quants = [_][]const u8{ "*", "+", "?", "{1,2}", "{2}", "{0,1}", "{2,}", "*?" };

fn gen(r: std.Random, b: *std.ArrayList(u8), depth: usize) !void {
    const a = testing.allocator;
    const n = r.intRangeAtMost(usize, 1, 4);
    for (0..n) |_| {
        if (depth < 3 and r.uintLessThan(u8, 6) == 0) {
            try b.append(a, '(');
            try gen(r, b, depth + 1);
            if (r.boolean()) {
                try b.append(a, '|');
                try gen(r, b, depth + 1);
            }
            try b.append(a, ')');
        } else try b.appendSlice(a, atoms[r.uintLessThan(usize, atoms.len)]);
        if (r.uintLessThan(u8, 3) == 0) try b.appendSlice(a, quants[r.uintLessThan(usize, quants.len)]);
    }
    if (depth == 0 and r.uintLessThan(u8, 5) == 0) {
        try b.append(a, '|');
        try gen(r, b, 1);
    }
}

test "pattern: the matcher and the slow one agree on random patterns and lines" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    var checked: usize = 0;
    for (0..6000) |case| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(testing.allocator);
        try gen(r, &src, 0);
        const fold = case % 2 == 0;
        const tree = parse.parse(a, src.items, fold) catch continue;
        const m = try pattern.Matcher.init(a, src.items, fold);
        if (m.plain) continue;
        var v = try m.scratch(a);
        var text: [40]u8 = undefined;
        var starts: [4]usize = undefined;
        var n: usize = 0;
        var lines: usize = 0;
        while (lines < 4) : (lines += 1) {
            starts[lines] = n;
            for (0..r.uintAtMost(usize, 8)) |_| {
                text[n] = "abc A_ \tb"[r.uintLessThan(usize, 9)];
                n += 1;
            }
            if (lines < 3) {
                text[n] = '\n';
                n += 1;
            }
        }
        for (0..4) |k| {
            if (k == 3 and starts[k] == n) continue; // no line after the last newline
            const end = if (k < 3) starts[k + 1] - 1 else n;
            const want = slow(tree, text[starts[k]..end], m.fold);
            const got = m.next(&v, text[0..n], starts[k]);
            const here = got != null and got.?.start == starts[k];
            errdefer std.debug.print("pattern {s} fold {} line '{s}' want {} got {}\n", .{ src.items, m.fold, text[starts[k]..end], want, here });
            try testing.expectEqual(want, here);
            checked += 1;
        }
    }
    try testing.expect(checked > 10000);
}

fn first(a: std.mem.Allocator, src: []const u8, text: []const u8) !?pattern.Line {
    const m = try pattern.Matcher.init(a, src, !std.ascii.isUpper(if (src.len > 0) src[0] else 'a'));
    var v = try m.scratch(a);
    return m.next(&v, text, 0);
}

test "pattern: fixed text, regex, plain fallback and the line a hit stands in" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const t = "one\nfn main() void {\r\n  return 42;\nlast fn";
    const l = (try first(a, "fn main", t)).?;
    try testing.expectEqualStrings("fn main() void {", t[l.start..l.end]);
    try testing.expectEqual(@as(usize, 0), l.at);
    const l2 = (try first(a, "return \\d+", t)).?;
    try testing.expectEqualStrings("  return 42;", t[l2.start..l2.end]);
    try testing.expectEqual(@as(usize, 2), l2.at);
    try testing.expect(try first(a, "fn.*last", t) == null); // no match crosses a line
    try testing.expect(try first(a, "void \\{$", t) != null); // $ before the \r
    const m = try pattern.Matcher.init(a, "foo(", false);
    try testing.expect(m.plain and m.text != null);
    try testing.expect(!(try pattern.Matcher.init(a, "foo\\(", false)).plain);
    try testing.expect(try first(a, "caf.\\b", "x café y") != null); // a dot is a whole letter
    try testing.expect(try first(a, "[^a]b", "éb") != null);
    try testing.expect(try first(a, "(?i)MAIN", t) != null);
    try testing.expect(try first(a, "x{3}", "xx") == null and try first(a, "x{2,3}", "xx") != null);
}

test "pattern: a pattern that would blow up a backtracking matcher takes no time" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const m = try pattern.Matcher.init(a, "(a*)*(a|aa)+b", false);
    var v = try m.scratch(a);
    const text: [5000]u8 = @splat('a');
    try testing.expect(m.next(&v, &text, 0) == null);
}

test "pattern: a class of letters that is named nothing, or not to its end, is a text" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "[[:]", "[[:]]", "[[:]a:]", "[[:", "[[:alpha" }) |p| try testing.expect((try pattern.Matcher.init(ar.allocator(), p, false)).plain);
    try testing.expect(!(try pattern.Matcher.init(ar.allocator(), "[[:alpha:]]+", false)).plain);
}
