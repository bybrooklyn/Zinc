//! Which words of a changed line are the change: the lines that went and those that came are
//! compared word by word, and what only one side has is drawn brighter (tools.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Range = [2]usize; // bytes of a line, from and to
const Word = struct { line: usize, from: usize, to: usize };
const most = 400; // words of one side: past that the whole of it is new

/// For each line of `old` and of `new` the parts that changed. Lines that have little in common
/// have none: all of them would shine, and that says nothing.
pub fn between(a: Allocator, old: []const []const u8, new: []const []const u8) ![2][]const []const Range {
    const none = .{ try blank(a, old.len), try blank(a, new.len) };
    if (old.len == 0 or new.len == 0) return none;
    const x = try words(a, old);
    const y = try words(a, new);
    if (x.len == 0 or y.len == 0 or x.len > most or y.len > most) return none;
    // the longest row of words that both have, in order
    const w = y.len + 1;
    const t = try a.alloc(u16, (x.len + 1) * w);
    @memset(t, 0);
    var i = x.len;
    while (i > 0) {
        i -= 1;
        var j = y.len;
        while (j > 0) {
            j -= 1;
            t[i * w + j] = if (same(old, x[i], new, y[j])) t[(i + 1) * w + j + 1] + 1 else @max(t[(i + 1) * w + j], t[i * w + j + 1]);
        }
    }
    if (@as(usize, t[0]) * 3 < @min(x.len, y.len)) return none;
    const kx = try a.alloc(bool, x.len);
    const ky = try a.alloc(bool, y.len);
    @memset(kx, false);
    @memset(ky, false);
    i = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (same(old, x[i], new, y[j])) {
            kx[i] = true;
            ky[j] = true;
            i += 1;
            j += 1;
        } else if (t[(i + 1) * w + j] >= t[i * w + j + 1]) i += 1 else j += 1;
    }
    return .{ try ranges(a, old, x, kx), try ranges(a, new, y, ky) };
}

fn blank(a: Allocator, n: usize) ![]const []const Range {
    const o = try a.alloc([]const Range, n);
    @memset(o, &.{});
    return o;
}

fn ranges(a: Allocator, lines: []const []const u8, ws: []const Word, kept: []const bool) ![]const []const Range {
    const out = try a.alloc([]const Range, lines.len);
    for (out, 0..) |*o, n| {
        var l: std.ArrayList(Range) = .empty;
        for (ws, kept) |x, k| {
            if (x.line != n or k) continue;
            // (the space between two new words is new, too)
            if (l.items.len > 0) if (std.mem.trim(u8, lines[n][l.items[l.items.len - 1][1]..x.from], " \t").len == 0) {
                l.items[l.items.len - 1][1] = x.to;
                continue;
            };
            try l.append(a, .{ x.from, x.to });
        }
        o.* = l.items;
    }
    return out;
}

fn same(p: []const []const u8, x: Word, q: []const []const u8, y: Word) bool {
    return std.mem.eql(u8, p[x.line][x.from..x.to], q[y.line][y.from..y.to]);
}

/// Names and numbers, and every other character by itself; no spaces.
fn words(a: Allocator, lines: []const []const u8) ![]const Word {
    var out: std.ArrayList(Word) = .empty;
    for (lines, 0..) |l, n| {
        var i: usize = 0;
        while (i < l.len) {
            var j = i + 1;
            if (part(l[i])) while (j < l.len and part(l[j])) {
                j += 1;
            };
            if (l[i] != ' ' and l[i] != '\t') try out.append(a, .{ .line = n, .from = i, .to = j });
            i = j;
        }
    }
    return out.items;
}

fn part(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
