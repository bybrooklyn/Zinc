//! The row at the mouse: what Copy takes, what Info says, and that it is gone without a trace.
const std = @import("std");
const theme = @import("../screen/theme.zig");
const Typed = @import("../loop.zig").Typed;
const at_mouse = @import("at_mouse.zig");
const t = std.testing;
const eq = t.expectEqualStrings;

const code = "def nightly(db):\n    for loan in db.open():\n        loan.late = True";
const answer = "Nothing marks them **late**. This does:\n\n```python\n" ++ code ++ "\n```\n\nAnd `ls` is a command:\n\n```\nls\n```\n\nDone.";

const Stand = struct {
    x: Typed = undefined,
    out: std.Io.Writer.Allocating = undefined,
    from: usize = 0, // rows before this one are not looked at

    fn init(s: *Stand) !void {
        s.x.init();
        s.out = .init(t.allocator);
        const d = &s.x.c.disp;
        d.out = &s.out.writer;
        d.flows = true;
        d.color = true;
        d.width = 100;
        s.x.b.dock.color = true;
        s.x.b.dock.rows = 60;
        s.x.b.theme = theme.from(.{ 0, 0, 0 }, true);
        s.x.b.dock.th = &s.x.b.theme;
        d.th = &s.x.b.theme;
    }

    fn deinit(s: *Stand) void {
        s.x.c.disp.out = &s.x.none.writer;
        s.x.deinit();
        s.out.deinit();
    }

    /// What was written stands on the screen.
    fn stands(s: *Stand) !void {
        try s.x.c.disp.out.flush();
        try s.x.b.dock.scr.?.add(s.out.written(), &s.x.b.dock.past);
        s.out.clearRetainingCapacity();
        s.x.b.dock.stale = true;
        _ = s.x.shows("");
    }

    /// The first row of the window that has `part` in it.
    fn row(s: *Stand, part: []const u8) !usize {
        const scr = &s.x.b.dock.scr.?;
        var b: [2000]u8 = undefined;
        for (scr.rows.items, 0..) |r, i| {
            if (i < s.from) continue;
            const got = @import("../screen/live.zig").strip(&b, scr.b.items[r.from..r.to]);
            if (std.mem.indexOf(u8, got, part) != null) return @intCast(@as(isize, @intCast(i)) - scr.at);
        }
        return error.TestNotThere;
    }

    fn right(s: *Stand, part: []const u8, col: usize) !*at_mouse.Row {
        const b = &s.x.b;
        b.dock.stale = true;
        _ = s.x.shows(""); // (a step can have opened)
        b.dock.lock();
        defer b.dock.unlock();
        try b.mouse(.{ .what = .menu, .y = @intCast(try s.row(part)), .x = @intCast(col) });
        return &b.row;
    }

    fn do(s: *Stand, m: @import("keys.zig").Key) !void {
        const b = &s.x.b;
        b.dock.lock();
        defer b.dock.unlock();
        try b.key(m);
    }

    fn lies(s: *Stand, buf: []u8) []const u8 {
        return @import("../screen/live.zig").strip(buf, (s.x.b.dock.scr.?.lay orelse return "").s);
    }
};

test "a right click opens one row: Copy takes what is under it, as it was written, and Info has what is known" {
    var s: Stand = .{};
    try s.init();
    defer s.deinit();
    const b = &s.x.b;
    const d = &s.x.c.disp;
    var buf: [400]u8 = undefined;
    try d.said("why are they\nnever late?");
    d.keep(.{ .text = "why are they\nnever late?", .mine = true });
    const k = d.sink();
    d.begin();
    try k.text(k.ctx, "First the tests.\n");
    try d.end();
    try k.tool.?(k.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make test\"}}", "Ran make test", "exit 2   a.c:3: no\none\ntwo\n", false, 2300);
    try k.tool.?(k.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"b.zig\"}}", "Changed b.zig at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try k.tool.?(k.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"ls\"}}", "Ran ls", "a\nb\n[exit 0]\n", true, 40);
    d.begin();
    try k.text(k.ctx, answer);
    try d.end();
    d.keep(.{ .text = answer, .name = "Qwen4", .ms = 86_000, .tokens = 412, .rate = 41 });
    try d.finished("took 1m 26s");
    try s.stands();

    const y = try s.row("nightly");
    try eq(code, (try s.right("nightly", 12)).of.copy);
    try eq("  Copy   Info ", s.lies(&buf)[1..15]);
    try t.expect(b.row.y == y + 1 and b.row.x == 12);
    try eq("ls", (try s.right("  ls", 5)).of.copy); // the second block
    try eq("Copied the code", b.row.of.said);
    // Info stands in the same place; any other key closes it and is typed
    try s.do(.right);
    try s.do(.enter);
    try eq("   Qwen4   1m 26s   412 tokens   41 tok/s   ", s.lies(&buf));
    try s.x.keys_("a");
    try t.expect(!b.row.there() and b.dock.scr.?.lay == null);
    try eq("a", s.x.line());
    // the words around the code: all of it, with its Markdown
    try eq(answer, (try s.right("Done.", 3)).of.copy);
    try eq(answer, (try s.right("Nothing marks", 3)).of.copy);
    try eq("Copied the answer", b.row.of.said);
    // a click on Copy
    b.dock.lock();
    try t.expect(b.takes(b.row.y, b.row.x + 3) and !b.takes(b.row.y, b.row.x + 90));
    try b.mouse(.{ .what = .press, .y = @intCast(b.row.y), .x = @intCast(b.row.x + 3) });
    b.dock.unlock();
    try t.expect(!b.row.there());
    try eq("Copied the answer", b.said[0..b.said_n]);
    // the line of work
    const r = try s.right("Ran 1 command", 4);
    try eq("make test", r.of.copy);
    try eq("Copied the command", r.of.said);
    try t.expect(std.mem.endsWith(u8, r.of.info, "   2.3s   3 lines"));
    try eq("  Copy   Info   Open ", s.lies(&buf)[1..22]);
    const id = r.of.id;
    for ([_]@import("keys.zig").Key{ .left, .enter }) |x| try s.do(x);
    try t.expect(b.dock.scr.?.isOpen(id) and !b.row.there());
    s.from = try s.row("Changed b.zig");
    try eq("exit 0   0.0s   2 lines", (try s.right("Ran 1 command", 4)).of.info);
    s.from = 0;
    try eq("b.zig", (try s.right("Changed b.zig", 4)).of.copy);
    // the user's own, and words that nobody kept
    try eq("why are they\nnever late?", (try s.right("never late?", 4)).of.copy);
    try eq("5 words", b.row.of.info);
    try eq("First the tests.", (try s.right("First the tests", 4)).of.copy);
    try eq("Copied the text", b.row.of.said);
    // nothing: an empty row, and the time under the answer. A click beside it only closes it
    for ([_][]const u8{ "took 1m", "Done." }) |p| {
        _ = try s.right("Done.", 3);
        b.dock.lock();
        try b.mouse(.{ .what = .menu, .y = @intCast(try s.row(p) + @intFromBool(p[0] == 'D')), .x = 4 });
        b.dock.unlock();
        try t.expect(!b.row.there());
    }
    try t.expect((try s.right("Done.", 3)).there());
    b.dock.lock();
    try b.mouse(.{ .what = .press, .y = 3, .x = 90 });
    b.dock.unlock();
    try t.expect(!b.row.there() and b.from == null and b.dock.scr.?.mark == null);
    // it stays inside the window, and what is marked goes before all else
    try t.expect((try s.right("Nothing marks", 99)).x == b.dock.scr.?.width - b.row.w);
    b.dock.scr.?.mark = .{ b.dock.scr.?.spot(@intCast(try s.row("Nothing marks")), 2), b.dock.scr.?.spot(@intCast(try s.row("Nothing marks")), 9) };
    try eq("Nothing", (try s.right("Nothing marks", 4)).of.copy);
    // by the keyboard: the last thing that stands there
    try s.do(.escape);
    b.dock.scr.?.mark = null;
    try s.do(.look);
    try eq(answer, b.row.of.copy);
}

test "a right click: /clear closes the row, and /undo brings the old text back without it" {
    var s: Stand = .{};
    try s.init();
    defer s.deinit();
    const b = &s.x.b;
    const d = &s.x.c.disp;
    d.turn = .{ .ctx = b, .f = @TypeOf(b.*).leaf, .hold = @TypeOf(b.*).hold };
    try d.said("hello there");
    try s.stands();
    _ = try s.right("hello", 5);
    try t.expect(b.row.there());
    var p = (try @import("../screen/page.zig").Page.aside(d)).?; // (what /clear does; it waited for the turn)
    // the words of the row are the row's: the text that is put away must not go on pointing at them
    const kept = p.scr.lay != null;
    try p.back();
    try t.expect(!kept);
    try t.expect(!b.row.there() and b.dock.scr.?.lay == null);
}

test "a right click: a row that the part below covers is gone, and Enter sends the message" {
    var s: Stand = .{};
    try s.init();
    defer s.deinit();
    const b = &s.x.b;
    const d = &s.x.c.disp;
    b.dock.rows = 24;
    const k = d.sink();
    d.begin();
    for (0..40) |_| try k.text(k.ctx, "- a line of the answer\n");
    try d.end();
    try s.stands();
    try s.x.keys_("a draft");
    _ = s.x.shows("");
    b.dock.lock();
    try b.mouse(.{ .what = .menu, .y = @intCast(b.dock.rows - b.dock.h - 2), .x = 5 });
    b.dock.unlock();
    try t.expect(b.row.there());
    d.crew.start();
    for ([_][]const u8{ "Audit the site", "Audit the codecs", "Audit the docs" }) |n| d.crew.begin(d.crew.add(n));
    for (0..3) |_| _ = s.x.shows("");
    try t.expect(b.row.y >= b.dock.rows - b.dock.h or !b.row.there()); // (else this tests nothing)
    try s.do(.enter);
    try eq("", s.x.line());
    try t.expect(b.waiting.any());
}

test "a right click: Copy takes an answer whose thinking was cut short as it was written" {
    var s: Stand = .{};
    try s.init();
    defer s.deinit();
    const d = &s.x.c.disp;
    const k = d.sink();
    for ([_][]const u8{ "took 1m 26s", "stopped", "cut: the context is full", "thinking cut short" }) |end| {
        errdefer std.debug.print("{s}\n", .{end});
        d.begin();
        try k.text(k.ctx, "It is **late**.");
        try d.end();
        d.keep(.{ .text = "It is **late**.", .tokens = 5 });
        try d.finished(end);
        try s.stands();
        try eq("It is **late**.", (try s.right("It is late", 5)).of.copy);
        try s.do(.escape);
        s.from = s.x.b.dock.scr.?.rows.items.len;
    }
}
