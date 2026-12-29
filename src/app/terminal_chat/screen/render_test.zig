//! Tests of render.zig.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const Places = @import("../permissions/places.zig").Places;
const render = @import("render.zig");
const Renderer = render.Renderer;
const renderAs = render.renderAs;
const seen = render.seen;
const visible = render.visible;

fn renderChunks(a: std.mem.Allocator, src: []const u8, chunk: usize, color: bool) ![]u8 {
    return renderAs(a, src, chunk, .{ .out = undefined, .color = color, .width = 24 });
}

fn expectSeen(want: []const u8, src: []const u8, width: usize) !void {
    const a = std.testing.allocator;
    const got = try seen(a, src, width);
    defer a.free(got);
    try std.testing.expectEqualStrings(want, got);
}

const sample =
    "# Título\nSome **bold** and `côde` text that is *long* enough to wrap twice here.\n" ++
    "- one 日本語\n12. two\n> quoted line that goes on and on\n```zig\nconst x = \"**no bold**\";\n```\n* * end*\n" ++
    "| a | `b|c` |\n|---|--:|\n| 1 | [x](http://y.z) |\n```mermaid\ngraph TD\nA --> B\n```\nafter \\*this\\* 2*3 snake_case ~~no~~\n\n\n---\n- [x] done\n";

test "output does not depend on how the stream is split, UTF-8 included" {
    const a = std.testing.allocator;
    const whole = try renderChunks(a, sample, sample.len, true);
    defer a.free(whole);
    for ([_]usize{ 1, 2, 3, 5, 7 }) |n| {
        const got = try renderChunks(a, sample, n, true);
        defer a.free(got);
        try std.testing.expectEqualStrings(whole, got);
    }
    try std.testing.expect(std.unicode.utf8ValidateSlice(whole));
}

test "markdown styling, code fences and wrapping" {
    const a = std.testing.allocator;
    const out = try renderChunks(a, sample, 1, true);
    defer a.free(out);
    const vis = try visible(a, out);
    defer a.free(vis);
    for ([_][]const u8{ "\n  const x = \"**no bold**\n  \";\n", "- one 日本語", "12. two", "  quoted line that goes\n  on and on\n", "✓ done", "after *this* 2*3", "snake_case no", "a              b|c\n──────────────────\n1   x (http://y.z)\n\n┌───┐\n│ A │\n└─┬─┘\n  ▼\n┌───┐\n│ B │\n└───┘\n\nafter" }) |x|
        if (std.mem.indexOf(u8, vis, x) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ x, vis });
            return error.TestUnexpectedResult;
        };
    for ([_][]const u8{ "**bold**", "```", "# ", "\n\n\n", "](" }) |x| try std.testing.expect(std.mem.indexOf(u8, vis, x) == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1mbold") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[3mlong") != null);
    var lines = std.mem.splitScalar(u8, vis, '\n');
    while (lines.next()) |l| try std.testing.expect(text.width(l) <= 24);
}

test "emphasis: what is text stays text, and a wrapped word keeps its style" {
    try expectSeen("2 * 3 * 4, a*b, f(*args), x_y_z, ** no **, `\n", "2 * 3 * 4, a*b, f(\\*args), x_y_z, ** no **, `\n", 80);
    try expectSeen("both, one, code *x* and C:\\dir\n", "***both***, _one_, ``code *x*`` and C:\\dir\n", 80);
    try expectSeen("[1] and [a](b\n", "[1] and [a](b\n", 80);
    try expectSeen("a.md, y.z (http://x.w/y.z)\n", "[a.md](docs/a.md), [y.z](http://x.w/y.z)\n", 80);
    const a = std.testing.allocator;
    const out = try renderAs(a, "aaaa **bbbb cccc** d\n", 1, .{ .out = undefined, .width = 9 });
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n\x1b[0m\x1b[1mcccc") != null);
}

test "an emoji with its sign, its colour or its family counts as it is drawn" {
    const a = std.testing.allocator;
    const src = "one ⚠️ two ✔️ three 👨‍👩‍👧 four 👍🏽 five ℹ️ six ❤️ seven ▶️ eight ⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️\n";
    for (10..40) |w| {
        const out = try renderAs(a, src, 1, .{ .out = undefined, .width = w });
        defer a.free(out);
        const v = try visible(a, out);
        defer a.free(v);
        var it = std.mem.splitScalar(u8, v, '\n');
        while (it.next()) |l| {
            try std.testing.expect(text.width(l) <= w);
            try std.testing.expect(!std.mem.startsWith(u8, l, "\u{fe0f}") and !std.mem.startsWith(u8, l, "\u{200d}"));
        }
    }
    try expectSeen("a    b\n──────\n⚠️   x\nok   y\n", "| a | b |\n|---|---|\n| ⚠️ | x |\n| ok | y |\n", 40);
}

test "long words break at the width; list items wrap with a hanging indent" {
    try expectSeen("see\n" ++ "xxxxxxxxxxxxxxxxxxxxxxxx" ++ "\n" ++ "xxxxxx" ++ " ok\n" ++
        "- a list item that is\n  long enough to wrap\n  - two\n", "see " ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ " ok\n- a list item that is long enough to wrap\n  - two\n", 24);
}

test "code between tildes is code, a fence's long line goes with it, and code in one line is no fence" {
    try expectSeen("a\n\n  # no heading\n  ```\n\nb\n", "a\n~~~python\n# no heading\n```\n~~~\nb\n", 40);
    try expectSeen("  x\n", "```python title=\"a name of a file that is longer than what is looked at.py\"\nx\n```\n", 40);
    try expectSeen("ls -l and no\n", "```ls -l``` and ~~no~~\n", 40);
}

test "a table of many columns loses none" {
    const a = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..3) |row| {
        for (0..50) |i| try if (row == 1) src.appendSlice(a, "|-") else src.print(a, "|{d}", .{i});
        try src.appendSlice(a, "|\n");
    }
    const got = try seen(a, src.items, 400);
    defer a.free(got);
    for (0..50) |i| {
        var b: [8]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, got, try std.fmt.bufPrint(&b, "{d}", .{i})) != null);
    }
}

test "one blank line between blocks, none at the top or the end; the margin holds" {
    const a = std.testing.allocator;
    const out = try renderAs(a, "\n\nintro\n# Head\ntext\n\n\n\nmore\n```\ncode\n```\nend\n\n\n", 4, .{ .out = undefined, .width = 40, .margin = 2 });
    defer a.free(out);
    const vis = try visible(a, out);
    defer a.free(vis);
    try std.testing.expectEqualStrings("  intro\n\n  Head\n  text\n\n  more\n\n    code\n\n  end\n", vis);
}

test "a table's columns line up, wrap when they must, and align right" {
    try expectSeen(
        "name                      value\n───────────────────────────────\nx                            42\na fairly long cell here      99\n",
        "| name | value |\n| --- | ---: |\n| x | 42 |\n| a fairly long cell here | 99 |\n",
        60,
    );
    try expectSeen(
        "name            value\n─────────────────────\nx                  42\n\na fairly long      99\ncell here\n\nafter\n",
        "| name | value |\n| --- | --- |\n| x | 42 |\n| a fairly long cell here | 99 |\nafter\n",
        21,
    );
}

test "a mermaid block is a picture, one that is not known or not closed is there too, and a table goes on behind an empty line" {
    try expectSeen("a\n\n┌───┐\n│ X │\n└─┬─┘\n  ▼\n┌───┐\n│ Y │\n└───┘\n\nb\n", "a\n```mermaid\ngraph TD\n  X --> Y\n```\nb\n", 40);
    try expectSeen("┌───┐\n│ X │\n└───┘\n\nIt broke off here: something may be missing.\n", "~~~Mermaid\ngraph TD\nX", 50);
    try expectSeen("a\n\n  gitGraph\n    commit\n\nb\n", "a\n```mermaid\ngitGraph\n  commit\n```\nb\n", 40);
    try expectSeen("a   b\n─────\n1   2\n3   4\n\nc\n", "| a | b |\n|---|---|\n| 1 | 2 |\n\n| 3 | 4 |\nc\n", 40);
}

test "a code block is set in, has no bar and no label, and long lines stay inside" {
    const a = std.testing.allocator;
    const out = try renderAs(a, "```py\nx = 'aaaaaaaaaaaaaaaaaaaaaaaaaaa'\n\n```\n", 5, .{ .out = undefined, .width = 24, .margin = 2 });
    defer a.free(out);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    var n: usize = 0;
    while (rows.next()) |l| : (n += 1) {
        try std.testing.expect(std.mem.startsWith(u8, l, "    ") and std.mem.indexOf(u8, l, "│") == null);
        const v = try visible(a, l);
        defer a.free(v);
        try std.testing.expect(text.width(v) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 3), n); // two rows for the long line, the empty line
}

test "a code word that a click opens is blue, a command that is there to be run is bold, and no other is anything" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "p/shelf");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/shelf/store.py", .data = "x\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "p", a);
    defer a.free(root);
    const at: Places = .{ .io = io, .root = root, .home = "/nonexistent/home" };
    const src = "# H `shelf/store.py`\nThe check in `shelf/store.py:3` is wrong, `is_late` and **`npm test`** say so,\n`gone/x.py` too. Run `npm run dev` in `shelf/`, then `make -j4 all`.\n\n| h |\n|---|\n| `shelf/store.py` |\n";
    for ([_][3]u8{ .{ 20, 20, 20 }, .{ 250, 250, 250 } }) |bg| for ([_]usize{ 148, 60 }) |cols| for ([_]bool{ false, true }) |flows| {
        const th = theme.from(bg, true);
        const got = try renderAs(a, src, 3, .{ .out = undefined, .width = cols, .th = &th, .files = &at, .flows = flows });
        defer a.free(got);
        errdefer std.debug.print("{s}\n", .{got});
        for ([_][]const u8{ "shelf/store.py", "shelf/store.py:3", "shelf/" }) |w| {
            const want = try std.mem.concat(a, u8, &.{ theme.code, w, theme.reset });
            defer a.free(want);
            try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
        }
        // (each further row of a colour begins with it again: only in rows of 60, and no name here is cut)
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, got, theme.code));
        for ([_][]const u8{ theme.bold ++ "npm run", theme.bold ++ "npm test", theme.bold ++ "make -j4" }) |w| try std.testing.expect(std.mem.indexOf(u8, got, w) != null);
        try std.testing.expect(std.mem.indexOf(u8, got, theme.reset ++ "is_late") == null and std.mem.indexOf(u8, got, "wrong, is_late and ") != null);
        // the words are the same as without any of it, however they came in
        const plain = try renderAs(a, src, 5, .{ .out = undefined, .width = cols, .th = &th, .flows = flows });
        defer a.free(plain);
        const v1 = try visible(a, got);
        defer a.free(v1);
        const v2 = try visible(a, plain);
        defer a.free(v2);
        try std.testing.expectEqualStrings(v2, v1);
        try std.testing.expect(std.mem.indexOf(u8, plain, theme.code) == null);
    };
    // one that never ends, one that is longer than what is held, and backticks in it
    try expectSeen("a b c\nd\n", "a `b c\nd\n", 80);
    try expectSeen("x a`b c y\n", "x ``a`b c`` y\n", 80);
    const long = "`" ++ @as([700]u8, @splat('z')) ++ "` y";
    const l = try renderAs(a, long, 7, .{ .out = undefined, .width = 1000, .files = &at });
    defer a.free(l);
    try std.testing.expect(std.mem.indexOf(u8, l, &@as([700]u8, @splat('z'))) != null);
}

test "the first line of prose has the mark in its margin, code and tables have none" {
    const a = std.testing.allocator;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "one two three four\n\nfive\n", "● one two\n  three\n  four\n\n  five\n" },
        .{ "# H\ntext\n", "● H\n  text\n" },
        .{ "- a\n- b\n", "● - a\n  - b\n" },
        .{ "```\nx\n```\ny\n", "    x\n\n  y\n" },
        .{ "| a |\n|---|\n| b |\n", "  a\n  ─\n  b\n" },
    }) |c| {
        const out = try renderAs(a, c[0], 3, .{ .out = undefined, .width = 11, .margin = 2, .mark = "● " });
        defer a.free(out);
        const v = try visible(a, out);
        defer a.free(v);
        try std.testing.expectEqualStrings(c[1], v);
    }
}

test "a heading stands on its text, and prose takes the width it is given" {
    const a = std.testing.allocator;
    const w = "word word word word word word word word word word ";
    const out = try renderAs(a, "## H\n\ntext\n\n" ++ w ++ w ++ w ++ w ++ "\n", 7, .{ .out = undefined, .width = 150 });
    defer a.free(out);
    const v = try visible(a, out);
    defer a.free(v);
    try std.testing.expect(std.mem.startsWith(u8, v, "H\ntext\n\n"));
    var it = std.mem.splitScalar(u8, v, '\n');
    var most: usize = 0;
    while (it.next()) |l| most = @max(most, text.width(l));
    try std.testing.expect(most > 140 and most <= 150);
}

test "without color the text passes through untouched" {
    const a = std.testing.allocator;
    const out = try renderChunks(a, sample, 3, false);
    defer a.free(out);
    try std.testing.expectEqualStrings(sample, out);
}

test "terminal controls in model text are dropped, with color or without" {
    const a = std.testing.allocator;
    const src = "a\x1b]52;c;ZXZpbA==\x07b\rc\x7f\td\n";
    for ([_]bool{ true, false }) |color| {
        const out = try renderChunks(a, src, 2, color);
        defer a.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "]52") != null); // the text stays
        try std.testing.expect(std.mem.indexOfAny(u8, out, "\x07\r\x7f") == null);
        if (!color) try std.testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
    }
}

test "signs that turn the reading direction are dropped: a command must read as what it runs" {
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |color| for ([_]usize{ 1, 2, 3, 64 }) |chunk| {
        const out = try renderChunks(a, "rm \u{202e}txt.sh \u{2066}x\u{2069} \u{2026}שלום\u{200f}\n", chunk, color);
        defer a.free(out);
        for ([_][]const u8{ "\u{202e}", "\u{2066}", "\u{2069}" }) |x| try std.testing.expect(std.mem.indexOf(u8, out, x) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\u{2026}שלום\u{200f}") != null);
    };
}

test "a space at the edge before a change of style is no column too many" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = 12 };
    try r.feed("one two four `code`\n\n \u{1f600}abcdefghijklmnopqrstuvwxyz\n");
    try r.finish();
    var it = std.mem.splitScalar(u8, out.written(), '\n');
    while (it.next()) |l| try std.testing.expect(Renderer.shown(l) <= 12);
}

test "C1 controls in UTF-8 (OSC, CSI as U+009D, U+009B) are dropped, at any split" {
    const a = std.testing.allocator;
    const src = "x\xc2\x9d52;c;ZXZpbA==\xc2\x9c y\xc2\x9b2J \xc3\xa9\xc2\xa0z\n";
    for ([_]bool{ true, false }) |color| for ([_]usize{ 1, 2, 3, 64 }) |chunk| {
        const out = try renderChunks(a, src, chunk, color);
        defer a.free(out);
        for ([_][]const u8{ "\xc2\x9d", "\xc2\x9c", "\xc2\x9b" }) |c| try std.testing.expect(std.mem.indexOf(u8, out, c) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "52;c;") != null and std.mem.indexOf(u8, out, "2J") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\xc3\xa9\xc2\xa0z") != null); // é and NBSP stay
    };
}

fn renderAt(a: std.mem.Allocator, src: []const u8, width: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = width, .markdown = false, .base = "\x1b[2;3m" };
    for (src) |b| try r.feed(&.{b});
    try r.finish();
    return out.toOwnedSlice();
}

test "thinking wraps at word boundaries; wide characters and escapes keep the columns" {
    const a = std.testing.allocator;
    const src = "思考は日本語で続きます、とても長い文です。 then English words 🙂🙂 mixed in, " ++
        "an escape \x1b[31mred\x1b[0m and a\rcarriage return, e\u{301}tude.";
    for ([_]usize{ 12, 17, 30 }) |w| {
        const out = try renderAt(a, src, w);
        defer a.free(out);
        // only the renderer's own styles: the model's ESC was dropped
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[31m") == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, out, '\r') == null);
        const vis = try visible(a, out);
        defer a.free(vis);
        try std.testing.expect(std.mem.indexOf(u8, vis, "red") != null);
        var lines = std.mem.splitScalar(u8, vis, '\n');
        while (lines.next()) |l| {
            try std.testing.expect(text.width(l) <= w);
            try std.testing.expect(!std.mem.startsWith(u8, l, " ")); // breaks eat the space
        }
    }
}

test "a narrower width takes effect mid-stream" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = 60, .markdown = false };
    try r.feed("one two three four five six seven eight nine ten\n");
    r.width = 12;
    try r.feed("one two three four five six seven eight nine ten");
    try r.finish();
    const vis = try visible(a, out.written());
    defer a.free(vis);
    var lines = std.mem.splitScalar(u8, vis, '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) if (n >= 1) try std.testing.expect(text.width(l) <= 12);
    try std.testing.expect(n >= 6);
}
