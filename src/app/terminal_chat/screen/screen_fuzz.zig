//! Fuzz targets for what the chat draws and what is typed into it: text of the model, of tools
//! and of web pages must not drive the terminal, may be split anywhere, and stays in its width.
const std = @import("std");
const fuzz = @import("../../../tests/broken_input/fuzz.zig");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const cells = @import("cells.zig");
const highlight = @import("highlight.zig");
const keys = @import("../typing/keys.zig");
const Renderer = @import("render.zig").Renderer;
const Screen = @import("screen.zig").Screen;
const Editor = @import("../typing/editor.zig").Editor;
const History = @import("../typing/history.zig").History;
const Allocator = std.mem.Allocator;

const words = [_][]const u8{
    "# ",                     "## ",       "- ",                                          "1. ",                 "> ",       "```",      "```zig\n",      "```mermaid\ngraph LR\nA-->B{b}\n", "```mermaid\npie\n\"a\":1\n```\n", "~~~",           "`",                  "``",                     "*",       "**",    "***",    "_",     "__",         "~~",       "|",
    "| a | b |\n|---|:-:|\n", "| c ",      "[a](",                                        "https://a.example/x", ")",        "](",       "![",            "<b>",                              "\n",                              "\n\n",          "\r\n",               "\t",                     " ",       "    ",  "\\",     "---\n", "- [ ] ",     "word",     "aVeryLongWordThatHasNoSpaceInItAndGoesOnForLongerThanAnyWindowIsWide",
    "\u{65e5}\u{672c}",       "\u{1f600}", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", "\u{1f1e9}\u{1f1ea}",  "e\u{301}", "\u{202e}", "\u{200b}",      "\u{fe0f}",                         "\x1b" ++ "[31m",                  "\x1b" ++ "[0m", "\x1b]52;c;QQ==\x07", "\x1b]8;;http://x\x1b\\", "\x1b[2J", "\x1bP", "\x1b\\", "\x9b",  "\xc2\x9b2J", "\xc2\x9d", "\x07",
    "\x00",                   "\x7f",      "\xff",                                        "\xf0\x9f",            "\xe2\x80", "\x1b]z",   "\x1b[1;2;3;1z", "\x1b[",
};

const seeds = [_][]const u8{
    "So:\n\n```mermaid\nflowchart TD\n  A[One] -->|yes| B{Two?}\n  B -.-> A\n```\n\n| a | b |\n|---|---|\n| 1 | a longer cell than the others |\n\nlast\n",
    "# Title\n\nSome **bold** and *it* and `code` with a [link](https://a.example/x_(y)).\n\n- one\n- two that is long enough to be wrapped at a small width\n  - in it\n\n```zig\nconst x = \"a // b\"; // note\n```\n\n> quoted\n\n| a | b |\n|---|--:|\n| 1 | \u{65e5}\u{672c} |\n\nlast",
    "1. a\n2. b\n\n~~~diff\n-old\n+new\n~~~\ntext \u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467} and \\*no\\* ***x*** ~~y~~ `` a`b ``\n",
    "\x1b" ++ "[31mred\x1b" ++ "[0m \x1b]0;title\x07plain\r\nline\tx\n",
};

/// Only colours and links of ours, and of `flows` the marks for the screen.
fn tame(s: []const u8, flows: bool) !void {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b == 0x1b) {
            if (i + 1 >= s.len) return error.Invariant;
            if (s[i + 1] == ']') { // a link, or (`flows`) a block's mark
                if (!std.mem.startsWith(u8, s[i..], "\x1b]8;") and !(flows and std.mem.startsWith(u8, s[i..], Screen.block))) return bad(s, i);
                i += 2;
                while (i < s.len and s[i] != 0x07 and !std.mem.startsWith(u8, s[i..], "\x1b\\")) : (i += 1) {}
                if (i >= s.len) return bad(s, i);
                i += if (s[i] == 0x07) 1 else 2;
                continue;
            }
            if (s[i + 1] != '[') return bad(s, i);
            i += 2;
            while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == ';' or s[i] == ':')) i += 1;
            if (i >= s.len or (s[i] != 'm' and !(flows and s[i] == 'z'))) return bad(s, i);
        } else if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) return bad(s, i);
        if (b == 0xc2 and i + 1 < s.len and text.c1(s[i + 1])) return bad(s, i);
        if (i + 3 <= s.len and text.turns(s[i..][0..3])) return bad(s, i);
        i += 1;
    }
}

fn bad(s: []const u8, i: usize) error{Invariant} {
    std.debug.print("at {d}: {f}\n", .{ i, std.ascii.hexEscape(s[i -| 40..@min(s.len, i + 20)], .lower) });
    return error.Invariant;
}

fn drawn(a: Allocator, in: []const u8, step: usize, r_: Renderer) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var r = r_;
    r.out = &out.writer;
    r.gpa = a;
    var i: usize = 0;
    while (i < in.len) : (i += step) try r.feed(in[i..@min(in.len, i + step)]);
    try r.finish();
    return out.written();
}

fn wide(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = (std.mem.indexOfScalarPos(u8, s, i, 'm') orelse s.len - 1) + 1;
            continue;
        }
        const j = text.next(s, i);
        w += text.seqWidth(s[i..j]);
        i = j;
    }
    return w;
}

fn markdownOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const h = std.hash.Wyhash.hash(1, in);
    const width = 12 + h % 90;
    for ([_]Renderer{
        .{ .out = undefined, .width = width, .margin = 2, .mark = "* " },
        .{ .out = undefined, .width = width, .markdown = false, .base = "\x1b" ++ "[2m" },
        .{ .out = undefined, .width = width, .color = false },
        .{ .out = undefined, .width = width, .flows = true, .margin = 2 },
    }) |r| {
        const whole = try drawn(a, in, @max(1, in.len), r);
        try tame(whole, r.flows);
        for ([_]usize{ 1, 1 + (h >> 8) % 7 }) |k| if (!std.mem.eql(u8, whole, try drawn(a, in, k, r))) return error.Invariant;
        if (!r.color or r.flows or std.mem.indexOf(u8, whole, "\x1b]8;") != null) continue;
        var it = std.mem.splitScalar(u8, whole, '\n');
        while (it.next()) |l| if (std.mem.indexOfScalar(u8, l, '\t') == null and wide(l) > width) {
            std.debug.print("{d} columns of {d}: {s}\n", .{ wide(l), width, l });
            return error.Invariant;
        };
    }
}

test "fuzz: Markdown on the screen" {
    try fuzz.run("markdown", &seeds, .{ .iters = 400, .words = &words }, {}, markdownOne);
}

fn textOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const safe = try std.fmt.allocPrint(a, "{f}", .{text.safe(in)});
    if (!std.unicode.utf8ValidateSlice(safe) or std.mem.indexOfScalar(u8, safe, 0x1b) != null) return error.Invariant;
    try tame(safe, false);
    if (!std.unicode.utf8ValidateSlice(try text.utf8Clean(a, in))) return error.Invariant;
    if (!std.mem.startsWith(u8, in, text.completePrefix(in))) return error.Invariant;
    for ([_][]const u8{ in, safe }) |s| {
        // there and back over the same characters
        var i: usize = 0;
        while (i < s.len) {
            const j = text.next(s, i);
            if (j <= i or j > s.len) return error.Invariant;
            if (s.ptr == safe.ptr and s.len < 256 and text.prev(s, j) != i) return error.Invariant;
            i = j;
        }
        for ([_]usize{ 0, 1, 2, 7, 40 }) |w| {
            var b: [400]u8 = undefined;
            const cut = wrap.truncate(&b, s, w);
            if (s.ptr == safe.ptr and text.width(cut) > w) return error.Invariant;
            var rows: [3][]const u8 = undefined;
            _ = wrap.tail(s, w, &rows);
            var at: std.ArrayList(usize) = .empty;
            if (w > 1) {
                try wrap.starts(a, &at, s, w);
                for (at.items[1..], at.items[0 .. at.items.len - 1]) |x, y| if (x < y) return error.Invariant;
                _ = wrap.rowOf(at.items, s.len / 2);
            }
        }
        var t: [300]u8 = undefined;
        const title = @import("title.zig").clean(&t, s, 60);
        for (title) |c| if (c < 0x20 or c == 0x7f) return error.Invariant;
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |l| for ([_][]const u8{ "zig", "py", "sql", "json", "diff", "" }) |lang| {
            var h: highlight.Iterator = .{ .line = l, .lang = .of(lang) };
            var n: usize = 0;
            while (h.next()) |p| : (n += p.s.len) if (p.s.len == 0) return error.Invariant;
            if (n != l.len) return error.Invariant;
        };
    }
    _ = try @import("../typing/clip.zig").codeBlocks(a, in);
    _ = try @import("../typing/outside.zig").clean(a, in);
    _ = try @import("../subagents/does.zig").line(a, in);
    _ = @import("../subagents/does.zig").command(in);
    var o: std.ArrayList(u8) = .empty;
    try cells.Style.plainOf(a, &o, in);
}

test "fuzz: text for the terminal: made safe, cut, wrapped" {
    try fuzz.run("terminal_text", &seeds, .{ .iters = 1000, .words = &words }, {}, textOne);
}

/// Where the line at `i` ends, or the next one: a block's mark can hold line breaks of its own.
fn lineEnd(s: []const u8, from: usize, i_: usize) usize {
    var i = from;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "\x1b]")) {
            i = (std.mem.indexOfScalarPos(u8, s, i, 0x07) orelse return s.len) + 1;
            continue;
        }
        i += 1;
        if (s[i - 1] == '\n' and i >= i_) return i;
    }
    return s.len;
}

/// The rows after pieces, other widths and marks are those of a screen that was so from the start.
fn screenOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var rng: std.Random.DefaultPrng = .init(std.hash.Wyhash.hash(2, in));
    const r = rng.random();
    const flow = try drawn(a, in, @max(1, in.len), .{ .out = undefined, .width = 80, .flows = true, .margin = 2 });
    var s: Screen = .{ .gpa = gpa, .width = 30 + r.uintLessThan(usize, 60) };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(gpa);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    var pen: cells.Pen = .{};
    const high = 12;
    // whole lines, as the renderer writes them
    var i: usize = 0;
    while (i < flow.len) {
        const to = lineEnd(flow, i, i + r.uintLessThan(usize, 200));
        try s.add(flow[i..to], &past);
        i = to;
        switch (r.uintLessThan(u8, 6)) {
            0 => s.scroll(r.intRangeAtMost(isize, -20, 20), high),
            1 => {
                try s.resize(4 + r.uintLessThan(usize, 90));
                pen = .{};
            },
            2 => s.mark = .{ s.spot(r.uintLessThan(u8, high), r.uintLessThan(usize, 40)), s.spot(r.uintLessThan(u8, high), r.uintLessThan(usize, 40)) },
            3 => s.grow(s.spot(r.uintLessThan(u8, high), r.uintLessThan(usize, 40)), r.boolean()),
            else => {},
        }
        for (s.rows.items) |x| if (x.line > x.from or x.from > x.to or x.to > s.b.items.len) {
            std.debug.print("a row from {d} ({d}) to {d}, of {d}\n", .{ x.from, x.line, x.to, s.b.items.len });
            return error.Invariant;
        };
        o.clearRetainingCapacity();
        try s.draw(&o, &pen, high);
        _ = try s.taken(a);
        _ = try s.linkAt(a, s.spot(r.uintLessThan(u8, high), r.uintLessThan(usize, 40)));
        if (s.total() > 0 and s.rows.items.len > 0 and s.rows.items[s.rows.items.len - 1].to > s.b.items.len) return error.Invariant;
    }
    // the rows are those of a screen that had this width from the start
    var t: Screen = .{ .gpa = gpa, .width = s.width };
    defer t.deinit();
    try t.b.appendSlice(gpa, s.b.items);
    if (t.b.items.len > 0) try t.resize(s.width);
    if (t.rows.items.len != s.rows.items.len) {
        std.debug.print("{d} rows, and {d} of a new one, {d} columns\n", .{ s.rows.items.len, t.rows.items.len, s.width });
        return error.Invariant;
    }
    for (s.rows.items, t.rows.items) |x, y| if (!std.meta.eql(x, y)) return error.Invariant;
}

test "fuzz: the chat's screen: drawn in pieces, scrolled, marked, made wider" {
    try fuzz.run("screen", &seeds, .{ .iters = 300, .words = &words }, {}, screenOne);
}

const typed = [_][]const u8{
    "\x1b",                       "\x1b[",    "\x1b[A", "\x1b[B", "\x1b[C",                         "\x1b[D",               "\x1b[1;5C", "\x1b[1;5D", "\x1b[3~", "\x1b[200~", "\x1b[201~", "\x1b[<0;5;5M", "\x1b[<64;1;1M", "\x1b[<0;0;0m", "\x1b[13;2u", "\x1b[97;5u", "\x1b[?997;1n", "\x1b]11;rgb:0/0/0\x07", "\x1bO", "\x1bOH", "\x1b[999999999999;5~",
    "\x01",                       "\x02",     "\x05",   "\x06",   "\x0b",                           "\x0c",                 "\x0e",      "\x10",      "\x12",    "\x15",      "\x17",      "\x19",         "\x1a",          "\x1f",         "\x7f",       "\t",         "\r",           "\n",                    "a",     "word ",  "\u{65e5}",
    "\u{1f468}\u{200d}\u{1f469}", "e\u{301}", "\xc2",   "\xff",   "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n", "[pasted 1: 10 lines]",
};

fn keysOne(_: void, gpa: Allocator, in: []const u8) !void {
    var hist: History = .init(gpa, 20);
    defer hist.deinit();
    try hist.add("an older line");
    try hist.add("two\nrows of \u{65e5}\u{672c}");
    var e: Editor = .init(gpa, &hist);
    defer e.deinit();
    e.width = 20;
    for (in) |b| {
        _ = try e.feed(b);
        const s = e.buf.items;
        if (s.len > 1 << 20) break; // (what was cut can be put in twice, and cut again)
        if (e.cur > s.len or !std.unicode.utf8ValidateSlice(s) or (e.cur < s.len and s[e.cur] & 0xc0 == 0x80)) {
            std.debug.print("the cursor at {d} of {f}\n", .{ e.cur, std.ascii.hexEscape(s, .lower) });
            return error.Invariant;
        }
    }
    _ = e.parser.timeout();
    gpa.free(try e.full(gpa));
    var p: keys.Parser = .{};
    _ = p.alone(in, true);
}

test "fuzz: keys, pastes and answers of the terminal, into the line" {
    const s = [_][]const u8{ "hello w\x1b[D\x1b[D\x7f\x15\x19", "\x1b[200~a\nb\nc\nd\ne\nf\ng\nh\ni\nj\x1b[201~ and\x1a\x1a", "\x12two\x12\r", "\x1b[A\x1b[A\x1b[Bx\x17\x1b[1;5D\x0b" };
    try fuzz.run("keys", &s, .{ .iters = 1500, .words = &typed }, {}, keysOne);
}
