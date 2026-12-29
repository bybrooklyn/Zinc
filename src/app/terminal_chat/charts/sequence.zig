//! A sequence as Mermaid writes it: who takes part side by side, and what goes from one to the other,
//! row by row. A block (loop, alt, opt) is a line across with its words, not a frame.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const Canvas = canvas.Canvas;
const Allocator = std.mem.Allocator;

pub const Step = union(enum) {
    says: struct { from: usize, to: usize, label: []const u8, dots: bool, head: enum { arrow, cross, none } },
    note: struct { from: usize, to: usize, label: []const u8 },
    block: struct { word: []const u8, label: []const u8 }, // "loop", "alt", "else"
    end,
};

pub const Sequence = struct {
    a: Allocator,
    who: std.ArrayList(struct { id: []const u8, name: []const u8 }) = .empty,
    steps: std.ArrayList(Step) = .empty,
    counted: bool = false,

    fn one(s: *Sequence, id_: []const u8) !usize {
        const id = std.mem.trim(u8, id_, " \t\"");
        for (s.who.items, 0..) |w, i| if (std.mem.eql(u8, w.id, id)) return i;
        if (s.who.items.len == 24) return error.TooLarge;
        try s.who.append(s.a, .{ .id = id, .name = id });
        return s.who.items.len - 1;
    }
};

pub fn parse(a: Allocator, src: []const u8) !Sequence {
    var s: Sequence = .{ .a = a };
    const say: graph.Reader = .{ .a = a, .s = "" };
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        var l = std.mem.trim(u8, raw, " \t\r;");
        if (std.mem.startsWith(u8, l, "%%")) continue;
        if (l.len == 0) continue;
        if (s.steps.items.len > 300) return error.TooLarge;
        const w = l[0 .. std.mem.indexOfAny(u8, l, " \t") orelse l.len];
        const rest = std.mem.trim(u8, l[w.len..], " \t");
        if (among(w, "participant actor create")) {
            const r = if (std.mem.startsWith(u8, rest, "participant ") or std.mem.startsWith(u8, rest, "actor ")) rest[std.mem.indexOfScalar(u8, rest, ' ').? + 1 ..] else rest;
            const as = std.mem.indexOf(u8, r, " as ");
            const i = try s.one(r[0 .. as orelse r.len]);
            if (as) |k| s.who.items[i].name = try say.words(r[k + 4 ..]);
        } else if (among(w, "autonumber")) {
            s.counted = true;
        } else if (among(w, "activate deactivate destroy title link links box")) {
            continue;
        } else if (among(w, "loop alt opt par and else critical option break rect")) {
            if (!std.mem.eql(u8, w, "rect")) try s.steps.append(a, .{ .block = .{ .word = w, .label = try say.words(rest) } });
        } else if (std.ascii.eqlIgnoreCase(w, "end")) {
            try s.steps.append(a, .end);
        } else if (std.ascii.eqlIgnoreCase(w, "note")) {
            const colon = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
            var at = std.mem.trim(u8, rest[0..colon], " \t");
            for ([_][]const u8{ "over", "right of", "left of" }) |x| if (std.ascii.startsWithIgnoreCase(at, x)) {
                at = std.mem.trim(u8, at[x.len..], " \t");
            };
            const comma = std.mem.indexOfScalar(u8, at, ',');
            const from = try s.one(at[0 .. comma orelse at.len]);
            const to = if (comma) |c| try s.one(at[c + 1 ..]) else from;
            try s.steps.append(a, .{ .note = .{ .from = @min(from, to), .to = @max(from, to), .label = try say.words(rest[colon + 1 ..]) } });
        } else if (arrow(l)) |x| {
            const from = std.mem.trim(u8, l[0..x.at], " \t");
            l = std.mem.trimStart(u8, l[x.at + x.len ..], " \t+-");
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse l.len;
            if (from.len == 0 or std.mem.trim(u8, l[0..colon], " \t").len == 0) continue;
            const i = try s.one(from);
            const k = try s.one(l[0..colon]);
            try s.steps.append(a, .{ .says = .{ .from = i, .to = k, .label = try say.words(l[@min(colon + 1, l.len)..]), .dots = x.dots, .head = if (x.cross) .cross else if (x.bare) .none else .arrow } });
        }
    }
    return s;
}

const Arrow = struct { at: usize, len: usize, dots: bool, cross: bool, bare: bool };

fn arrow(l: []const u8) ?Arrow {
    const all = [_][]const u8{ "<<-->>", "<<->>", "-->>", "->>", "--x", "-x", "--)", "-)", "-->", "->", "=>>", "=>", "→" };
    var best: ?Arrow = null;
    for (all) |x| if (std.mem.indexOf(u8, l[0 .. std.mem.indexOfScalar(u8, l, ':') orelse l.len], x)) |i| {
        if (best == null or i < best.?.at or (i == best.?.at and x.len > best.?.len)) best = .{ .at = i, .len = x.len, .dots = std.mem.indexOf(u8, x, "--") != null, .cross = x[x.len - 1] == 'x', .bare = std.mem.eql(u8, x, "->") or std.mem.eql(u8, x, "-->") };
    };
    return best;
}

pub fn draw(a: Allocator, s: *const Sequence, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    if (s.who.items.len == 0 or s.steps.items.len == 0) return null;
    for ([_]usize{ 44, 32, 24, 18, 14 }) |most| if (try sized(a, s, wide, most, th)) |r| return r;
    return try list(a, s, wide);
}

/// "Browser → Gateway   the words", when they do not fit side by side.
fn list(a: Allocator, s: *const Sequence, wide: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    for (s.steps.items) |st| {
        var quiet = true;
        const l = switch (st) {
            .says => |x| blk: {
                n += 1;
                quiet = false;
                const who = try std.fmt.allocPrint(a, "{d}. {s} {s} {s}", .{ n, s.who.items[x.from].name, if (x.head == .cross) "×" else "→", s.who.items[x.to].name });
                break :blk if (x.label.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ who, x.label }) else who;
            },
            .note => |x| x.label,
            .block => |x| try std.fmt.allocPrint(a, "{s} {s}", .{ x.word, x.label }),
            .end => continue,
        };
        const one = try a.dupe(u8, l);
        std.mem.replaceScalar(u8, one, '\n', ' ');
        for (try canvas.wrap(a, one, wide -| 3), 0..) |r, i| try out.append(a, try std.mem.concat(a, u8, &.{ if (i > 0) "   " else "", if (quiet) theme.dim else "", r, if (quiet) theme.reset else "" }));
    }
    return out.items;
}

fn sized(a: Allocator, s: *const Sequence, wide: usize, most: usize, th: *const theme.Theme) !?[]const []const u8 {
    const n = s.who.items.len;
    const names = try a.alloc([]const []const u8, n);
    const w = try a.alloc(usize, n);
    var head: usize = 0;
    for (s.who.items, names, w) |p, *l, *x| {
        l.* = try canvas.wrap(a, p.name, @min(most, 24));
        x.* = canvas.widest(l.*) + 4;
        head = @max(head, l.len + 2);
    }
    // the distances: the names beside each other, then what is said between two
    const mid = try a.alloc(usize, n);
    mid[0] = w[0] / 2;
    for (1..n) |i| mid[i] = mid[i - 1] + (w[i - 1] - w[i - 1] / 2) + w[i] / 2 + 2;
    const words = try a.alloc([]const []const u8, s.steps.items.len);
    var beside: usize = 0; // what the last one needs to its right (where it stands is known at the end)
    var count: usize = 0;
    for (s.steps.items, words) |st, *l| {
        l.* = &.{};
        switch (st) {
            .says => |x| {
                count += 1;
                l.* = try canvas.wrap(a, if (s.counted) try std.fmt.allocPrint(a, "{d}. {s}", .{ count, x.label }) else x.label, most);
                const lo, const hi = .{ @min(x.from, x.to), @max(x.from, x.to) };
                const need = canvas.widest(l.*) + 3;
                if (lo == hi) {
                    if (lo + 1 < n) push(mid, lo + 1, mid[lo] + need + 5) else beside = @max(beside, need + 4);
                } else push(mid, hi, mid[lo] + need);
            },
            .note => |x| {
                l.* = try canvas.wrap(a, x.label, most);
                const need = canvas.widest(l.*) + 4;
                if (x.from == x.to) {
                    if (x.from > 0) push(mid, x.from, mid[x.from - 1] + need / 2 + 2) else push(mid, 0, need / 2);
                    if (x.from + 1 < n) push(mid, x.from + 1, mid[x.from] + need / 2 + 2) else beside = @max(beside, need / 2 + 1);
                } else push(mid, x.to, mid[x.from] + need - @min(need, 5));
            },
            .block => |x| l.* = try canvas.wrap(a, if (x.label.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ x.word, x.label }) else x.word, @max(most, 24)),
            .end => {},
        }
    }
    const size = @max(mid[n - 1] + @max(beside, w[n - 1] - w[n - 1] / 2) + 1, 8);
    if (size > wide) return null;
    var high: usize = head;
    for (s.steps.items, words) |st, l| high += switch (st) {
        .says => |x| if (x.from == x.to) @max(l.len, 2) + 1 else l.len + 1,
        .note => l.len + 2,
        .block => l.len,
        .end => 1,
    };
    var c = Canvas.init(a, size, high + 1) catch return null;
    for (mid) |x| c.along(x, head - 1, high, .{});
    for (names, w, mid) |l, b, x| {
        c.box(x - b / 2, 0, b, head, false);
        for (l, 0..) |t, y| c.put(x - b / 2 + (b - text.width(t)) / 2, 1 + y, t, .strong);
        c.arm(x, head - 1, canvas.down, .{});
    }
    var y = head;
    for (s.steps.items, words) |st, l| switch (st) {
        .says => |x| if (x.from == x.to) {
            const m = mid[x.from];
            c.across(y, m, m + 3, .{ .round = true, .dots = x.dots });
            c.along(m + 3, y, y + @max(l.len, 2) - 1, .{ .round = true });
            c.across(y + @max(l.len, 2) - 1, m, m + 3, .{ .round = true, .dots = x.dots });
            c.put(m + 1, y + @max(l.len, 2) - 1, "◀", .line);
            for (l, 0..) |t, k| c.put(m + 5, y + k, t, .words);
            y += @max(l.len, 2) + 1;
        } else {
            const lo, const hi = .{ @min(mid[x.from], mid[x.to]), @max(mid[x.from], mid[x.to]) };
            for (l, 0..) |t, k| c.put(lo + 2 + (hi - lo - 3 - text.width(t)) / 2, y + k, t, .words);
            y += l.len;
            c.across(y, lo + 1, hi - 1, .{ .dots = x.dots });
            c.arm(lo + 1, y, canvas.left, .{ .dots = x.dots });
            c.arm(hi - 1, y, canvas.right, .{ .dots = x.dots });
            c.arm(mid[x.from], y, if (x.from < x.to) canvas.right else canvas.left, .{});
            const tip = switch (x.head) {
                .arrow => if (x.to > x.from) "▶" else "◀",
                .cross => "×",
                .none => "",
            };
            if (tip.len > 0) c.put(if (x.to > x.from) hi - 1 else lo + 1, y, tip, .line);
            y += 1;
        },
        .note => |x| {
            const b = @max(canvas.widest(l) + 4, if (x.from == x.to) 0 else mid[x.to] - mid[x.from] + 5);
            const m = (mid[x.from] + mid[x.to]) / 2;
            const from = m -| b / 2;
            c.box(from, y, b, l.len + 2, true);
            for (l, 0..) |t, k| c.put(from + (b - text.width(t)) / 2, y + 1 + k, t, .quiet);
            y += l.len + 2;
        },
        .block => {
            for (l, 0..) |t, k| {
                if (k == 0) for (0..size) |xx| c.put(xx, y, "╌", .line);
                c.put(2, y + k, " ", .none);
                c.put(3, y + k, t, .quiet);
                c.put(3 + text.width(t), y + k, " ", .none);
            }
            y += l.len;
        },
        .end => {
            for (0..size) |xx| c.put(xx, y, "╌", .line);
            y += 1;
        },
    };
    return try c.rows(th);
}

/// `i` stands at `to` at least, and those behind it move along.
fn push(mid: []usize, i: usize, to: usize) void {
    if (mid[i] >= to) return;
    const by = to - mid[i];
    for (mid[i..]) |*x| x.* += by;
}

fn among(x: []const u8, all: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, all, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, x)) return true;
    return false;
}
