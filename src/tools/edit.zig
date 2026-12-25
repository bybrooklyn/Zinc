//! One text edit: `old` is replaced where it stands exactly once, or an error says why not.
//! An exact match goes first. The second try reads both sides without what a model gets
//! wrong (CRLF, spaces at a line's end, curly quotes, long dashes, odd spaces) and still
//! replaces only the matched bytes: every other byte of the file stays as it was. The third
//! looks for whole lines, their indentation aside, and gives the new ones the file's own.
const std = @import("std");
const line_diff = @import("line_diff.zig");
const Allocator = std.mem.Allocator;

pub const Edited = struct {
    text: []const u8,
    line: usize, // the first changed line, from 1
    gone: usize = 1, // how many lines of the file the change took the place of
    loose: bool = false, // matched on the second try
};

pub const Outcome = union(enum) {
    ok: Edited,
    /// Not found; the line that holds `old`'s first line but for its indentation, if one does.
    missing: ?usize,
    /// Found more than once: how often, and the first two lines.
    many: struct { n: usize, lines: [2]usize },
    empty, // `old` has no text
    /// edits.zig `between`: the end text is too short to say where a block ends, is not
    /// there after the start, or stands more than once after it (how often, first two lines).
    until_short,
    until_missing,
    until_many: struct { n: usize, lines: [2]usize },
    same, // `new` changes nothing
};

pub fn apply(a: Allocator, text: []const u8, old: []const u8, new: []const u8) !Outcome {
    if (std.mem.trim(u8, old, " \t\r\n").len == 0) return .empty;
    switch (find(text, old)) {
        .one => |at| return splice(a, text, at, at + old.len, new, false),
        .many => |m| return many(text, m.n, m.at, null),
        .none => {},
    }
    const t = try View.init(a, text);
    const o = try View.init(a, old);
    if (o.text.len == 0) return .empty;
    switch (find(t.text, o.text)) {
        .one => |at| return splice(a, text, t.from[at], t.to[at + o.text.len - 1], new, true),
        .many => |m| return many(text, m.n, m.at, t.from),
        .none => return try byLines(a, text, old, new) orelse .{ .missing = hint(text, old) },
    }
}

/// Lines that differ from the file's in their indentation alone, where they stand once and
/// the difference is one and the same (the first may differ on its own: it is often cut).
fn byLines(a: Allocator, text: []const u8, old_in: []const u8, new: []const u8) !?Outcome {
    const old = try split(a, std.mem.trim(u8, old_in, "\r\n"));
    const all = try split(a, text);
    var n: usize = 0;
    for (old) |l| n += std.mem.trim(u8, l, " \t").len;
    if (n < 8 or all.len < old.len) return null; // a lone brace stands everywhere
    var at: ?usize = null;
    outer: for (0..all.len - old.len + 1) |i| {
        for (old, all[i..][0..old.len]) |o, l| if (!std.mem.eql(u8, std.mem.trim(u8, o, " \t"), std.mem.trim(u8, l, " \t"))) continue :outer;
        if (at) |first| return .{ .many = .{ .n = 2, .lines = .{ first + 1, i + 1 } } };
        at = i;
    }
    const i = at orelse return null;
    const top = shift(old[0], all[i]) orelse return null;
    var rest: ?Shift = null;
    for (old[1..], all[i + 1 ..][0 .. old.len - 1]) |o, l| {
        if (std.mem.trim(u8, o, " \t").len == 0) continue;
        const x = shift(o, l) orelse return null;
        if (rest) |r| if (!r.same(x)) return null;
        rest = x;
    }
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, new, "\r\n"), '\n');
    var k: usize = 0;
    while (it.next()) |l_in| : (k += 1) {
        const l = std.mem.trimEnd(u8, l_in, "\r");
        if (k > 0) try out.append(a, '\n');
        if (std.mem.trim(u8, l, " \t").len > 0) try (if (k == 0) top else rest orelse top).put(a, &out, l) orelse return null;
    }
    var from: usize = 0;
    for (all[0..i]) |_| from = std.mem.indexOfScalarPos(u8, text, from, '\n').? + 1;
    var to = from;
    for (0..old.len) |j| {
        if (j > 0) to = std.mem.indexOfScalarPos(u8, text, to, '\n').? + 1;
    }
    to = std.mem.indexOfScalarPos(u8, text, to, '\n') orelse text.len;
    if (to > from and text[to - 1] == '\r') to -= 1;
    return try splice(a, text, from, to, if (new.len == 0) "" else out.items, true);
}

/// From an edit's indentation to the file's: so much more, so much less, or tabs for spaces.
const Shift = union(enum) {
    more: []const u8,
    less: []const u8,
    tabs: usize, // so many spaces are one

    fn same(x: Shift, y: Shift) bool {
        return switch (x) {
            .more => |s| y == .more and std.mem.eql(u8, s, y.more),
            .less => |s| y == .less and std.mem.eql(u8, s, y.less),
            .tabs => |n| y == .tabs and y.tabs == n or (y == .more and y.more.len == 0),
        };
    }

    /// Null: this line is not indented far enough for it.
    fn put(x: Shift, a: Allocator, out: *std.ArrayList(u8), l: []const u8) !?void {
        const t = std.mem.trimStart(u8, l, " \t");
        const in = l[0 .. l.len - t.len];
        switch (x) {
            .more => |s| try out.print(a, "{s}{s}", .{ s, l }),
            .less => |s| {
                if (!std.mem.startsWith(u8, in, s)) return null;
                try out.appendSlice(a, l[s.len..]);
            },
            .tabs => |n| {
                if (std.mem.indexOfScalar(u8, in, '\t') != null) return null;
                try out.appendNTimes(a, '\t', in.len / n);
                try out.appendNTimes(a, ' ', in.len % n);
                try out.appendSlice(a, t);
            },
        }
    }
};

fn shift(old: []const u8, file: []const u8) ?Shift {
    const o = old[0 .. std.mem.indexOfNone(u8, old, " \t") orelse old.len];
    const f = file[0 .. std.mem.indexOfNone(u8, file, " \t") orelse file.len];
    if (std.mem.endsWith(u8, f, o)) return .{ .more = f[0 .. f.len - o.len] };
    if (std.mem.endsWith(u8, o, f)) return .{ .less = o[0 .. o.len - f.len] };
    if (f.len > 0 and std.mem.indexOfNone(u8, f, "\t") == null and std.mem.indexOfScalar(u8, o, '\t') == null and o.len % f.len == 0) return .{ .tabs = o.len / f.len };
    return null;
}

test "an edit with other indentation goes in with the file's own, where it can only mean one place" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const py = "class A:\n    def f(self):\n        return 1\n\n    def g(self):\n        return 2\n";
    const C = struct { []const u8, []const u8, []const u8, ?[]const u8 };
    for ([_]C{
        // all of it further left
        .{ py, "def f(self):\n    return 1", "def f(self):\n    x = 1\n    return x", "class A:\n    def f(self):\n        x = 1\n        return x\n\n    def g(self):\n        return 2\n" },
        // only the first line cut
        .{ py, "def g(self):\n        return 2\n", "def g(self):\n        return 3\n", "class A:\n    def f(self):\n        return 1\n\n    def g(self):\n        return 3\n" },
        // further right
        .{ "a = 1\nif a:\n    go()\n", "    if a:\n        go()", "    if a > 1:\n        go()", "a = 1\nif a > 1:\n    go()\n" },
        // spaces for the file's tabs, and its line ends
        .{ "func f() {\r\n\tif x {\r\n\t\treturn\r\n\t}\r\n}\r\n", "    if x {\n        return\n    }", "    if y {\n        return\n    }", "func f() {\r\n\tif y {\r\n\t\treturn\r\n\t}\r\n}\r\n" },
        // each line off by its own amount: what is meant is not clear
        .{ py, "def f(self):\n  return 1\n\n def g(self):", "x", null },
    }) |c| switch (try apply(a, c[0], c[1], c[2])) {
        .ok => |e| try std.testing.expectEqualStrings(c[3] orelse return error.TestUnexpectedResult, e.text),
        else => try std.testing.expect(c[3] == null),
    };
    // twice in the file: it says where
    const two = try apply(a, "if a:\n    go_on()\nif b:\n        go_on()\n", "  go_on()\n", "stop()");
    try std.testing.expect(two == .many);
}

pub const Found = union(enum) { none, one: usize, many: struct { n: usize, at: [2]usize } };

/// Overlapping matches count: "aa" stands twice in "aaa".
pub fn find(text: []const u8, old: []const u8) Found {
    var n: usize = 0;
    var at: [2]usize = undefined;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, old)) |p| : (i = p + 1) {
        if (n < 2) at[n] = p;
        n += 1;
    }
    return if (n == 0) .none else if (n == 1) .{ .one = at[0] } else .{ .many = .{ .n = n, .at = at } };
}

fn many(text: []const u8, n: usize, at: [2]usize, from: ?[]const usize) Outcome {
    var lines: [2]usize = undefined;
    for (at, &lines) |p, *l| l.* = lineOf(text, if (from) |f| f[p] else p);
    return .{ .many = .{ .n = n, .lines = lines } };
}

pub fn splice(a: Allocator, text: []const u8, from: usize, to: usize, new_in: []const u8, loose: bool) !Outcome {
    const new = try endings(a, new_in, crlf(text));
    if (std.mem.eql(u8, text[from..to], new)) return .same;
    return .{ .ok = .{ .text = try std.mem.concat(a, u8, &.{ text[0..from], new, text[to..] }), .line = lineOf(text, from), .gone = std.mem.count(u8, std.mem.trimEnd(u8, text[from..to], "\n"), "\n") + 1, .loose = loose } };
}

pub fn lineOf(text: []const u8, at: usize) usize {
    return std.mem.count(u8, text[0..at], "\n") + 1;
}

/// The file's line ending, by its first line.
fn crlf(text: []const u8) bool {
    const n = std.mem.indexOfScalar(u8, text, '\n') orelse return false;
    return n > 0 and text[n - 1] == '\r';
}

/// All its lines end in CRLF.
pub fn dos(text: []const u8) bool {
    const n = std.mem.count(u8, text, "\n");
    return n > 0 and n == std.mem.count(u8, text, "\r\n");
}

pub fn endings(a: Allocator, s: []const u8, to_dos: bool) ![]const u8 {
    const lf = try std.mem.replaceOwned(u8, a, s, "\r\n", "\n");
    return if (to_dos) std.mem.replaceOwned(u8, a, lf, "\n", "\r\n") else lf;
}

/// The text as the second try reads it; byte i came from the original's [from[i], to[i]).
pub const View = struct {
    text: []const u8,
    from: []const usize,
    to: []const usize,

    pub fn init(a: Allocator, s: []const u8) !View {
        const text = try a.alloc(u8, s.len);
        const from = try a.alloc(usize, s.len);
        const to = try a.alloc(usize, s.len);
        var n: usize = 0;
        var keep: usize = 0; // the line's length without its trailing spaces
        var i: usize = 0;
        while (i < s.len) {
            const c, const len = plain(s[i..]);
            if (c == '\n') n = keep;
            text[n] = c;
            from[n] = i;
            to[n] = i + len;
            n += 1;
            i += len;
            if (c != ' ' and c != '\t' and c != '\r') keep = n;
        }
        return .{ .text = text[0..keep], .from = from[0..keep], .to = to[0..keep] };
    }
};

/// The next character as plain ASCII where a look-alike stands, and its length in bytes.
fn plain(s: []const u8) struct { u8, usize } {
    if (s[0] == 0xc2 and s.len > 1 and s[1] == 0xa0) return .{ ' ', 2 };
    if (s[0] == 0xe2 and s.len > 2) {
        const c: ?u8 = switch (s[1]) {
            0x80 => switch (s[2]) {
                0x82...0x8a, 0xaf => ' ',
                0x90...0x95 => '-',
                0x98...0x9b => '\'',
                0x9c...0x9f => '"',
                else => null,
            },
            0x81 => if (s[2] == 0x9f) ' ' else null,
            0x88 => if (s[2] == 0x92) '-' else null,
            else => null,
        };
        if (c) |x| return .{ x, 3 };
    }
    if (s[0] == 0xe3 and s.len > 2 and s[1] == 0x80 and s[2] == 0x80) return .{ ' ', 3 };
    return .{ s[0], 1 };
}

/// Where `old`'s first line with text stands, indentation aside.
fn hint(text: []const u8, old: []const u8) ?usize {
    var want: []const u8 = "";
    var ol = std.mem.splitScalar(u8, old, '\n');
    while (ol.next()) |l| {
        want = std.mem.trim(u8, l, " \t\r");
        if (want.len > 0) break;
    }
    if (want.len < 4) return null; // a lone brace stands everywhere
    var n: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| : (n += 1) if (std.mem.eql(u8, std.mem.trim(u8, l, " \t\r"), want)) return n;
    return null;
}

/// The change as unified hunks with `ctx` lines around each (line_diff.zig), one behind the other; ""
/// when nothing changed but the ends of lines.
pub fn diff(a: Allocator, before: []const u8, after: []const u8, ctx: usize) ![]const u8 {
    const d = try line_diff.between(a, try split(a, before), try split(a, after), ctx);
    return std.mem.concat(a, u8, d.hunks);
}

/// The hunks of a piece of a file: `by` lines further down, or (null) nobody knows where.
pub fn moved(a: Allocator, hunks: []const u8, by: ?usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, hunks, '\n');
    while (it.next()) |l| {
        const last = it.peek() == null;
        const at = if (std.mem.startsWith(u8, l, "@@ -")) std.mem.indexOfPos(u8, l, 4, " @@") else null;
        var n: [4]usize = @splat(0);
        if (at) |e| if (by) |k| {
            var ns = std.mem.tokenizeAny(u8, l[4..e], ", +");
            for (&n) |*x| x.* = std.fmt.parseInt(usize, ns.next() orelse "", 10) catch 0;
            n[0] += k;
            n[2] += k;
        };
        if (at) |e| try out.print(a, "@@ -{d},{d} +{d},{d}{s}", .{ n[0], n[1], n[2], n[3], l[e..] }) else try out.appendSlice(a, l);
        if (!last) try out.append(a, '\n');
    }
    return out.items;
}

pub fn split(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| try out.append(a, std.mem.trimEnd(u8, l, "\r"));
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop(); // the last newline ends a line
    return out.items;
}

const testing = std.testing;

fn expectEdit(text: []const u8, old: []const u8, new: []const u8, want: []const u8, loose: bool) !void {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const o = try apply(ar.allocator(), text, old, new);
    try testing.expect(o == .ok);
    try testing.expectEqualStrings(want, o.ok.text);
    try testing.expectEqual(loose, o.ok.loose);
}

test "edit: an exact match, once; the rest of the file keeps its bytes" {
    try expectEdit("a\nb\nc\n", "b", "x\ny", "a\nx\ny\nc\n", false);
    try expectEdit("a\nb\nc\n", "b\n", "", "a\nc\n", false);
    try expectEdit("\xef\xbb\xbfa = 1", "a = 1", "a = 2", "\xef\xbb\xbfa = 2", false);
}

test "edit: CRLF, trailing spaces, curly quotes and odd spaces match on the second try" {
    try expectEdit("a\r\nb\r\nc\r\n", "a\nb", "a\nx\nb", "a\r\nx\r\nb\r\nc\r\n", true);
    // the mixed ending and the spaces on other lines stay
    try expectEdit("p  \nif x:   \n    y\nq\r\n", "if x:\n    y", "if z:\n    y", "p  \nif z:\n    y\nq\r\n", true);
    try expectEdit("say(\u{201c}hi\u{201d})\u{00a0}\u{2014} ok \u{201c}", "say(\"hi\") - ok", "say('yo')", "say('yo') \u{201c}", true);
}

test "edit: not found, found twice, empty and unchanged each say so" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqual(Outcome{ .missing = 2 }, try apply(a, "x\n        return 1\n", "    return 1\nz", "q"));
    try testing.expectEqual(Outcome{ .missing = null }, try apply(a, "x\n}\n", "}\ny", "q"));
    const m = try apply(a, "aaa\nb\naa\n", "aa", "q");
    try testing.expectEqual(@as(usize, 3), m.many.n);
    try testing.expectEqual([2]usize{ 1, 1 }, m.many.lines);
    const l = try apply(a, "f(1) \r\ng\r\nf(1)\r\ng\r\n", "f(1)\ng", "q"); // twice on the second try only
    try testing.expectEqual([2]usize{ 1, 3 }, l.many.lines);
    try testing.expectEqual(Outcome.empty, try apply(a, "x", " \n", "q"));
    try testing.expectEqual(Outcome.same, try apply(a, "x\ny", "y", "y"));
}

test "edit: diff has hunks with their context" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("@@ -2,3 +2,4 @@\n b\n-c\n+x\n+y\n d\n", try diff(a, "a\nb\nc\nd\ne\n", "a\nb\nx\ny\nd\ne\n", 1));
    try testing.expectEqualStrings("@@ -1,0 +1,1 @@\n+a\n", try diff(a, "", "a\n", 3));
    try testing.expectEqualStrings("", try diff(a, "a\r\n", "a\n", 3));
    // two that are far from each other are two, and each says where it stands
    const two = try diff(a, "a\nb\nc\nd\ne\nf\n", "A\nx\nb\nc\nd\ne\nF\n", 1);
    try testing.expectEqualStrings("@@ -1,2 +1,3 @@\n-a\n+A\n+x\n b\n@@ -5,2 +6,2 @@\n e\n-f\n+F\n", two);
    try testing.expectEqualStrings("@@ -41,2 +41,3 @@\n-a\n+A\n+x\n b\n@@ -45,2 +46,2 @@\n e\n-f\n+F\n", try moved(a, two, 40));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, try moved(a, two, null), "@@ -0,0 +0,0 @@\n"));
}

test "edit: random files, one spot changed: only that spot differs" {
    var prng: std.Random.DefaultPrng = .init(0x21c);
    const r = prng.random();
    const bits = [_][]const u8{ "a", "b", " ", "\t", "\n", "\r\n", "\u{2019}", "\u{00a0}", "\u{2013}", "\xe2", "\xc2", "}" };
    for (0..4000) |_| {
        var ar: std.heap.ArenaAllocator = .init(testing.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 40)) |_| try text.appendSlice(a, bits[r.uintLessThan(usize, bits.len)]);
        var old: std.ArrayList(u8) = .empty;
        for (0..1 + r.uintLessThan(usize, 4)) |_| try old.appendSlice(a, bits[r.uintLessThan(usize, bits.len)]);
        switch (try apply(a, text.items, old.items, "NEW")) {
            .ok => |e| {
                const at = std.mem.indexOf(u8, e.text, "NEW").?;
                try testing.expectEqualStrings(text.items[0..at], e.text[0..at]);
                const rest = e.text[at + 3 ..];
                try testing.expect(std.mem.endsWith(u8, text.items, rest));
                try testing.expect(at + rest.len < text.items.len);
            },
            else => {},
        }
    }
}
