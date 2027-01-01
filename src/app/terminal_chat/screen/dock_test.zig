//! Tests of dock.zig.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const term = @import("term.zig");
const Row = @import("../typing/menu.zig").Row;
const screen = @import("screen.zig");
const dock = @import("dock.zig");
const View_ = dock.View_;
const Dock = dock.Dock;
const fitting = dock.fitting;
const whole = dock.whole;
const lastShown = dock.lastShown;

test "chat dock: the text begins at the top, and what stands under the free rows is where a click finds it" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        /// The row of the box with `s` in it.
        fn at(x: *Dock, s: []const u8) !usize {
            for (0..x.was.n) |i| if (std.mem.indexOf(u8, x.was.get(i), s) != null) return i;
            return error.TestUnexpectedResult;
        }
    };
    for (0..30) |i| { // from an empty chat to one that is longer than the window
        try d.scr.?.add("words\n", &past);
        d.stale = true;
        d.show(.{ .line = "typed", .cur = 5, .now = "Running", .tail = "out\n", .mode = "auto" });
        const text_rows = d.rows - d.h;
        if (i < 8) try std.testing.expectEqual(i + 2, text_rows); // the words, and the empty row under them
        try std.testing.expect(text_rows <= 20 - 7);
        try std.testing.expectEqual(d.h - 6, try T.at(&d, "Running")); // always the same row, over the composer
        try std.testing.expectEqual(d.h - 7, try T.at(&d, "out"));
        try std.testing.expectEqual(d.h - 1, try T.at(&d, "auto")); // and the mode in the last row
        try std.testing.expectEqual(@as(?usize, 3), d.inLine("typed", d.h - 3, 5));
        try std.testing.expect(d.inPlace(d.h - 1) and !d.inPlace(d.h - 2) and d.inPanel(3) == null);
        d.stale = true;
        d.show(.{ .line = "typed", .cur = 5, .now = "Thinking", .thought = "why\n", .waiting = &.{.{ .name = "then this" }}, .mode = "auto" });
        try std.testing.expectEqual(d.h - 6, try T.at(&d, "Thinking")); // also with what is thought, under the text, and with what waits
        try std.testing.expectEqual(d.h - 8, try T.at(&d, "then this"));
        if (i < 10) try std.testing.expectEqual(@as(usize, 0), try T.at(&d, "why"));
        d.stale = true;
        d.show(.{ .panel = "  Which?\n\n› 1. Yes\n  2. No\n", .mode = "auto" });
        const yes = try T.at(&d, "1. Yes");
        try std.testing.expectEqual(d.h - 4, yes);
        try std.testing.expectEqual(@as(?usize, 2), d.inPanel(yes));
        try std.testing.expectEqual(@as(?usize, 3), d.inPanel(yes + 1));
        if (i < 10) try std.testing.expectEqual(@as(?usize, null), d.inPanel(0)); // an empty row over it
    }
    // the subagents stand right under the line, then an empty row, and where you are is the last one
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .under = "  one\n  two\n" });
    try std.testing.expect(!d.hidden and d.inPlace(d.h - 1) and d.was.get(d.h - 2).len == 0);
    try std.testing.expectEqual(@as(?usize, 1), d.inUnder(d.h - 3));
    try std.testing.expectEqual(@as(?usize, 0), d.inUnder(try T.at(&d, "one")));
    try std.testing.expect(d.inUnder(d.h - 2) == null and d.inUnder(d.h - 5) == null);
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(d.h - 5), "────") != null);
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .under = "  one\n  two\n", .listed = true });
    try std.testing.expect(d.hidden); // the user is in the list
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto" });
    try std.testing.expect(!d.hidden and d.inUnder(d.h - 3) == null);
    // the text takes free rows by itself, between two pictures of the box
    d.scr.?.b.clearRetainingCapacity();
    d.scr.?.rows.clearRetainingCapacity();
    d.scr.?.base = 0;
    try d.scr.?.add("one\n", &past);
    d.show(.{ .now = "Running", .mode = "auto" });
    const free = d.was.free;
    const h = d.h;
    try d.scr.?.add("two\nthree\n", &past);
    d.stale = true;
    d.paint();
    try std.testing.expect(d.was.free == free - 2 and d.h == h - 2 and d.inPlace(d.h - 1));
    try std.testing.expectEqual(d.h - 1, try T.at(&d, "auto"));
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
}

test "chat dock: following the newest, a shorter box lets the text down at once and earlier rows come back; scrolled up it stays, and a short chat starts at the top" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    var buf: [32]u8 = undefined;
    for (0..25) |i| try d.scr.?.add(try std.fmt.bufPrint(&buf, "line {d}\n", .{i}), &past);
    const tall: Dock.View = .{ .line = "typed", .cur = 5, .now = "Running", .thought = "why\n", .tail = "out\n", .mode = "auto" };
    const short: Dock.View = .{ .line = "typed", .cur = 5, .mode = "auto" };
    d.stale = true;
    d.drawn_at = 0;
    d.show(tall);
    try std.testing.expectEqual(@as(usize, 0), d.was.free);
    const at_tall = d.scr.?.at;
    d.stale = true;
    d.drawn_at = 0;
    d.show(short); // the thinking and the output are gone: no empty rows under the text
    try std.testing.expectEqual(@as(usize, 0), d.was.free);
    try std.testing.expect(d.scr.?.at < at_tall); // earlier rows are back in view
    try std.testing.expectEqual(@as(isize, @intCast(d.scr.?.total())) - @as(isize, @intCast(d.rows - d.h)), d.scr.?.at); // the newest sits right over the box
    // scrolled up, a shorter box moves nothing
    d.scroll(-5);
    d.stale = true;
    d.drawn_at = 0;
    d.show(tall);
    const at_up = d.scr.?.at;
    d.stale = true;
    d.drawn_at = 0;
    d.show(short);
    try std.testing.expectEqual(at_up, d.scr.?.at);
    // a chat that does not fill the window still starts at the top, with its empty rows under it
    var e: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer e.free();
    for (0..3) |i| try e.scr.?.add(try std.fmt.bufPrint(&buf, "line {d}\n", .{i}), &past);
    e.stale = true;
    e.drawn_at = 0;
    e.show(tall);
    try std.testing.expectEqual(@as(isize, 0), e.scr.?.at);
    e.stale = true;
    e.drawn_at = 0;
    e.show(short);
    try std.testing.expectEqual(@as(isize, 0), e.scr.?.at);
    try std.testing.expect(e.was.free > 0);
}

test "chat dock: text and what goes on change in one picture, which the terminal shows once it is whole" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 20, .sync = true, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    d.start();
    d.sync = true;
    d.shared = true;
    d.cols = 60;
    d.rows = 20;
    d.scr.?.width = 60;
    d.still();
    d.show(.{});
    try std.testing.expect(d.due().? > 0 and !d.soon()); // (nothing has come: a panel is drawn at once)
    try d.w.writeAll("one\ntwo\n");
    try d.w.flush();
    try std.testing.expect(d.soon());
    d.still_till = 0;
    try std.testing.expect(d.stale and d.due() != null); // the chat's thread draws nothing
    d.drawn_at = 0;
    d.stale_at = 0;
    d.show(.{ .now = "Reading", .spin = "+" });
    const o = d.o.items;
    try std.testing.expect(std.mem.startsWith(u8, o, "\x1b[?2026h") and std.mem.endsWith(u8, o, "\x1b[?2026l") and std.mem.count(u8, o, "\x1b[?2026") == 2);
    try std.testing.expect(std.mem.indexOf(u8, o, "two") != null and std.mem.indexOf(u8, o, "Reading") != null);
    // the model's words come up over the time they have; other text is there at once, and they with it
    try d.w.writeAll("the words of a model" ++ screen.Screen.flowing);
    try d.w.flush();
    d.drawn_at = 0;
    d.stale_at = 0;
    const now = term.nowMs();
    d.stream.at = now - 5000;
    d.stream.till = now + 5000;
    d.show(.{ .now = "Writing", .spin = "+" });
    try std.testing.expect(std.mem.indexOf(u8, d.o.items, "the words") != null and std.mem.indexOf(u8, d.o.items, "model") == null and d.due() != null);
    try d.w.writeAll("\n\nRan 1 command\n");
    try d.w.flush();
    d.drawn_at = 0;
    d.stale_at = 0;
    d.show(.{ .now = "Writing", .spin = "+" });
    try std.testing.expect(std.mem.indexOf(u8, d.o.items, "model") != null and std.mem.indexOf(u8, d.o.items, "command") != null and d.due() == null);
}

test "in a narrower window parts go from the end of the status line" {
    var b: [96]u8 = undefined;
    const all = "Qwen4   17K of 1M   branch main   RAM 22 GB free";
    try std.testing.expectEqualStrings(all, fitting(&b, all, all.len));
    try std.testing.expectEqualStrings("Qwen4   17K of 1M   branch main", fitting(&b, all, all.len - 1));
    try std.testing.expectEqualStrings("Qwen4", fitting(&b, all, 10));
}

test "chat dock: one row says the mode and who answers; what does not fit goes from the end, and the mode never" {
    const a = std.testing.allocator;
    const all = "Claude Sonnet 5.6   88 tok/s   17K of 1M   $0.42";
    for ([_]struct { usize, View_, []const u8 }{
        .{ 148, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 66, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 62, .{ .mode = "auto", .right = all }, "  auto   " ++ all },
        .{ 58, .{ .mode = "auto", .right = all }, "  auto   Claude Sonnet 5.6   88 tok/s   17K of 1M" },
        .{ 40, .{ .mode = "auto", .right = all }, "  auto   Claude Sonnet 5.6   88 tok/s" },
        .{ 16, .{ .mode = "auto", .right = all }, "  auto" },
        .{ 148, .{ .mode = "plan", .loose = true, .right = "Qwen4", .left = "Copied" }, "  plan mode   Qwen4   Copied" },
        .{ 148, .{ .mode = "auto", .root = "sudo", .right = "Qwen4" }, "  auto mode   sudo   Qwen4" },
        .{ 40, .{ .mode = "auto", .right = all, .left = "ctrl+c again quits" }, "  auto   ctrl+c again quits" },
        .{ 30, .{ .mode = "auto", .right = all, .left = "enter opens it   esc goes back" }, "  auto   enter opens it…" },
        .{ 148, .{ .right = "Qwen4" }, "  Qwen4" },
    }) |x| for ([_]bool{ true, false }) |color| {
        var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = x[0], .rows = 20, .color = color, .scr = .{ .gpa = a, .width = x[0] } };
        defer d.free();
        // it stays while the menu is open, an empty row under that
        for ([_][]const Row{ &.{}, &.{.{ .name = "/commit", .note = "commit the changes", .on = true }} }) |menu| {
            var v = x[1];
            v.menu = menu;
            d.show(v);
            var b: [600]u8 = undefined;
            const row_ = d.was.get(d.was.n - 1);
            try std.testing.expectEqualStrings(x[2], @import("live.zig").strip(&b, row_));
            try std.testing.expect(d.inPlace(d.h - 1) and text.width(x[2]) <= x[0]);
            if (menu.len > 0) try std.testing.expect(d.was.get(d.was.n - 2).len == 0 and d.inMenu(d.h - 3) == @as(?usize, 0) and d.inMenu(d.h - 2) == null);
            if (color) try std.testing.expect(std.mem.indexOf(u8, row_, theme.live) == null or v.loose or v.root.len > 0);
        }
    };
}

test "chat dock: # stands before the line while Zinc has root" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 80, .rows = 20, .scr = .{ .gpa = a, .width = 80 } };
    defer d.free();
    const th = theme.from(.{ 0, 0, 0 }, true);
    d.th = &th;
    var v: Dock.View = .{ .line = "make", .cur = 4 };
    v.says("auto");
    try std.testing.expect(v.root.len == 0 and std.mem.eql(u8, v.mode, "auto"));
    v.says("auto   sudo");
    d.show(v);
    try std.testing.expectEqualStrings("  " ++ theme.live ++ theme.bold ++ "auto mode" ++ theme.reset ++ "   " ++ theme.live ++ "sudo" ++ theme.reset, d.was.get(d.was.n - 1));
    try std.testing.expectEqualStrings(theme.live ++ theme.bold ++ "#" ++ theme.reset ++ " make", d.was.get(d.was.n - 3));
}

test "chat dock: what is typed has a command and files in blue and code in sand, over the end of a row too; plain without colour" {
    const a = std.testing.allocator;
    const th = theme.from(.{ 0, 0, 0 }, true);
    const live = @import("live.zig");
    for ([_]bool{ true, false }) |color| {
        var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 23, .rows = 20, .color = color, .scr = .{ .gpa = a, .width = 23 } };
        defer d.free();
        d.th = &th;
        const line = "/help @a/b.zig `zig build test` ok";
        d.show(.{ .line = line, .cur = line.len, .mode = "auto" });
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(a);
        for (d.was.n - 4..d.was.n - 2) |i| try all.appendSlice(a, d.was.get(i));
        const named = "\x1b[38;2;157;188;245m";
        for ([_][]const u8{ named ++ theme.bold ++ "/help" ++ theme.reset, named ++ "@a/b.zig" ++ theme.reset, "\x1b[38;2;214;188;150mbuild test" }) |w|
            try std.testing.expectEqual(color, std.mem.indexOf(u8, all.items, w) != null);
        var b: [200]u8 = undefined;
        errdefer std.debug.print("{s}\n", .{live.strip(&b, all.items)});
        try std.testing.expect(std.mem.indexOf(u8, live.strip(&b, all.items), "build test` ok") != null);
    }
}

test "chat dock: at the start the text and what is known of other chats stand right over the line, and move nothing in it" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 20, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    try d.scr.?.add("\n  Zinc 1.1.3   ~/a\n", &past);
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .start = true });
    try std.testing.expectEqual(@as(usize, 4), d.h); // the two lines, what is typed, the last row
    try std.testing.expectEqual(@as(isize, -13), d.scr.?.at); // 16 rows for the text's three
    const row_ = d.rows - d.h + d.at_row;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .start = true, .recent = "  one\n  two\n" });
    try std.testing.expect(d.h == 7 and d.rows - d.h + d.at_row == row_ and d.at_col == 7);
    try std.testing.expect(d.inRecent(0) == @as(?usize, 0) and d.inRecent(1) == @as(?usize, 1) and d.inRecent(2) == null);
    try std.testing.expectEqualStrings("  two", d.was.get(1));
    // the chat has begun: its text stands at the top
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto" });
    try std.testing.expect(d.scr.?.at == 0 and d.h == 17 and d.rows - d.h + d.at_row == row_ and d.inRecent(0) == null);
}

test "chat dock: the real size is taken, even under 16 by 6, and the box stays inside it (audit)" {
    const a = std.testing.allocator;
    try std.testing.expect(Dock.tooSmall(10, 5) and Dock.tooSmall(15, 6) and Dock.tooSmall(16, 5));
    try std.testing.expect(!Dock.tooSmall(16, 6) and !Dock.tooSmall(80, 24));
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    try d.scr.?.add("words\n", &past);
    d.takeSize(.{ .cols = 10, .rows = 5 });
    try std.testing.expectEqual(@as(usize, 10), d.cols);
    try std.testing.expectEqual(@as(usize, 5), d.rows);
    try std.testing.expect(d.h <= 3); // clamped into the real height, not the old invented 6
    d.scr.?.resize(10) catch {};
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto" });
    try std.testing.expect(d.h <= d.rows);
    try std.testing.expect(d.was.n <= d.rows);
    // and a tiny size clamps the box away instead of underflowing
    d.takeSize(.{ .cols = 3, .rows = 2 });
    try std.testing.expectEqual(@as(usize, 0), d.h);
    try std.testing.expectEqual(@as(usize, 3), d.cols);
}

test "chat dock: the steps stand in their order over the live line, dim, and go with it" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        /// The row of the box with `s` in it.
        fn at(x: *Dock, s: []const u8) !usize {
            for (0..x.was.n) |i| if (std.mem.indexOf(u8, x.was.get(i), s) != null) return i;
            return error.TestUnexpectedResult;
        }
    };
    try d.scr.?.add("words\n", &past);
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .now = "Running tail on x.jsonl", .steps = "Read MEMORY.md\nRan make\n", .mode = "auto" });
    const now_row = try T.at(&d, "Running tail on x.jsonl");
    try std.testing.expectEqual(now_row - 1, try T.at(&d, "Ran make"));
    try std.testing.expectEqual(now_row - 2, try T.at(&d, "Read MEMORY.md"));
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(now_row - 1), theme.dim) != null);
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .now = "Running tail on x.jsonl", .mode = "auto" });
    try std.testing.expectEqual(@as(usize, now_row), try T.at(&d, "Running tail on x.jsonl"));
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(now_row - 1), "Ran make") == null);
}

test "chat dock: a chunk is written up to its last whole character and sequence" {
    for ([_]struct { []const u8, usize }{
        .{ "abc", 3 },             .{ "ab\x1b", 2 },        .{ "ab\x1b[1", 2 },  .{ "ab\x1b[1m", 6 },
        .{ "a\xc3", 1 },           .{ "a\x1b[38;5;2", 1 },  .{ "\x1b[0m\n", 5 }, .{ "", 0 },
        .{ "a\x1b]9;x", 1 },       .{ "a\x1b]9;x\x07", 7 }, .{ "a\x1b_Gx", 1 },  .{ "a\x1b_Gx\x1b", 1 },
        .{ "a\x1b_Gx\x1b\\b", 8 },
    }) |c| try std.testing.expectEqual(c[1], whole(c[0]));
    try std.testing.expectEqual(@as(?u8, '\n'), lastShown("ab\n\x1b[0m"));
    try std.testing.expectEqual(@as(?u8, null), lastShown("\x1b[1m"));
    try std.testing.expectEqual(@as(?u8, '\n'), lastShown("a\n\x1b]52;c;QQ==\x07"));
}
