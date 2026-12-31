//! "stateDiagram-v2" as a graph: the states are its boxes, "[*]" is the dot it begins or ends at.
const std = @import("std");
const graph = @import("graph.zig");
const Graph = graph.Graph;
const Reader = graph.Reader;
const Allocator = std.mem.Allocator;

pub fn parse(a: Allocator, src: []const u8) !Graph {
    var g: Graph = .{ .a = a };
    const say: Reader = .{ .a = a, .s = "" };
    var note = false;
    var lines = std.mem.splitAny(u8, src, "\n;");
    while (lines.next()) |raw| {
        var l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.indexOf(u8, l, "%%")) |i| l = std.mem.trimEnd(u8, l[0..i], " \t");
        if (l.len == 0 or std.mem.eql(u8, l, "}") or std.mem.eql(u8, l, "--")) continue;
        if (note) {
            note = !std.ascii.startsWithIgnoreCase(l, "end note");
            continue;
        }
        const w = l[0 .. std.mem.indexOfAny(u8, l, " \t") orelse l.len];
        const rest = std.mem.trim(u8, l[w.len..], " \t{");
        if (std.mem.eql(u8, w, "note")) {
            note = std.mem.indexOfScalar(u8, l, ':') == null; // (one without a colon goes on to its end)
            continue;
        }
        if (std.mem.eql(u8, w, "direction")) {
            g.across = std.mem.eql(u8, rest, "LR") or std.mem.eql(u8, rest, "RL");
            continue;
        }
        if (std.mem.eql(u8, w, "classDef") or std.mem.eql(u8, w, "class") or std.mem.eql(u8, w, "hide") or std.mem.eql(u8, w, "scale")) continue;
        if (std.mem.eql(u8, w, "state")) {
            if (std.mem.lastIndexOf(u8, rest, " as ")) |i| {
                const n = try g.node(std.mem.trim(u8, rest[i + 4 ..], " \t"));
                g.nodes.items[n].label = try say.words(rest[0..i]);
            } // (a state that holds others is no box: they stand for it)
            continue;
        }
        var r: Reader = .{ .a = a, .s = l };
        const from = r.name();
        if (from.len == 0) continue;
        if (r.link()) |k| {
            const to = r.name();
            if (to.len == 0) continue;
            r.space();
            const label = if (r.i < l.len and l[r.i] == ':') try say.words(l[r.i + 1 ..]) else k.label;
            const u = try one(&g, from, true);
            const v = try one(&g, to, false);
            try g.edge(.{ .from = u, .to = v, .label = label, .line = k.line });
            continue;
        }
        const n = try one(&g, from, true);
        r.space();
        if (r.i < l.len and l[r.i] == ':') g.nodes.items[n].label = try say.words(l[r.i + 1 ..]);
    }
    return g;
}

fn one(g: *Graph, id: []const u8, first: bool) !usize {
    const dot = std.mem.eql(u8, id, "[*]");
    const i = try g.node(if (!dot) id else if (first) "[*]" else "[*] ");
    if (dot) g.nodes.items[i] = .{ .id = g.nodes.items[i].id, .label = if (first) "●" else "◉", .shape = .bare } else if (g.nodes.items[i].shape == .square) g.nodes.items[i].shape = .round;
    return i;
}
