//! Tests of screen.zig.
const std = @import("std");
const text = @import("text.zig");
const cells = @import("cells.zig");
const theme = @import("theme.zig");
const Renderer = @import("render.zig").Renderer;
const screen = @import("screen.zig");
const Allocator = screen.Allocator;
const edge = screen.edge;
const Flow = screen.Flow;
const Spot = screen.Spot;
const Lay = screen.Lay;
const Screen = screen.Screen;
const seq = screen.seq;

test "screen: what is written, scrolled and resized shows as it would in the terminal" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 10 };
    defer s.deinit();
    var f: cells.Fake = try .init(a, 10, 12);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: *cells.Fake, w: *std.ArrayList(u8), h: usize, want: []const u8) !void {
            var pen: cells.Pen = .{};
            w.clearRetainingCapacity();
            try x.draw(w, &pen, h);
            try y.feed(w.items);
            const l = try y.a.alloc([]const u8, h);
            for (l, 0..) |*r, i| r.* = try y.line(i);
            try std.testing.expectEqualStrings(want, try std.mem.join(y.a, "|", l));
            const n = w.items.len;
            try x.draw(w, &pen, h); // nothing changed: nothing is written
            try std.testing.expectEqual(n, w.items.len);
        }
    };
    try s.add("one\ntwo\n", &past);
    try T.see(&s, &f, &o, 5, "one|two|||");
    try s.add("three", &past);
    try T.see(&s, &f, &o, 5, "one|two|three||");
    try s.add(" four five\n", &past);
    try T.see(&s, &f, &o, 5, "one|two|three four| five|");
    try s.add("\x1b[31mred\nstill\x1b[0m\nend\n", &past);
    try T.see(&s, &f, &o, 5, " five|red|still|end|");
    try T.see(&s, &f, &o, 3, "still|end|"); // the box under it grew
    try T.see(&s, &f, &o, 6, "three four| five|red|still|end|");
    s.scroll(-2, 4);
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    try std.testing.expectEqual(@as(usize, 2), s.below(4));
    try s.add("new\n", &past); // it stays where it is
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    s.scroll(-99, 4);
    try T.see(&s, &f, &o, 4, "one|two|three four| five");
    s.scroll(99, 4);
    try T.see(&s, &f, &o, 4, "still|end|new|");
    try s.resize(5);
    f = try .init(a, 5, 12);
    try T.see(&s, &f, &o, 9, "two|three| four| five|red|still|end|new|");
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
    // a colour that goes on is in the next line too
    try std.testing.expect(std.mem.indexOf(u8, s.b.items, "\x1b[31mred\x1b[0m\n\x1b[31mstill") != null);
}

test "screen: lines are wrapped by what they are, again in another window, and copied without what is ours" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const []const u8) !void {
            var f: cells.Fake = try .init(y, x.width, want.len + 1); // (an empty row stands under them)
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, want.len + 1);
            try f.feed(o.items);
            for (want, 0..) |w, i| try std.testing.expectEqualStrings(w, try f.line(i));
        }
        fn copied(x: *Screen, y: Allocator, from: Spot, to: Spot) ![]const u8 {
            x.mark = .{ from, to };
            defer x.mark = null;
            return x.taken(y);
        }
    };
    const text_ = try std.fmt.allocPrint(a, "{f}  - the quick brown fox  jumps\n" ++ "{f}  \x1b[2m│\x1b[0m make --one=1 --two=2\n" ++
        "{f}  日本語日本語日本語\n" ++ "{f}  12 +\x1b[32mxxxxxxxxxxxxxxxx", .{
        Flow{ .own = 2, .hang = 4, .most = 90 }, Flow{ .own = 4, .hang = 4, .cut = true }, Flow{ .own = 2, .hang = 2, .most = 90 }, Flow{ .own = 6, .hang = 6, .cut = true },
    });
    var at: usize = 0;
    while (at < text_.len) { // (a line that grows is wrapped anew)
        const n = if (text_[at] == 0x1b) seq(text_[at..]) else text.next(text_, at) - at;
        try s.add(text_[at..][0..n], &past);
        at += n;
    }
    try T.see(&s, a, &.{ "  - the quick brown", "    fox  jumps", "  │ make --one=1 --t", "  │ wo=2", "  日本語日本語日本", "  語", "  12 +xxxxxxxxxxxxxx", "      xx" });
    try std.testing.expectEqualStrings("- the quick brown fox  jumps\nmake --one=1 --two=2\n日本語日本語日本語\nxxxxxxxxxxxxxxxx", try T.copied(&s, a, .{ .row = 0, .col = 0 }, .{ .row = 7, .col = 20 }));
    try std.testing.expectEqualStrings("--two", try T.copied(&s, a, .{ .row = 2, .col = 17 }, .{ .row = 3, .col = 6 }));
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(std.testing.allocator);
    try s.everything(&whole);
    try std.testing.expectEqualStrings("  - the quick brown fox  jumps\n  \x1b[2m│\x1b[0m make --one=1 --two=2\n  日本語日本語日本語\n  12 +\x1b[32mxxxxxxxxxxxxxxxx", whole.items);
    s.grow(.{ .row = 3, .col = 5 }, true);
    try std.testing.expectEqualStrings("make --one=1 --two=2", try s.taken(a));
    s.mark = null;
    try s.resize(40);
    try T.see(&s, a, &.{ "  - the quick brown fox  jumps", "  │ make --one=1 --two=2", "  日本語日本語日本語", "  12 +xxxxxxxxxxxxxxxx" });
    try s.resize(16);
    try T.see(&s, a, &.{ "  - the quick", "    brown fox", "    jumps", "  │ make --one=1", "  │  --two=2", "  日本語日本語", "  日本語", "  12 +xxxxxxxxxx", "      xxxxxx" });
    // the tone of a line goes to the edge in each of its rows, also of a wider window
    s.b.clearRetainingCapacity();
    s.rows.clearRetainingCapacity();
    s.style.clearRetainingCapacity();
    try s.resize(10);
    try s.add(try std.fmt.allocPrint(a, "{f}\x1b[48;5;236m\x1b[4X  one two six\x1b[0m\n", .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    var f: cells.Fake = try .init(a, 10, 2);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var pen: cells.Pen = .{};
    s.scroll(-1, 2);
    try s.draw(&o, &pen, 2);
    try f.feed(o.items);
    for (0..2) |y| for (f.row(y)) |c| try std.testing.expect(c.style.bg != 0);
    try std.testing.expectEqualStrings("  six", try f.line(1));
}

test "screen: in a window of another size a chat looks as if it had been written there" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct {
        fn fresh(y: Allocator, width: usize) !Screen {
            var s: Screen = .{ .gpa = std.testing.allocator, .width = width };
            errdefer s.deinit();
            var out: std.Io.Writer.Allocating = .init(y);
            var r: Renderer = .{ .out = &out.writer, .width = edge(width), .margin = 2, .flows = true, .gpa = y };
            const doc = "# A title\nSome words of prose that are longer than a narrow window is wide, with `code` and ⚠️ a sign.\n\n" ++
                "| file | what it does | rows |\n|---|---|---:|\n| `a.zig` | reads the **whole** file and gives it back in one piece | 12 |\n| b | x | 3 |\n\n" ++
                "```mermaid\nflowchart LR\nA[one step] --> B[another step] -->|yes| C[the last]\n```\n\n" ++
                "- one that goes on and on until it does not fit any more\n  - two\n\n---\n\n> said by somebody who had a lot to say about it\n\n```sh\nmake --one=1 --two=2 --three=3 --four=4 --five=5\n```\n" ++
                "| a | b |\n|---|---|\n| c | d |\nend\n";
            for (doc) |c| try r.feed(&.{c});
            try r.finish();
            var past: std.ArrayList(u8) = .empty;
            try s.add(out.written(), &past);
            try std.testing.expectEqual(@as(usize, 0), past.items.len);
            return s;
        }
        fn text_(s: *Screen, y: Allocator) ![]const u8 {
            var all: std.ArrayList(u8) = .empty;
            for (0..s.rows.items.len) |i| {
                s.tmp.clearRetainingCapacity();
                try s.put(i);
                try all.print(y, "{s}\n", .{s.tmp.items});
            }
            return all.items;
        }
    };
    var s = try T.fresh(a, 100);
    defer s.deinit();
    for ([_]usize{ 60, 30, 18, 41, 160, 100 }) |w| {
        try s.resize(w);
        var f = try T.fresh(a, w);
        defer f.deinit();
        try std.testing.expectEqualStrings(try T.text_(&f, a), try T.text_(&s, a));
    }
    // read somewhere in the middle: that place stays in sight
    s.scroll(-2, 6);
    const lineOf = struct {
        fn f(x: *Screen) []const u8 {
            const from = x.rows.items[x.top.?].line;
            return x.b.items[from..std.mem.indexOfScalarPos(u8, x.b.items, from, '\n').?];
        }
    }.f;
    const was = try a.dupe(u8, lineOf(&s));
    try std.testing.expect(std.mem.indexOf(u8, was, "make") != null);
    for ([_]usize{ 37, 20, 90 }) |w| {
        try s.resize(w);
        try std.testing.expectEqualStrings(was, lineOf(&s));
    }
}

test "screen: scrolled up, the message stands on the first row and the way back on the last, and no other row moves for them" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn message(x: *Screen, y: Allocator, t: []const u8, p: *std.ArrayList(u8)) !void {
            try x.add(try std.fmt.allocPrint(y, "{f}\x1b[48;5;236m\x1b[40X" ++ theme.dim ++ theme.pick ++ theme.reset ++ "\x1b[48;5;236m {s}" ++ theme.reset ++ "\n", .{ Flow{ .own = 2, .hang = 2 }, t }), p);
        }
        fn line(f: *cells.Fake, i: usize) ![]const u8 {
            return std.mem.trimEnd(u8, try f.line(i), " ");
        }
    };
    const eq = std.testing.expectEqualStrings;
    for ([_][]const u8{ "first", "the second one, which is longer than a row of the window" }, 0..) |m, k| {
        try T.message(&s, a, m, &past);
        for (0..20) |i| try s.add(try std.fmt.allocPrint(a, "  row {d}.{d}\n", .{ k, i }), &past);
    }
    try s.add(theme.dim ++ theme.pick ++ " /usage" ++ theme.reset ++ "\n  a command is no message\n", &past);
    const h = 8;
    var seen: cells.Fake = try .init(a, 40, h);
    var pen: cells.Pen = .{};
    s.foot_n = (try std.fmt.bufPrint(&s.foot, "    back", .{})).len;
    // whatever way it went there, it looks as if it were drawn anew; the terminal moves all but those two
    var r: std.Random.DefaultPrng = .init(7);
    for (0..300) |n| {
        s.scroll(if (n == 0) -5 else r.random().intRangeAtMost(isize, -6, 6), h);
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(std.testing.allocator);
        try s.draw(&o, &pen, h);
        try seen.feed(o.items);
        const at: usize = @intCast(s.at);
        for (0..h) |i| {
            errdefer std.debug.print("{d}: row {d} of {d}\n", .{ n, i, at });
            const over = if (i == 0) s.asked() != null else i + 1 == h and s.top != null;
            if (i + 1 == h and over) try eq("    back", try T.line(&seen, i));
            if (over) continue;
            var f: cells.Fake = try .init(a, 40, h);
            s.tmp.clearRetainingCapacity();
            if (at + i < s.up()) try s.put(at + i);
            var one: std.ArrayList(u8) = .empty;
            defer one.deinit(std.testing.allocator);
            var p2: cells.Pen = .{};
            try p2.row(s.gpa, &one, 1, null, s.tmp.items, s.width);
            try f.feed(one.items);
            try eq(try T.line(&f, 0), try T.line(&seen, i));
        }
        if (at > 0 and at <= 20 and s.top != null) try eq("› first", try T.line(&seen, 0));
        if (at == 0 or at == 21) try std.testing.expect(s.asked() == null); // it stands there itself
        if (at > 22) if (s.top != null) try std.testing.expect(std.mem.startsWith(u8, try T.line(&seen, 0), "› the second one, which") and std.mem.endsWith(u8, try T.line(&seen, 0), "…"));
    }
    // what comes meanwhile is told, and forgotten at the end
    s.top = 3;
    try s.add("  new\n", &past);
    try std.testing.expect(s.more);
    s.scroll(999, h);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    try s.draw(&o, &pen, h);
    try std.testing.expect(!s.more and s.asked() == null);
}

test "screen: words come up letter by letter, each where it will stay, and all of them once other text comes" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, i: usize) ![]const u8 {
            var f: cells.Fake = try .init(y, x.width, 6);
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, 6);
            try f.feed(o.items);
            return f.line(i);
        }
    };
    const eq = std.testing.expectEqualStrings;
    try s.add("before\n", &past);
    try s.add(try std.fmt.allocPrint(a, "{f}  the quick \x1b[1mbrown\x1b[0m foxes jump" ++ Screen.flowing, .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    try std.testing.expect(s.dark() == 28 and s.total() == 2);
    s.light(7);
    try eq("  the q", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    s.light(9);
    try eq("  the quick brow", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    try std.testing.expect(s.total() == 3);
    s.light(4); // the next word does not fit any more: its first letter stands in the row that it will be in
    try eq("  the quick brown", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    try eq("  fo", std.mem.trimEnd(u8, try T.see(&s, a, 2), " "));
    try s.add(" over" ++ Screen.flowing, &past); // (nothing that is there goes)
    try std.testing.expect(s.dark() == 13);
    try s.add("\nand on\n", &past);
    try std.testing.expect(s.lit == null and s.dark() == 0);
    try eq("  foxes jump over", std.mem.trimEnd(u8, try T.see(&s, a, 2), " "));
}

test "screen: a step opens where it stands, folds again, and the rows over it stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const u8) !void {
            var f: cells.Fake = try .init(y, x.width, 5);
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, 5);
            try f.feed(o.items);
            const l = try y.alloc([]const u8, 5);
            for (l, 0..) |*r, i| r.* = try f.line(i);
            try std.testing.expectEqualStrings(want, try std.mem.join(y, "|", l));
        }
    };
    const bel = "\x07";
    try s.add("before\n" ++ Screen.block ++ "s;7" ++ bel ++ "* ran a\n  \x1b[2m… 2 more\x1b[0m\n" ++ Screen.block ++ bel ++ "after\n", &past);
    try s.add(Screen.block ++ "s;8" ++ bel ++ "* ran b\n" ++ Screen.block ++ bel, &past);
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    try std.testing.expect(s.stepAt(s.spot(0, 1)).id == 7 and !s.stepAt(s.spot(0, 1)).more and s.stepAt(s.spot(1, 3)).more);
    try std.testing.expect(s.stepAt(s.spot(2, 1)).id == 0 and s.stepAt(s.spot(3, 1)).id == 8 and s.stepAt(s.spot(4, 1)).id == 0);
    // where the pointer is a hand: the words of a step's first line and of "more", not beside them
    for ([_][3]usize{ .{ 0, 1, 1 }, .{ 0, 6, 1 }, .{ 0, 7, 0 }, .{ 1, 3, 1 }, .{ 2, 1, 0 }, .{ 3, 1, 1 }, .{ 4, 1, 0 } }) |x| try std.testing.expectEqual(x[2] == 1, s.takes(a, s.spot(@intCast(x[0]), x[1])));
    try std.testing.expect(!try s.open(8, "\x1b[1m* ran\x1b[0m b\n", true) and !try s.open(8, "", false)); // no more to it
    try std.testing.expect(try s.open(7, "* ran a\n1\n2\n3\n4\n5\n", true));
    try T.see(&s, a, "* ran a|1|2|3|4"); // its first row has not moved
    try std.testing.expect(s.isOpen(7) and s.below(5) == 4 and s.stepAt(s.spot(3, 0)).id == 7);
    try s.resize(12);
    s.scroll(99, 5);
    try T.see(&s, a, "4|5|after|* ran b|");
    try s.fold(7);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    // a window that grew to its end follows what comes
    s.scroll(-2, 2);
    try std.testing.expect(s.top != null);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    try std.testing.expect(s.top == null);
    try std.testing.expect(!s.isOpen(7) and s.top == null and !try s.open(9, "x", false));
}

test "screen: words lie over one row; what stands beside them keeps its colours and its place" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add("\x1b[1m0123\x1b[31m4567890\x1b[0mab\nshort\n夜夜夜夜夜夜\n", &past);
    for ([_]struct { Lay, []const u8 }{
        .{ .{ .y = 0, .x = 2, .w = 4, .s = "[ab]" }, "01[ab]67890ab|short|夜夜夜夜夜夜" },
        .{ .{ .y = 0, .x = 0, .w = 3, .s = "[a]" }, "[a]34567890ab|short|夜夜夜夜夜夜" },
        .{ .{ .y = 1, .x = 8, .w = 3, .s = "[a]" }, "01234567890ab|short   [a]|夜夜夜夜夜夜" },
        .{ .{ .y = 1, .x = 3, .w = 4, .s = "[ab]" }, "01234567890ab|sho[ab]|夜夜夜夜夜夜" },
        .{ .{ .y = 2, .x = 3, .w = 4, .s = "[ab]" }, "01234567890ab|short|夜 [ab] 夜夜" },
    }) |x| {
        s.lay = x[0];
        s.forget();
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(std.testing.allocator);
        var pen: cells.Pen = .{};
        try s.draw(&o, &pen, 4);
        var f: cells.Fake = try .init(a, 20, 4);
        try f.feed(o.items);
        try std.testing.expectEqualStrings(x[1], try std.mem.join(a, "|", &.{ try f.line(0), try f.line(1), try f.line(2) }));
        if (x[0].x == 2) { // bold and red go on
            s.tmp.clearRetainingCapacity();
            try s.put(0);
            try s.laid(x[0]);
            try std.testing.expect(std.mem.indexOf(u8, s.tmp.items, "[ab]" ++ theme.reset ++ "\x1b[1m\x1b[31m67890") != null);
        }
    }
}

test "screen: the pointer is a hand over a file and a link, and over nothing else in the text" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add("\x1b[1mSee\x1b[0m " ++ theme.code ++ "a.zig" ++ theme.reset ++ " (https://x.org/a), and more\nplain\n", &past);
    for (0..40) |x| { // (a click on the ")," behind a link takes it too)
        errdefer std.debug.print("column {d}\n", .{x});
        try std.testing.expectEqual((x >= 4 and x < 9) or (x >= 11 and x < 28), s.takes(ar.allocator(), .{ .row = 0, .col = x }));
    }
    for ([_]usize{ 1, 2, 9 }) |y| try std.testing.expect(!s.takes(ar.allocator(), .{ .row = y, .col = 1 }));
}

test "screen: a line grows where it stands, opens into its steps, and each of them opens by itself" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 24 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const u8) !void {
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            try x.everything(&o);
            try std.testing.expectEqualStrings(want, try std.mem.replaceOwned(u8, y, std.mem.trimEnd(u8, o.items, "\n"), "\n", "|"));
            var at: usize = 0; // the rows cover all of it, in order
            for (x.rows.items) |r| {
                try std.testing.expect(r.line >= at and r.from >= r.line and r.to >= r.from and r.to <= x.b.items.len);
                at = r.line;
            }
        }
    };
    const b = Screen.block;
    try s.add("words\n" ++ b ++ "s;1\x07Read a\n" ++ b ++ "\x07", &past);
    try s.add(b ++ "u;1\x07Read 2 files\n" ++ b ++ "\x07", &past);
    try T.see(&s, a, "words|Read 2 files");
    try s.add("more\n" ++ b ++ "s;5\x07question\n" ++ b ++ "\x07", &past);
    try s.add(b ++ "u;5\x07" ++ b ++ "\x07", &past); // what stood over a question goes
    try T.see(&s, a, "words|Read 2 files|more");
    const two = b ++ "s;2\x07 a\n" ++ b ++ "\x07" ++ b ++ "s;3\x07 b\n" ++ b ++ "\x07";
    try std.testing.expect(try s.open(1, two, false));
    try T.see(&s, a, "words|Read 2 files| a| b|more");
    try std.testing.expect(s.stepAt(.{ .row = 1, .col = 1 }).id == 1 and s.stepAt(.{ .row = 2, .col = 1 }).id == 2 and s.stepAt(.{ .row = 3, .col = 1 }).id == 3 and s.stepAt(.{ .row = 4, .col = 1 }).id == 0);
    try std.testing.expect(try s.open(2, "  x\n  y\n", false));
    try std.testing.expect(try s.open(3, "  z\n", false));
    try T.see(&s, a, "words|Read 2 files| a|  x|  y| b|  z|more");
    try s.add("end\n", &past);
    try s.fold(2);
    try T.see(&s, a, "words|Read 2 files| a| b|  z|more|end");
    try std.testing.expect(s.isOpen(3) and s.stepAt(.{ .row = 4, .col = 1 }).id == 3 and s.stepNear(9) == 1);
    try s.fold(1); // and with it what is open in it
    try T.see(&s, a, "words|Read 2 files|more|end");
    try std.testing.expect(!s.isOpen(3) and s.blocks.items.len == 1);
    // one more step while it is open: the rows stay, and the new line is there once it is folded
    try std.testing.expect(try s.open(1, two, false));
    try s.add(b ++ "u;1\x07Read 3 files\n" ++ b ++ "\x07", &past);
    try T.see(&s, a, "words|Read 2 files| a| b|more|end");
    try s.fold(1);
    try T.see(&s, a, "words|Read 3 files|more|end");
}

test "screen: another background, and the tones of what stands there follow" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dark = theme.from(.{ 0, 0, 0 }, true);
    const light = theme.from(.{ 255, 255, 255 }, true);
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 12, .th = &dark };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add(try std.fmt.allocPrint(a, "{s}\x1b[12Xhi{s}\n{s}no{s}\n", .{ dark.user.seq(), theme.reset, theme.bad, theme.reset }), &past);
    for ([_]*const theme.Theme{ &dark, &light, &dark }) |t| {
        if (t != s.th) try s.old.append(s.gpa, s.th.*);
        s.th = t;
        s.forget();
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(s.gpa);
        var pen: cells.Pen = .{};
        try s.draw(&o, &pen, 3);
        const want = t.user.seq();
        const other = if (t == &light) dark.user.seq() else light.user.seq();
        errdefer std.debug.print("want {s} not {s} in {s}\n", .{ want[1..], other[1..], std.mem.replaceOwned(u8, a, o.items, "\x1b", "^") catch "" });
        try std.testing.expect(std.mem.indexOf(u8, o.items, want[2 .. want.len - 1]) != null and std.mem.indexOf(u8, o.items, other[2 .. other.len - 1]) == null);
        try std.testing.expect(std.mem.indexOf(u8, o.items, "31m") != null);
    }
}

test "screen: the address under a click, whole over its rows and without the sentence round it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add(try std.fmt.allocPrint(a, "{f}  see \x1b[2m(https://a.org/one/two/three_(x)?q=1).\x1b[0m And http://b.c, or not\n", .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    // "  see", "  (https://a.org/on", "  e/two/three_(x)?q", "  =1). And", "  http://b.c, or", "  not"
    for ([_]struct { usize, usize, ?[]const u8 }{
        .{ 0, 3, null },                                  .{ 1, 2, null }, // the bracket before it
        .{ 1, 5, "https://a.org/one/two/three_(x)?q=1" }, .{ 2, 4, "https://a.org/one/two/three_(x)?q=1" },
        .{ 3, 2, "https://a.org/one/two/three_(x)?q=1" }, .{ 3, 8, null },
        .{ 4, 4, "http://b.c" },                          .{ 4, 14, null },
        .{ 9, 0, null },
    }) |x| {
        const got = try s.linkAt(a, .{ .row = x[0], .col = x[1] });
        errdefer std.debug.print("row {d} col {d}: {s}\n", .{ x[0], x[1], got orelse "none" });
        try std.testing.expect((got == null) == (x[2] == null));
        if (got) |g| try std.testing.expectEqualStrings(x[2].?, g);
    }
}

test "screen: marked text comes back as it was written" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 12 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(std.testing.allocator);
    try s.add("  see \x1b[1msrc/a.zig\x1b[0m now\n    in\x1b]52;c;QQ==\x07dent\n\n  end\n", &past);
    try std.testing.expectEqualStrings("\x1b]52;c;QQ==\x07", past.items);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var pen: cells.Pen = .{};
    try s.draw(&o, &pen, 6);
    s.mark = .{ s.spot(0, 0), s.spot(4, 5) };
    try std.testing.expectEqualStrings("see src/a.zig now\n  indent\n\nend", try s.taken(ar.allocator()));
    o.clearRetainingCapacity();
    try s.draw(&o, &pen, 6);
    try std.testing.expect(std.mem.indexOf(u8, o.items, "\x1b[7m") != null);
    s.mark = .{ s.spot(0, 8), s.spot(0, 6) }; // from right to left
    try std.testing.expectEqualStrings("sr", try s.taken(ar.allocator()));
    s.grow(s.spot(2, 5), false);
    try std.testing.expectEqualStrings("indent", try s.taken(ar.allocator()));
    s.grow(s.spot(1, 1), true);
    try std.testing.expectEqualStrings("see src/a.zig now", try s.taken(ar.allocator()));
}

test "screen: a picture says that it is coming, is there at once, and its source is what one copies" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 60 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    var out: std.Io.Writer.Allocating = .init(a);
    var r: Renderer = .{ .out = &out.writer, .width = 60, .margin = 2, .flows = true, .gpa = a };
    const src = "```mermaid\npie title Time\n\"Read\" : 3\n\"Write\" : 1\n```";
    var last: usize = 0;
    for ("So:\n" ++ src ++ "\nend\n", 0..) |c, i| {
        try r.feed(&.{c});
        if (c == '\n') {
            const new = try a.dupe(u8, out.written());
            out.clearRetainingCapacity();
            try s.add(new, &past);
            const coming = std.mem.indexOf(u8, s.b.items, "Drawing a chart") != null;
            const there = std.mem.indexOf(u8, s.b.items, "75%") != null;
            const n = i + 1 - "So:\n".len;
            try std.testing.expectEqual(n >= "```mermaid\npie title Time\n".len and n < src.len + 1, coming);
            try std.testing.expectEqual(n >= src.len + 1, there);
            try std.testing.expect(s.rows.items.len >= last); // nothing moves up
            last = s.rows.items.len;
        }
    }
    const title = for (s.rows.items, 0..) |x, i| {
        if (std.mem.indexOf(u8, s.b.items[x.from..x.to], "Time") != null) break i;
    } else return error.NoPicture;
    s.mark = .{ .{ .row = title, .col = 0 }, .{ .row = title + 2, .col = 10 } };
    try std.testing.expectEqualStrings(src, try s.taken(a));
    s.mark = .{ .{ .row = 0, .col = 0 }, .{ .row = s.rows.items.len - 1, .col = 10 } };
    try std.testing.expectEqualStrings("So:\n\n" ++ src ++ "\n\nend", try s.taken(a));
    s.mark = .{ .{ .row = title, .col = 2 }, .{ .row = title, .col = 6 } }; // a word of it
    try std.testing.expectEqualStrings("Time", try s.taken(a));
}

test "screen: a long chat keeps its newest part, and the rows shown stay" {
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40, .max = 4000 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    var b: [40]u8 = undefined;
    for (0..1000) |i| {
        try s.add(try std.fmt.bufPrint(&b, "line {d}\n", .{i}), &past);
        if (i == 900) s.scroll(-3, 10);
        try std.testing.expect(s.b.items.len <= 4000);
    }
    const r = s.rows.items[s.rows.items.len - 1];
    try std.testing.expectEqualStrings("line 999", s.b.items[r.from..r.to]);
    const t = s.rows.items[s.top.?];
    try std.testing.expectEqualStrings("line 889", s.b.items[t.from..t.to]);
}

test {
    _ = @import("screen_test.zig");
}
