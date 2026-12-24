//! Two texts line by line, as hunks: what /diff shows of a file after many changes to it (one
//! change has edit.zig's `diff`, a single hunk). Myers' way: the fewest lines out and in.
const std = @import("std");
const Allocator = std.mem.Allocator;

const most = 3000; // lines out and in; past it the middle is one change
const Op = enum { same, out, in };

fn split(a: Allocator, s: []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |x| if (it.peek() != null or x.len > 0) try l.append(a, x); // (a text ends with a line break)
    return l.items;
}

/// What becomes of the lines of `x` to make `y`: x.len + y.len steps at most.
fn ops(a: Allocator, x: []const []const u8, y: []const []const u8) ![]const Op {
    var out: std.ArrayList(Op) = .empty;
    var top: usize = 0;
    while (top < x.len and top < y.len and std.mem.eql(u8, x[top], y[top])) top += 1;
    var end: usize = 0;
    while (end < x.len - top and end < y.len - top and std.mem.eql(u8, x[x.len - 1 - end], y[y.len - 1 - end])) end += 1;
    try out.appendNTimes(a, .same, top);
    try middle(a, &out, x[top .. x.len - end], y[top .. y.len - end]);
    try out.appendNTimes(a, .same, end);
    return out.items;
}

fn middle(a: Allocator, out: *std.ArrayList(Op), x: []const []const u8, y: []const []const u8) !void {
    const n: isize = @intCast(x.len);
    const m: isize = @intCast(y.len);
    const max: usize = @min(x.len + y.len, most);
    // how far down `x` each diagonal reaches after d changes, kept for the way back
    var trace: std.ArrayList([]isize) = .empty;
    var v = try a.alloc(isize, 2 * max + 3);
    @memset(v, 0);
    const mid: isize = @intCast(max + 1);
    const at = struct {
        fn f(c: isize, k: isize) usize {
            return @intCast(c + k);
        }
    }.f;
    const found = search: for (0..max + 1) |d_| {
        const d: isize = @intCast(d_);
        try trace.append(a, try a.dupe(isize, v[at(mid, -d) - 1 .. at(mid, d) + 2]));
        var k = -d;
        while (k <= d) : (k += 2) {
            const down = k == -d or (k != d and v[at(mid, k - 1)] < v[at(mid, k + 1)]);
            var i = if (down) v[at(mid, k + 1)] else v[at(mid, k - 1)] + 1;
            while (i < n and i - k < m and std.mem.eql(u8, x[@intCast(i)], y[@intCast(i - k)])) i += 1;
            v[at(mid, k)] = i;
            if (i >= n and i - k >= m) break :search true;
        }
    } else false;
    if (!found) {
        try out.appendNTimes(a, .out, x.len);
        return out.appendNTimes(a, .in, y.len);
    }
    const from = out.items.len;
    var i = n;
    var j = m;
    var d_ = trace.items.len;
    while (d_ > 0) {
        d_ -= 1;
        const d: isize = @intCast(d_);
        const t = trace.items[d_]; // diagonals -d-1 to d+1
        const c = d + 1;
        const k = i - j;
        const down = k == -d or (k != d and t[at(c, k - 1)] < t[at(c, k + 1)]);
        const pk = if (down) k + 1 else k - 1;
        const pi = if (d == 0) 0 else t[at(c, pk)];
        const pj = if (d == 0) 0 else pi - pk;
        while (i > pi and j > pj) : (i -= 1) {
            try out.append(a, .same);
            j -= 1;
        }
        if (d == 0) break;
        try out.append(a, if (down) .in else .out);
        i = pi;
        j = pj;
    }
    std.mem.reverse(Op, out.items[from..]);
}

pub const Hunks = struct { hunks: []const []const u8, add: usize, del: usize };

/// The changes from `before` to `after`, each with `ctx` lines around it, as "@@ -4,3 +4,3 @@" and
/// its lines. Those that are near each other are one.
pub fn hunks(a: Allocator, before: []const u8, after: []const u8, ctx: usize) !Hunks {
    const x = try split(a, before);
    const y = try split(a, after);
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
    for (0..300) |_| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var x: std.ArrayList(u8) = .empty;
        var y: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 12)) |_| try x.appendSlice(a, &.{ 'a' + r.uintLessThan(u8, 4), '\n' });
        for (0..r.uintLessThan(usize, 12)) |_| try y.appendSlice(a, &.{ 'a' + r.uintLessThan(u8, 4), '\n' });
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
        var t: [13][13]usize = @splat(@splat(0));
        for (xs, 1..) |p, u| for (ys, 1..) |q, v| {
            t[u][v] = if (std.mem.eql(u8, p, q)) t[u - 1][v - 1] + 1 else @max(t[u - 1][v], t[u][v - 1]);
        };
        try std.testing.expectEqual(t[xs.len][ys.len], same);
    }
}
