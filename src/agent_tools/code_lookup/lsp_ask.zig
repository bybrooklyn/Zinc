//! Questions to a language server by name: where something is declared, who uses it, what it is, and
//! what a file has in it. A model knows names; the protocol wants a line and a letter in it, so the
//! place is looked up first. All of it runs on the thread that talks to the server (lsp.zig).
const std = @import("std");
const wire = @import("lsp_wire.zig");
const others = @import("lsp_others.zig");
const listing = @import("../undo/listing.zig");
const Client = @import("lsp.zig").Client;
const get = @import("lsp.zig").get;
const num = @import("lsp.zig").num;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Do = enum { definition, references, hover, symbols, rename };
pub const Ask = struct { do: Do, name: []const u8, path: []const u8 = "", to: []const u8 = "" }; // path: whole, or ""
/// `edits`: of a rename, each file with its new text.
pub const Answer = struct { ok: bool, text: []const u8, edits: []const Edit = &.{} };
pub const Edit = struct { path: []const u8, before: []const u8, after: []const u8 };

const max_places = 60;
const max_shown = 40; // files with the name in them, for a server that is `shy`
const max_lines = 60; // of one declaration
const ms = 20_000;

const Place = struct { path: []const u8, line: u32, col: u32 }; // from 0, as the server counts

pub fn answer(k: *Client, a: Allocator, q: Ask) !Answer {
    if (q.do == .symbols) return if (q.path.len > 0) inFile(k, a, q.path) else byName(k, a, q.name);
    const p = try find(k, a, q) orelse return .{ .ok = false, .text = try std.fmt.allocPrint(a, "The language server knows no {s}{s}{s}. search finds it as text.", .{ q.name, if (q.path.len > 0) " in " else "", k.rel(q.path) }) };
    try shown(k, a, p.path);
    const at = .{ .textDocument = .{ .uri = try wire.uri(a, p.path) }, .position = .{ .line = p.line, .character = p.col } };
    switch (q.do) {
        .definition => {
            _ = try gather(k, a, q); // (where it is written, not only announced)
            var out: std.ArrayList(u8) = .empty;
            const v = k.ask("textDocument/definition", at, ms) catch |e| return refused(a, k, e);
            var n: usize = 0;
            for (try places(k, a, v)) |x| {
                if (n >= 5) break;
                if (n > 0) try out.appendSlice(a, "\n\n");
                try declared(k, a, &out, x, last(q.name));
                n += 1;
            }
            if (n == 0) try declared(k, a, &out, p, last(q.name));
            return .{ .ok = true, .text = out.items };
        },
        .hover => {
            const v = k.ask("textDocument/hover", at, ms) catch |e| return refused(a, k, e);
            const c = get(v, "contents") orelse return .{ .ok = true, .text = "It says nothing about that." };
            const text = if (c == .string) c.string else if (get(c, "value")) |x| (if (x == .string) x.string else "") else "";
            return .{ .ok = true, .text = try std.fmt.allocPrint(a, "{s}:{d}\n{s}", .{ k.rel(p.path), p.line + 1, try plain(a, text[0..@min(text.len, 3000)]) }) };
        },
        .references => {
            const more = try gather(k, a, q);
            const v = k.ask("textDocument/references", .{ .textDocument = at.textDocument, .position = at.position, .context = .{ .includeDeclaration = true } }, ms) catch |e| return refused(a, k, e);
            const text = try listed(k, a, q.name, try places(k, a, v));
            return .{ .ok = true, .text = if (more == 0) text else try std.fmt.allocPrint(a, "{s}\n({d} more files have the name in them and were not looked at)", .{ text, more }) };
        },
        .rename => {
            if (try gather(k, a, q) > 0) return .{ .ok = false, .text = "The name stands in more files than the language server can look at now. Rename it with search and edit_file." };
            const v = k.ask("textDocument/rename", .{ .textDocument = at.textDocument, .position = at.position, .newName = q.to }, ms) catch |e| return refused(a, k, e);
            return renamed(k, a, q, v);
        },
        .symbols => unreachable,
    }
}

fn refused(a: Allocator, k: *Client, e: anyerror) !Answer {
    return switch (e) {
        error.Refused => .{ .ok = false, .text = try std.fmt.allocPrint(a, "The language server refused{s}{s}", .{ if (k.said.len > 0) ": " else "", k.said }) },
        error.NoAnswer => .{ .ok = false, .text = "The language server did not answer in time." },
        else => e,
    };
}

/// Shows a shy server the files that have the name in them. How many there are beyond those.
fn gather(k: *Client, a: Allocator, q: Ask) !usize {
    if (!k.o.server.shy) return 0;
    const all = try having(k, a, last(q.name));
    for (all[0..@min(all.len, max_shown)]) |p| try shown(k, a, p);
    return all.len -| max_shown;
}

/// The files of its language with the name in their text.
fn having(k: *Client, a: Allocator, name: []const u8) ![]const []const u8 {
    if (comptime !listing.works) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var d = std.Io.Dir.cwd().openDir(k.io, k.o.dir, .{ .iterate = true }) catch return &.{};
    defer d.close(k.io);
    const list = listing.take(a, k.io, d, listing.Repo.find(a, k.io, k.o.dir) catch null, k.o.home, .{ .files = 20_000, .ms = 1000 }) catch return &.{};
    for (list.all.items) |x| {
        if (x.kind != .file or x.out != .no or x.size == 0 or x.size > 1 << 20 or k.o.server.id(x.path) == null) continue;
        const text = d.readFileAlloc(k.io, x.path, k.gpa, .limited((1 << 20) + 1)) catch continue;
        defer k.gpa.free(text);
        if (others.at(text, name) != null) try out.append(a, try std.fs.path.join(a, &.{ k.o.dir, x.path }));
    }
    return out.items;
}

/// "total" of "Store::total()".
fn last(name: []const u8) []const u8 {
    return std.mem.trim(u8, if (std.mem.lastIndexOfAny(u8, name, ":.#")) |i| name[i + 1 ..] else name, " ()&*");
}

/// clangd speaks only of files that it was shown.
fn shown(k: *Client, a: Allocator, path: []const u8) !void {
    const d = try k.doc(path);
    if (d.open) return;
    const text = std.Io.Dir.cwd().readFileAlloc(k.io, path, a, .limited(4 << 20)) catch return;
    try k.open(a, path, d, text);
    k.stand(path, d);
    const until = @import("../shell/shell.zig").ms(k.io) + ms;
    while (!k.calm() and @import("../shell/shell.zig").ms(k.io) < until) try k.listen(30);
    // (what is wrong in it is not news)
    try k.pulls();
    try k.know(d);
    d.new_pull = false;
    d.new_push = k.pull;
}

/// Where the name stands: declared, as the server lists it, or else where the text has it first.
fn find(k: *Client, a: Allocator, q: Ask) !?Place {
    const cut = std.mem.lastIndexOfAny(u8, q.name, ":.#");
    const name = last(q.name);
    const outer = if (cut) |i| std.mem.trim(u8, q.name[0..i], " :.#") else "";
    if (name.len == 0) return null;
    if (q.path.len > 0) try shown(k, a, q.path);
    var best: ?Place = null;
    var worth: u32 = 0;
    const v = k.ask("workspace/symbol", .{ .query = name }, ms) catch |e| if (e == error.Refused or e == error.NoAnswer) Value.null else return e;
    if (v == .array) for (v.array.items) |x| {
        const n = get(x, "name") orelse continue;
        const loc = get(x, "location") orelse continue;
        if (n != .string or !std.mem.eql(u8, base(n.string), name)) continue;
        const p = try place(k, a, loc) orelse continue;
        const in = if (get(x, "containerName")) |y| (if (y == .string) y.string else "") else "";
        const w = 1 + 4 * @as(u32, @intFromBool(q.path.len > 0 and std.mem.eql(u8, p.path, q.path))) + 2 * @as(u32, @intFromBool(outer.len > 0 and std.mem.endsWith(u8, in, outer)));
        if (w > worth) {
            worth = w;
            best = p;
        }
    };
    if (best) |p| if (q.path.len == 0 or std.mem.eql(u8, p.path, q.path)) return try exact(k, a, p, name);
    if (q.path.len > 0) return try inText(k, a, q.path, name) orelse best;
    // a name that is no symbol of the project (a library's, a local one)
    for (try having(k, a, name)) |p| if (try inText(k, a, p, name)) |x| return x;
    return null;
}

/// "add(name:count:)", "add(const T &)": without what stands behind it.
fn base(s: []const u8) []const u8 {
    const n = s[0 .. std.mem.indexOfAny(u8, s, "(<") orelse s.len];
    return n[if (std.mem.lastIndexOfAny(u8, n, ":.")) |i| i + 1 else 0..];
}

/// A list can name the start of the whole declaration: the name itself is what counts.
fn exact(k: *Client, a: Allocator, p: Place, name: []const u8) !Place {
    const text = std.Io.Dir.cwd().readFileAlloc(k.io, p.path, a, .limited(4 << 20)) catch return p;
    const l = lineOf(text, p.line) orelse return p;
    const from = @min(bytes(k, l, p.col), l.len);
    const i = others.at(l[from..], name) orelse return p;
    return .{ .path = p.path, .line = p.line, .col = units(k, l, from + i) };
}

fn inText(k: *Client, a: Allocator, path: []const u8, name: []const u8) !?Place {
    const text = std.Io.Dir.cwd().readFileAlloc(k.io, path, a, .limited(4 << 20)) catch return null;
    const i = others.at(text, name) orelse return null;
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..i], '\n')) |x| x + 1 else 0;
    const n: u32 = @intCast(std.mem.count(u8, text[0..i], "\n"));
    return .{ .path = path, .line = n, .col = units(k, lineOf(text, n).?, i - start) };
}

fn lineOf(text: []const u8, n: u32) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: u32 = 0;
    while (it.next()) |l| : (i += 1) if (i == n) return l;
    return null;
}

/// The protocol counts UTF-16, unless the server agreed to bytes.
fn units(k: *const Client, l: []const u8, to: usize) u32 {
    if (k.utf8) return @intCast(to);
    var n: u32 = 0;
    var i: usize = 0;
    while (i < to) {
        const len = std.unicode.utf8ByteSequenceLength(l[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return n;
}

fn bytes(k: *const Client, l: []const u8, col: u32) usize {
    if (k.utf8) return @min(col, l.len);
    var n: u32 = 0;
    var i: usize = 0;
    while (i < l.len and n < col) {
        const len = std.unicode.utf8ByteSequenceLength(l[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return @min(i, l.len);
}

/// A Location or a LocationLink.
fn place(k: *Client, a: Allocator, v: Value) !?Place {
    const u = get(v, "uri") orelse get(v, "targetUri") orelse return null;
    const from = get(get(v, "range") orelse get(v, "targetSelectionRange") orelse return null, "start") orelse return null;
    const p = try wire.path(a, if (u == .string) u.string else return null) orelse return null;
    _ = k;
    return .{ .path = p, .line = num(get(from, "line")), .col = num(get(from, "character")) };
}

fn places(k: *Client, a: Allocator, v: Value) ![]Place {
    var out: std.ArrayList(Place) = .empty;
    if (v == .object) {
        if (try place(k, a, v)) |p| try out.append(a, p);
    } else if (v == .array) for (v.array.items) |x| if (try place(k, a, x)) |p| for (out.items) |y| {
        if (y.line == p.line and std.mem.eql(u8, y.path, p.path)) break;
    } else try out.append(a, p);
    std.mem.sort(Place, out.items, {}, struct {
        fn first(_: void, x: Place, y: Place) bool {
            const o = std.mem.order(u8, x.path, y.path);
            return if (o != .eq) o == .lt else x.line < y.line;
        }
    }.first);
    return out.items;
}

/// Its lines from the file, as read_file shows them.
fn declared(k: *Client, a: Allocator, out: *std.ArrayList(u8), p: Place, name: []const u8) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(k.io, p.path, a, .limited(4 << 20)) catch return out.print(a, "{s}:{d}", .{ k.rel(p.path), p.line + 1 });
    const from, const to = try extent(a, p, text, name);
    try out.print(a, "{s}:{d}-{d}\n", .{ k.rel(p.path), from + 1, to + 1 });
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: u32 = 0;
    while (it.next()) |l| : (i += 1) {
        if (i < from) continue;
        if (i > to) break;
        if (i - from >= max_lines) {
            try out.print(a, "({d} more lines)\n", .{to - i + 1});
            break;
        }
        try out.print(a, "{s}\n", .{try plain(a, l[0..@min(l.len, 300)])});
    }
    _ = out.pop();
}

/// The lines of the whole declaration, by the outline (outline.zig) or, without one, only its own.
fn extent(a: Allocator, p: Place, text: []const u8, name: []const u8) !struct { u32, u32 } {
    const line = p.line + 1;
    var got: struct { u32, u32 } = .{ p.line, p.line };
    var best: usize = std.math.maxInt(usize);
    if (try @import("outline.zig").decls(a, p.path, text)) |f| for (f.all) |d| {
        if (d.from > line or d.to < line or d.to - d.from >= best) continue;
        if (!std.mem.eql(u8, d.name, name)) continue; // it only stands in there
        best = d.to - d.from;
        got = .{ @intCast(d.from - 1), @intCast(d.to - 1) };
    };
    return got;
}

fn listed(k: *Client, a: Allocator, name: []const u8, all: []const Place) ![]const u8 {
    if (all.len == 0) return std.fmt.allocPrint(a, "Nothing uses {s}.", .{name});
    var out: std.ArrayList(u8) = .empty;
    var files: usize = 0;
    for (all, 0..) |p, i| files += @intFromBool(i == 0 or !std.mem.eql(u8, p.path, all[i - 1].path));
    try out.print(a, "{d} line{s} in {d} file{s}\n", .{ all.len, if (all.len == 1) "" else "s", files, if (files == 1) "" else "s" });
    var text: []const u8 = "";
    for (all, 0..) |p, i| {
        if (i == 0 or !std.mem.eql(u8, p.path, all[i - 1].path)) text = std.Io.Dir.cwd().readFileAlloc(k.io, p.path, a, .limited(4 << 20)) catch "";
        if (i >= max_places) { // the rest by file
            if (i > max_places and std.mem.eql(u8, p.path, all[i - 1].path)) continue;
            var n: usize = 0;
            for (all[i..]) |x| n += @intFromBool(std.mem.eql(u8, x.path, p.path));
            try out.print(a, "{s}: {d} more\n", .{ k.rel(p.path), n });
            continue;
        }
        const l = std.mem.trim(u8, lineOf(text, p.line) orelse "", " \t\r");
        try out.print(a, "{s}:{d}: {s}\n", .{ k.rel(p.path), p.line + 1, try plain(a, l[0..@min(l.len, 160)]) });
    }
    _ = out.pop();
    return out.items;
}

const kinds = [_][]const u8{ "", "file", "module", "namespace", "package", "class", "method", "property", "field", "constructor", "enum", "interface", "function", "variable", "constant", "string", "number", "boolean", "array", "object", "key", "null", "member", "struct", "event", "operator", "type parameter" };

fn kind(v: Value) []const u8 {
    const n = num(get(v, "kind"));
    return if (n < kinds.len) kinds[n] else "";
}

fn byName(k: *Client, a: Allocator, name: []const u8) !Answer {
    const v = k.ask("workspace/symbol", .{ .query = name }, ms) catch |e| return refused(a, k, e);
    var out: std.ArrayList(u8) = .empty;
    if (v == .array) for (v.array.items) |x| {
        const n = get(x, "name") orelse continue;
        const p = try place(k, a, get(x, "location") orelse continue) orelse continue;
        if (n != .string or !@import("../shell/shell.zig").under(p.path, k.o.root)) continue;
        if (std.mem.count(u8, out.items, "\n") >= 40) {
            try out.appendSlice(a, "(more: use a longer name)\n");
            break;
        }
        try out.print(a, "{s}:{d}: {s} {s}\n", .{ k.rel(p.path), p.line + 1, kind(x), try plain(a, n.string[0..@min(n.string.len, 200)]) });
    };
    if (out.items.len == 0) return .{ .ok = false, .text = try std.fmt.allocPrint(a, "The language server knows nothing in the project called {s}.", .{name}) };
    _ = out.pop();
    return .{ .ok = true, .text = out.items };
}

fn inFile(k: *Client, a: Allocator, path: []const u8) !Answer {
    try shown(k, a, path);
    const v = k.ask("textDocument/documentSymbol", .{ .textDocument = .{ .uri = try wire.uri(a, path) } }, ms) catch |e| return refused(a, k, e);
    var out: std.ArrayList(u8) = .empty;
    if (v == .array) try tree(a, &out, v, 0);
    if (out.items.len == 0) return .{ .ok = false, .text = "The language server finds nothing declared in it." };
    _ = out.pop();
    return .{ .ok = true, .text = out.items };
}

fn tree(a: Allocator, out: *std.ArrayList(u8), v: Value, depth: usize) !void {
    if (v != .array or depth > 4) return;
    for (v.array.items) |x| {
        const n = get(x, "name") orelse continue;
        const r = get(x, "range") orelse get(get(x, "location") orelse continue, "range") orelse continue;
        if (n != .string or out.items.len > 8000) continue;
        const kd = kind(x);
        if (std.mem.eql(u8, kd, "variable") and depth > 0) continue;
        try out.appendNTimes(a, ' ', depth * 2);
        try out.print(a, "{d}-{d} {s} {s}\n", .{ num(get(get(r, "start") orelse continue, "line")) + 1, num(get(get(r, "end") orelse continue, "line")) + 1, kd, try plain(a, n.string[0..@min(n.string.len, 200)]) });
        if (get(x, "children")) |ch| try tree(a, out, ch, depth + 1);
    }
}

/// The new text of each file. Only of files in the project, and all of them or none.
fn renamed(k: *Client, a: Allocator, q: Ask, v: Value) !Answer {
    var out: std.ArrayList(Edit) = .empty;
    if (get(v, "changes")) |ch| if (ch == .object) {
        var it = ch.object.iterator();
        while (it.next()) |e| if (try fileOf(k, a, e.key_ptr.*, e.value_ptr.*)) |x| try out.append(a, x) else return outsideOf(a);
    };
    if (get(v, "documentChanges")) |ch| if (ch == .array) for (ch.array.items) |x| {
        const d = get(x, "textDocument") orelse return .{ .ok = false, .text = "It would create, move or delete files. Do it by hand." };
        const u = get(d, "uri") orelse continue;
        if (u != .string) continue;
        if (try fileOf(k, a, u.string, get(x, "edits") orelse continue)) |e| try out.append(a, e) else return outsideOf(a);
    };
    if (out.items.len == 0) return .{ .ok = false, .text = try std.fmt.allocPrint(a, "Nothing to rename: the language server finds no {s} there.", .{q.name}) };
    // the same word that is another thing, or that it did not see
    var left: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (try having(k, a, last(q.name))) |p| {
        const text = for (out.items) |e| {
            if (std.mem.eql(u8, e.path, p)) break e.after;
        } else "";
        if (text.len > 0 and others.at(text, last(q.name)) == null) continue;
        n += 1;
        if (n <= 6) try left.print(a, "{s}{s}", .{ if (n == 1) "" else ", ", k.rel(p) });
    }
    return .{ .ok = true, .text = if (n == 0) "" else try std.fmt.allocPrint(a, "{s} still stands in {s}{s}: something else of that name, or text.", .{ last(q.name), left.items, if (n > 6) " and others" else "" }), .edits = out.items };
}

fn outsideOf(a: Allocator) !Answer {
    _ = a;
    return .{ .ok = false, .text = "It is declared or used outside the project, so it stays as it is." };
}

fn fileOf(k: *Client, a: Allocator, u: []const u8, edits: Value) !?Edit {
    const path = try wire.path(a, u) orelse return null;
    if (!@import("../shell/shell.zig").under(path, k.o.root) or std.mem.indexOf(u8, path, "/../") != null) return null;
    const text = std.Io.Dir.cwd().readFileAlloc(k.io, path, a, .limited(4 << 20)) catch return null;
    const One = struct { from: usize, to: usize, new: []const u8 };
    var all: std.ArrayList(One) = .empty;
    if (edits != .array) return null;
    for (edits.array.items) |e| {
        const r = get(e, "range") orelse return null;
        const new = get(e, "newText") orelse return null;
        if (new != .string) return null;
        const from = spot(k, text, get(r, "start") orelse return null) orelse return null;
        const to = spot(k, text, get(r, "end") orelse return null) orelse return null;
        if (to < from) return null;
        try all.append(a, .{ .from = from, .to = to, .new = new.string });
    }
    std.mem.sort(One, all.items, {}, struct {
        fn first(_: void, x: One, y: One) bool {
            return x.from < y.from;
        }
    }.first);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (all.items) |e| {
        if (e.from < at) return null; // two in one place
        try out.appendSlice(a, text[at..e.from]);
        try out.appendSlice(a, e.new);
        at = e.to;
    }
    try out.appendSlice(a, text[at..]);
    return .{ .path = path, .before = text, .after = out.items };
}

fn spot(k: *const Client, text: []const u8, p: Value) ?usize {
    const l = lineOf(text, num(get(p, "line"))) orelse return null;
    return @intFromPtr(l.ptr) - @intFromPtr(text.ptr) + bytes(k, l, num(get(p, "character")));
}

fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var n = s.len;
    while (n > 0 and !std.unicode.utf8ValidateSlice(s[0..n]) and s.len - n < 4) n -= 1;
    return @import("../../app/terminal_chat/permissions/plainly.zig").of(a, std.mem.trimEnd(u8, s[0..n], " \r\n"));
}

test "lsp ask: names as servers write them" {
    for ([_][2][]const u8{ .{ "add(name:count:)", "add" }, .{ "Store::add(const T &)", "add" }, .{ "Vec<T>", "Vec" }, .{ "x", "x" }, .{ "a.b.c", "c" } }) |t| try std.testing.expectEqualStrings(t[1], base(t[0]));
}
