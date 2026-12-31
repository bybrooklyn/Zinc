//! Draws a graph in layers. Every line keeps its own way: lines of different sources meet only where
//! they go to the same place, and one that has to cross another goes over it. What cannot be drawn like
//! that in the width there is gives null, and the caller shows a list.
//!
//! places.zig says who stands where in a layer, ways.zig how the lines go between two, frames.zig what
//! is round a group.
//!
//! Along: from layer to layer (down, or to the right). Side: within a layer.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const frames = @import("frames.zig");
const graph = @import("graph.zig");
const places = @import("places.zig");
const ways = @import("ways.zig");
const Canvas = canvas.Canvas;
const Graph = graph.Graph;
const Allocator = std.mem.Allocator;

/// A node, or the place where a long edge passes a layer.
pub const Item = struct {
    node: ?usize,
    layer: usize,
    side: usize, // its size within the layer
    off: usize, // where in that its lines go in and out
    along: usize,
    want: usize = 0, // the room it takes there, with the words beside its lines
    at: f64 = 0, // its middle
    mid: usize = 0,
    group: ?usize = null,
    weight: f64 = 1, // how hard it holds to its place
    lead: usize = 0, // the lines of frames before it
    order: f64 = 0,
    lines: []const []const u8 = &.{},
};

/// A part of an edge between two layers that follow each other.
pub const Part = struct {
    up: usize, // items
    low: usize,
    edge: usize,
    back: bool, // the edge runs against the layers
    begins: bool = false, // a head stands where it leaves its box
    label: []const []const u8 = &.{}, // in rows
};

const most_items = 700;

pub fn draw(a: Allocator, g: *const Graph, across: bool, wide: usize, wrap: usize, framed: bool, th: *const theme.Theme) !?[]const []const u8 {
    const near: usize = if (across) 1 else 3;
    if (try spaced(a, g, across, wide, wrap, near, framed, th)) |rows| return rows;
    // the words beside its lines had no room, or two lines ran into each other: farther apart
    var longest: usize = 0;
    for (g.edges.items) |e| longest = @max(longest, text.width(e.label));
    if (!across and longest == 0) return null;
    return spaced(a, g, across, wide, wrap, if (across) 2 else longest + 4, framed, th);
}

fn spaced(a: Allocator, g: *const Graph, across: bool, wide: usize, wrap: usize, gap: usize, framed: bool, th: *const theme.Theme) !?[]const []const u8 {
    const n = g.nodes.items.len;
    if (n == 0) return null;
    // ---- layers
    const layer = try a.alloc(usize, n);
    const flip = try a.alloc(bool, g.edges.items.len);
    try layers(a, g, layer, flip);
    var items: std.ArrayList(Item) = .empty;
    for (g.nodes.items, 0..) |*x, i| {
        const again = for (g.edges.items) |*e| { // an edge to itself stands in its box
            if (e.from == i and e.to == i) break e.label;
        } else null;
        const l = try canvas.wrap(a, if (again) |r| try std.fmt.allocPrint(a, "{s}{s}↻ {s}", .{ g.name(i), if (r.len > 0) "\n" else " ", r }) else g.name(i), wrap);
        const w = canvas.widest(l) + 4;
        const more = across and for (g.edges.items, flip) |*e, f| { // a row more for the lines that run back
            if (f and e.from != e.to and (e.from == i or e.to == i)) break true;
        } else false;
        const size = if (across) l.len + 2 + @intFromBool(more) else w;
        try items.append(a, .{ .node = i, .layer = layer[i], .side = size, .off = if (more) 1 + (l.len - 1) / 2 else size / 2, .along = (if (across) w else l.len + 2) - @as(usize, if (x.shape == .bare) 2 else 0), .lines = l, .group = x.group });
    }
    var parts: std.ArrayList(Part) = .empty;
    for (g.edges.items, 0..) |*e, ei| {
        if (e.from == e.to) continue; // (said in its box)
        const back = flip[ei];
        const u, const v = if (back) .{ e.to, e.from } else .{ e.from, e.to };
        var last = u;
        for (layer[u] + 1..layer[v]) |k| {
            if (items.items.len == most_items) return null;
            try items.append(a, .{ .node = null, .layer = k, .side = 1, .off = 0, .along = 0, .group = frames.common(g, g.nodes.items[u].group, g.nodes.items[v].group) });
            try parts.append(a, .{ .up = last, .low = items.items.len - 1, .edge = ei, .back = back });
            last = items.items.len - 1;
        }
        try parts.append(a, .{ .up = last, .low = v, .edge = ei, .back = back });
        const heads = if (back) e.head else e.tail;
        for (parts.items) |*p| if (p.edge == ei and p.up == u) {
            p.begins = heads;
        };
    }
    // the words of an edge stand at its real end, or where it begins when several end there
    const ends = try a.alloc(usize, items.items.len);
    const begins = try a.alloc(usize, items.items.len);
    @memset(ends, 0);
    @memset(begins, 0);
    for (parts.items) |p| {
        ends[p.low] += 1;
        begins[p.up] += 1;
    }
    for (g.edges.items, 0..) |*e, ei| if (e.label.len > 0 and e.from != e.to) {
        var first: ?*Part = null;
        var final: ?*Part = null;
        for (parts.items) |*p| if (p.edge == ei) {
            if (first == null) first = p;
            final = p;
        };
        const p = if (ends[final.?.low] == 1 or begins[first.?.up] > 1) final.? else first.?;
        const one = try a.dupe(u8, e.label);
        std.mem.replaceScalar(u8, one, '\n', ' ');
        p.label = try canvas.wrap(a, one, if (across) wide else wrap);
    };
    var count: usize = 0;
    for (items.items) |x| count = @max(count, x.layer + 1);
    const rows = try a.alloc(std.ArrayList(usize), count);
    @memset(rows, .empty);
    for (items.items, 0..) |x, i| try rows[x.layer].append(a, i);
    try places.order(a, items.items, parts.items, rows);
    const all = if (framed) try frames.of(a, g, items.items, across) else try a.alloc(frames.Frame, 0);
    const pad: usize = if (across) 2 else 1; // from a box to the line round it, along; and to the side
    const beside: usize = if (across) 1 else 2;
    if (framed) {
        try frames.gather(a, g, items.items, rows);
        for (rows) |r| for (r.items, 0..) |i, k| if (k > 0) {
            items.items[i].lead = beside * frames.between(g, items.items[i].group, items.items[r.items[k - 1]].group);
        };
    }
    // ---- places
    for (items.items) |*x| x.want = 2 * @max(x.off, x.side - x.off - 1) + 1;
    if (!across) for (parts.items) |p| if (p.label.len > 0) {
        const x = &items.items[p.low]; // words stand right of the line
        x.want = @max(x.want, 2 * (canvas.widest(p.label) + 2) + 1);
    };
    try places.set(a, items.items, parts.items, rows, gap);
    if (framed and !frames.clear(g, items.items, rows, all, beside)) return null;
    // ---- the ways between the layers
    const at = try a.alloc(usize, count + 1); // where each layer begins
    const thick = try a.alloc(usize, count);
    @memset(thick, 0);
    for (items.items) |x| thick[x.layer] = @max(thick[x.layer], x.along);
    const nets = try a.alloc([]ways.Net, count);
    const backs = try a.alloc(usize, count);
    const lines = try a.alloc([2]usize, count + 1); // of frames, before and behind each layer
    @memset(lines, .{ 0, 0 });
    for (all) |f| {
        lines[f.first][0] = @max(lines[f.first][0], f.outer * pad);
        lines[f.last][1] = @max(lines[f.last][1], f.under * pad);
    }
    at[0] = lines[0][0];
    for (0..count) |k| {
        nets[k] = for (0..4) |_| {
            if (try ways.find(a, items.items, parts.items, k, across)) |x| break x;
            for (items.items) |*x| { // two lines would run into each other: what follows moves a little
                if (x.layer > k) x.mid += 1;
            }
        } else return null;
        var tracks: usize = 0;
        var back = false;
        for (nets[k]) |x| tracks = @max(tracks, x.at + x.long);
        for (parts.items) |p| if (items.items[p.up].layer == k and p.begins) {
            back = true;
        };
        const head: usize = if (k + 1 == count) 0 else if (across) 2 else 1;
        backs[k] = if (back) head else 0;
        const before_ = backs[k] + lines[k][1] + @intFromBool(across and k + 1 < count);
        for (nets[k]) |*x| x.at += before_;
        at[k + 1] = at[k] + thick[k] + before_ + tracks + lines[k + 1][0] + head;
    }
    var size: usize = 0;
    for (items.items) |x| size = @max(size, x.mid - x.off + x.side);
    for (all) |f| size = @max(size, f.hi + 1);
    for (parts.items) |p| if (p.label.len > 0 and !across) {
        size = @max(size, ways.port(items.items, p, p.low) + 3 + canvas.widest(p.label));
    };
    if (!across and size > wide + 80) return null; // (what stays free at the left is cut off below)
    if (across and at[count] > wide) return null;
    var c = Canvas.init(a, if (across) at[count] else size, if (across) size else at[count]) catch return null;
    // ---- it is drawn: the lines, what crosses, the boxes, the heads and the words
    for (0..count) |k| {
        const low = at[k + 1];
        const top = at[k] + thick[k];
        for (nets[k]) |x| for (x.parts.items, x.to.items) |pi, t| {
            const p = &parts.items[pi];
            const e = &g.edges.items[p.edge];
            const kind: Canvas.Kind = .{ .round = true, .dots = e.line == .dotted, .thick = e.line == .thick };
            const first = at[k] + items.items[p.up].along;
            const y = top + x.at;
            if (x.straight) {
                line(&c, across, x.from, first, low - 1, kind);
            } else {
                line(&c, across, x.from, first, y, kind);
                side(&c, across, y, x.from, t, kind);
                line(&c, across, t, y, low - 1, kind);
            }
            c.arm(if (across) first else x.from, if (across) x.from else first, if (across) canvas.left else canvas.up, kind);
            c.arm(if (across) low - 1 else t, if (across) t else low - 1, if (across) canvas.right else canvas.down, kind);
        };
        // a line that only crosses another goes over it
        for (nets[k]) |x| if (!x.straight) for (nets[k]) |o| {
            if (x.parts.items[0] == o.parts.items[0]) continue;
            const y = top + x.at;
            for (0..o.to.items.len + 1) |i| {
                const s = if (i == 0) o.from else o.to.items[i - 1];
                const passes = if (o.straight) true else if (i == 0) o.at > x.at else o.at < x.at;
                if (!passes or s <= x.lo or s >= x.hi or has(x.to.items, s) or s == x.from) continue;
                const p = if (across) c.at_(y, s) else c.at_(s, y);
                if (p) |q| q.arms = if (across) canvas.left | canvas.right else canvas.up | canvas.down;
            }
        };
    }
    for (all) |f| {
        const head: usize = if (f.first == 0) 0 else if (across) 2 else 1;
        if (!frames.draw(&c, g.groups.items[f.group].label, f, across, at[f.first] - head - f.outer * pad, at[f.last] + thick[f.last] + backs[f.last] + f.under * pad - 1)) return null;
    }
    for (items.items) |*x| if (x.node) |ni| {
        if (g.nodes.items[ni].shape == .bare) {
            for (x.lines, 0..) |l, y| if (across) c.put(at[x.layer] + 1, x.mid - x.off + 1 + y, l, .words) else c.put(x.mid - text.width(l) / 2, at[x.layer] + y, l, .words);
            continue;
        }
        const s = x.mid - x.off;
        const bx, const by, const bw, const bh = if (across) .{ at[x.layer], s, x.along, x.side } else .{ s, at[x.layer], x.side, x.along };
        c.box(bx, by, bw, bh, g.nodes.items[ni].shape == .round);
        for (x.lines, 0..) |l, y| c.put(bx + (bw - text.width(l)) / 2, by + 1 + y, l, .words);
    };
    for (0..count) |k| for (nets[k]) |x| for (x.parts.items, x.to.items) |pi, t| {
        const p = &parts.items[pi];
        const e = &g.edges.items[p.edge];
        const up = &items.items[p.up];
        const low = &items.items[p.low];
        const end = at[k + 1];
        const start = at[k] + up.along;
        // where a line leaves its box; a head stands before it
        const forward = if (p.back) e.tail else e.head;
        const begins_ = for (x.parts.items) |o| {
            if (parts.items[o].begins) break true;
        } else false;
        if (up.node != null and !begins_) if (across) c.arm(start - 1, x.from, canvas.right, .{}) else c.arm(x.from, start - 1, canvas.down, .{});
        if (low.node != null and !forward) if (across) c.arm(end, t, canvas.left, .{}) else c.arm(t, end, canvas.up, .{});
        if (forward and low.node != null) if (across) c.put(end - 1, t, "▶", .line) else c.put(t, end - 1, "▼", .line);
        if (p.begins) if (across) c.put(start, x.from, "◀", .line) else c.put(x.from, start, "▲", .line);
        if (p.label.len == 0) continue;
        const y = at[k] + thick[k] + x.at + @intFromBool(!x.straight);
        if (across) {
            c.put(y, t, " ", .words);
            c.put(y + 1, t, p.label[0], .words);
            c.put(y + 1 + text.width(p.label[0]), t, " ", .words);
        } else {
            const w = canvas.widest(p.label);
            const right = c.free(t + 1, y, w + 2, p.label.len);
            if (!right and (t < w + 2 or !c.free(t - w - 2, y, w + 1, p.label.len))) return null;
            for (p.label, 0..) |l, i| c.put(if (right) t + 2 else t - 1 - text.width(l), y + i, l, .words);
        }
    };
    c.trim();
    return if (c.w > wide) null else try c.rows(th);
}

fn has(l: []const usize, x: usize) bool {
    return std.mem.indexOfScalar(usize, l, x) != null;
}

fn line(c: *Canvas, across: bool, s: usize, from: usize, to: usize, k: Canvas.Kind) void {
    if (across) c.across(s, from, to, k) else c.along(s, from, to, k);
}

fn side(c: *Canvas, across: bool, y: usize, from: usize, to: usize, k: Canvas.Kind) void {
    if (across) c.along(y, from, to, k) else c.across(y, from, to, k);
}

/// The longest way from the start; an edge that would close a circle is turned round for that.
fn layers(a: Allocator, g: *const Graph, layer: []usize, flip: []bool) !void {
    const n = layer.len;
    const state = try a.alloc(u8, n); // 0: not seen, 1: on the way, 2: done
    @memset(state, 0);
    @memset(flip, false);
    const Step = struct { node: usize, edge: usize };
    var way: std.ArrayList(Step) = .empty;
    for (0..n) |s| if (state[s] == 0) {
        state[s] = 1;
        try way.append(a, .{ .node = s, .edge = 0 });
        while (way.items.len > 0) {
            const top = &way.items[way.items.len - 1];
            if (top.edge == g.edges.items.len) {
                state[top.node] = 2;
                way.items.len -= 1;
                continue;
            }
            const ei = top.edge;
            top.edge += 1;
            const e = &g.edges.items[ei];
            if (e.from != top.node or e.from == e.to) continue;
            if (state[e.to] == 1) flip[ei] = true else if (state[e.to] == 0) {
                state[e.to] = 1;
                try way.append(a, .{ .node = e.to, .edge = 0 });
            }
        }
    };
    @memset(layer, 0);
    for (0..n) |_| {
        var again = false;
        for (g.edges.items, flip) |*e, f| {
            if (e.from == e.to) continue;
            const u, const v = if (f) .{ e.to, e.from } else .{ e.from, e.to };
            if (layer[v] < layer[u] + 1) {
                layer[v] = layer[u] + 1;
                again = true;
            }
        }
        if (!again) break;
    }
}
