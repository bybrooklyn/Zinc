//! Two texts line by line, as hunks: what every change shows, in the chat, in a question and in /diff.
//! Myers' way with the middle found from both ends, so it needs little memory: the fewest lines out
//! and in. Until 2026-12-24 one change was all from its first line to its last: +6 -3 where +4 -1 is
//! what there is.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Changes from either end after which a part is cut where it got furthest. Then the count may be
/// more than it has to be; a text with fewer changes than twice this is exact.
const most = 1000;
const Op = enum { same, out, in };

fn split(a: Allocator, s: []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |x| if (it.peek() != null or x.len > 0) try l.append(a, x); // (a text ends with a line break)
    return l.items;
}

/// What becomes of the lines of `x` to make `y`; in each change what goes comes first.
fn ops(a: Allocator, x: []const []const u8, y: []const []const u8) ![]const Op {
    var top: usize = 0;
    while (top < x.len and top < y.len and std.mem.eql(u8, x[top], y[top])) top += 1;
    var end: usize = 0;
    while (end < x.len - top and end < y.len - top and std.mem.eql(u8, x[x.len - 1 - end], y[y.len - 1 - end])) end += 1;
    const gone = try a.alloc(bool, x.len);
    const new = try a.alloc(bool, y.len);
    @memset(gone, false);
    @memset(new, false);
    try changes(a, x[top .. x.len - end], y[top .. y.len - end], gone[top .. x.len - end], new[top .. y.len - end]);
    slide(x, y, gone, new);
    var out: std.ArrayList(Op) = .empty;
    try out.ensureTotalCapacity(a, x.len + y.len);
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len or j < y.len) {
        while (i < x.len and gone[i]) : (i += 1) out.appendAssumeCapacity(.out);
        while (j < y.len and new[j]) : (j += 1) out.appendAssumeCapacity(.in);
        if (i == x.len) continue; // (what is left of `y` is new)
        out.appendAssumeCapacity(.same);
        i += 1;
        j += 1;
    }
    return out.items;
}

/// Marks the lines that go and those that are new. A line that the other side does not have at all is
/// one of them, whatever the rest does: only the others are compared.
fn changes(a: Allocator, x: []const []const u8, y: []const []const u8, gone: []bool, new: []bool) !void {
    if (x.len == 0 or y.len == 0) {
        @memset(gone, true);
        return @memset(new, true);
    }
    var ids: std.StringHashMapUnmanaged([2]u32) = .empty; // its number, and on which sides it is
    try ids.ensureTotalCapacity(a, @intCast(x.len + y.len));
    for ([_][]const []const u8{ x, y }, 1..) |ls, side| for (ls) |l| {
        const e = ids.getOrPutAssumeCapacity(l);
        if (!e.found_existing) e.value_ptr.* = .{ ids.count(), 0 };
        e.value_ptr[1] |= @intCast(side);
    };
    var p: [2]Part = undefined;
    for (&p, [_][]const []const u8{ x, y }, [_][]bool{ gone, new }) |*q, ls, marks| {
        var id: std.ArrayList(u32) = .empty;
        var at: std.ArrayList(u32) = .empty;
        for (ls, 0..) |l, i| {
            const v = ids.get(l).?;
            if (v[1] == 3) {
                try id.append(a, v[0]);
                try at.append(a, @intCast(i));
            } else marks[i] = true;
        }
        q.* = .{ .id = id.items, .at = at.items, .marks = marks };
    }
    const n = p[0].id.len + p[1].id.len + 3;
    var v: [2]Reach = undefined;
    for (&v) |*r| r.* = .{ .to = try a.alloc(i32, 2 * n + 1), .mid = @intCast(n) };
    compare(p[0], p[1], &v);
}

/// Lines by number, where they stand, and the marks.
const Part = struct {
    id: []const u32,
    at: []const u32,
    marks: []bool,

    fn cut(p: Part, from: usize, to: usize) Part {
        return .{ .id = p.id[from..to], .at = p.at[from..to], .marks = p.marks };
    }

    fn all(p: Part) void {
        for (p.at) |i| p.marks[i] = true;
    }
};

/// How far down `x` each diagonal has come (x - y is its number); less than 0: not reached.
const Reach = struct {
    to: []i32,
    mid: isize,

    fn at(r: *const Reach, k: isize) *i32 {
        return &r.to[@intCast(r.mid + k)];
    }
};

fn compare(x_: Part, y_: Part, v: *[2]Reach) void {
    var x = x_;
    var y = y_;
    while (true) {
        var top: usize = 0;
        while (top < x.id.len and top < y.id.len and x.id[top] == y.id[top]) top += 1;
        x = x.cut(top, x.id.len);
        y = y.cut(top, y.id.len);
        var end: usize = 0;
        while (end < x.id.len and end < y.id.len and x.id[x.id.len - 1 - end] == y.id[y.id.len - 1 - end]) end += 1;
        x = x.cut(0, x.id.len - end);
        y = y.cut(0, y.id.len - end);
        if (x.id.len == 0 or y.id.len == 0) {
            x.all();
            return y.all();
        }
        const m = middle(x.id, y.id, v);
        // (the smaller half in a call of its own: they never stand deep in each other)
        const first = m[0] + m[1] <= (x.id.len + y.id.len) / 2;
        const l: [2]Part = .{ x.cut(0, m[0]), y.cut(0, m[1]) };
        const r: [2]Part = .{ x.cut(m[0], x.id.len), y.cut(m[1], y.id.len) };
        const little, const rest = if (first) .{ l, r } else .{ r, l };
        compare(little[0], little[1], v);
        x, y = rest;
    }
}

/// A place on a shortest way from one to the other, about halfway: how much of `x` and of `y` is
/// before it. Both have lines, and begin and end differently.
fn middle(x: []const u32, y: []const u32, v: *[2]Reach) [2]usize {
    const n: isize = @intCast(x.len);
    const m: isize = @intCast(y.len);
    const over = n - m; // diagonal k from the front is `over` - k from the back
    const odd = @mod(over, 2) != 0;
    for (v) |*r| r.at(0).* = 0;
    var d: isize = 1;
    while (true) : (d += 1) {
        for (v, 0..) |*r, back| {
            // (those next to the ones that were reached)
            r.at(-d - 1).* = -1;
            r.at(d + 1).* = -1;
            r.at(-d).* = -1;
            r.at(d).* = -1;
            var k = -d;
            while (k <= d) : (k += 2) {
                const left = r.at(k - 1).*;
                const above = r.at(k + 1).*;
                var i: isize = @max(if (left >= 0 and left < n) left + 1 else -1, if (above >= 0 and above - k <= m) above else -1);
                if (i >= 0) while (i < n and i - k < m and (if (back == 0) x[@intCast(i)] == y[@intCast(i - k)] else x[@intCast(n - 1 - i)] == y[@intCast(m - 1 - i + k)])) {
                    i += 1;
                };
                r.at(k).* = @intCast(i);
                // where the two ways meet
                const o = over - k;
                if (i < 0 or odd == (back == 1) or @abs(o) > d - @as(isize, @intFromBool(odd))) continue;
                const other = v[1 - back].at(o).*;
                if (other < 0 or i + other < n) continue;
                return if (back == 0) .{ @intCast(i), @intCast(i - k) } else .{ @intCast(n - i), @intCast(m - i + k) };
            }
        }
        if (d < most) continue;
        // too many: where it got furthest, from the front or from the back
        var best: [2]struct { sum: isize = -1, i: isize = 0, k: isize = 0 } = .{ .{}, .{} };
        for (v, &best) |*r, *b| {
            var k = -d;
            while (k <= d) : (k += 2) {
                const i: isize = r.at(k).*;
                if (i >= 0 and 2 * i - k > b.sum) b.* = .{ .sum = 2 * i - k, .i = i, .k = k };
            }
        }
        const f, const b = best;
        return if (f.sum >= b.sum) .{ @intCast(f.i), @intCast(f.i - f.k) } else .{ @intCast(n - b.i), @intCast(m - b.i + b.k) };
    }
}

/// Lines that only came, or only went, can stand in several places: "}" and a function, or a function
/// and "}". They go down as far as they can, where a function begins with its own first line.
fn slide(x: []const []const u8, y: []const []const u8, gone: []bool, new: []bool) void {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len or j < y.len) {
        var a = i;
        var b = j;
        while (i < x.len and gone[i]) i += 1;
        while (j < y.len and new[j]) j += 1;
        const one = (i > a) != (j > b);
        const out = i > a;
        while (i < x.len and j < y.len and !gone[i] and !new[j]) {
            const ls, const marks, const from, const to = if (out) .{ x, gone, a, i } else .{ y, new, b, j };
            const goes = one and std.mem.eql(u8, ls[from], ls[to]);
            if (goes) {
                marks[from] = false;
                marks[to] = true;
            }
            i += 1; // (one line that both have)
            j += 1;
            a += 1;
            b += 1;
            if (!goes) break;
        }
    }
}

pub const Hunks = struct { hunks: []const []const u8, add: usize, del: usize };

/// The changes from `before` to `after`, each with `ctx` lines around it, as "@@ -4,3 +4,3 @@" and
/// its lines. Those that are near each other are one.
pub fn hunks(a: Allocator, before: []const u8, after: []const u8, ctx: usize) !Hunks {
    return between(a, try split(a, before), try split(a, after), ctx);
}

pub fn between(a: Allocator, x: []const []const u8, y: []const []const u8, ctx: usize) !Hunks {
    const o = try ops(a, x, y);
    var out: std.ArrayList([]const u8) = .empty;
    var r: Hunks = .{ .hunks = &.{}, .add = 0, .del = 0 };
    var p: usize = 0;
    var i: usize = 0; // in x
    var j: usize = 0; // in y
    while (p < o.len) {
        if (o[p] == .same) {
            p += 1;
            i += 1;
            j += 1;
            continue;
        }
        const back = @min(ctx, @min(i, j));
        var s: std.ArrayList(u8) = .empty;
        for (x[i - back .. i]) |l| try s.print(a, " {s}\n", .{l});
        const x0 = i - back;
        const y0 = j - back;
        var quiet: usize = 0; // lines that stay, since the last change
        while (p < o.len) : (p += 1) {
            if (o[p] == .same) {
                const next = std.mem.indexOfNonePos(Op, o, p, &.{.same}) orelse o.len;
                if (next == o.len or next - p > 2 * ctx) if (quiet == ctx) break;
                quiet += 1;
                try s.print(a, " {s}\n", .{x[i]});
                i += 1;
                j += 1;
                continue;
            }
            quiet = 0;
            if (o[p] == .out) {
                try s.print(a, "-{s}\n", .{x[i]});
                i += 1;
                r.del += 1;
            } else {
                try s.print(a, "+{s}\n", .{y[j]});
                j += 1;
                r.add += 1;
            }
        }
        try out.append(a, try std.fmt.allocPrint(a, "@@ -{d},{d} +{d},{d} @@\n{s}", .{ x0 + 1, i - x0, y0 + 1, j - y0, s.items }));
    }
    r.hunks = out.items;
    return r;
}

test "line diff: separate changes are separate hunks, with the lines around them" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h = try hunks(a, "a\nb\nc\nd\ne\nf\ng\nh\n", "a\nB\nc\nd\ne\nf\ng\nx\nh\n", 1);
    try std.testing.expectEqual(@as(usize, 2), h.hunks.len);
    try std.testing.expectEqualStrings("@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n", h.hunks[0]);
    try std.testing.expectEqualStrings("@@ -7,2 +7,3 @@\n g\n+x\n h\n", h.hunks[1]);
    try std.testing.expect(h.add == 2 and h.del == 1);
    const near = try hunks(a, "a\nb\nc\nd\n", "A\nb\nc\nD\n", 1);
    try std.testing.expectEqual(@as(usize, 1), near.hunks.len);
    try std.testing.expectEqualStrings("@@ -1,0 +1,2 @@\n+a\n+b\n", (try hunks(a, "", "a\nb\n", 3)).hunks[0]);
    try std.testing.expectEqual(@as(usize, 0), (try hunks(a, "a\n", "a\n", 3)).hunks.len);
}

test "line diff: what the hunks say makes one text of the other, with as few lines as can be" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var rnd: std.Random.DefaultPrng = .init(24);
    const r = rnd.random();
    for (0..3000) |n| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var x: std.ArrayList(u8) = .empty;
        var y: std.ArrayList(u8) = .empty;
        const len: usize, const of: u8 = if (n % 10 == 0) .{ 120, 20 } else .{ 12, 4 };
        for (0..r.uintLessThan(usize, len)) |_| try x.appendSlice(a, &.{ 'a' + r.uintLessThan(u8, of), '\n' });
        for (0..r.uintLessThan(usize, len)) |_| try y.appendSlice(a, &.{ 'a' + r.uintLessThan(u8, of), '\n' });
        const xs = try split(a, x.items);
        const ys = try split(a, y.items);
        var got: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var j: usize = 0;
        var same: usize = 0;
        for (try ops(a, xs, ys)) |o| switch (o) {
            .same => {
                try std.testing.expectEqualStrings(xs[i], ys[j]);
                try got.print(a, "{s}\n", .{xs[i]});
                i += 1;
                j += 1;
                same += 1;
            },
            .out => i += 1,
            .in => {
                try got.print(a, "{s}\n", .{ys[j]});
                j += 1;
            },
        };
        try std.testing.expectEqualStrings(y.items, got.items);
        try std.testing.expect(i == xs.len and j == ys.len);
        // the longest run of lines in both, by the slow way
        var t: [121][121]u32 = @splat(@splat(0));
        for (xs, 1..) |p, u| for (ys, 1..) |q, v| {
            t[u][v] = if (std.mem.eql(u8, p, q)) t[u - 1][v - 1] + 1 else @max(t[u - 1][v], t[u][v - 1]);
        };
        try std.testing.expectEqual(@as(usize, t[xs.len][ys.len]), same);
    }
}

test {
    _ = @import("line_diff_test.zig");
}
