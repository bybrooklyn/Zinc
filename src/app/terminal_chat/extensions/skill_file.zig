//! A skill's SKILL.md (docs/29), read as Claude Code reads it: the header between its `---`
//! lines, and the arguments of `/name arguments` put into its text.
const std = @import("std");
const text_mod = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

pub const Skill = struct {
    name: []const u8 = "", // empty: the folder's
    about: []const u8 = "", // what it is for, in one line
    hint: []const u8 = "", // its arguments, as it names them
    model: bool = true, // the model may load it
    user: bool = true, // the user may run it as /name
    broken: bool = false, // the header has no end: what it said is not known
    tools: []const u8 = "", // an agent's: the only ones it may use
    without: []const u8 = "", // and those it may not
    body: []const u8 = "",
};

/// The header's name, description, argument-hint, disable-model-invocation, user-invocable, tools and
/// disallowedTools; other keys are passed over. No description: the text's first line.
pub fn parse(a: Allocator, raw: []const u8) !Skill {
    var s = try text_mod.utf8Clean(a, raw);
    if (std.mem.startsWith(u8, s, "\u{feff}")) s = s[3..];
    var k: Skill = .{ .body = s };
    var at = lineEnd(s, 0);
    if (std.mem.eql(u8, bare(s[0..at]), "---")) {
        const from = at;
        k.broken = true;
        while (at < s.len) {
            const l = bare(s[at..lineEnd(s, at)]);
            at = lineEnd(s, at);
            if (std.mem.eql(u8, l, "---") or std.mem.eql(u8, l, "...")) {
                k.broken = false;
                break;
            }
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            var v: std.ArrayList(u8) = .empty;
            try v.appendSlice(a, std.mem.trim(u8, l[colon + 1 ..], " \t"));
            if (v.items.len > 0 and (v.items[0] == '|' or v.items[0] == '>')) v.items.len = 0;
            // the indented lines under it belong to it: a block, a long line, a map
            while (at < s.len) {
                const m = bare(s[at..lineEnd(s, at)]);
                if (m.len > 0 and m[0] != ' ' and m[0] != '\t') break;
                at = lineEnd(s, at);
                try v.append(a, ' ');
                try v.appendSlice(a, std.mem.trim(u8, m, " \t"));
            }
            const key = l[0..colon];
            if (eql(key, "name")) {
                k.name = try oneLine(a, beforeComment(try unquoted(a, v.items)));
            } else if (eql(key, "description")) {
                k.about = try oneLine(a, try unquoted(a, v.items));
            } else if (eql(key, "tools")) {
                k.tools = try oneLine(a, v.items);
            } else if (eql(key, "disallowedTools")) {
                k.without = try oneLine(a, v.items);
            } else if (eql(key, "argument-hint")) {
                k.hint = try oneLine(a, beforeComment(try unquoted(a, v.items)));
            } else if (eql(key, "disable-model-invocation")) {
                k.model = !yes(v.items, false);
            } else if (eql(key, "user-invocable")) k.user = yes(v.items, true);
        }
        k.body = if (k.broken) s[from..] else s[at..];
        // it may have said that only the user runs it
        if (k.broken) k = .{ .body = k.body, .broken = true, .model = false };
    }
    k.body = std.mem.trim(u8, k.body, " \t\r\n");
    if (k.about.len == 0) k.about = try oneLine(a, std.mem.trimStart(u8, bare(k.body[0..lineEnd(k.body, 0)]), "# "));
    return k;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// Where the line at `at` ends, its line feed included.
fn lineEnd(s: []const u8, at: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, s, at, '\n')) |n| n + 1 else s.len;
}

fn bare(l: []const u8) []const u8 {
    return std.mem.trimEnd(u8, l, " \t\r\n");
}

fn beforeComment(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOf(u8, s, " #") orelse s.len];
}

fn yes(v: []const u8, default: bool) bool {
    const w = std.mem.trim(u8, std.mem.sliceTo(v, ' '), "\"'");
    if (std.ascii.eqlIgnoreCase(w, "true") or std.ascii.eqlIgnoreCase(w, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(w, "false") or std.ascii.eqlIgnoreCase(w, "no")) return false;
    return default;
}

fn unquoted(a: Allocator, v: []const u8) ![]const u8 {
    if (v.len == 0 or (v[0] != '"' and v[0] != '\'')) return v;
    var i: usize = 1;
    while (i < v.len) : (i += 1) {
        if (v[0] == '"' and v[i] == '\\') i += 1 else if (v[i] == v[0]) {
            if (v[0] == '\'' and i + 1 < v.len and v[i + 1] == '\'') i += 1 else break;
        }
    }
    if (i >= v.len) return v[1..]; // never closed
    if (v[0] == '\'') return std.mem.replaceOwned(u8, a, v[1..i], "''", "'");
    // double quotes escape as JSON does, near enough
    return std.json.parseFromSliceLeaky([]const u8, a, v[0 .. i + 1], .{}) catch v[1..i];
}

/// Spaces, line ends and control bytes as single spaces.
fn oneLine(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try std.fmt.allocPrint(a, "{f}", .{text_mod.safe(raw)})) |b| {
        const c = if (b <= ' ' or b == 0x7f) ' ' else b;
        if (c == ' ' and (out.items.len == 0 or out.items[out.items.len - 1] == ' ')) continue;
        try out.append(a, c);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

/// The text with `args` in it: $ARGUMENTS is all of them as typed, $ARGUMENTS[N] and $N one
/// of them from 0, split as a shell does. A backslash before one keeps it as text. When none
/// took them they follow at the end. ${CLAUDE_SKILL_DIR} is the skill's folder.
pub fn fill(a: Allocator, body: []const u8, args: []const u8, dir: []const u8) ![]const u8 {
    return fillIn(a, body, args, dir, true);
}

/// `end`: whether they follow at the end, or stand in the message anyway.
pub fn fillIn(a: Allocator, body: []const u8, args: []const u8, dir: []const u8, end: bool) ![]const u8 {
    const list = try split(a, args);
    var out: std.ArrayList(u8) = .empty;
    var used = false;
    var i: usize = 0;
    while (i < body.len) {
        const p = holder(body[i..]) orelse {
            try out.append(a, body[i]);
            i += 1;
            continue;
        };
        const raw = body[i..][0..p.len];
        if (i > 0 and body[i - 1] == '\\' and !(i > 1 and body[i - 2] == '\\')) {
            out.items.len -= 1;
            try out.appendSlice(a, raw);
        } else switch (p.what) {
            .dir => try out.appendSlice(a, dir),
            .all => {
                used = true;
                try out.appendSlice(a, args);
            },
            .one => |n| {
                used = used or n < list.len;
                try out.appendSlice(a, if (n < list.len) list[n] else raw);
            },
        }
        i += p.len;
    }
    if (end and args.len > 0 and !used) try out.print(a, "\n\nARGUMENTS: {s}", .{args});
    return out.items;
}

const Holder = struct { len: usize, what: union(enum) { all, one: usize, dir } };

fn holder(s: []const u8) ?Holder {
    const all = "$ARGUMENTS";
    const dir = "${CLAUDE_SKILL_DIR}";
    if (s[0] != '$') return null;
    if (std.mem.startsWith(u8, s, dir)) return .{ .len = dir.len, .what = .dir };
    if (std.mem.startsWith(u8, s, all)) {
        if (s.len > all.len and s[all.len] == '[') if (number(s[all.len + 1 ..])) |n| {
            const end = all.len + 1 + n.len;
            if (end < s.len and s[end] == ']') return .{ .len = end + 1, .what = .{ .one = n.value } };
        };
        return .{ .len = all.len, .what = .all };
    }
    const n = number(s[1..]) orelse return null;
    return .{ .len = 1 + n.len, .what = .{ .one = n.value } };
}

fn number(s: []const u8) ?struct { len: usize, value: usize } {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return .{ .len = n, .value = std.fmt.parseInt(usize, s[0..n], 10) catch return null };
}

/// As a shell splits words: quotes hold one together, a backslash takes the next as it is.
fn split(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (quote == 0 and std.ascii.isWhitespace(b)) {
            if (in) try out.append(a, try word.toOwnedSlice(a));
            in = false;
            continue;
        }
        in = true;
        if (b == '\\' and quote != '\'' and i + 1 < s.len) {
            i += 1;
            try word.append(a, s[i]);
        } else if (quote == 0 and (b == '"' or b == '\'')) {
            quote = b;
        } else if (quote != 0 and b == quote) {
            quote = 0;
        } else try word.append(a, b);
    }
    if (in) try out.append(a, try word.toOwnedSlice(a));
    return out.items;
}

const testing = std.testing;

fn parsed(ar: *std.heap.ArenaAllocator, raw: []const u8) !Skill {
    return parse(ar.allocator(), raw);
}

test "skill file: the header, with CRLF, a BOM, quotes, blocks and keys of others" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const k = try parsed(&ar, "\u{feff}---\r\nname: review\r\ndescription: Reviews code: bugs first. Use it for #12 too\r\nallowed-tools: Read, Bash\r\nmetadata:\r\n  description: not this\r\n  name: nor this\r\n---\r\n\r\n# Review\r\nLook.\r\n");
    try testing.expectEqualStrings("review", k.name);
    try testing.expectEqualStrings("Reviews code: bugs first. Use it for #12 too", k.about);
    try testing.expectEqualStrings("# Review\r\nLook.", k.body);
    try testing.expect(k.model and k.user and !k.broken);

    const quoted = [_][2][]const u8{
        .{ "\"Says \\\"hi\\\": yes\\nand\\tno\"", "Says \"hi\": yes and no" },
        .{ "'it''s: fine' # a remark", "it's: fine" },
        .{ ">\n  one\n  two\n\n  three", "one two three" },
        .{ ">-\n  one\n  two", "one two" },
        .{ "|\n  one\n    two: x\n", "one two: x" },
        .{ "one\n  two", "one two" },
        .{ "\n  one\n  two", "one two" },
        .{ "\"one\n  two\"", "one two" },
        .{ "\"never closed", "never closed" },
        .{ "a\x1b[31mred\x07", "ared" },
    };
    for (quoted) |q| {
        const s = try std.fmt.allocPrint(ar.allocator(), "---\ndescription: {s}\nname: n\n---\nbody", .{q[0]});
        const got = try parsed(&ar, s);
        try testing.expectEqualStrings(q[1], got.about);
        try testing.expectEqualStrings("n", got.name);
        try testing.expectEqualStrings("body", got.body);
    }
}

test "skill file: who may run it; no header; a header without an end" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const only_user = try parsed(&ar, "---\ndisable-model-invocation: true # mine\nuser-invocable: maybe\n---\n\n\n## Deploy it\nnow");
    try testing.expect(!only_user.model and only_user.user);
    try testing.expectEqualStrings("Deploy it", only_user.about); // no description: the first line
    const only_model = try parsed(&ar, "---\nuser-invocable: \"false\"\n---\nx");
    try testing.expect(only_model.model and !only_model.user);

    const none = try parsed(&ar, "Just text.\n---\nname: no\n---\n");
    try testing.expectEqualStrings("", none.name);
    try testing.expectEqualStrings("Just text.", none.about);
    try testing.expect(none.model and std.mem.startsWith(u8, none.body, "Just text.\n---"));

    // it may have forbidden the model: only the user runs it
    const open = try parsed(&ar, "---\nname: x\ndescription: y\n\n# Text\n");
    try testing.expect(open.broken and !open.model and open.user);
    try testing.expectEqualStrings("", open.name);
    try testing.expect(std.mem.endsWith(u8, open.body, "# Text"));
    for ([_][]const u8{ "", "---", "---\n---", "---\n---\n", "\xff\xfe", "---\n:\n: x\n---" }) |s| _ = try parsed(&ar, s);
}

test "skill file: arguments go where the text asks for them, else at the end" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const cases = [_][3][]const u8{
        .{ "Fix $ARGUMENTS now", "12 high", "Fix 12 high now" },
        .{ "Fix $0 at $1, $ARGUMENTS[1] ($2)", "12 high", "Fix 12 at high, high ($2)" },
        .{ "$0|$1", "\"hello world\" it\\'s", "hello world|it's" },
        .{ "Fix it", "12", "Fix it\n\nARGUMENTS: 12" },
        .{ "Fix it", "", "Fix it" },
        .{ "Fix: $ARGUMENTS.", "", "Fix: ." },
        .{ "costs \\$1.00 or \\$ARGUMENTS", "5", "costs $1.00 or $ARGUMENTS\n\nARGUMENTS: 5" },
        .{ "a \\\\$0 b \\$HOME $HOME $", "5", "a \\\\5 b \\$HOME $HOME $" },
        .{ "$0", "$ARGUMENTS", "$ARGUMENTS" }, // what was put in is not read again
        .{ "$ARGUMENTS[x] $ARGUMENTS[0", "q", "q[x] q[0" },
        .{ "$99999999999999999999999 $7", "q", "$99999999999999999999999 $7\n\nARGUMENTS: q" },
        .{ "run ${CLAUDE_SKILL_DIR}/a.sh", "", "run /s/a.sh" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[2], try fill(ar.allocator(), c[0], c[1], "/s"));
}
