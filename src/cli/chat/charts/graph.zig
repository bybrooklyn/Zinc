//! A flowchart as Mermaid writes it ("graph TD", "flowchart LR"), read forgivingly: a model leaves out
//! an end or a quote, or invents an arrow. What is only about looks (classDef, style, click) is left out.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Shape = enum { square, round, bare }; // round: what is no plain step, a question too
pub const Node = struct { id: []const u8, label: []const u8 = "", shape: Shape = .square, group: ?usize = null };
pub const Line = enum { plain, dotted, thick, hidden };
pub const Edge = struct { from: usize, to: usize, label: []const u8 = "", line: Line = .plain, head: bool = true, tail: bool = false };
pub const Group = struct { id: []const u8, label: []const u8, up: ?usize = null };

pub const Graph = struct {
    a: Allocator,
    across: bool = false, // from left to right
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    groups: std.ArrayList(Group) = .empty,

    pub const most_nodes = 120;
    pub const most_edges = 240;

    pub fn node(g: *Graph, id: []const u8) !usize {
        for (g.nodes.items, 0..) |n, i| if (std.mem.eql(u8, n.id, id)) return i;
        if (g.nodes.items.len == most_nodes) return error.TooLarge;
        try g.nodes.append(g.a, .{ .id = id });
        return g.nodes.items.len - 1;
    }

    pub fn edge(g: *Graph, e: Edge) !void {
        if (g.edges.items.len == most_edges) return error.TooLarge;
        try g.edges.append(g.a, e);
    }

    pub fn name(g: *const Graph, i: usize) []const u8 {
        const n = &g.nodes.items[i];
        return if (n.label.len > 0) n.label else n.id;
    }
};

/// `src` without its first line; `head` is that ("TD").
pub fn parse(a: Allocator, head: []const u8, src: []const u8) !Graph {
    var g: Graph = .{ .a = a };
    g.across = side(head);
    var in: ?usize = null; // the subgraph we are in
    var lines = std.mem.splitAny(u8, src, "\n;");
    while (lines.next()) |raw| {
        var l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.indexOf(u8, l, "%%")) |i| l = std.mem.trimEnd(u8, l[0..i], " \t");
        if (l.len == 0) continue;
        const w = l[0 .. std.mem.indexOfAny(u8, l, " \t[") orelse l.len];
        if (among(w, "classDef class style linkStyle click accTitle: accDescr: title")) continue;
        if (eql(w, "direction")) continue;
        if (eql(l, "end")) {
            if (in) |i| in = g.groups.items[i].up;
            continue;
        }
        if (eql(w, "subgraph")) {
            var p: Reader = .{ .a = a, .s = std.mem.trim(u8, l[w.len..], " \t") };
            const rest = p.s;
            const id = p.name();
            p.space();
            const label = if (p.shape()) |s| try p.words(s.text) else |_| "";
            if (g.groups.items.len == 20) return error.TooLarge;
            try g.groups.append(a, .{ .id = if (id.len > 0) id else rest, .label = if (label.len > 0) label else try p.words(rest), .up = in });
            in = g.groups.items.len - 1;
            continue;
        }
        try chain(&g, l, in);
    }
    // an edge to a subgraph's name goes to its first node
    for (g.groups.items, 0..) |x, gi| for (g.nodes.items, 0..) |*n, i| if (n.label.len == 0 and eql(n.id, x.id)) {
        const first = for (g.nodes.items, 0..) |m, k| {
            if (k != i and m.group != null and m.group.? == gi) break k;
        } else continue;
        for (g.edges.items) |*e| {
            if (e.from == i) e.from = first;
            if (e.to == i) e.to = first;
        }
        n.shape = .bare; // (it is gone)
        n.id = "";
    };
    return g;
}

fn side(head: []const u8) bool {
    const h = std.mem.trim(u8, head, " \t;");
    return std.ascii.startsWithIgnoreCase(h, "LR") or std.ascii.startsWithIgnoreCase(h, "RL");
}

/// "A[one] & B --> C -- text --> D"
fn chain(g: *Graph, l: []const u8, in: ?usize) !void {
    var p: Reader = .{ .a = g.a, .s = l };
    var from: std.ArrayList(usize) = .empty;
    try several(g, &p, &from, in);
    if (from.items.len == 0) return;
    while (p.link()) |k| {
        var to: std.ArrayList(usize) = .empty;
        try several(g, &p, &to, in);
        if (to.items.len == 0) return; // it breaks off: the rest is not known
        const label = try p.words(k.label);
        if (k.line != .hidden) for (from.items) |x| for (to.items) |y| try g.edge(.{ .from = x, .to = y, .label = label, .line = k.line, .head = k.head, .tail = k.tail });
        from = to;
    }
}

fn several(g: *Graph, p: *Reader, out: *std.ArrayList(usize), in: ?usize) !void {
    while (true) {
        p.space();
        const id = p.name();
        if (id.len == 0) return;
        const i = try g.node(id);
        const n = &g.nodes.items[i];
        if (n.group == null) n.group = in;
        if (p.i + 1 < p.s.len and p.s[p.i] == ' ' and std.mem.indexOfScalar(u8, "[({", p.s[p.i + 1]) != null) p.i += 1;
        if (p.shape()) |s| {
            n.shape = s.shape;
            n.label = try p.words(s.text);
        } else |_| {}
        try out.append(g.a, i);
        p.space();
        if (p.i < p.s.len and p.s[p.i] == '&') p.i += 1 else return;
    }
}

pub const Reader = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,

    pub fn space(p: *Reader) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }

    fn rest(p: *const Reader) []const u8 {
        return p.s[p.i..];
    }

    fn begins(p: *const Reader, x: []const u8) bool {
        return std.mem.startsWith(u8, p.rest(), x);
    }

    /// A name: letters, digits, and '-', '.' or '_' where no arrow begins with it.
    pub fn name(p: *Reader) []const u8 {
        p.space();
        const from = p.i;
        if (p.begins("[*]")) {
            p.i += 3;
            return p.s[from..p.i];
        }
        while (p.i < p.s.len) : (p.i += 1) {
            const c = p.s[p.i];
            if (std.ascii.isAlphanumeric(c) or c == '_' or (c >= 0x80 and !arrowAt(p.rest()))) continue;
            const next = if (p.i + 1 < p.s.len) p.s[p.i + 1] else ' ';
            if ((c == '-' or c == '.' or c == '/' or c == '#' or c == '$' or c == '\'') and p.i > from and (std.ascii.isAlphanumeric(next) or next == '_')) continue;
            break;
        }
        return p.s[from..p.i];
    }

    const Shaped = struct { shape: Shape, text: []const u8 };

    /// "[text]", "([text])", "{text}" and the like, right behind a name. The end is the bracket that a
    /// link, another node or the end of the line comes after: brackets in the text are text.
    pub fn shape(p: *Reader) !Shaped {
        const all = [_]struct { []const u8, []const u8, Shape }{
            .{ "(((", ")))", .round }, .{ "([", "])", .round },  .{ "((", "))", .round },    .{ "[(", ")]", .round },
            .{ "[[", "]]", .square },  .{ "[/", "/]", .square }, .{ "[\\", "\\]", .square }, .{ "[/", "\\]", .square },
            .{ "[\\", "/]", .square }, .{ "{{", "}}", .round },  .{ "[", "]", .square },     .{ "(", ")", .round },
            .{ "{", "}", .round },     .{ ">", "]", .square },
        };
        const was = p.i;
        defer p.class();
        for (all) |x| if (p.begins(x[0])) {
            const from = p.i + x[0].len;
            var i = from;
            var quoted = false;
            var last: ?usize = null; // an end that something else stands behind
            while (i < p.s.len) : (i += 1) {
                if (p.s[i] == '"') quoted = !quoted;
                if (quoted or !std.mem.startsWith(u8, p.s[i..], x[1])) continue;
                last = i;
                if (closes(p.s[i + x[1].len ..])) break;
            }
            const end = if (i < p.s.len) i else last orelse {
                if (x[0].len > 1 and x[0][0] != '(' or std.mem.eql(u8, x[0], "((")) continue; // (another shape may have its end)
                // no end at all: the rest of the line up to a link
                const e = for (from..p.s.len) |k| {
                    if (p.s[k] == ' ' and arrowAt(p.s[k + 1 ..])) break k;
                } else p.s.len;
                p.i = e;
                return .{ .shape = x[2], .text = p.s[from..e] };
            };
            p.i = @min(end + x[1].len, p.s.len);
            return .{ .shape = x[2], .text = p.s[from..end] };
        };
        p.i = was;
        return error.None;
    }

    fn closes(s_: []const u8) bool {
        const s = std.mem.trimStart(u8, s_, " \t");
        return s.len == 0 or s[0] == '&' or s[0] == '@' or std.mem.startsWith(u8, s, ":::") or arrowAt(s);
    }

    fn class(p: *Reader) void {
        if (!p.begins(":::")) return;
        p.i += 3;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_' or p.s[p.i] == '-')) p.i += 1;
    }

    pub const Link = struct { label: []const u8 = "", line: Line = .plain, head: bool = false, tail: bool = false };

    /// "-->", "---|text|", "-- text -->", "-. text .->", "==>", "<-->", "--x", and what models make of them:
    /// "->", "=>", "→".
    pub fn link(p: *Reader) ?Link {
        p.space();
        if (!arrowAt(p.rest())) return null;
        var k: Link = .{};
        const c = p.s[p.i];
        if (c == '<') {
            k.tail = true;
            p.i += 1;
        } else if (c == 'o' or c == 'x') p.i += 1;
        const first = p.run(&k);
        if (!k.head and first >= 2) { // is there a text in it?
            var i = p.i;
            while (i < p.s.len) : (i += 1) {
                if (i > p.i and (p.s[i - 1] == ' ' or p.s[i] != '-') and arrowRun(p.s[i..])) {
                    const words_ = std.mem.trim(u8, p.s[p.i..i], " \t");
                    // "A --- B --> C": what stands between is a node, not a text
                    if (first >= 3 and std.mem.indexOfScalar(u8, words_, ' ') == null) break;
                    k.label = words_;
                    p.i = i;
                    _ = p.run(&k);
                    break;
                }
            }
        }
        p.space();
        if (p.i < p.s.len and p.s[p.i] == '|') {
            const e = std.mem.indexOfScalarPos(u8, p.s, p.i + 1, '|') orelse p.s.len;
            k.label = p.s[p.i + 1 .. e];
            p.i = @min(e + 1, p.s.len);
        }
        return k;
    }

    /// The strokes of an arrow and its head. How many strokes.
    fn run(p: *Reader, k: *Link) usize {
        var n: usize = 0;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '-' or c == '=' or c == '.' or c == '~') {
                if (c == '=') k.line = .thick;
                if (c == '.') k.line = .dotted;
                if (c == '~') k.line = .hidden;
                p.i += 1;
                n += 1;
            } else if (dash(p.rest())) |w| {
                p.i += w;
                n += 2;
            } else break;
        }
        if (p.i < p.s.len) {
            const c = p.s[p.i];
            const next = if (p.i + 1 < p.s.len) p.s[p.i + 1] else ' ';
            if (c == '>') {
                k.head = true;
                p.i += 1;
            } else if ((c == 'x' or c == 'o') and n >= 2 and (next == ' ' or next == '|')) {
                k.head = true;
                p.i += 1;
            } else for ([_][]const u8{ "→", "⇒", "➜", "▶" }) |x| if (p.begins(x)) {
                k.head = true;
                p.i += x.len;
                n += 1;
            };
        }
        return n;
    }

    /// Words as they are shown: no quotes, "<br>" is a new line, "#quot;" and "&amp;" are their signs.
    pub fn words(p: *const Reader, s_: []const u8) ![]const u8 {
        var s = std.mem.trim(u8, s_, " \t");
        while (s.len > 1 and (s[0] == '"' or s[0] == '`') and s[s.len - 1] == s[0]) s = s[1 .. s.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '<') if (std.mem.indexOfScalarPos(u8, s, i, '>')) |e| {
                const tag = std.mem.trim(u8, s[i + 1 .. e], " /");
                if (std.ascii.eqlIgnoreCase(tag, "br")) {
                    try out.append(p.a, '\n');
                    i = e + 1;
                    continue;
                }
                if (among(tag, "b i u em strong small sub sup code span")) {
                    i = e + 1;
                    continue;
                }
            };
            if (s[i] == '#' or s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |e| if (e - i < 9) {
                const n = s[i + 1 .. e];
                const c: ?[]const u8 = for ([_][2][]const u8{ .{ "quot", "\"" }, .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "nbsp", " " }, .{ "35", "#" }, .{ "59", ";" }, .{ "40", "(" }, .{ "41", ")" } }) |x| {
                    if (eql(n, x[0])) break x[1];
                } else null;
                if (c) |x| {
                    try out.appendSlice(p.a, x);
                    i = e + 1;
                    continue;
                }
            };
            if (std.mem.startsWith(u8, s[i..], "\\n")) {
                try out.append(p.a, '\n');
                i += 2;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "fa:fa-") or std.mem.startsWith(u8, s[i..], "**")) {
                i += if (s[i] == '*') 2 else std.mem.indexOfScalar(u8, s[i..], ' ') orelse s.len - i;
                continue;
            }
            try out.append(p.a, s[i]);
            i += 1;
        }
        return std.mem.trim(u8, out.items, " \t\n");
    }
};

/// A dash or a double line that is no ASCII: how many bytes.
fn dash(s: []const u8) ?usize {
    for ([_][]const u8{ "\u{2014}", "\u{2013}", "─", "═" }) |x| if (std.mem.startsWith(u8, s, x)) return x.len;
    return null;
}

/// Whether a link begins here.
fn arrowAt(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '<') return arrowRun(s[1..]);
    if ((s[0] == 'o' or s[0] == 'x') and s.len > 2) return s[1] == '-' and s[2] == '-' or s[1] == '=' and s[2] == '=';
    return arrowRun(s);
}

fn arrowRun(s: []const u8) bool {
    if (s.len == 0) return false;
    if (dash(s) != null) return true;
    for ([_][]const u8{ "→", "⇒", "➜" }) |x| if (std.mem.startsWith(u8, s, x)) return true;
    for ([_][]const u8{ "--", "==", "-.", "->", "=>", "~~", ".-", ".->" }) |x| if (std.mem.startsWith(u8, s, x)) return true;
    return false;
}

fn among(x: []const u8, all: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, all, ' ');
    while (it.next()) |w| if (eql(w, x)) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
