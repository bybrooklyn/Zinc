//! A "```mermaid" block of an answer as a picture in characters, or as a tidy list where a picture does
//! not fit or would not be sure. Null: it is shown as the code that it is.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const layout = @import("layout.zig");
const plan = @import("plan.zig");
const sequence = @import("sequence.zig");
const state = @import("state.zig");
const xy = @import("xy.zig");
const Allocator = std.mem.Allocator;

pub const most = 32 << 10; // bytes of one block

const Kind = enum { flow, state, sequence, xy, pie, gantt, timeline, mindmap };
const kinds = [_]struct { []const u8, Kind, []const u8 }{
    .{ "flowchart", .flow, "a flowchart" },
    .{ "graph", .flow, "a flowchart" },
    .{ "stateDiagram", .state, "a flowchart" },
    .{ "sequenceDiagram", .sequence, "a sequence" },
    .{ "xychart", .xy, "a chart" },
    .{ "pie", .pie, "a chart" },
    .{ "gantt", .gantt, "a plan" },
    .{ "timeline", .timeline, "a timeline" },
    .{ "mindmap", .mindmap, "a mind map" },
};

/// What the first line says is coming: "a flowchart"; null: not known here.
pub fn coming(first: []const u8) ?[]const u8 {
    const l = std.mem.trim(u8, first, " \t\r");
    for (kinds) |k| if (std.ascii.startsWithIgnoreCase(l, k[0])) return k[2];
    return null;
}

pub fn draw(gpa: Allocator, src_: []const u8, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    if (src_.len > most or wide < 16) return null;
    var src = src_;
    // "---\ntitle: x\n---" and "%%{init: ...}%%" stand before it
    var title: []const u8 = "";
    const t = std.mem.trimStart(u8, src, " \t\r\n");
    if (std.mem.startsWith(u8, t, "---")) if (std.mem.indexOfPos(u8, t, 3, "\n---")) |e| {
        if (std.mem.indexOf(u8, t[0..e], "title:")) |i| title = std.mem.trim(u8, t[i + 6 .. std.mem.indexOfScalarPos(u8, t, i, '\n') orelse e], " \t\"");
        src = t[@min(t.len, e + 4)..];
    };
    var head: []const u8 = "";
    var rest: []const u8 = "";
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or std.mem.startsWith(u8, l, "%%")) continue;
        head = l;
        rest = lines.rest();
        break;
    }
    const k = for (kinds) |x| {
        if (std.ascii.startsWithIgnoreCase(head, x[0])) break x;
    } else return null;
    const got = switch (k[1]) {
        .flow => blk: {
            const g = graph.parse(gpa, head[std.mem.indexOfAny(u8, head, " \t") orelse head.len ..], rest) catch |e| break :blk e;
            break :blk flow(gpa, &g, wide, th);
        },
        .state => blk: {
            const g = state.parse(gpa, rest) catch |e| break :blk e;
            break :blk flow(gpa, &g, wide, th);
        },
        .gantt => plan.gantt(gpa, rest, wide, th),
        .timeline => plan.timeline(gpa, rest, wide, th),
        .mindmap => plan.mindmap(gpa, rest, wide, th),
        .sequence => blk: {
            const s = sequence.parse(gpa, rest) catch |e| break :blk e;
            break :blk sequence.draw(gpa, &s, wide, th);
        },
        .xy => blk: {
            // the whole source: its head line says vertical or horizontal
            var c = xy.parse(gpa, src) catch |e| break :blk e;
            break :blk xy.draw(gpa, &c, wide, th);
        },
        .pie => blk: {
            var c = xy.parsePie(gpa, head, rest) catch |e| break :blk e;
            break :blk xy.draw(gpa, &c, wide, th);
        },
    } catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const rows = got orelse return null;
    return try canvas.titled(gpa, title, "", wide, rows);
}

fn flow(a: Allocator, g: *const graph.Graph, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    if (g.nodes.items.len == 0) return null;
    // as it is asked for, with the words wrapped more and more; then turned
    const widths: []const usize = if (g.nodes.items.len > 40) &.{ 24, 13 } else &.{ 32, 24, 18, 13 }; // (a big one takes its time)
    for ([_]bool{ true, false }) |framed| {
        if (framed and g.groups.items.len == 0) continue;
        for ([_]bool{ g.across, !g.across }) |across| for (widths) |w| {
            const r = try layout.draw(a, g, across, wide, w, framed, th) orelse continue;
            return if (framed) r else try std.mem.concat(a, []const u8, &.{ r, try groups(a, g, wide) });
        };
    }
    return try list(a, g, wide);
}

/// A grey line under a picture, in rows.
pub fn quiet(a: Allocator, s: []const u8, wide: usize) ![]const []const u8 {
    const rows = try canvas.wrap(a, s, wide);
    const out = try a.alloc([]const u8, rows.len);
    for (out, rows) |*o, r| o.* = try std.mem.concat(a, u8, &.{ theme.dim, r, theme.reset });
    return out;
}

/// "Server: HTTP API, Queue": where they could not be framed.
fn groups(a: Allocator, g: *const graph.Graph, wide: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (g.groups.items, 0..) |x, i| {
        var o: std.ArrayList(u8) = .empty;
        for (g.nodes.items, 0..) |n, k| if (n.group != null and n.group.? == i) try o.print(a, "{s}{s}", .{ if (o.items.len > 0) ", " else "", g.name(k) });
        if (o.items.len == 0) continue;
        std.mem.replaceScalar(u8, o.items, '\n', ' ');
        if (out.items.len == 0) try out.append(a, "");
        try out.appendSlice(a, try quiet(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ x.label, o.items }), wide));
    }
    return out.items;
}

/// "Order → Is it paid?   yes"
fn list(a: Allocator, g: *const graph.Graph, wide: usize) !?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (g.edges.items) |e| {
        const s = try std.fmt.allocPrint(a, "{s} {s} {s}{s}{s}", .{ g.name(e.from), if (e.head and e.tail) "↔" else if (e.tail) "←" else if (e.head) "→" else "-", g.name(e.to), if (e.label.len > 0) text.sep else "", e.label });
        std.mem.replaceScalar(u8, s, '\n', ' ');
        for (try canvas.wrap(a, s, wide -| 2), 0..) |l, i| try out.append(a, if (i == 0) l else try std.mem.concat(a, u8, &.{ "  ", l }));
    }
    for (0..g.nodes.items.len) |i| {
        const joined = for (g.edges.items) |e| {
            if (e.from == i or e.to == i) break true;
        } else false;
        if (joined or g.nodes.items[i].id.len == 0) continue;
        const s = try a.dupe(u8, g.name(i));
        std.mem.replaceScalar(u8, s, '\n', ' ');
        for (try canvas.wrap(a, s, wide -| 2), 0..) |l, y| try out.append(a, if (y == 0) l else try std.mem.concat(a, u8, &.{ "  ", l }));
    }
    try out.appendSlice(a, try groups(a, g, wide));
    return if (out.items.len == 0) null else out.items;
}

test {
    _ = @import("mermaid_test.zig");
}
