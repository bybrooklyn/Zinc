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

test "in a narrower window the speed goes first, with the places it left" {
    var b: [64]u8 = undefined;
    const all = "Qwen4   84 tok/s    17K of 1M";
    try std.testing.expectEqualStrings(all, fitting(&b, all, all.len));
    try std.testing.expectEqualStrings("Qwen4   17K of 1M", fitting(&b, all, all.len - 1));
}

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
    var top: isize = 0;
    for (0..30) |i| { // from an empty chat to one that is longer than the window
        try d.scr.?.add("words\n", &past);
        d.stale = true;
        d.show(.{ .line = "typed", .cur = 5, .now = "Running", .tail = "out\n", .mode = "auto" });
        const text_rows = d.rows - d.h;
        if (i < 8) try std.testing.expectEqual(i + 2, text_rows); // the words, and the empty row under them
        try std.testing.expect(text_rows <= 20 - 7 and d.scr.?.at >= top); // no row of it ever comes down again
        top = d.scr.?.at;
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

test "chat dock: text goes up for what comes, and never down when something ends; what the user opened gives its place back" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 24, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        /// The text's first row in the window, and the one the user types in.
        fn stands(x: *Dock, v: View_) [2]isize {
            x.stale = true;
            x.show(v);
            return .{ x.scr.?.at, @intCast(x.rows - x.h + x.at_row) };
        }
    };
    const eq = std.testing.expectEqual;
    for (0..60) |_| try d.scr.?.add("words\n", &past);
    const rest = T.stands(&d, .{ .line = "", .mode = "auto" });
    // all of the thinking's rows are there from its first one, and the text that comes takes them
    const work = T.stands(&d, .{ .now = "Thinking", .thought = "one\n", .deep = 3 });
    try eq([2]isize{ rest[0] + 6, rest[1] }, work);
    try eq(work, T.stands(&d, .{ .now = "Thinking", .thought = "one\ntwo\nthree\n", .deep = 3 }));
    try eq(work, T.stands(&d, .{ .now = "Writing", .deep = 3 }));
    try d.scr.?.add("\nan answer\n", &past);
    try eq(work, T.stands(&d, .{ .now = "Writing", .deep = 3 }));
    const out = T.stands(&d, .{ .now = "Running", .tail = "out\n", .deep = 3 }); // (three rows, and two are free)
    try eq([2]isize{ work[0] + 1, work[1] }, out);
    try eq(out, T.stands(&d, .{ .now = "Running", .tail = "out\nout\nout\n", .deep = 3 }));
    const end = T.stands(&d, .{});
    try eq(work[0] + 1, end[0]);
    // a question of the model's, and after it
    const asks = T.stands(&d, .{ .panel = "  Which?\n\n› 1. Yes\n  2. No\n  a\n  b\n  c\n  d\n" });
    try std.testing.expect(asks[0] > end[0]);
    try eq(asks[0], T.stands(&d, .{ .now = "Reading" })[0]);
    // a menu: it goes up once, not with each letter, the names' column stands too, and all of it comes back
    const before = T.stands(&d, .{});
    const five: [5]Row = @splat(.{ .name = "/compact", .note = "shorter" });
    const many: [12]Row = five ++ five ++ [2]Row{ five[0], five[0] };
    const open_ = T.stands(&d, .{ .line = "/", .cur = 1, .menu = &many });
    try std.testing.expect(open_[0] > before[0] and open_[1] == before[1] - 13);
    try eq(open_, T.stands(&d, .{ .line = "/p", .cur = 2, .menu = &.{.{ .name = "/plan", .note = "look" }} }));
    var b: [300]u8 = undefined;
    try std.testing.expectEqualStrings("  /plan     look", @import("live.zig").strip(&b, d.was.get(d.hit.menu)));
    try std.testing.expect(d.inMenu(d.hit.menu + 1) == null);
    try eq(before, T.stands(&d, .{ .line = "" }));
    // a long message is sent: its rows are kept for what comes of it
    const long = T.stands(&d, .{ .line = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three twenty-four twenty-five twenty-six twenty-seven twenty-eight twenty-nine thirty thirty-one thirty-two" });
    try std.testing.expect(long[0] >= before[0]);
    d.still();
    try eq(long[0], T.stands(&d, .{})[0]);
    d.still_till = 1; // (the moment is over)
    try eq(before[0], T.stands(&d, .{})[0]);
    // the wheel takes the empty rows first: no step of it is lost, and none is two
    const n = d.was.free;
    try std.testing.expect(n > 2);
    d.scroll(-2);
    try std.testing.expect(d.below() == 0);
    try eq(before[0] - 2, T.stands(&d, .{})[0]);
    d.scroll(-@as(isize, @intCast(n)));
    try std.testing.expect(d.below() == 2);
    try eq(before[0] - 2 - @as(isize, @intCast(n)), T.stands(&d, .{})[0]);
    // subagents: a row that goes does not move the line; what the user looked up goes with its rows
    d.scr.?.top = null;
    const four = T.stands(&d, .{ .now = "Reading", .under = "  a\n  b\n  c\n  d\n" });
    try eq(four, T.stands(&d, .{ .now = "Reading", .under = "  b\n" }));
    try eq(@as(?usize, null), d.inUnder(d.hit.under + 1));
    try eq(four[1] - 2, T.stands(&d, .{ .now = "Reading", .listed = true, .under = "  a\n  b\n  c\n  d\n  e\n  f\n" })[1]);
    try eq(four[1] + 3, T.stands(&d, .{ .now = "Reading", .under = "  b\n" })[1]);
    try eq(four[1] + 5, T.stands(&d, .{})[1]);
    // a window of another size begins anew
    d.scr.?.top = null;
    try d.scr.?.resize(50);
    _ = T.stands(&d, .{});
    try eq(@as(usize, 0), d.was.free);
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

test "chat dock: one row says the mode and who answers; what does not fit goes, the speed first, and the mode never" {
    const a = std.testing.allocator;
    const all = "Claude Sonnet 5.6   88 tok/s   17K of 1M   $0.42";
    for ([_]struct { usize, View_, []const u8 }{
        .{ 148, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 66, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 62, .{ .mode = "auto", .right = all }, "  auto   " ++ all },
        .{ 58, .{ .mode = "auto", .right = all }, "  auto   Claude Sonnet 5.6   17K of 1M   $0.42" },
        .{ 40, .{ .mode = "auto", .right = all }, "  auto   17K of 1M   $0.42" },
        .{ 16, .{ .mode = "auto", .right = all }, "  auto   $0.42" },
        .{ 148, .{ .mode = "plan", .loose = true, .right = "Qwen4", .left = "Copied" }, "  plan mode   Qwen4   Copied" },
        .{ 148, .{ .mode = "auto", .root = "sudo", .right = "Qwen4" }, "  auto mode   sudo   Qwen4" },
        .{ 40, .{ .mode = "auto", .right = all, .left = "ctrl+c again quits" }, "  auto   $0.42   ctrl+c again quits" },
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

test "chat dock: the mark, the mode and who answers are blue, the cursor stands before the words of an empty line, and # while Zinc has root" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 80, .rows = 20, .scr = .{ .gpa = a, .width = 80 } };
    defer d.free();
    const th = theme.from(.{ 0, 0, 0 }, true);
    d.th = &th;
    d.show(.{ .empty = "Ask", .mode = "auto", .right = "Qwen4   9 tok/s", .who = 5 });
    const blue = "\x1b[38;2;97;133;204m";
    try std.testing.expectEqualStrings(blue ++ theme.bold ++ theme.pick ++ theme.reset ++ "   " ++ theme.dim ++ "Ask" ++ theme.reset, d.was.get(d.was.n - 3));
    try std.testing.expectEqualStrings("  " ++ blue ++ theme.bold ++ "auto mode" ++ theme.reset ++ "   " ++ blue ++ "Qwen4" ++ theme.reset ++ theme.dim ++ "   9 tok/s" ++ theme.reset, d.was.get(d.was.n - 1));
    for ([_]usize{ 2, 4 }) |k| try std.testing.expect(std.mem.startsWith(u8, d.was.get(d.was.n - k), "\x1b[38;2;46;63;97m─"));
    try std.testing.expect(d.at_col == 2);
    var v: Dock.View = .{ .line = "make", .cur = 4 };
    v.says("auto");
    try std.testing.expect(v.root.len == 0 and std.mem.eql(u8, v.mode, "auto"));
    v.says("auto   sudo");
    d.show(v);
    try std.testing.expectEqualStrings("  " ++ theme.live ++ theme.bold ++ "auto mode" ++ theme.reset ++ "   " ++ theme.live ++ "sudo" ++ theme.reset, d.was.get(d.was.n - 1));
    try std.testing.expectEqualStrings(theme.live ++ theme.bold ++ "#" ++ theme.reset ++ " make", d.was.get(d.was.n - 3));
    d.show(.{ .line = "make", .cur = 4, .mode = "auto", .under = "  one\n", .listed = true });
    try std.testing.expect(std.mem.startsWith(u8, d.was.get(d.was.n - 5), theme.dim ++ theme.pick)); // the mark is in the list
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
