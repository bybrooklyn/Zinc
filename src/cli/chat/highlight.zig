//! Light highlighting of a line of code: keywords, strings, numbers and comments, by the
//! language's family. A language it does not know stays plain.
const std = @import("std");

pub const Lang = enum {
    none,
    slash, // C, Zig, JavaScript, Rust, Go and the like: // comments
    hash, // Python, shells, YAML, TOML: # comments
    dash, // SQL, Lua: -- comments
    data, // JSON
    diff,

    pub fn of(s: []const u8) Lang {
        const sets = [_]struct { Lang, []const []const u8 }{
            .{ .slash, &.{ "zig", "c", "cc", "cpp", "h", "hpp", "js", "jsx", "ts", "tsx", "javascript", "typescript", "java", "rust", "rs", "go", "cs", "csharp", "kotlin", "swift", "php", "glsl", "css", "scss", "gdscript3", "cuda" } },
            .{ .hash, &.{ "py", "python", "sh", "bash", "zsh", "fish", "shell", "console", "rb", "ruby", "yaml", "yml", "toml", "ini", "make", "makefile", "dockerfile", "perl", "r", "gdscript", "gd", "nix", "cmake", "just" } },
            .{ .dash, &.{ "sql", "lua", "haskell", "hs" } },
            .{ .data, &.{ "json", "jsonc", "json5" } },
            .{ .diff, &.{ "diff", "patch" } },
        };
        for (sets) |x| for (x[1]) |n| if (std.ascii.eqlIgnoreCase(n, s)) return x[0];
        return .none;
    }
};

pub const Piece = struct { s: []const u8, style: []const u8 = "" };

const key = "\x1b[35m";
const str = "\x1b[32m";
const num = "\x1b[33m";
const note = "\x1b[2;3m";

pub const Iterator = struct {
    line: []const u8,
    lang: Lang,
    i: usize = 0,

    pub fn next(it: *Iterator) ?Piece {
        const l = it.line;
        const i = it.i;
        if (i >= l.len) return null;
        if (it.lang == .none) return it.take(l.len, "");
        if (it.lang == .diff) return it.take(l.len, switch (l[0]) {
            '+' => "\x1b[32m",
            '-' => "\x1b[31m",
            '@' => "\x1b[36m",
            else => "",
        });
        if (it.comment()) return it.take(l.len, note);
        const b = l[i];
        if (b == '"' or b == '\'' or b == '`') {
            if (std.mem.indexOfScalarPos(u8, l, i + 1, b) != null) {
                var j = i + 1;
                while (j < l.len and l[j] != b) : (j += 1) if (l[j] == '\\') {
                    j += 1;
                };
                return it.take(@min(j + 1, l.len), str);
            }
            return it.take(i + 1, ""); // an apostrophe, or a string over more lines
        }
        if (isWord(b)) {
            var j = i;
            while (j < l.len and (isWord(l[j]) or (std.ascii.isDigit(b) and l[j] == '.'))) j += 1;
            return it.take(j, if (std.ascii.isDigit(b)) num else if (keyword(l[i..j])) key else "");
        }
        var j = i + 1;
        while (j < l.len and !isWord(l[j]) and std.mem.indexOfScalar(u8, "\"'`/#-", l[j]) == null) j += 1;
        return it.take(j, "");
    }

    fn take(it: *Iterator, to: usize, style: []const u8) Piece {
        defer it.i = to;
        return .{ .s = it.line[it.i..to], .style = style };
    }

    fn comment(it: *const Iterator) bool {
        const l = it.line[it.i..];
        const starts = it.i == 0 or it.line[it.i - 1] == ' ' or it.line[it.i - 1] == '\t';
        return switch (it.lang) {
            .slash => std.mem.startsWith(u8, l, "//") or std.mem.startsWith(u8, l, "/*"),
            .hash => starts and l[0] == '#',
            .dash => std.mem.startsWith(u8, l, "--"),
            .data => std.mem.startsWith(u8, l, "//"),
            else => false,
        };
    }
};

fn isWord(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

fn keyword(w: []const u8) bool {
    const all = [_][]const u8{
        "const",  "fn",    "pub",    "var",    "let",    "mut",    "if",       "else",      "for",    "while",    "return",   "struct",     "enum",      "union",
        "import", "from",  "class",  "def",    "try",    "catch",  "switch",   "case",      "break",  "continue", "defer",    "errdefer",   "async",     "await",
        "true",   "false", "null",   "None",   "True",   "False",  "nil",      "undefined", "new",    "void",     "static",   "public",     "private",   "protected",
        "in",     "is",    "not",    "and",    "or",     "with",   "as",       "lambda",    "yield",  "raise",    "except",   "finally",    "throw",     "throws",
        "do",     "then",  "fi",     "done",   "esac",   "elif",   "local",    "function",  "export", "default",  "extends",  "implements", "interface", "type",
        "impl",   "trait", "match",  "use",    "mod",    "crate",  "self",     "this",      "super",  "func",     "extends",  "signal",     "package",   "include",
        "int",    "float", "double", "char",   "bool",   "string", "unsigned", "long",      "short",  "orelse",   "comptime", "test",       "inline",    "extern",
        "SELECT", "FROM",  "WHERE",  "INSERT", "UPDATE", "DELETE", "JOIN",     "ORDER",     "GROUP",  "BY",       "AND",      "OR",         "NOT",       "INTO",
    };
    for (all) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

test "chat highlight: comments, strings and keywords by family; every byte comes back" {
    const T = struct { lang: []const u8, line: []const u8, style: []const u8, piece: []const u8 };
    for ([_]T{
        .{ .lang = "zig", .line = "const x = \"a // b\"; // note", .style = note, .piece = "// note" },
        .{ .lang = "zig", .line = "const x = \"a // b\";", .style = str, .piece = "\"a // b\"" },
        .{ .lang = "bash", .line = "curl http://x/#a # get", .style = note, .piece = "# get" },
        .{ .lang = "css", .line = "color: #fff; // c", .style = note, .piece = "// c" },
        .{ .lang = "python", .line = "def f(n=12): return 'é'", .style = num, .piece = "12" },
        .{ .lang = "py", .line = "it's", .style = "", .piece = "'" },
        .{ .lang = "diff", .line = "-old", .style = "\x1b[31m", .piece = "-old" },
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
