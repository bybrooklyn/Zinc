//! How the lines of a graph go from one layer to the next (layout.zig): which of them share a track, and
//! in what order the tracks lie, so that few cross and none runs into another.
const std = @import("std");
const text = @import("../screen/text.zig");
const Item = @import("layout.zig").Item;
const Part = @import("layout.zig").Part;
const Allocator = std.mem.Allocator;

/// The lines that leave one item at one place.
pub const Net = struct {
    from: usize, // where along the side it begins
    to: std.ArrayList(usize) = .empty, // where its parts end
    parts: std.ArrayList(usize) = .empty,
    lo: usize = 0,
    hi: usize = 0,
    long: usize = 0, // how much it takes along: a track, and its words
    at: usize = 0,
    straight: bool = false,
    placed: bool = false,
};

/// Where a line touches an item. One that runs back has its own place, right of the middle.
pub fn port(items: []const Item, p: Part, item: usize) usize {
    const x = &items[item];
    if (!p.back or x.node == null) return x.mid;
    return x.mid - x.off + x.side - 2;
}

/// The nets between layer `k` and the next, each with its track. Null: they cannot be told apart.
pub fn find(a: Allocator, items: []const Item, parts: []const Part, k: usize, across: bool) !?[]Net {
    var nets: std.ArrayList(Net) = .empty;
    for (parts, 0..) |p, pi| if (items[p.up].layer == k) {
        const from = port(items, p, p.up);
        const to = port(items, p, p.low);
        const net = for (nets.items) |*x| {
            if (x.from == from) break x;
        } else blk: {
            try nets.append(a, .{ .from = from, .lo = from, .hi = from });
            break :blk &nets.items[nets.items.len - 1];
        };
        try net.to.append(a, to);
        try net.parts.append(a, pi);
        net.lo = @min(net.lo, to);
        net.hi = @max(net.hi, to);
        if (p.label.len > 0) net.long = @max(net.long, if (across) text.width(p.label[0]) + 2 else p.label.len);
    };
    for (nets.items) |*x| {
        x.straight = x.lo == x.hi;
        x.long += @intFromBool(!x.straight);
    }
    // one whose begin stands where another ends has its track before that one's
    for (0..nets.items.len) |_| {
        // of those that may be next the one that crosses the fewest of the others there
        var best: ?struct { net: usize, more: isize } = null;
        pick: for (nets.items, 0..) |*x, i| {
            if (x.placed) continue;
            var more: isize = 0;
            for (nets.items, 0..) |*o, j| if (i != j and !o.placed) {
                if (before(o, x, parts)) continue :pick;
                more += over(x, o) - over(o, x);
            };
            if (best == null or more < best.?.more) best = .{ .net = i, .more = more };
        }
        const next = if (best) |b| b.net else return if (left(nets.items)) null else nets.items;
        const x = &nets.items[next];
        var y: usize = 0;
        again: while (true) {
            for (nets.items) |*o| {
                if (!o.placed) continue;
                if (before(o, x, parts) and y <= o.at and !o.straight) {
                    y = o.at + 1;
                    continue :again;
                }
                const near = x.lo <= o.hi + 1 and o.lo <= x.hi + 1 and !(joins(x, parts) and joins(o, parts) and x.to.items[0] == o.to.items[0]);
                if (near and y < o.at + o.long and o.at < y + x.long) {
                    y = o.at + o.long;
                    continue :again;
                }
            }
            break;
        }
        x.at = y;
        x.placed = true;
    }
    // a line down one side is one line: two of them there have to go to the same place
    for (nets.items, 0..) |*x, i| for (nets.items, 0..) |*o, j| if (i != j) for (o.to.items, o.parts.items) |t, pi| {
        if (t != x.from) continue;
        if (x.straight and parts[x.parts.items[0]].low != parts[pi].low) return null;
        if (!x.straight and x.at >= o.at and !o.straight) return null;
        if (!x.straight and o.straight and x.from == o.from) return null;
    };
    return nets.items;
}

/// Goes to one place alone, without words: two of them there are one line.
fn joins(x: *const Net, parts: []const Part) bool {
    return !x.straight and x.parts.items.len == 1 and parts[x.parts.items[0]].label.len == 0 and !parts[x.parts.items[0]].begins;
}

fn left(nets: []const Net) bool {
    for (nets) |x| if (!x.placed) return true;
    return false;
}

/// How often two cross when the track of `x` is the upper one.
fn over(x: *const Net, o: *const Net) isize {
    var n: isize = @intFromBool(x.lo < o.from and o.from < x.hi);
    for (x.to.items) |t| n += @intFromBool(o.lo < t and t < o.hi);
    return n;
}

/// Whether `o` begins where `x` ends, and would run into it.
fn before(o: *const Net, x: *const Net, parts: []const Part) bool {
    if (o.straight) return false;
    for (x.to.items, x.parts.items) |t, pi| if (t == o.from) {
        for (o.parts.items) |q| if (parts[q].low == parts[pi].low) continue;
        return true;
    };
    return false;
}
