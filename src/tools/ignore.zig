//! What a .gitignore leaves out (gitignore(5)), for listing.zig: the last rule that fits a path
//! decides. A folder left out is not looked into, so a rule never brings back what is in one.
const std = @import("std");

const Rule = struct {
    pat: []const u8,
    from: usize, // the path of the folder the rule stands in is this long
    no: bool, // "!": not left out after all
    dir: bool, // "x/": folders only
    path: bool, // it has a "/": it fits from its folder on; else any name below
    plain: enum { name, end, any }, // no pattern; "*.o"; the rest
};

pub const Rules = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Rule) = .empty,

    /// `text` stays with the caller. `from`: the length of its folder's path, with the "/".
    pub fn add(r: *Rules, text: []const u8, from: usize) !void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l0| {
            var l = std.mem.trimEnd(u8, l0, "\r");
            while (std.mem.endsWith(u8, l, " ") and !std.mem.endsWith(u8, l, "\\ ")) l = l[0 .. l.len - 1];
            if (l.len == 0 or l[0] == '#') continue;
            var x: Rule = .{ .pat = l, .from = from, .no = l[0] == '!', .dir = false, .path = false, .plain = .any };
            if (x.no) x.pat = x.pat[1..];
            if (std.mem.endsWith(u8, x.pat, "/")) {
                x.dir = true;
                x.pat = x.pat[0 .. x.pat.len - 1];
            }
            x.path = std.mem.indexOfScalar(u8, x.pat, '/') != null;
            if (std.mem.startsWith(u8, x.pat, "/")) x.pat = x.pat[1..];
            if (x.pat.len == 0) continue;
            const special = "*?[\\";
            if (std.mem.indexOfAny(u8, x.pat, special) == null) x.plain = .name;
            if (x.pat[0] == '*' and !x.path and std.mem.indexOfAny(u8, x.pat[1..], special) == null) {
                x.plain = .end;
                x.pat = x.pat[1..];
            }
            try r.list.append(r.a, x);
        }
    }

    /// `path` from the top of the repository, its last part `name`.
    pub fn out(r: *const Rules, path: []const u8, name: []const u8, dir: bool) bool {
        var i = r.list.items.len;
        while (i > 0) {
            i -= 1;
            const x = r.list.items[i];
            if (x.dir and !dir) continue;
            const s = if (x.path) path[@min(x.from, path.len)..] else name;
            const fits = switch (x.plain) {
                .name => std.mem.eql(u8, x.pat, s),
                .end => std.mem.endsWith(u8, s, x.pat),
                .any => match(x.pat, s),
            };
            if (fits) return !x.no;
        }
        return false;
    }
};

/// Shell patterns where only "**" crosses a "/". It goes back to the last star alone, so no
/// repository can bring a rule that takes forever.
pub fn match(p: []const u8, s: []const u8) bool {
    const At = struct { p: usize, s: usize };
    var star: ?At = null;
    var deep: ?At = null; // the last "**/"
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        if (i < p.len) {
            const starts = i == 0 or p[i - 1] == '/';
            if (starts and std.mem.eql(u8, p[i..], "**")) return j < s.len;
            if (starts and std.mem.startsWith(u8, p[i..], "**/")) {
                i += 3;
                deep = .{ .p = i, .s = j };
                star = null;
                continue;
            }
            if (p[i] == '*') {
                while (i < p.len and p[i] == '*') i += 1;
                star = .{ .p = i, .s = j };
                continue;
            }
            if (one(p[i..], if (j < s.len) s[j] else '/', j < s.len)) |n| {
                i += n;
                j += 1;
                continue;
            }
        } else if (j == s.len) return true;
        if (star) |*x| if (x.s < s.len and s[x.s] != '/') {
            x.s += 1;
            i = x.p;
            j = x.s;
            continue;
        };
        if (deep) |*x| {
            x.s = (std.mem.indexOfScalarPos(u8, s, x.s, '/') orelse return false) + 1;
            i = x.p;
            j = x.s;
            star = null;
        } else return false;
    }
}

/// How much of `p` stands for the one letter `c`; null: it is not this one.
fn one(p: []const u8, c: u8, there: bool) ?usize {
    if (!there) return null;
    if (p[0] == '?') return if (c != '/') 1 else null;
    if (p[0] == '[') return if (c != '/') class(p, c) else null;
    const n: usize = if (p[0] == '\\' and p.len > 1) 2 else 1;
    return if (p[n - 1] == c) n else null;
}

/// The length of the "[...]" at the start of `p` when `c` is in it.
fn class(p: []const u8, c: u8) ?usize {
    var i: usize = 1;
    const not = i < p.len and (p[i] == '!' or p[i] == '^');
    if (not) i += 1;
    var hit = false;
    const first = i;
    while (i < p.len and (p[i] != ']' or i == first)) {
        // ("[[:]" names no class: there it is a set as any other, as in git)
        const e = if (std.mem.startsWith(u8, p[i..], "[:")) std.mem.indexOfScalarPos(u8, p, i + 2, ']') orelse 0 else 0;
        if (e > i + 2 and p[e - 1] == ':') {
            const is = std.meta.stringToEnum(enum { alpha, digit, alnum, upper, lower, space, xdigit, punct }, p[i + 2 .. e - 1]) orelse return null;
            hit = hit or switch (is) {
                .alpha => std.ascii.isAlphabetic(c),
                .digit => std.ascii.isDigit(c),
                .alnum => std.ascii.isAlphanumeric(c),
                .upper => std.ascii.isUpper(c),
                .lower => std.ascii.isLower(c),
                .space => std.ascii.isWhitespace(c),
                .xdigit => std.ascii.isHex(c),
                .punct => std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ',
            };
            i = e + 1;
            continue;
        }
        if (p[i] == '\\' and i + 1 < p.len) i += 1;
        const lo = p[i];
        var hi = lo;
        i += 1;
        if (i + 1 < p.len and p[i] == '-' and p[i + 1] != ']') {
            i += 1;
            if (p[i] == '\\' and i + 1 < p.len) i += 1;
            hi = p[i];
            i += 1;
        }
        hit = hit or (c >= lo and c <= hi);
    }
    if (i >= p.len) return null; // it does not close: no pattern
    return if (hit != not) i + 1 else null;
}

test "ignore: rules as git reads them, the last one that fits decides" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var r: Rules = .{ .a = ar.allocator() };
    try r.add("# no\n\n*.log\n!keep.log\nnode_modules/\n/top\nsub/x\na/**/z\n**/deep/q\nlogs/**\nx[0-9]?.t\n\\#hash\nend\\ \n[!a-c]zz\n", 0);
    try r.add("/own\n*.tmp\n", 4); // in "lib/"
    const T = struct { []const u8, bool };
    for ([_]T{
        .{ "a.log", true },         .{ "d/a.log", true },         .{ "d/keep.log", false }, .{ "node_modules/", true },
        .{ "node_modules", false }, .{ "d/node_modules/", true }, .{ "top", true },         .{ "d/top", false },
        .{ "sub/x", true },         .{ "d/sub/x", false },        .{ "a/z", true },         .{ "a/b/c/z", true },
        .{ "deep/q", true },        .{ "m/n/deep/q", true },      .{ "logs/a/b", true },    .{ "logs/", false },
        .{ "x1y.t", true },         .{ "xay.t", false },          .{ "#hash", true },       .{ "end ", true },
        .{ "dzz", true },           .{ "bzz", false },            .{ "lib/own", true },     .{ "own", false },
        .{ "lib/d/own", false },    .{ "lib/d/e.tmp", true },
    }) |t| {
        const dir = std.mem.endsWith(u8, t[0], "/");
        const p = std.mem.trimEnd(u8, t[0], "/");
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], r.out(p, std.fs.path.basenamePosix(p), dir));
    }
}

test "ignore: a class in brackets, and one that is none" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "[[:digit:]]k", "5k", true }, .{ "[[:digit:]x]k", "xk", true }, .{ "[[:digit:]]k", "ak", false },
        .{ "[[:]k", ":k", true },        .{ "[[:]k", "[k", true },         .{ "[[:]k", "ak", false },
        .{ "[[:]", "a", false },         .{ "[[:", "a", false },           .{ "[[:x]k", "xk", true },
    }) |t| {
        errdefer std.debug.print("{s} {s}\n", .{ t[0], t[1] });
        try std.testing.expectEqual(t[2], match(t[0], t[1]));
    }
}
