//! The outline of a source file: what it declares, each with its lines (docs/29). No parser: it
//! goes line by line. A line declares something by its first words, its end is where the
//! indentation comes back; comments and strings over several lines are stepped over. What stands
//! in a function is left out, what stands in a type is one level further in. `decls` is the same
//! for every language (outline_langs.zig), `write` is what the model reads in place of a long file.
const std = @import("std");
const langs = @import("outline_langs.zig");
const Lang = langs.Lang;
const Allocator = std.mem.Allocator;

pub const Kind = enum { import, value, type, func, trial, heading }; // trial: a test

pub const Decl = struct {
    name: []const u8,
    kind: Kind,
    level: usize, // 0, or how many types it stands in
    from: usize, // its lines, from 1
    to: usize,
    text: []const u8, // its first line as it stands in the file
    note: []const u8 = "", // the first line of the comment over it
};

pub const Found = struct {
    all: []Decl,
    head: usize = 0, // the file's own comment ends here
    lines: usize,
    flat: usize = 0, // so many have a body that is not further in: their last lines are not known
};

/// Null: a language that is not known here.
pub fn decls(a: Allocator, path: []const u8, text: []const u8) !?Found {
    const l = langs.of(path) orelse return null;
    return if (l.shape == .headings) try headings(a, text) else try lines(a, l, text);
}

const Open = struct { i: usize, indent: usize, holds: bool };

fn lines(a: Allocator, l: *const Lang, text: []const u8) !Found {
    var all: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |x| try all.append(a, std.mem.trimEnd(u8, x, " \t\r"));
    if (all.items.len > 1 and all.items[all.items.len - 1].len == 0) all.items.len -= 1;
    const ls = all.items;
    var out: std.ArrayList(Decl) = .empty;
    var open: std.ArrayList(Open) = .empty; // those the line stands in
    var inside: ?langs.Block = null; // the comment or string it begins in
    var note: ?usize = null; // where the comment right above begins
    var head: usize = 0;
    var flat: usize = 0;
    var code = false; // there was some
    for (ls, 0..) |raw, n| {
        const t = std.mem.trimStart(u8, raw, " \t");
        if (inside) |b| {
            if (langs.ends(b, raw, 0)) |i| inside = langs.goesOn(l, raw[i..]);
            if (b.comment) {
                if (!code) head = n + 1;
            } else for (open.items) |o| {
                out.items[o.i].to = n + 1;
            }
            continue;
        }
        if (t.len == 0) {
            note = null;
            continue;
        }
        inside = langs.goesOn(l, t);
        if (langs.isComment(l, t) or (!code and langs.isText(l, t))) {
            if (inside) |*b| b.comment = true;
            if (note == null) note = n;
            if (!code) head = n + 1;
            continue;
        }
        const aside = langs.aside(l, t);
        if (aside == .free or (n > 0 and l.shape == .c and std.mem.endsWith(u8, ls[n - 1], "\\"))) { // it neither ends nor holds anything
            if (open.items.len == 0) if (langs.macro(l, t)) |m| {
                code = true;
                try out.append(a, .{ .name = m.name, .kind = m.kind, .level = 0, .from = n + 1, .to = n + 1, .text = t });
            };
            continue;
        }
        code = true;
        const in = indentOf(raw);
        const follows = langs.follows(l, t);
        while (open.items.len > 0) {
            const o = open.items[open.items.len - 1];
            const d = &out.items[o.i];
            if (in > o.indent) break;
            if (in == o.indent and follows) {
                d.to = n + 1;
                if (d.name.len == 0) d.name = langs.nameAfter(t); // } name;
                if (langs.closes(t)) _ = open.pop();
                break;
            }
            if (d.to == d.from and std.mem.endsWith(u8, d.text, "{")) {
                // a namespace of which that is so says nothing by its lines
                if (o.holds) d.text = "" else flat += 1;
            }
            _ = open.pop();
        }
        for (open.items) |o| out.items[o.i].to = n + 1;
        if (aside == .mark) continue;
        const over = note;
        note = null;
        if (follows or (open.items.len > 0 and !open.items[open.items.len - 1].holds)) continue;
        const m = langs.declares(l, ls, n, open.items.len > 0) orelse continue;
        var said: []const u8 = "";
        if (over) |x| for (ls[x..n]) |c| {
            said = langs.words(c);
            if (said.len > 0) break;
        };
        try out.append(a, .{ .name = m.name, .kind = m.kind, .level = open.items.len, .from = m.from + 1, .to = n + 1, .text = std.mem.trimStart(u8, ls[m.from], " \t"), .note = said });
        try open.append(a, .{ .i = out.items.len - 1, .indent = in, .holds = m.holds });
    }
    var kept: usize = 0;
    for (out.items) |d| if (d.text.len > 0) {
        out.items[kept] = d;
        kept += 1;
    };
    out.items.len = kept;
    return .{ .all = out.items, .head = head, .lines = ls.len, .flat = flat };
}

fn indentOf(l: []const u8) usize {
    var n: usize = 0;
    for (l) |c| n += if (c == ' ') 1 else if (c == '\t') 4 else break;
    return n;
}

fn headings(a: Allocator, text: []const u8) !Found {
    var out: std.ArrayList(Decl) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var n: usize = 0;
    var fence: []const u8 = "";
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        const t = std.mem.trimStart(u8, l, " ");
        if (fence.len > 0) {
            if (std.mem.startsWith(u8, t, fence)) fence = "";
            continue;
        }
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
            fence = t[0..3];
            continue;
        }
        const k = std.mem.indexOfNone(u8, l, "#") orelse continue;
        if (k == 0 or k > 6 or l[k] != ' ') continue;
        for (out.items) |*d| if (d.to == 0 and d.level + 1 >= k) {
            d.to = n - 1;
        };
        try out.append(a, .{ .name = std.mem.trim(u8, l[k..], " #"), .kind = .heading, .level = k - 1, .from = n, .to = 0, .text = l });
    }
    for (out.items) |*d| if (d.to == 0) {
        d.to = n;
    };
    return .{ .all = out.items, .lines = n };
}

const few = 6; // declarations: with fewer an outline says too little
const wide = 130; // bytes of one of them

/// What the model gets in place of a long file; null: its text is the better answer.
pub fn write(a: Allocator, path: []const u8, text: []const u8) !?[]const u8 {
    const f = try decls(a, path, text) orelse return null;
    if (f.all.len < few or f.flat * 20 > f.all.len) return null; // (code a program wrote may have no indentation)
    for (f.all) |d| if (d.kind != .type and d.kind != .heading and (d.to - d.from) * 10 > f.lines * 6 and text.len <= 48 << 10) return null; // one function is nearly all of it
    const room = std.math.clamp(text.len / 7, 6 << 10, 12 << 10);
    var ex: ?Decl = null; // a part to name in the first line
    for (f.all) |d| if (d.to - d.from > 20 and d.to - d.from < 400 and (ex == null or d.kind == .func and ex.?.kind != .func)) {
        ex = d;
    };
    const from, const to = if (ex) |d| .{ d.from, d.to } else .{ 1, @min(200, f.lines) };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}, {d} lines: too long to show at once, so this is its outline: {s}, each with its lines. No other text of it is shown.\n", .{ path, f.lines, if (f.all[0].kind == .heading) "the headings" else "what it declares" });
    try out.print(a, "For a part of it: read_file {s}:{d}-{d}, or several parts at once in paths. To get all of it, ask for {s} again{s}.\n", .{ path, from, to, path, if (text.len > 48 << 10) " (it comes in parts)" else "" });
    if (f.head > 0 and f.all[0].from > f.head) {
        var it = std.mem.splitScalar(u8, text, '\n');
        for (0..@min(f.head, 8)) |_| {
            const l = std.mem.trimEnd(u8, it.next() orelse break, " \t\r");
            try out.print(a, "{s}\n", .{cut(l, wide)});
        }
        if (f.head > 8) try out.print(a, "[... its comment goes on to line {d}]\n", .{f.head});
    }
    const start = out.items.len;
    for ([_]Detail{ .{}, .{ .notes = false }, .{ .notes = false, .deep = 0 }, .{ .notes = false, .deep = 0, .room = room } }) |d| {
        out.items.len = start;
        try list(a, &out, f.all, d);
        if (out.items.len - start <= room) break;
    }
    return if (out.items.len * 3 < text.len) out.items else null;
}

const Detail = struct { notes: bool = true, deep: usize = 5, room: usize = std.math.maxInt(usize) };

fn list(a: Allocator, out: *std.ArrayList(u8), all: []const Decl, how: Detail) !void {
    const start = out.items.len;
    var deepest: usize = 0;
    var top: usize = 9; // a document can begin with ##
    for (all) |d| {
        deepest = @max(deepest, d.level);
        top = @min(top, d.level);
    }
    const deep = top + how.deep;
    var i: usize = 0;
    while (i < all.len) {
        const d = all[i];
        if (d.level > deep) {
            i += 1;
            continue;
        }
        if (out.items.len - start > how.room) {
            var left: usize = 0;
            for (all[i..]) |x| left += @intFromBool(x.level <= deep);
            try out.print(a, "[{d} more from line {d} on: read_file from there]\n", .{ left, d.from });
            return;
        }
        // a run of what is small and alike is one line
        var j = i;
        while (j < all.len and all[j].kind == d.kind and all[j].level == d.level and (d.kind == .import or d.kind == .trial or (d.kind == .value and all[j].to - all[j].from < 3))) j += 1;
        try out.appendNTimes(a, ' ', 2 * (d.level - top));
        if (j - i > 2 or (j > i and d.kind == .import)) {
            const last = all[j - 1].to;
            try out.print(a, "{d}-{d} ", .{ d.from, last });
            if (d.kind == .import) try out.appendSlice(a, "imports") else {
                try out.print(a, "{d} {s}: ", .{ j - i, if (d.kind == .trial) "tests" else "values" });
                var used: usize = 0;
                for (all[i..j], 0..) |x, k| {
                    if (used > 160) {
                        try out.appendSlice(a, ", ...");
                        break;
                    }
                    const s = cut(x.name, 60);
                    try out.print(a, "{s}{s}", .{ if (k == 0) "" else ", ", s });
                    used += s.len + 2;
                }
            }
            try out.append(a, '\n');
            i = j;
            continue;
        }
        if (d.to > d.from) try out.print(a, "{d}-{d} ", .{ d.from, d.to }) else try out.print(a, "{d} ", .{d.from});
        const t = std.mem.trimEnd(u8, d.text, " {");
        const most: usize = if (d.kind == .value) 70 else wide;
        try out.appendSlice(a, cut(t, most));
        if (t.len > most) try out.appendSlice(a, "...");
        if (how.notes and d.note.len > 0) try out.print(a, "  // {s}{s}", .{ cut(d.note, 80), if (d.note.len > 80) "..." else "" });
        if (d.level == deep and deepest > deep) {
            var in: usize = 0;
            for (all[i + 1 ..]) |x| {
                if (x.level <= d.level) break;
                in += 1;
            }
            if (in > 0) try out.print(a, "  [{d} more in it]", .{in});
        }
        try out.append(a, '\n');
        i += 1;
    }
}

fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var k = n;
    while (k > 0 and s[k] & 0xc0 == 0x80) k -= 1;
    return s[0..k];
}

/// The files this chat got an outline of: asked for again, unchanged, such a one comes whole.
pub const Given = struct {
    least: usize, // bytes of a file that gets one
    all: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn first(g: *Given, gpa: Allocator, a: Allocator, path: []const u8, shown: []const u8, text: []const u8) !?[]const u8 {
        if (text.len < g.least) return null;
        const k = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, path), text);
        if (g.all.contains(k)) return null;
        const s = try write(a, shown, text) orelse return null;
        try g.all.put(gpa, k, {});
        return s;
    }

    pub fn deinit(g: *Given, gpa: Allocator) void {
        g.all.deinit(gpa);
    }
};

test {
    _ = @import("outline_test.zig");
}
