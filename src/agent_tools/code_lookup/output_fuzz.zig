//! Fuzz targets for what programs print and what stands in other people's files: the output of
//! compilers and tests, source files (outline, edits, differences), search patterns, git's index.
const std = @import("std");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const errors = @import("../shell/errors.zig");
const errors_tools = @import("../shell/errors_tools.zig");
const outcome = @import("../shell/outcome.zig");
const diagnose = @import("diagnose.zig");
const squeeze = @import("../shell/squeeze.zig");
const outline = @import("outline.zig");
const edit = @import("../files/edit.zig");
const edits = @import("../files/edits.zig");
const pattern = @import("pattern.zig");
const git_index = @import("../git/git_index.zig");
const ignore = @import("../files/ignore.zig");

const root = "/home/u/p";
const words = [_][]const u8{
    "\n",              "\r\n",          " ",                          "\t",                    ":",                                    "error: ",      "warning: ",    "note: ",        "error[E0308]: ",
    "/home/u/p/",      "/home/u/p",     "src/a.zig",                  "a.py",                  ":12",                                  ":3:4: ",       ":4294967296:", "-1",            "18446744073709551615",
    "99999999999999",  "  File \"",     "\", line ",                  ", in f",                "Traceback (most recent call last):\n", "TypeError: x", "--- FAIL: ",   "--- PASS: ",    "ok  \t",
    "FAILED (",        "failures=",     "Ran ",                       " tests in ",            "test result: ",                        " passed",      " failed",      "Tests:       ", " total",
    "Build Summary: ", " tests passed", "% tests passed, ",           " tests failed out of ", "\u{2139} pass ",                       "# fail ",      " | ",          "   ^~~~",       "In file included from ",
    "make: *** [",     "] Error 2",     "thread 'main' panicked at ", "\x1b" ++ "[31m",        "\x1b" ++ "[0m",                        "\xff",         "\u{e9}",       "at ",           "(node:internal/",
    "node_modules/",   "exit status 1", "rc=1",                       "assertion",             "expected ",                            "got ",         "#",            "[x] ",          "1 of 2",
};

const log_seeds = [_][]const u8{
    "src/a.zig:3:4: error: expected type 'u8', found 'u16'\n    x = y;\n        ^\nsrc/a.zig:9:1: note: here\nerror: the following command failed\nBuild Summary: 3/5 steps succeeded; 11/12 tests passed; 1 failed\n",
    "Traceback (most recent call last):\n  File \"/home/u/p/t.py\", line 3, in <module>\n    f()\n  File \"/usr/lib/python3/x.py\", line 9, in g\nTypeError: bad\n\nRan 4 tests in 0.001s\n\nFAILED (failures=1, errors=2, skipped=1)\n",
    "error[E0308]: mismatched types\n --> src/main.rs:4:5\n  |\n4 |     x\n  |     ^ expected `u8`\n\ntest a::b ... FAILED\n\ntest result: FAILED. 3 passed; 1 failed; 0 ignored\n",
    "In file included from /usr/include/x.h:3,\n                 from a.c:1:\n/usr/include/y.h:7:3: error: unknown type name 'z'\na.c:4:1: warning: unused\nmake: *** [Makefile:3: a.o] Error 1\n",
    "--- FAIL: TestX (0.00s)\n    x_test.go:12: got 1, want 2\nFAIL\nok  \texample.com/a\t0.1s\n",
    "Tests:       1 failed, 2 passed, 3 total\n \u{2139} pass 3\n# fail 1\n 2 pass\n 1 fail\nRan 3 tests across 1 file.\n    at f (node:internal/a:1:2)\n    at g (node_modules/x.js:1:2)\n    at h (node:b:1)\n",
};

fn logOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ true, false }) |ok| if (try outcome.read(a, in, "exit 1", ok)) |l| {
        _ = outcome.split(try outcome.join(a, l), ok);
    };
    _ = errors.saysFailed(in);
    // as long as an output has to be to be shortened
    const long = try std.mem.concat(a, u8, &.{ in, "\n", in, "\nsome other line\n", in, "\n", in });
    for ([_]bool{ true, false }) |failed| if (try errors.shorten(a, long, .{ .root = root, .saved = "/tmp/out", .failed = failed })) |s| {
        if (s.len >= long.len or !std.mem.startsWith(u8, s, errors.lead)) return error.Invariant;
    };
    const f = try errors.find(a, in, root);
    for (f.all) |*b| {
        if (b.at > b.head or b.head >= b.end or b.end > f.lines.len) return error.Invariant;
        _ = try b.place(a);
        _ = try b.key(a);
    }
    _ = try squeeze.squeeze(a, in, root);
    for (std.enums.values(diagnose.Kind)) |k| for ([_]bool{ true, false }) |w| {
        const l = try diagnose.parseRecords(a, k, in, "", 1, "a.zig", root, .{ .include_warnings = w });
        if (l.len == 0) return error.Invariant; // it failed: the model is told so
        for (l) |r| if (std.unicode.utf8ValidateSlice(in) and std.mem.indexOfScalar(u8, r.key, 0xaa) != null and std.mem.indexOfScalar(u8, in, 0xaa) == null) return error.Invariant;
    };
}

test "fuzz: what compilers and tests print" {
    try fuzz.run("output", &log_seeds, .{ .words = &words }, {}, logOne);
}

const names = [_][]const u8{ "a.zig", "a.py", "a.rs", "a.go", "a.c", "a.cpp", "a.js", "a.ts", "a.java", "a.md", "a.rb", "a.lua", "a.sh", "a.gd", "a.css", "a.html", "a.toml", "a.cs", "a.swift", "a.kt", "a.php", "a.sql", "a.ex", "Makefile", "a" };
const code_words = [_][]const u8{
    "\n", "\n    ", "\n\t", "{",  "}",   "(",     ")",     ";",    "fn f() void ", "pub const A = struct ", "def f(x):", "class A:", "func f() ", "impl X for Y ", "/*", "*/", "//",   "#",      "\"\"\"", "'''",
    "`",  "\"",     "'",    "# ", "## ", "```\n", "---\n", "<!--", "-->",          "\\",                    "@x\n",      "export ",  "async ",    "=> {",          "::", "\r", "\xff", "\u{e9}", "end\n",  "--[[",
};
const code_seeds = [_][]const u8{
    "//! A file.\nconst std = @import(\"std\");\n\n/// What it does.\npub fn f(a: u8) !void {\n    if (a > 0) {\n        g();\n    }\n}\n\npub const S = struct {\n    x: u8,\n\n    fn h(s: S) u8 {\n        return s.x;\n    }\n};\n\ntest \"t\" {\n    try f(1);\n}\n",
    "\"\"\"Doc.\"\"\"\nimport os\n\n@x\nclass A(B):\n    '''About.'''\n    def f(self, x):\n        return \"\"\"a\n        b\"\"\"\n\n    async def g(self): pass\n\ndef h():\n    pass\n",
    "# Title\n\ntext\n\n## Part\n\n```sh\n# no heading\n```\n\n### Deep\n\nSetext\n===\n",
    "/* c */\nint f(int a)\n{\n\treturn a;\n}\n\nstruct x {\n\tint y;\n};\n#define Z 1\n",
};

fn sourceOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    for (names) |n| {
        const f = try outline.decls(a, n, in) orelse continue;
        for (f.all) |d| if (d.from < 1 or d.to < d.from or d.to > f.lines) {
            std.debug.print("{s}: a part from line {d} to {d} of {d}\n", .{ n, d.from, d.to, f.lines });
            return error.Invariant;
        };
        _ = try outline.write(a, n, in);
    }
    // a change of the file: half of it, as the model may write it
    const mid = std.mem.indexOfScalarPos(u8, in, in.len / 3, '\n') orelse in.len / 2;
    const to = std.mem.indexOfScalarPos(u8, in, @min(in.len, mid + 40), '\n') orelse in.len;
    const old = in[@min(mid, to)..to];
    for ([_][]const u8{ old, std.mem.trim(u8, old, " \t\n"), "    return", "" }) |o| {
        switch (try edit.apply(a, in, o, "new\n  text")) {
            .many => |m| if (m.n < 2 or m.lines[0] > m.lines[1]) return error.Invariant,
            else => {},
        }
        if (try edits.nearest(a, in, o)) |at| _ = try edits.lines(a, in, at);
        _ = try edits.between(a, in, o, "return s.x;", "x");
        _ = edit.lineOf(in, @min(mid, in.len));
    }
    const other = try std.mem.concat(a, u8, &.{ in[0..@min(mid, in.len)], "\nnew\n", in[to..] });
    const d = try edit.diff(a, in, other, 3);
    _ = try edit.moved(a, d, 7);
    _ = try edit.moved(a, in, null);
    _ = try edit.endings(a, in, true);
}

test "fuzz: source files: their outline, an edit, a difference" {
    try fuzz.run("source", &code_seeds, .{ .words = &code_words }, {}, sourceOne);
}

const pat_words = [_][]const u8{ "(", ")", "[", "]", "[^", "{", "}", "{2,3}", "{1000}", "{,}", "*", "+", "?", "*?", "|", "^", "$", ".", "\\b", "\\d", "\\w", "\\s", "\\x41", "\\u{e9}", "\\", "a", "b", "-", "(?i)", "(?:", "(?P<x>", "\u{e9}", "\xff", "[[:alpha:]]", "\\B", "a-z" };

fn patternOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cut = std.mem.indexOfScalar(u8, in, '\n') orelse in.len;
    const p = in[0..cut];
    const text = in[@min(in.len, cut + 1)..];
    for ([_]bool{ true, false }) |fold| {
        const m = try pattern.Matcher.init(a, p, fold);
        var v = try m.scratch(a);
        var from: usize = 0;
        while (m.next(&v, text, from)) |l| {
            if (l.start < from or l.end < l.start or l.end > text.len or l.start + l.at > text.len) return error.Invariant;
            from = (std.mem.indexOfScalarPos(u8, text, l.end, '\n') orelse break) + 1;
        }
    }
    _ = @import("search.zig").globs(p, text);
    _ = ignore.match(p, text);
    var r: ignore.Rules = .{ .a = a };
    try r.add(in, 0);
    for ([_]bool{ true, false }) |dir| _ = r.out("src/deep/a.o", "a.o", dir);
}

test "fuzz: patterns and .gitignore" {
    const seeds = [_][]const u8{
        "fn (\\w+)\\(\npub fn abc(x: u8) void {\n}\nfn (y)\n", "(a|b)*c$\naabbc\nabab\n\nc\n", "^\\s*[A-Z][^a-z]{2,4}\\b\n  ABC d\nXYZ\n", "*.o\n!keep.o\n/build/\nsrc/**/x\n[a-c]?\n\\#x\nfoo\\ \n", "h\u{e9}llo.*w\nh\u{e9}llo w\n",
    };
    try fuzz.run("pattern", &seeds, .{ .iters = 1000, .words = &pat_words, .slow_ms = 2000 }, {}, patternOne);
}

fn entry(comptime name: []const u8, comptime flags: u16, comptime more: []const u8, comptime pad: usize) []const u8 {
    return comptime blk: {
        const zeros: [40]u8 = @splat(0);
        const id: [20]u8 = @splat(7);
        const z: [pad]u8 = @splat(0);
        break :blk zeros ++ id ++ [2]u8{ flags >> 8, flags & 0xff } ++ more ++ name ++ z;
    };
}

fn indexOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    for ([_]usize{ 20, 32 }) |hash| {
        var x: git_index.Index = .init(ar.allocator(), in, hash);
        var n: usize = 0;
        while (try x.next()) |e| : (n += 1) {
            _ = e.isRepo();
            if (n > in.len) return error.Invariant;
        }
    }
}

test "fuzz: git's index" {
    const head = "DIRC\x00\x00\x00";
    const seeds = comptime [_][]const u8{
        head ++ "\x02\x00\x00\x00\x02" ++ entry("a.txt", 5, "", 5) ++ entry("b", 1, "", 9),
        head ++ "\x03\x00\x00\x00\x02" ++ entry("a.txt", 0x4005, "\x20\x00", 3) ++ entry("b", 1, "", 9),
        head ++ "\x04\x00\x00\x00\x03" ++ entry("a.txt", 0x4005, "\x20\x00\x00", 1) ++ entry("b.txt", 5, "\x05", 1) ++ entry("", 0x4005, "\x20\x00", 0),
    };
    try fuzz.run("git_index", &seeds, .{ .iters = 2000 }, {}, indexOne);
}
