//! Fitting text to a width: truncation with … and the last lines of a word-wrapped tail.
const std = @import("std");
const text = @import("text.zig");

/// `s` cut to `width` columns, ending in … when it was cut (`buf` holds the result).
pub fn truncate(buf: []u8, s: []const u8, width: usize) []const u8 {
    if (text.width(s) <= width) return s;
    if (width == 0) return "";
    if (buf.len < 3) return "";
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const j = text.next(s, i);
        const cw = text.seqWidth(s[i..j]);
        if (w + cw > width - 1 or j + 3 > buf.len) break;
        w += cw;
        i = j;
    }
    if (i < s.len and s[i] != ' ') { // mid-word: back to the last space, if not too far
        if (std.mem.lastIndexOfScalar(u8, s[0..i], ' ')) |sp| if (sp > i * 2 / 3) {
            i = sp;
        };
    }
    var keep = std.mem.trimEnd(u8, s[0..i], " ,;:-");
    if (std.mem.endsWith(u8, keep, "—")) keep = std.mem.trimEnd(u8, keep[0 .. keep.len - 3], " ");
    @memcpy(buf[0..keep.len], keep);
    @memcpy(buf[keep.len..][0..3], "…");
    return buf[0 .. keep.len + 3];
}

/// Word-wrap `s` to `width` columns and keep the last `out.len` lines;
/// returns how many lines the whole text took. Words wider than a line are broken.
pub fn tail(s: []const u8, width: usize, out: [][]const u8) usize {
    if (out.len == 0 or width == 0) return 0;
    var n: usize = 0;
    var start: usize = 0; // current line
    var w: usize = 0;
    var brk: ?usize = null; // last space on the line
    var i: usize = 0;
    while (i < s.len) {
        const j = text.next(s, i);
        if (s[i] == '\n') {
            const line = std.mem.trim(u8, s[start..i], " ");
            if (line.len > 0) push(out, &n, line);
            start = j;
            brk = null;
            w = 0;
            i = j;
            continue;
        }
        const cw = text.seqWidth(s[i..j]);
        if (s[i] == ' ') brk = i;
        if (w + cw > width and s[i] != ' ') {
            const end = brk orelse i;
            push(out, &n, std.mem.trimEnd(u8, s[start..end], " "));
            start = if (brk != null) end + 1 else end;
            brk = null;
            w = text.width(s[start..i]);
        }
        w += cw;
        i = j;
    }
    const last = std.mem.trim(u8, s[start..], " ");
    if (last.len > 0) push(out, &n, last);
    return n;
}

/// Where each row of typed text begins, word-wrapped to `width` columns. A space at a row's
/// end may stand past the edge.
pub fn starts(gpa: std.mem.Allocator, out: *std.ArrayList(usize), s: []const u8, width_: usize) !void {
    out.clearRetainingCapacity();
    try out.append(gpa, 0);
    var w: usize = 0;
    var word: usize = 0; // where the last word began
    var i: usize = 0;
    while (i < s.len) {
        const j = text.next(s, i);
        defer i = j;
        if (s[i] == '\n') {
            try out.append(gpa, j);
            w = 0;
            word = j;
            continue;
        }
        const cw = @max(text.seqWidth(s[i..j]), @intFromBool(s[i] == '\t'));
        if (w + cw > width_ and s[i] != ' ') {
            const from = if (word > out.items[out.items.len - 1]) word else i;
            try out.append(gpa, from);
            w = text.width(s[from..i]);
            word = from;
        }
        w += cw;
        if (s[i] == ' ') word = j;
    }
}

/// The row of `starts` that `at` is on.
pub fn rowOf(at_starts: []const usize, at: usize) usize {
    var r: usize = at_starts.len - 1;
    while (r > 0 and at_starts[r] > at) r -= 1;
    return r;
}

fn push(out: [][]const u8, n: *usize, line: []const u8) void {
    if (n.* < out.len) {
        out[n.*] = line;
    } else {
        std.mem.copyForwards([]const u8, out[0 .. out.len - 1], out[1..]);
        out[out.len - 1] = line;
    }
    n.* += 1;
}

test "truncate fits the width and marks the cut" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("short", truncate(&buf, "short", 10));
    try std.testing.expectEqualStrings("hello…", truncate(&buf, "hello world", 7));
    try std.testing.expectEqualStrings("hello big…", truncate(&buf, "hello big world", 13));
    try std.testing.expectEqualStrings("日本…", truncate(&buf, "日本語です", 6));
    try std.testing.expect(text.width(truncate(&buf, "日本語です", 6)) <= 6);
}

test "tail keeps the last wrapped lines, breaking only long words" {
    var lines: [2][]const u8 = undefined;
    const n = tail("the quick brown fox jumps over the lazy dog", 10, &lines);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqualStrings("the lazy", lines[0]);
    try std.testing.expectEqualStrings("dog", lines[1]);
    var three: [3][]const u8 = undefined;
    const m = tail("a abcdefghijklmnop", 8, &three);
    try std.testing.expectEqualStrings("a", three[0]);
    try std.testing.expectEqualStrings("abcdefgh", three[1]);
    try std.testing.expectEqualStrings("ijklmnop", three[2]);
    try std.testing.expectEqual(@as(usize, 3), m);
    try std.testing.expectEqual(@as(usize, 1), tail("日本語", 6, &three));
}

test "typed text wraps between words, and the cursor's row is found" {
    const a = std.testing.allocator;
    var l: std.ArrayList(usize) = .empty;
    defer l.deinit(a);
    const s = "fix the slug test\n\nabcdefghijkl 日本語";
    try starts(a, &l, s, 9);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(a);
    for (l.items, 0..) |from, i| {
        const to = if (i + 1 < l.items.len) l.items[i + 1] else s.len;
        try got.print(a, "{s}|", .{std.mem.trimEnd(u8, s[from..to], "\n")});
    }
    try std.testing.expectEqualStrings("fix the |slug test||abcdefghi|jkl |日本語|", got.items);
    try std.testing.expectEqual(@as(usize, 0), rowOf(l.items, 7));
    try std.testing.expectEqual(@as(usize, 1), rowOf(l.items, 8));
    try std.testing.expectEqual(@as(usize, 2), rowOf(l.items, 18));
    try std.testing.expectEqual(@as(usize, 5), rowOf(l.items, s.len));
}
