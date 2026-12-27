//! What goes beside edit.zig's one replacement: a block named by its first and last lines
//! (`between`), and, when `old` is not in the file, the lines it is nearest to (`nearest`).
const std = @import("std");
const edit = @import("edit.zig");
const Allocator = std.mem.Allocator;
const Outcome = edit.Outcome;

/// The end of a block must say something: a lone brace stands everywhere.
const until_min = 8;
const near_max = 40; // lines of `old` looked at
pub const show_max = 24; // lines shown of the nearest text

pub const Change = struct { old: []const u8, new: []const u8, until: ?[]const u8 = null };

const Spot = struct { from: usize, to: usize, loose: bool };
const Located = union(enum) { one: Spot, many: struct { n: usize, lines: [2]usize }, none, empty };

/// Where `old` stands once: as it is, else as a model usually gets it wrong (edit.zig View).
fn locate(a: Allocator, text: []const u8, old: []const u8) !Located {
    if (std.mem.trim(u8, old, " \t\r\n").len == 0) return .empty;
    switch (edit.find(text, old)) {
        .one => |at| return .{ .one = .{ .from = at, .to = at + old.len, .loose = false } },
        .many => |m| return .{ .many = .{ .n = m.n, .lines = .{ edit.lineOf(text, m.at[0]), edit.lineOf(text, m.at[1]) } } },
        .none => {},
    }
    const t = try edit.View.init(a, text);
    const o = try edit.View.init(a, old);
    if (o.text.len == 0) return .empty;
    return switch (edit.find(t.text, o.text)) {
        .one => |at| .{ .one = .{ .from = t.from[at], .to = t.to[at + o.text.len - 1], .loose = true } },
        .many => |m| .{ .many = .{ .n = m.n, .lines = .{ edit.lineOf(text, t.from[m.at[0]]), edit.lineOf(text, t.from[m.at[1]]) } } },
        .none => .none,
    };
}

/// From `start` (once in the file) to the end of `end` (once after it) becomes `new`. The
/// answer tells how many lines that was, so a block longer than meant shows at once.
pub fn between(a: Allocator, text: []const u8, start: []const u8, end: []const u8, new: []const u8) !Outcome {
    if (std.mem.trim(u8, end, " \t\r\n").len < until_min) return .until_short;
    const s = switch (try locate(a, text, start)) {
        .one => |x| x,
        .many => |m| return .{ .many = .{ .n = m.n, .lines = m.lines } },
        .none => return .{ .missing = null },
        .empty => return .empty,
    };
    const e = switch (try locate(a, text[s.to..], end)) {
        .one => |x| x,
        .many => |m| return .{ .until_many = .{ .n = m.n, .lines = .{ m.lines[0] + edit.lineOf(text, s.to) - 1, m.lines[1] + edit.lineOf(text, s.to) - 1 } } },
        .none, .empty => return .until_missing,
    };
    return edit.splice(a, text, s.from, s.to + e.to, new, s.loose or e.loose);
}

/// The lines (from, to; from 1, to included) where the most of `old`'s lines stand, in order
/// and one after the other, indentation aside; null when not even one longer line is there.
pub fn nearest(a: Allocator, text: []const u8, old: []const u8) !?[2]usize {
    const want = try edit.split(a, std.mem.trim(u8, old, "\r\n"));
    const all = try edit.split(a, text);
    const n = @min(want.len, near_max);
    if (n == 0) return null;
    var tried: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var best: ?usize = null;
    var best_hits: usize = 0;
    for (all, 0..) |l, i| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len < 6) continue;
        for (want[0..n], 0..) |w, k| {
            if (!std.mem.eql(u8, t, std.mem.trim(u8, w, " \t"))) continue;
            const from = i -| k;
            if ((try tried.getOrPut(a, from)).found_existing) continue;
            var hits: usize = 0;
            for (want[0..n], 0..) |x, j| {
                if (from + j >= all.len) break;
                const xt = std.mem.trim(u8, x, " \t");
                hits += @intFromBool(xt.len > 0 and std.mem.eql(u8, xt, std.mem.trim(u8, all[from + j], " \t")));
            }
            if (hits > best_hits) {
                best_hits = hits;
                best = from;
            }
        }
    }
    const from = best orelse return null;
    return .{ from + 1, @min(all.len, from + n) };
}

/// Where `old`'s longest line almost stands, when none of its lines does word for word: one such
/// place and no second as good, or null. One pass over the file.
pub fn alike(a: Allocator, text: []const u8, old: []const u8) !?[2]usize {
    const want = try edit.split(a, std.mem.trim(u8, old, "\r\n"));
    const n = @min(want.len, near_max);
    var w: []const u8 = "";
    var k: usize = 0;
    for (want[0..n], 0..) |l, i| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len > w.len) {
            w = t;
            k = i;
        }
    }
    if (w.len < 12) return null;
    const all = try edit.split(a, text);
    var best: usize = 0;
    var at: usize = 0;
    var twice = false;
    for (all, 0..) |l, i| {
        const t = std.mem.trim(u8, l, " \t");
        const short = @min(t.len, w.len);
        const long = @max(t.len, w.len);
        if (short * 5 < long * 4) continue;
        var head: usize = 0;
        while (head < short and t[head] == w[head]) head += 1;
        var end: usize = 0;
        while (end < short - head and t[t.len - 1 - end] == w[w.len - 1 - end]) end += 1;
        const score = (head + end) * 100 / long;
        if (score > best) {
            best = score;
            at = i;
            twice = false;
        } else if (score == best) twice = true;
    }
    if (best < 80 or twice) return null;
    const from = at -| k;
    return .{ from + 1, @min(all.len, from + n) };
}

/// Those lines as they stand, each cut at 240 bytes, at most `show_max` of them.
pub fn lines(a: Allocator, text: []const u8, at: [2]usize) ![]const u8 {
    const all = try edit.split(a, text);
    var out: std.ArrayList(u8) = .empty;
    for (all[at[0] - 1 .. @min(at[1], at[0] - 1 + show_max)]) |l| {
        try out.appendSlice(a, l[0..@min(l.len, 240)]);
        try out.append(a, '\n');
    }
    return out.items;
}

test "between: the block from its first lines to its last, once, or a reason" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = "fn a() void {\n    one();\n}\n\nfn b() void {\n    two();\n    three();\n}\n\nfn c() void {\n    one();\n}\n";
    const ok = try between(a, src, "fn b() void {", "    three();\n}", "fn b() void {}");
    try std.testing.expectEqualStrings("fn a() void {\n    one();\n}\n\nfn b() void {}\n\nfn c() void {\n    one();\n}\n", ok.ok.text);
    try std.testing.expectEqual(@as(usize, 5), ok.ok.line);
    try std.testing.expectEqual(@as(usize, 4), ok.ok.gone);
    // the end stands twice after the start: not a guess
    const two = try between(a, src, "fn a() void {", "    one();\n}", "x");
    try std.testing.expectEqual(@as(usize, 2), two.until_many.n);
    try std.testing.expectEqual([2]usize{ 2, 11 }, two.until_many.lines);
    // the end is not after the start (it stands before it), is too short, or the start is not unique
    try std.testing.expect((try between(a, src, "fn c() void {", "fn a() void {\n", "x")) == .until_missing);
    try std.testing.expect((try between(a, src, "fn b() void {", "}", "x")) == .until_short);
    try std.testing.expect((try between(a, src, "one();", "    three();\n}", "x")) == .many);
    try std.testing.expect((try between(a, src, "fn z()", "    three();\n}", "x")) == .missing);
    // indentation and line ends as in edit.zig's second try
    const dos = try between(a, "a {\r\n  x\r\n  yyyyyyyy\r\n}\r\n", "a {", "  yyyyyyyy\n}", "b");
    try std.testing.expectEqualStrings("b\r\n", dos.ok.text);
}

test "nearest: the lines of the file that old is nearest to" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = "line zero\nfn parse(x: u8) u8 {\n    const y = x + 1;\n    return y * 2;\n}\n\nfn other() void {}\n";
    // one line changed by the model: the other two lead to the place
    const at = (try nearest(a, src, "fn parse(x: u8) u8 {\n    const y = x + 2;\n    return y * 2;\n}")).?;
    try std.testing.expectEqual([2]usize{ 2, 5 }, at);
    try std.testing.expectEqualStrings("fn parse(x: u8) u8 {\n    const y = x + 1;\n    return y * 2;\n}\n", try lines(a, src, at));
    // nothing alike
    try std.testing.expect((try nearest(a, src, "completely different text")) == null);
    // a lone brace says nothing
    try std.testing.expect((try nearest(a, src, "}")) == null);
}

test "alike: a line that differs by a sign is found; two as near, or nothing near, are not" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = "function next(start) {\n  let candidate = step(start);\n  if (candidate >= start) {\n    return candidate;\n  }\n}\n";
    try std.testing.expect((try nearest(a, src, "if (candidate > start) {")) == null);
    try std.testing.expectEqual([2]usize{ 3, 3 }, (try alike(a, src, "if (candidate > start) {")).?);
    try std.testing.expectEqual([2]usize{ 2, 3 }, (try alike(a, src, "let candidate = stepp(start);\n  if (candidate > start) {")).?);
    try std.testing.expect((try alike(a, "  total = total + a;\n  total = total + b;\n", "total = total + c;")) == null);
    try std.testing.expect((try alike(a, src, "while (queue.length > 0) {")) == null);
    try std.testing.expect((try alike(a, src, "}")) == null);
}
