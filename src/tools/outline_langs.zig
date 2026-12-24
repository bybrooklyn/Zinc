//! How each language declares, for outline.zig: the words that do it, what may stand before them,
//! comments and long strings. Functions without a word of their own (C, Java, a class in
//! JavaScript) are known by their shape: `name(...)` with a body after it.
const std = @import("std");
const Kind = @import("outline.zig").Kind;

const Word = struct { []const u8, Kind, enum { leaf, holds } };
pub const Block = struct { begin: []const u8, end: []const u8, comment: bool, raw: bool = false }; // raw: a backslash is one

pub const Lang = struct {
    ends: []const u8, // the files' endings
    before: []const u8 = "", // words that may come first
    words: []const Word = &.{},
    line: []const []const u8 = &.{"//"}, // a comment to the line's end
    blocks: []const Block = &.{slash_star},
    quotes: []const u8 = "\"",
    shape: enum { words, c, methods, headings } = .words, // c, methods: functions by their shape, everywhere or in a class
};

const slash_star: Block = .{ .begin = "/*", .end = "*/", .comment = true };
const three: Block = .{ .begin = "\"\"\"", .end = "\"\"\"", .comment = false };
const tick: Block = .{ .begin = "`", .end = "`", .comment = false };

const all = [_]Lang{
    .{ .ends = "md markdown", .shape = .headings },
    .{
        .ends = "zig",
        .before = "pub export extern inline noinline threadlocal comptime",
        .words = &.{ .{ "fn", .func, .leaf }, .{ "const", .value, .leaf }, .{ "var", .value, .leaf }, .{ "test", .trial, .leaf }, .{ "usingnamespace", .import, .leaf } },
        .blocks = &.{},
    },
    .{
        .ends = "c h cc cpp cxx hpp hh hxx cu cuh comp vert frag glsl hlsl metal m mm ino",
        .before = "typedef static extern template inline constexpr",
        .words = &.{ .{ "struct", .type, .holds }, .{ "class", .type, .holds }, .{ "union", .type, .leaf }, .{ "enum", .type, .leaf }, .{ "namespace", .type, .holds }, .{ "using", .import, .leaf }, .{ "@interface", .type, .holds }, .{ "@implementation", .type, .holds } },
        .shape = .c,
    },
    .{
        .ends = "go",
        .words = &.{ .{ "func", .func, .leaf }, .{ "type", .type, .leaf }, .{ "const", .value, .leaf }, .{ "var", .value, .leaf }, .{ "import", .import, .leaf } },
        .blocks = &.{ slash_star, .{ .begin = "`", .end = "`", .comment = false, .raw = true } },
    },
    .{
        .ends = "rs",
        .before = "pub async unsafe extern default const",
        .words = &.{ .{ "fn", .func, .leaf }, .{ "struct", .type, .leaf }, .{ "enum", .type, .leaf }, .{ "union", .type, .leaf }, .{ "trait", .type, .holds }, .{ "impl", .type, .holds }, .{ "mod", .type, .holds }, .{ "type", .value, .leaf }, .{ "static", .value, .leaf }, .{ "const", .value, .leaf }, .{ "macro_rules!", .func, .leaf }, .{ "use", .import, .leaf }, .{ "crate", .import, .leaf } },
        .blocks = &.{ slash_star, .{ .begin = "r#\"", .end = "\"#", .comment = false, .raw = true }, .{ .begin = "r\"", .end = "\"", .comment = false, .raw = true }, .{ .begin = "\"", .end = "\"", .comment = false } },
        .quotes = "",
    },
    .{
        .ends = "py pyi pyx",
        .before = "async cdef cpdef",
        .words = &.{ .{ "def", .func, .leaf }, .{ "class", .type, .holds }, .{ "import", .import, .leaf }, .{ "from", .import, .leaf } },
        .line = &.{"#"},
        .blocks = &.{ three, .{ .begin = "'''", .end = "'''", .comment = false } },
        .quotes = "\"'",
    },
    .{
        .ends = "js mjs cjs jsx ts tsx mts cts",
        .before = "export default declare async abstract",
        .words = &.{ .{ "function", .func, .leaf }, .{ "function*", .func, .leaf }, .{ "class", .type, .holds }, .{ "interface", .type, .leaf }, .{ "enum", .type, .leaf }, .{ "type", .type, .leaf }, .{ "namespace", .type, .holds }, .{ "module", .type, .holds }, .{ "const", .value, .leaf }, .{ "let", .value, .leaf }, .{ "var", .value, .leaf }, .{ "import", .import, .leaf } },
        .blocks = &.{ slash_star, tick },
        .quotes = "\"'",
        .shape = .methods,
    },
    .{
        .ends = "java cs kt kts scala swift dart groovy",
        .before = "public private protected internal static final abstract sealed open override async partial data case inline suspend virtual readonly export unsafe mutating fileprivate indirect lazy external operator infix implicit",
        .words = &.{ .{ "class", .type, .holds }, .{ "interface", .type, .holds }, .{ "enum", .type, .holds }, .{ "record", .type, .holds }, .{ "struct", .type, .holds }, .{ "object", .type, .holds }, .{ "namespace", .type, .holds }, .{ "extension", .type, .holds }, .{ "protocol", .type, .holds }, .{ "trait", .type, .holds }, .{ "actor", .type, .holds }, .{ "mixin", .type, .holds }, .{ "fun", .func, .leaf }, .{ "func", .func, .leaf }, .{ "def", .func, .leaf }, .{ "init", .func, .leaf }, .{ "import", .import, .leaf }, .{ "using", .import, .leaf }, .{ "package", .import, .leaf } },
        .blocks = &.{ slash_star, three },
        .shape = .methods,
    },
    .{
        .ends = "php",
        .before = "public private protected static final abstract readonly",
        .words = &.{ .{ "function", .func, .leaf }, .{ "class", .type, .holds }, .{ "interface", .type, .holds }, .{ "trait", .type, .holds }, .{ "enum", .type, .holds }, .{ "const", .value, .leaf }, .{ "use", .import, .leaf }, .{ "namespace", .import, .leaf } },
        .line = &.{ "//", "#" },
        .quotes = "\"'",
    },
    .{
        .ends = "gd",
        .before = "static @export @onready @tool",
        .words = &.{ .{ "func", .func, .leaf }, .{ "class", .type, .holds }, .{ "enum", .type, .leaf }, .{ "signal", .value, .leaf }, .{ "const", .value, .leaf }, .{ "var", .value, .leaf }, .{ "class_name", .value, .leaf }, .{ "extends", .value, .leaf } },
        .line = &.{"#"},
        .blocks = &.{three},
        .quotes = "\"'",
    },
    .{
        .ends = "lua",
        .before = "local",
        .words = &.{.{ "function", .func, .leaf }},
        .line = &.{"--"},
        .blocks = &.{ .{ .begin = "--[[", .end = "]]", .comment = true }, .{ .begin = "[[", .end = "]]", .comment = false, .raw = true } },
        .quotes = "\"'",
    },
    .{
        .ends = "rb rake",
        .words = &.{ .{ "def", .func, .leaf }, .{ "class", .type, .holds }, .{ "module", .type, .holds }, .{ "require", .import, .leaf }, .{ "require_relative", .import, .leaf } },
        .line = &.{"#"},
        .blocks = &.{},
        .quotes = "\"'",
    },
    .{ .ends = "sh bash zsh", .words = &.{.{ "function", .func, .leaf }}, .line = &.{"#"}, .blocks = &.{}, .quotes = "\"'" },
};

pub fn of(path: []const u8) ?*const Lang {
    const e = std.fs.path.extension(path);
    if (e.len < 2) return null;
    for (&all) |*l| if (among(l.ends, e[1..])) return l;
    return null;
}

pub const Match = struct { name: []const u8, kind: Kind, holds: bool = false, from: usize };

/// What line `n` declares. `within`: it stands in a type.
pub fn declares(l: *const Lang, ls: []const []const u8, n: usize, within: bool) ?Match {
    const t = std.mem.trimStart(u8, ls[n], " \t");
    var rest = t;
    while (true) {
        const w = first(rest);
        if (w.len == 0) break;
        const after = std.mem.trimStart(u8, rest[w.len..], " \t");
        for (l.words) |x| if (std.mem.eql(u8, x[0], w)) {
            if (word(l, x, after, t, within)) |m| return .{ .name = m.name, .kind = m.kind, .holds = m.holds, .from = n };
            break;
        };
        if (!among(l.before, bare(w)) and w[0] != '@') break;
        rest = after;
        // pub(crate), extern "C", @export_range(...), template <class T>
        if (rest.len > 0 and (rest[0] == '(' or rest[0] == '"' or rest[0] == '<')) {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, switch (rest[0]) {
                '(' => ')',
                '<' => '>',
                else => '"',
            }) orelse break;
            rest = std.mem.trimStart(u8, rest[end + 1 ..], " \t");
        }
    }
    if (l.shape == .c or (l.shape == .methods and within)) if (shaped(l, ls, n, t)) |m| return m;
    if (std.mem.startsWith(u8, l.ends, "sh")) if (std.mem.indexOf(u8, t, "()")) |i| if (i > 0 and first(t).len == i) return .{ .name = t[0..i], .kind = .func, .from = n };
    if (std.mem.startsWith(u8, l.ends, "js")) {
        for ([_]struct { []const u8, bool }{ .{ "describe(", true }, .{ "it(", false }, .{ "test(", false } }) |x| if (std.mem.startsWith(u8, t, x[0])) return .{ .name = quoted(t), .kind = .trial, .holds = x[1], .from = n };
    }
    if (within) return null;
    // NAME = ..., exports.name = function (...)
    if (std.mem.startsWith(u8, l.ends, "js")) {
        if (std.mem.indexOf(u8, t, " = ")) |i| if (std.mem.indexOfAny(u8, t[0..i], " (") == null and (has(t[i..], "function") or has(t[i..], "=>") or has(t[i..], "class"))) {
            const name = if (std.mem.lastIndexOfScalar(u8, t[0..i], '.')) |k| t[k + 1 .. i] else t[0..i];
            return .{ .name = name, .kind = .func, .from = n };
        };
    }
    if (std.mem.startsWith(u8, l.ends, "py") and ls[n].len == t.len) {
        const w = first(t);
        const after = std.mem.trimStart(u8, t[w.len..], " ");
        if (w.len > 0 and (std.mem.startsWith(u8, after, "= ") or (std.mem.startsWith(u8, after, ": ") and has(after, " = ")))) return .{ .name = w, .kind = .value, .from = n };
    }
    return null;
}

const Said = struct { name: []const u8, kind: Kind, holds: bool };

/// A line whose declaring word is `x`, with `after` behind it.
fn word(l: *const Lang, x: Word, after: []const u8, t: []const u8, within: bool) ?Said {
    var kind = x[1];
    var holds = x[2] == .holds;
    if (std.mem.startsWith(u8, l.ends, "zig")) {
        if (std.mem.eql(u8, x[0], "test")) return .{ .name = quoted(t), .kind = .trial, .holds = false };
        if (kind == .func) holds = has(after, ") type {"); // a generic type
        if (kind == .value) {
            const is = if (std.mem.indexOfScalar(u8, after, '=')) |i| std.mem.trimStart(u8, after[i + 1 ..], " ") else ""; // extern: none
            if (std.mem.startsWith(u8, is, "@import(")) kind = .import;
            const w = first(is);
            const what = if (among("extern packed", w)) first(std.mem.trimStart(u8, is[w.len..], " ")) else w;
            if (among("struct union enum opaque", what)) {
                kind = .type;
                holds = std.mem.endsWith(u8, t, "{");
            } else if (std.mem.eql(u8, what, "error")) kind = if (std.mem.startsWith(u8, is, "error{")) .type else .value;
        }
        return if (first(after).len == 0) null else .{ .name = first(after), .kind = kind, .holds = holds };
    }
    if (std.mem.startsWith(u8, l.ends, "go") and kind == .func and after.len > 0 and after[0] == '(') {
        const i = std.mem.indexOf(u8, after, ") ") orelse return null; // the receiver
        return .{ .name = first(after[i + 2 ..]), .kind = .func, .holds = false };
    }
    if (l.shape == .c) {
        if (kind == .import) return .{ .name = first(after), .kind = kind, .holds = false };
        // `struct x *f(int a)` is a function, `struct x y = ...;` a value, `struct x;` nothing
        if (std.mem.endsWith(u8, t, ";") and !has(t, "{")) return null;
        if (std.mem.indexOfScalar(u8, after, '(')) |i| if (std.mem.indexOfScalar(u8, after[0..i], '{') == null) return null;
        if (std.mem.indexOfScalar(u8, after, '=')) |i| if (std.mem.indexOfScalar(u8, after[0..i], '{') == null) return .{ .name = first(after), .kind = .value, .holds = false };
        return .{ .name = nameOf(after), .kind = kind, .holds = holds };
    }
    if (l.shape == .methods or std.mem.startsWith(u8, l.ends, "php")) {
        // words that are names as well: `type.x = 1`, `record(...)`, `object: 3`
        const c = if (after.len > 0) after[0] else ' ';
        if (kind != .import and !std.ascii.isAlphabetic(c) and c != '_' and c != '$' and c != '`' and c != '#') {
            if (kind == .type and c == '\'' or c == '"') return .{ .name = quoted(after), .kind = kind, .holds = holds }; // declare module "x"
            if (!(kind == .func and c == '(')) return null; // init(...)
        }
        if (kind == .type and std.mem.eql(u8, x[0], "type") and !has(after, "=")) return null;
        if (std.mem.eql(u8, x[0], "object") and has(after, "(")) return null; // C#'s object Clone()
        if (kind == .func and c == '(') return .{ .name = x[0], .kind = kind, .holds = false };
        if (std.mem.startsWith(u8, l.ends, "js") and kind == .value) {
            const i = std.mem.indexOfScalar(u8, after, '=') orelse return .{ .name = first(after), .kind = .value, .holds = false };
            const is = std.mem.trimStart(u8, after[i + 1 ..], " ");
            if (std.mem.startsWith(u8, is, "function") or std.mem.startsWith(u8, is, "async ") or has(is, "=>") or (std.mem.startsWith(u8, is, "(") and std.mem.endsWith(u8, is, "("))) kind = .func;
            if (std.mem.startsWith(u8, is, "class")) return .{ .name = first(after), .kind = .type, .holds = true };
            if (std.mem.startsWith(u8, is, "require(")) kind = .import;
        }
        if (within and kind == .value) return null;
    }
    if (std.mem.startsWith(u8, l.ends, "lua") or std.mem.startsWith(u8, l.ends, "rb")) {
        const n = std.mem.indexOfAny(u8, after, " (;<") orelse after.len; // a.b:c, self.x?
        return if (n == 0 and kind == .func) null else .{ .name = after[0..n], .kind = kind, .holds = holds };
    }
    if (std.mem.startsWith(u8, l.ends, "rs")) {
        if (std.mem.eql(u8, x[0], "const") and among("fn unsafe async extern", first(after))) return null; // const fn
        if (std.mem.eql(u8, x[0], "impl")) return .{ .name = std.mem.trimEnd(u8, after, " {"), .kind = kind, .holds = holds };
        if (std.mem.eql(u8, x[0], "mod") and std.mem.endsWith(u8, t, ";")) return .{ .name = first(after), .kind = .import, .holds = false };
    }
    if (std.mem.startsWith(u8, l.ends, "py") and std.mem.eql(u8, x[0], "from") and !has(after, " import")) return null;
    return .{ .name = nameOf(after), .kind = kind, .holds = holds };
}

const control = "if for while switch catch return else do try using lock foreach synchronized when guard sizeof defined new await yield throw delete case super assert elif with";

/// `static int name(int a) {`, also with its `{` or its type on a line of their own.
fn shaped(l: *const Lang, ls: []const []const u8, n: usize, t: []const u8) ?Match {
    const p = std.mem.indexOfScalar(u8, t, '(') orelse return null;
    if (!std.ascii.isAlphabetic(t[0]) and std.mem.indexOfScalar(u8, "_~#$*[", t[0]) == null) return null;
    var lead = std.mem.trimEnd(u8, t[0..p], " ");
    if (std.mem.endsWith(u8, lead, ">") and l.shape == .methods) lead = lead[0 .. std.mem.indexOfScalar(u8, lead, '<') orelse lead.len]; // name<T>(
    if (lead.len == 0 or among(control, first(t)) or std.mem.indexOfAny(u8, lead, "=;.!?+/|{}") != null and !has(lead, "operator") and !(l.shape == .c and has(lead, "::"))) return null;
    // the name: the last word before the round bracket
    var i = lead.len;
    while (i > 0 and (std.ascii.isAlphanumeric(lead[i - 1]) or lead[i - 1] == '_' or lead[i - 1] == '$' or lead[i - 1] == '#' or lead[i - 1] == '~')) i -= 1;
    const name = lead[i..];
    if (name.len == 0 or std.ascii.isDigit(name[0]) or among(control, name)) return null;
    // a body has to follow
    var depth: i32 = 0;
    const body = look: for (ls[n..@min(ls.len, n + 24)], 0..) |x, k| {
        const s = std.mem.trim(u8, x, " \t");
        if (k > 0 and (s.len == 0 or std.mem.startsWith(u8, s, "//") or std.mem.startsWith(u8, s, "#"))) continue;
        // `MACRO(a, b)` by itself, and something else after it
        if (k > 0 and depth == 0 and std.mem.indexOfScalar(u8, "{:-=", s[0]) == null and !among("const noexcept override final throw throws where requires attribute __attribute__", first(s))) break :look false;
        for (s, 0..) |c, at| switch (c) {
            '(' => depth += 1,
            ')' => depth -= 1,
            '{' => if (depth == 0) break :look true,
            ';' => if (depth == 0) break :look false,
            '=' => if (depth == 0) break :look at + 1 < s.len and s[at + 1] == '>', // C#: => ...
            else => {},
        };
    } else false;
    if (!body) return null;
    var from = n;
    if (i == 0 and l.shape == .c and n > 0) { // `static int` stands on the line before
        const b = ls[n - 1];
        if (b.len > 0 and std.mem.trimStart(u8, b, " \t").len == b.len and std.mem.indexOfAny(u8, b, ";{}()#=/") == null and !std.mem.endsWith(u8, b, ":")) from = n - 1;
    }
    if (l.shape == .c and n > 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, ls[n - 1], " \t"), "template")) from = n - 1;
    return .{ .name = name, .kind = .func, .from = from };
}

/// `#define NAME(...)`, `#include <...>`
pub fn macro(l: *const Lang, t: []const u8) ?Match {
    if (l.shape != .c) return null;
    if (std.mem.startsWith(u8, t, "#include")) return .{ .name = "", .kind = .import, .from = 0 };
    if (!std.mem.startsWith(u8, t, "#define ")) return null;
    return .{ .name = first(std.mem.trimStart(u8, t[8..], " ")), .kind = .value, .from = 0 };
}

/// Such a line that ends it: `}`, `});`, `end`, but not `}) {` or `} else if (x)`.
pub fn closes(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "end")) return true;
    if (t[0] == ';') return true;
    if (t[0] != '}' or has(t, " else") or has(t, " catch")) return false;
    return std.mem.indexOfScalar(u8, "{([,=", t[t.len - 1]) == null;
}

/// A line that belongs to what stands before it, though it is not further in.
pub fn follows(l: *const Lang, t: []const u8) bool {
    if (std.mem.indexOfScalar(u8, "})]{>|&?:=+.;", t[0]) != null and !std.mem.startsWith(u8, t, "...")) return true;
    if (among("else orelse catch where", first(t))) return true;
    return std.mem.startsWith(u8, t, "end") and (t.len == 3 or !std.ascii.isAlphanumeric(t[3]) and t[3] != '_') and (std.mem.startsWith(u8, l.ends, "lua") or std.mem.startsWith(u8, l.ends, "rb"));
}

pub const Aside = enum { no, free, mark };

/// Lines that declare nothing. `free`: they stand where they like (`#if`, a label), so they end
/// nothing either. `mark`: a decorator or an attribute, which belongs to what comes next.
pub fn aside(l: *const Lang, t: []const u8) Aside {
    if (l.shape == .c and t[0] == '#') return .free;
    if (std.mem.startsWith(u8, t, "#[") or std.mem.startsWith(u8, t, "#![")) return .mark; // Rust, PHP
    const python = std.mem.startsWith(u8, l.ends, "py") or std.mem.startsWith(u8, l.ends, "gd");
    if (t[0] == '@' and l.shape != .c) return if (std.mem.indexOfScalar(u8, t, ' ') == null or python and !has(t, " var ") and !has(t, " func ")) .mark else .no;
    const w = if (std.mem.endsWith(u8, t, ":;")) t[0 .. t.len - 1] else t;
    if (python or w[w.len - 1] != ':') return .no;
    for (w[0 .. w.len - 1]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return .no;
    return .free;
}

pub fn isComment(l: *const Lang, t: []const u8) bool {
    for (l.line) |x| if (std.mem.startsWith(u8, t, x)) return true;
    for (l.blocks) |b| if (b.comment and std.mem.startsWith(u8, t, b.begin)) return true;
    return false;
}

/// A long string by itself: at the top of a file it says what the file is.
pub fn isText(l: *const Lang, t: []const u8) bool {
    if (!std.mem.startsWith(u8, l.ends, "py")) return false;
    const s = if (t[0] == 'r' or t[0] == 'u') t[1..] else t;
    return std.mem.startsWith(u8, s, "\"\"\"") or std.mem.startsWith(u8, s, "'''") or std.mem.startsWith(u8, s, "\"");
}

/// The comment or string that `s` begins and does not end.
pub fn goesOn(l: *const Lang, s: []const u8) ?Block {
    var i: usize = 0;
    next: while (i < s.len) {
        for (l.blocks) |b| if (std.mem.startsWith(u8, s[i..], b.begin)) {
            i = ends(b, s, i + b.begin.len) orelse return b;
            continue :next;
        };
        for (l.line) |x| if (std.mem.startsWith(u8, s[i..], x)) return null;
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and s[i + 1] == '\\' and std.mem.startsWith(u8, l.ends, "zig")) return null;
        if (std.mem.indexOfScalar(u8, l.quotes, c) != null) {
            i = past(s, i + 1, c);
        } else if (c == '\'') { // one character; in Rust also a lifetime
            const end = past(s, i + 1, c);
            i = if (end <= i + 12 and end > i + 1 and s[end - 1] == '\'') end else i + 1;
        } else if (c == '/' and std.mem.startsWith(u8, l.ends, "js") and pattern(s[0..i])) {
            i = past(s, i + 1, '/');
        } else i += 1;
    }
    return null;
}

/// Behind the block's end; null: it goes on past `s`.
pub fn ends(b: Block, s: []const u8, from: usize) ?usize {
    var i = from;
    while (i < s.len) : (i += 1) {
        if (std.mem.startsWith(u8, s[i..], b.end)) return i + b.end.len;
        if (s[i] == '\\' and !b.comment and !b.raw) i += 1;
    }
    return null;
}

/// Behind the next `q` that is not escaped; the line's end without one.
fn past(s: []const u8, from: usize, q: u8) usize {
    var i = from;
    var set = false; // [/] in a pattern
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '[' => set = q == '/',
        ']' => set = false,
        else => |c| if (c == q and !set) return i + 1,
    };
    return s.len;
}

/// Whether a `/` after this begins a pattern, not a division.
fn pattern(b: []const u8) bool {
    const t = std.mem.trimEnd(u8, b, " \t");
    return t.len == 0 or std.mem.indexOfScalar(u8, "(,=:[!&|?{};+", t[t.len - 1]) != null or std.mem.endsWith(u8, t, "return");
}

/// The words of a comment's line, without its marks.
pub fn words(l: []const u8) []const u8 {
    return std.mem.trim(u8, l, " \t/*!#-=\"'");
}

/// "} name;"
pub fn nameAfter(t: []const u8) []const u8 {
    return if (t.len > 2) first(std.mem.trimStart(u8, t[1..], " ")) else "";
}

fn quoted(t: []const u8) []const u8 {
    const i = std.mem.indexOfAny(u8, t, "\"'`") orelse return first(std.mem.trimStart(u8, t[first(t).len..], " "));
    const j = std.mem.indexOfScalarPos(u8, t, i + 1, t[i]) orelse t.len;
    return t[i + 1 .. j];
}

/// Past `<T>`, `*` and the like to the name.
fn nameOf(s: []const u8) []const u8 {
    var r = s;
    if (r.len > 0 and r[0] == '<') r = r[(std.mem.indexOfScalar(u8, r, '>') orelse 0) + 1 ..];
    r = std.mem.trimStart(u8, r, " *&");
    return first(r);
}

fn bare(w: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, w, "@export")) "@export" else w;
}

/// The first word, a name or a keyword; "" when something else stands there.
fn first(s: []const u8) []const u8 {
    var i: usize = 0;
    if (s.len > 0 and (s[0] == '@' or s[0] == '#')) i = 1;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '$' or s[i] == '!' or s[i] == '*' or s[i] >= 0x80)) i += 1;
    // `!` and `*` only for macro_rules! and function*
    const w = s[0..i];
    if (std.mem.eql(u8, w, "macro_rules!") or std.mem.eql(u8, w, "function*")) return w;
    return w[0 .. std.mem.indexOfAny(u8, w, "!*") orelse w.len];
}

fn among(list: []const u8, w: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn has(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}
