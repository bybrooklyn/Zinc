//! Light highlighting of code, a line at a time: keywords, strings, numbers, comments and the name
//! a definition gives, by the language's family. What goes on over lines (a block comment, a string)
//! is in `State`, which goes from one line to the next. A language it does not know stays plain.
const std = @import("std");

pub const Lang = enum {
    none,
    slash, // // comments, and ' holds a string: PHP, CSS, Dart and the like
    c, // ... and ' holds one character: C, C++, shaders
    zig,
    rust,
    js, // JavaScript and TypeScript
    go,
    jvm, // Java, Kotlin, Swift, C#: """ too
    hash, // shells, YAML, TOML: # comments
    python, // ... and """
    dash, // SQL, Lua: -- comments
    data, // JSON
    diff,

    pub fn of(s: []const u8) Lang {
        const sets = [_]struct { Lang, []const []const u8 }{
            .{ .slash, &.{ "php", "css", "scss", "dart" } },
            .{ .c, &.{ "c", "cc", "cpp", "h", "hpp", "glsl", "cuda" } },
            .{ .zig, &.{"zig"} },
            .{ .rust, &.{ "rust", "rs" } },
            .{ .js, &.{ "js", "jsx", "ts", "tsx", "mjs", "cjs", "javascript", "typescript" } },
            .{ .go, &.{ "go", "golang" } },
            .{ .jvm, &.{ "java", "kotlin", "kt", "swift", "cs", "csharp" } },
            .{ .hash, &.{ "sh", "bash", "zsh", "fish", "shell", "console", "rb", "ruby", "yaml", "yml", "ini", "make", "makefile", "dockerfile", "perl", "r", "nix", "cmake", "just" } },
            .{ .python, &.{ "py", "python", "toml", "gdscript", "gdscript3", "gd" } },
            .{ .dash, &.{ "sql", "lua", "haskell", "hs" } },
            .{ .data, &.{ "json", "jsonc", "json5" } },
            .{ .diff, &.{ "diff", "patch" } },
        };
        for (sets) |x| for (x[1]) |n| if (std.ascii.eqlIgnoreCase(n, s)) return x[0];
        return .none;
    }

    fn slashes(l: Lang) bool {
        return switch (l) {
            .slash, .c, .zig, .rust, .js, .go, .jvm => true,
            else => false,
        };
    }
};

/// What is open where a line, or a part of one, ends.
pub const State = struct {
    open: enum { none, comment, line_comment, double3, single3, tick, string, raw } = .none,
    hashes: u8 = 0, // of a Rust r#"..."#

    /// The line is over: a // comment ends with it.
    pub fn endLine(s: *State) void {
        if (s.open == .line_comment) s.open = .none;
    }
};

pub const Piece = struct { s: []const u8, style: []const u8 = "" };

const theme = @import("theme.zig");
const note = theme.note;
const fuzz = @import("../../../tests/broken_input/fuzz.zig");

pub const Iterator = struct {
    line: []const u8,
    lang: Lang,
    th: *const theme.Theme = &plain,
    state: State = .{},
    i: usize = 0,
    names: bool = false, // the next word is what a definition is called

    const plain: theme.Theme = .{};

    pub fn next(it: *Iterator) ?Piece {
        const l = it.line;
        const i = it.i;
        if (i >= l.len) return null;
        if (it.lang == .none) return it.take(l.len, "");
        if (it.lang == .diff) return it.take(l.len, switch (l[0]) {
            '+' => theme.good,
            '-' => theme.bad,
            '@' => theme.dim,
            else => "",
        });
        const str = it.th.code_str.seq();
        switch (it.state.open) {
            .none => {},
            .comment => return it.until(i, "*/", false, note),
            .line_comment => return it.take(l.len, note),
            .double3 => return it.until(i, "\"\"\"", true, str),
            .single3 => return it.until(i, "'''", true, str),
            .tick => return it.until(i, "`", it.lang == .js, str),
            .string => return it.until(i, "\"", true, str),
            .raw => return it.rawEnd(i),
        }
        const rest = l[i..];
        const b = l[i];
        if (!std.ascii.isWhitespace(b) and !isWord(b)) it.names = false;
        if (it.lang.slashes() and std.mem.startsWith(u8, rest, "/*")) {
            it.state.open = .comment;
            return it.until(i + 2, "*/", false, note);
        }
        if (it.comment()) {
            it.state.open = .line_comment;
            return it.take(l.len, note);
        }
        if (it.lang == .zig and std.mem.startsWith(u8, rest, "\\\\")) return it.take(l.len, str);
        if (it.lang == .js and b == '/') if (regexEnd(l, i)) |end| return it.take(end, "");
        if (it.lang == .python or it.lang == .jvm) {
            if (std.mem.startsWith(u8, rest, "\"\"\"")) {
                it.state.open = .double3;
                return it.until(i + 3, "\"\"\"", true, str);
            }
            if (it.lang == .python and std.mem.startsWith(u8, rest, "'''")) {
                it.state.open = .single3;
                return it.until(i + 3, "'''", true, str);
            }
        }
        if (b == '`') {
            if (it.lang == .js or it.lang == .go) {
                it.state.open = .tick;
                return it.until(i + 1, "`", it.lang == .js, str);
            }
            // a shell's command, a name in SQL: as it is
            return it.take(if (closes(l, i + 1, "`", true)) |end| end else i + 1, "");
        }
        if (b == '"') {
            if (closes(l, i + 1, "\"", true)) |end| return it.take(end, str);
            if (it.lang != .rust) return it.take(i + 1, "");
            it.state.open = .string;
            return it.take(l.len, str);
        }
        if (b == '\'') {
            const end = switch (it.lang) {
                .c, .zig, .rust, .go, .jvm => character(l, i), // (a lifetime's ' is alone)
                else => if (apostrophe(l, i)) null else closes(l, i + 1, "'", true),
            };
            return if (end) |e| it.take(e, str) else it.take(i + 1, "");
        }
        if (isWord(b)) return it.word();
        var j = i + 1;
        while (j < l.len and !isWord(l[j]) and std.mem.indexOfScalar(u8, "\"'`/#-\\", l[j]) == null) : (j += 1) {
            if (!std.ascii.isWhitespace(l[j])) it.names = false;
        }
        return it.take(j, "");
    }

    fn word(it: *Iterator) Piece {
        const l = it.line;
        const i = it.i;
        const digit = std.ascii.isDigit(l[i]);
        var j = i;
        while (j < l.len and (isWord(l[j]) or (digit and l[j] == '.'))) j += 1;
        const w = l[i..j];
        if (it.lang == .rust and (std.mem.eql(u8, w, "r") or std.mem.eql(u8, w, "br"))) {
            var q = j;
            while (q < l.len and l[q] == '#' and q - j < 255) q += 1;
            if (q < l.len and l[q] == '"') {
                it.state = .{ .open = .raw, .hashes = @intCast(q - j) };
                it.i = q + 1;
                const p = it.rawEnd(i);
                return p;
            }
        }
        const named = it.names;
        it.names = false;
        if (digit) return it.take(j, it.th.code_num.seq());
        if (among(w, &literals)) return it.take(j, it.th.code_lit.seq());
        if (among(w, &keywords)) {
            it.names = among(w, &.{ "def", "fn", "class", "func" });
            return it.take(j, it.th.code_kw.seq());
        }
        return it.take(j, if (named) it.th.code_name.seq() else "");
    }

    fn take(it: *Iterator, to: usize, style: []const u8) Piece {
        defer it.i = to;
        return .{ .s = it.line[it.i..to], .style = style };
    }

    /// What is open goes up to `end`, searched from `from`, or over the whole rest.
    fn until(it: *Iterator, from: usize, end: []const u8, escapes: bool, style: []const u8) Piece {
        const to = closes(it.line, from, end, escapes) orelse return it.take(it.line.len, style);
        it.state.open = .none;
        return it.take(to, style);
    }

    /// The same for r#"..."#; the piece begins at `from`, the search where `i` stands.
    fn rawEnd(it: *Iterator, from: usize) Piece {
        const l = it.line;
        var at = it.i;
        const to = while (std.mem.indexOfScalarPos(u8, l, at, '"')) |q| : (at = q + 1) {
            const end = q + 1 + it.state.hashes;
            if (end <= l.len and std.mem.allEqual(u8, l[q + 1 .. end], '#')) {
                it.state = .{};
                break end;
            }
        } else l.len;
        it.i = from;
        return it.take(to, it.th.code_str.seq());
    }

    fn comment(it: *const Iterator) bool {
        const l = it.line[it.i..];
        const starts = it.i == 0 or it.line[it.i - 1] == ' ' or it.line[it.i - 1] == '\t';
        return switch (it.lang) {
            .slash, .c, .zig, .rust, .js, .go, .jvm, .data => std.mem.startsWith(u8, l, "//"),
            .hash, .python => starts and l[0] == '#',
            .dash => std.mem.startsWith(u8, l, "--"),
            .none, .diff => false,
        };
    }
};

/// Where `end` ends, from `from` on; null: not in this line.
fn closes(l: []const u8, from: usize, end: []const u8, escapes: bool) ?usize {
    var j = from;
    while (j < l.len) {
        if (escapes and l[j] == '\\') {
            j += 2;
        } else if (std.mem.startsWith(u8, l[j..], end)) {
            return j + end.len;
        } else j += 1;
    }
    return null;
}

/// 'x', '\n', 'é': where it ends; null: a ' that holds no character.
fn character(l: []const u8, i: usize) ?usize {
    if (i + 2 >= l.len) return null;
    if (l[i + 1] == '\\') {
        const end = std.mem.indexOfScalarPos(u8, l, i + 3, '\'') orelse return null;
        return if (end - i <= 12) end + 1 else null;
    }
    const end = i + 1 + (std.unicode.utf8ByteSequenceLength(l[i + 1]) catch 1);
    return if (end < l.len and l[end] == '\'') end + 1 else null;
}

/// The ' of "it's": behind a word that is no string's prefix (b'..', rf'..').
fn apostrophe(l: []const u8, i: usize) bool {
    var n: usize = 0;
    while (n < i and isWord(l[i - 1 - n])) n += 1;
    if (n == 0) return false;
    return n > 2 or std.mem.indexOfNone(u8, l[i - n .. i], "rbfuRBFU") != null;
}

/// A JavaScript /pattern/, that a quote in it opens nothing: where it ends.
fn regexEnd(l: []const u8, i: usize) ?usize {
    const before = std.mem.trimEnd(u8, l[0..i], " \t");
    if (before.len > 0 and std.mem.indexOfScalar(u8, "(,=:[!&|?{};", before[before.len - 1]) == null and !std.mem.endsWith(u8, before, "return")) return null;
    var class = false;
    var j = i + 1;
    while (j < l.len) : (j += 1) switch (l[j]) {
        '\\' => j += 1,
        '[' => class = true,
        ']' => class = false,
        '/' => if (!class) return j + 1,
        else => {},
    };
    return null;
}

fn isWord(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

fn among(w: []const u8, all: []const []const u8) bool {
    for (all) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

const literals = [_][]const u8{ "true", "false", "null", "None", "True", "False", "nil", "undefined" };

const keywords = [_][]const u8{
    "const",     "fn",       "pub",    "var",   "let",   "mut",    "if",       "else",     "for",     "while",     "return",   "struct",
    "enum",      "union",    "import", "from",  "class", "def",    "try",      "catch",    "switch",  "case",      "break",    "continue",
    "defer",     "errdefer", "async",  "await", "new",   "void",   "static",   "public",   "private", "protected", "in",       "is",
    "not",       "and",      "or",     "with",  "as",    "lambda", "yield",    "raise",    "except",  "finally",   "throw",    "throws",
    "do",        "then",     "fi",     "done",  "esac",  "elif",   "local",    "function", "export",  "default",   "extends",  "implements",
    "interface", "type",     "impl",   "trait", "match", "use",    "mod",      "crate",    "func",    "signal",    "package",  "include",
    "int",       "float",    "double", "char",  "bool",  "string", "unsigned", "long",     "short",   "orelse",    "comptime", "test",
    "inline",    "extern",   "SELECT", "FROM",  "WHERE", "INSERT", "UPDATE",   "DELETE",   "JOIN",    "ORDER",     "GROUP",    "BY",
    "AND",       "OR",       "NOT",    "INTO",
};

test "chat highlight: comments, strings and keywords by family; every byte comes back" {
    const T = struct { lang: []const u8, line: []const u8, style: []const u8, piece: []const u8 };
    for ([_]T{
        .{ .lang = "zig", .line = "const x = \"a // b\"; // note", .style = note, .piece = "// note" },
        .{ .lang = "zig", .line = "const x = \"a // b\";", .style = "", .piece = "\"a // b\"" },
        .{ .lang = "bash", .line = "curl http://x/#a # get", .style = note, .piece = "# get" },
        .{ .lang = "css", .line = "color: #fff; // c", .style = note, .piece = "// c" },
        .{ .lang = "python", .line = "def f(n=12): return 'é'", .style = theme.kw, .piece = "return" },
        .{ .lang = "py", .line = "it's", .style = "", .piece = "'" },
        .{ .lang = "diff", .line = "-old", .style = theme.bad, .piece = "-old" },
        .{ .lang = "", .line = "const \"x\"", .style = "", .piece = "const \"x\"" },
    }) |c| {
        var it: Iterator = .{ .line = c.line, .lang = .of(c.lang) };
        var n: usize = 0;
        var seen = false;
        while (it.next()) |p| {
            try std.testing.expectEqualStrings(c.line[n..][0..p.s.len], p.s);
            n += p.s.len;
            if (std.mem.eql(u8, p.s, c.piece) and std.mem.eql(u8, p.style, c.style)) seen = true;
        }
        try std.testing.expectEqual(c.line.len, n);
        try std.testing.expect(seen);
    }
}
/// The pieces of `src`, its lines one after the other: each as `style|piece`, and every byte comes back.
fn colours(lang: []const u8, src: []const u8, th: *const theme.Theme, want: []const [2][]const u8) !void {
    var state: State = .{};
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        var it: Iterator = .{ .line = line, .lang = .of(lang), .th = th, .state = state };
        var n: usize = 0;
        while (it.next()) |p| {
            try std.testing.expect(p.s.len > 0);
            try std.testing.expectEqualStrings(line[n..][0..p.s.len], p.s);
            n += p.s.len;
            if (found < want.len and std.mem.eql(u8, p.s, want[found][1]) and std.mem.eql(u8, p.style, want[found][0])) found += 1;
        }
        try std.testing.expectEqual(line.len, n);
        state = it.state;
        state.endLine();
    }
    errdefer std.debug.print("{s}: \"{s}\" not found in its colour\n", .{ lang, want[found][1] });
    try std.testing.expectEqual(want.len, found);
}

test "chat highlight: the colours, and what goes over lines" {
    const th = theme.from(.{ 0, 0, 0 }, true);
    const kw = th.code_kw.seq();
    const str = th.code_str.seq();
    const num = th.code_num.seq();
    const name = th.code_name.seq();
    try colours("py", "def area(r):\n    \"\"\"A doc\n    with 'quotes' # and\n    \"\"\"\n    return 3.14 * r, None, f'{r}', it's", &th, &.{ .{ kw, "def" }, .{ name, "area" }, .{ str, "\"\"\"A doc" }, .{ str, "    with 'quotes' # and" }, .{ str, "    \"\"\"" }, .{ kw, "return" }, .{ num, "3.14" }, .{ num, "None" }, .{ str, "'{r}'" }, .{ "", "'" } });
    try colours("js", "const re = /[`\"]/g, s = `a\nb ${x} \\` c\nd`; /* `\n it's */ let n = 1", &th, &.{ .{ kw, "const" }, .{ str, "`a" }, .{ str, "b ${x} \\` c" }, .{ str, "d`" }, .{ note, "/* `" }, .{ note, " it's */" }, .{ kw, "let" }, .{ num, "1" } });
    try colours("zig", "const s =\n    \\\\a \"b\n;\nfn f() void {}", &th, &.{ .{ kw, "const" }, .{ str, "\\\\a \"b" }, .{ kw, "fn" }, .{ name, "f" }, .{ kw, "void" } });
    try colours("rs", "fn f<'a>(x: &'a str) -> char { '\"' }\nlet s = r#\"one \"\ntwo\"#; let t = \"a\nb\"; let u = 2;", &th, &.{ .{ kw, "fn" }, .{ name, "f" }, .{ "", "'" }, .{ "", "a" }, .{ str, "'\"'" }, .{ str, "r#\"one \"" }, .{ str, "two\"#" }, .{ kw, "let" }, .{ str, "\"a" }, .{ str, "b\"" }, .{ kw, "let" }, .{ num, "2" } });
    try colours("bash", "echo \"hi\" # it's\necho done", &th, &.{ .{ str, "\"hi\"" }, .{ note, "# it's" }, .{ kw, "done" } });
    // no colours: as it was, keywords and literals bold and nothing else
    try colours("py", "def f(): return True, 'a', 2", &Iterator.plain, &.{ .{ theme.kw, "def" }, .{ "", "f" }, .{ theme.kw, "return" }, .{ theme.kw, "True" }, .{ "", "'a'" }, .{ "", "2" } });
}

fn fuzzOne(_: void, _: std.mem.Allocator, in: []const u8) !void {
    for ([_][]const u8{ "zig", "rs", "js", "go", "java", "c", "py", "sh", "sql", "json", "css", "diff", "" }) |lang| {
        var state: State = .{};
        var lines = std.mem.splitScalar(u8, in, '\n');
        while (lines.next()) |line| {
            var it: Iterator = .{ .line = line, .lang = .of(lang), .state = state };
            var n: usize = 0;
            while (it.next()) |p| : (n += p.s.len) {
                if (p.s.len == 0 or n + p.s.len > line.len or p.s.ptr != line.ptr + n) return error.Invariant;
            }
            if (n != line.len) return error.Invariant;
            state = it.state;
            state.endLine();
        }
    }
}

test "fuzz: highlighted code comes back byte for byte" {
    try fuzz.run("highlight", &.{ "def f():\n \"\"\"x\n'''", "r#\"a\"# br\" '\\", "/* ` \n */ `\\", "a = /[/]/ '\\u{1}' é'", "" }, .{ .iters = 2000, .words = &.{ "\"\"\"", "'''", "`", "/*", "*/", "//", "#", "r#\"", "\"#", "'", "\"", "\\", "/", "\n", " def ", "é" } }, {}, fuzzOne);
}
