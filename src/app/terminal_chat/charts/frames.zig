//! The frames round the groups of a graph ("subgraph"). A group stands together in every layer, and what
//! is not in it is moved out of its frame. Where that does not work out the frames are left away and the
//! groups are named under the picture (mermaid.zig).
const std = @import("std");
const text = @import("../screen/text.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const Item = @import("layout.zig").Item;
const Canvas = canvas.Canvas;
const Graph = graph.Graph;
const Allocator = std.mem.Allocator;
const Rows = []std.ArrayList(usize);

pub const Frame = struct {
    group: usize,
    first: usize, // layers
    last: usize,
    lo: usize = 0, // its two lines within the layers
    hi: usize = 0,
    outer: usize = 1, // which of the lines before its first layer is its own, counted from there
    under: usize = 1,
    least: usize = 0, // so wide that its name has room beside a line that comes in
};

/// Those with something in them, each before what it stands in.
pub fn of(a: Allocator, g: *const Graph, items: []const Item, across: bool) ![]Frame {
    var out: std.ArrayList(Frame) = .empty;
    var i = g.groups.items.len;
    while (i > 0) {
        i -= 1;
        var f: Frame = .{ .group = i, .first = std.math.maxInt(usize), .last = 0 };
        for (items) |x| if (x.node != null and holds(g, i, x.group)) {
            f.first = @min(f.first, x.layer);
            f.last = @max(f.last, x.layer);
        };
        if (f.first > f.last) continue;
        const name = text.width(g.groups.items[i].label) + 3;
        if (!across) f.least = if (f.first == 0) name + 1 else name * 2 + 1;
        for (out.items) |o| if (holds(g, i, o.group)) {
            if (o.first == f.first) f.outer = @max(f.outer, o.outer + 1);
            if (o.last == f.last) f.under = @max(f.under, o.under + 1);
        };
        try out.append(a, f);
    }
    return out.items;
}

/// Whether what stands in `in` stands in `group`.
pub fn holds(g: *const Graph, group: usize, in: ?usize) bool {
    var x = in;
    while (x) |k| : (x = g.groups.items[k].up) if (k == group) return true;
    return false;
}

/// The group that holds both.
pub fn common(g: *const Graph, x: ?usize, y: ?usize) ?usize {
    var k = x;
    while (k) |i| : (k = g.groups.items[i].up) if (holds(g, i, y)) return i;
    return null;
}

/// What is in one group stands side by side, in every layer in the same order.
pub fn gather(a: Allocator, g: *const Graph, items: []Item, rows: Rows) !void {
    const n = g.groups.items.len;
    const mean = try a.alloc(f64, n);
    for (mean, 0..) |*m, i| {
        var sum: f64 = 0;
        var many: f64 = 0;
        for (items) |x| if (holds(g, i, x.group)) {
            sum += (x.order + 0.5) / @as(f64, @floatFromInt(rows[x.layer].items.len));
            many += 1;
        };
        m.* = if (many > 0) sum / many else 0;
    }
    for (rows) |*r| {
        const By = struct {
            g: *const Graph,
            items: []const Item,
            mean: []const f64,
            all: f64,

            /// The groups it stands in, the outermost first.
            fn path(by: @This(), i: usize, b: *[20]usize) []const usize {
                var k: usize = 0;
                var x = by.items[i].group;
                while (x) |v| : (x = by.g.groups.items[v].up) {
                    b[k] = v;
                    k += 1;
                }
                std.mem.reverse(usize, b[0..k]);
                return b[0..k];
            }

            fn less(by: @This(), x: usize, y: usize) bool {
                var bx: [20]usize = undefined;
                var by_: [20]usize = undefined;
                const px = by.path(x, &bx);
                const py = by.path(y, &by_);
                var d: usize = 0;
                while (d < px.len and d < py.len and px[d] == py[d]) d += 1;
                const kx = if (d < px.len) by.mean[px[d]] else (by.items[x].order + 0.5) / by.all;
                const ky = if (d < py.len) by.mean[py[d]] else (by.items[y].order + 0.5) / by.all;
                if (kx != ky) return kx < ky;
                const ix = if (d < px.len) px[d] + 1 else 0;
                const iy = if (d < py.len) py[d] + 1 else 0;
                return if (ix != iy) ix < iy else by.items[x].order < by.items[y].order;
            }
        };
        std.mem.sort(usize, r.items, By{ .g = g, .items = items, .mean = mean, .all = @floatFromInt(r.items.len) }, By.less);
        for (r.items, 0..) |i, k| items[i].order = @floatFromInt(k);
    }
}

/// How many lines of frames stand between two.
pub fn between(g: *const Graph, x: ?usize, y: ?usize) usize {
    var n: usize = 0;
    for (0..g.groups.items.len) |i| n += @intFromBool(holds(g, i, x) != holds(g, i, y));
    return n;
}

/// Moves what stands in a frame without being in it. `pad`: from a box to the line round it.
/// False: it does not come to an end.
pub fn clear(g: *const Graph, items: []Item, rows: Rows, frames: []Frame, pad: usize) bool {
    for (0..200) |_| {
        // room at the left for the lines
        measure(g, items, frames, pad) orelse {
            for (items) |*x| x.mid += pad;
            continue;
        };
        const moved = for (frames) |f| {
            if (repair(g, items, rows, f)) break true;
        } else apart(g, items, rows, frames);
        if (moved) continue;
        var least: usize = std.math.maxInt(usize);
        for (items) |x| least = @min(least, x.mid - x.off);
        for (frames) |f| least = @min(least, f.lo);
        for (items) |*x| x.mid -= least;
        for (frames) |*f| {
            f.lo -= least;
            f.hi -= least;
        }
        return true;
    }
    return false;
}

fn measure(g: *const Graph, items: []const Item, frames: []Frame, pad: usize) ?void {
    for (frames, 0..) |*f, k| {
        f.lo = std.math.maxInt(usize);
        f.hi = 0;
        for (items) |x| if (holds(g, f.group, x.group)) {
            f.lo = @min(f.lo, x.mid - x.off);
            f.hi = @max(f.hi, x.mid - x.off + x.side);
        };
        for (frames[0..k]) |o| if (holds(g, f.group, o.group)) {
            f.lo = @min(f.lo, o.lo);
            f.hi = @max(f.hi, o.hi + 1);
        };
        if (f.lo < pad) return null;
        f.lo -= pad;
        f.hi += pad - 1;
        const more = f.least -| (f.hi - f.lo + 1);
        if (f.lo < more / 2) return null;
        f.lo -= more / 2;
        f.hi += more - more / 2;
    }
}

fn repair(g: *const Graph, items: []Item, rows: Rows, f: Frame) bool {
    for (rows[f.first .. f.last + 1]) |r| {
        var after = false; // the group's own stood before it in the row
        for (r.items, 0..) |i, k| {
            const x = &items[i];
            if (holds(g, f.group, x.group)) {
                after = true;
                continue;
            }
            const from = x.mid - x.off;
            const to = from + x.side;
            if (to < f.lo or from > f.hi + 1) continue;
            const own = for (r.items) |o| {
                if (holds(g, f.group, items[o].group)) break true;
            } else false;
            if (if (own) after else x.mid * 2 >= f.lo + f.hi) {
                const by = f.hi + 2 - from;
                for (r.items[k..]) |o| items[o].mid += by;
            } else {
                shift(g, items, rows, f.group, to + 1 - f.lo);
            }
            return true;
        }
    }
    return false;
}

/// The group, and in each layer what stands behind it.
fn shift(g: *const Graph, items: []Item, rows: Rows, group: usize, by: usize) void {
    for (rows) |r| {
        var in = false;
        for (r.items) |i| {
            in = in or holds(g, group, items[i].group);
            if (in) items[i].mid += by;
        }
    }
}

/// Two frames over the same layers stand beside each other. True: one was moved.
fn apart(g: *const Graph, items: []Item, rows: Rows, frames: []const Frame) bool {
    for (frames, 0..) |f, i| for (frames[i + 1 ..]) |o| {
        if (holds(g, f.group, o.group) or holds(g, o.group, f.group)) continue;
        if (f.last < o.first or o.last < f.first or f.hi < o.lo or o.hi < f.lo) continue;
        const x, const y = if (f.lo + f.hi <= o.lo + o.hi) .{ f, o } else .{ o, f };
        shift(g, items, rows, y.group, x.hi + 1 - y.lo);
        return true;
    };
    return false;
}

/// `at1`, `at2`: where its lines before and behind its layers stand. A line that crosses it goes over it.
/// False: its name has no place.
pub fn draw(c: *Canvas, name: []const u8, f: Frame, across: bool, at1: usize, at2: usize) bool {
    const x1, const x2, const y1, const y2 = if (across) .{ at1, at2, f.lo, f.hi } else .{ f.lo, f.hi, at1, at2 };
    const k: Canvas.Kind = .{ .round = true, .dots = true, .look = .quiet };
    for (x1..x2 + 1) |x| for ([_]usize{ y1, y2 }) |y| {
        if (c.free(x, y, 1, 1)) c.arm(x, y, (if (x > x1) canvas.left else 0) | (if (x < x2) canvas.right else 0), k);
    };
    for (y1..y2 + 1) |y| for ([_]usize{ x1, x2 }) |x| {
        const own = (y == y1 or y == y2) and if (c.at_(x, y)) |p| p.look == .quiet else false;
        if (own or c.free(x, y, 1, 1)) c.arm(x, y, (if (y > y1) canvas.up else 0) | (if (y < y2) canvas.down else 0), k);
    };
    // its name in the first line, where nothing crosses
    const n = text.width(name) + 2;
    if (n == 2) return true;
    var x = x1 + 1;
    next: while (x + n <= x2) : (x += 1) {
        for (x..x + n) |i| if (c.at_(i, y1).?.look != .quiet) continue :next;
        c.put(x, y1, " ", .quiet);
        c.put(x + 1, y1, name, .quiet);
        c.put(x + n - 1, y1, " ", .quiet);
        return true;
    }
    return false;
}
