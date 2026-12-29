//! Tests of display.zig.
const std = @import("std");
const live = @import("live.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const Screen = @import("screen.zig").Screen;
const display = @import("display.zig");
const Panel = display.Panel;
const Display = display.Display;

test "what goes on: reading, thinking, a file being written, and the tokens of the whole exchange" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .docked = true, .gpa = std.testing.allocator };
    d.t0 = std.Io.Timestamp.now(d.io, .awake);
    d.think_start = d.t0;
    d.md = .{ .out = &out.writer, .color = false };
    const s = d.sink();
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    var q: [600]u8 = undefined;
    d.began();
    s.progress.?(s.ctx, 4096, 8400);
    try std.testing.expectEqualStrings("Reading", d.now(&b, &t, &q, 40).what);
    try std.testing.expectEqual([2]usize{ 4096, 8400 }, d.now(&b, &t, &q, 40).read);
    try s.thinking(s.ctx, "The test fails.\nSo ");
    const n = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("The test fails.\nSo\n", n.thought);
    s.writing.?(s.ctx, "write_file", "a/b.py", 1, 8);
    s.writing.?(s.ctx, "write_file", "a/b.py", 12, 96);
    const w = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("Writing a/b.py, line 12", w.what);
    try std.testing.expectEqualStrings("", w.thought);
    try std.testing.expectEqual(@as(usize, 97), w.tokens);
    d.counted(120); // the server's own count
    s.writing.?(s.ctx, "run_command", "", 1, 8);
    try std.testing.expectEqual(@as(usize, 128), d.now(&b, &t, &q, 40).tokens);
}

test "a thought is one short line afterwards" {
    var buf: [512]u8 = undefined;
    var vis: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Thought for 12s\n", live.strip(&vis, Display.summary(&buf, 12.2)));
}

fn never(_: *anyopaque) bool {
    return false;
}

test "approvals: always allows (not denied), y allows, empty denies" {
    try std.testing.expect(Display.parseApproval("always") == .always);
    try std.testing.expect(Display.parseApproval("y") == .allow);
    try std.testing.expect(Display.parseApproval("") == .deny);
    try std.testing.expectEqualStrings("always", Display.sinkDecision("always"));
    try std.testing.expectEqualStrings("allow", Display.sinkDecision("y"));
    try std.testing.expectEqualStrings("deny", Display.sinkDecision("n"));
}

test "a remote tool_start shows in the live line and tool_end clears it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.thinking(s.ctx, "I look it up.");
    try s.tool_start.?(s.ctx, "Bash zig build test");
    try std.testing.expectEqual(@as(usize, 19), d.st.tool_len);
    try s.tool.?(s.ctx, "{}", "Bash zig build test", "ok output", true, 12);
    try std.testing.expectEqual(@as(usize, 0), d.st.tool_len);
    try s.thinking(s.ctx, "So that is it."); // it goes on in the same reply
    try std.testing.expect(d.st.phase == .thinking);
    try d.end();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Used 1 tool") != null);
    d.deinit();
}

test "an edit tool result shows its diff and counts" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\",\"old\":\"x\\n\",\"new\":\"y\\n\"}}", "Edit a.zig", "--- old\none\ntwo\nx\n+++ new\none\ntwo\ny\n", true, 3);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Edit a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "+1 -1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n  one\n  two\n- x\n+ y\n") != null); // no numbers: nobody said where it is
    try d.end();
    d.deinit();
}

test "per-line arena: tool lines do not leak on the GPA" {
    // onTool parses/summarises in a per-line arena freed on return; with the
    // testing allocator any leak of parse/valueAlloc memory fails this test.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":{\"path\":\"src/x.zig\"}}", "", "fn main(){}", true, 1);
    try d.end();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Read 1 file") != null);
    d.deinit();
}

test "an approval without an ask hook fails, an ask returning deny denies" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = gpa };
    // no ask hook (headless): the decision errors rather than approving
    try std.testing.expectError(error.NoApproval, Display.onApproveDecision(&d, "run_code", "{}", "c"));
    const No = struct {
        fn f(_: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            return "n";
        }
    };
    var dummy: u8 = 0;
    d.ask = .{ .ctx = &dummy, .f = No.f };
    try std.testing.expectEqualStrings("deny", try Display.onApproveDecision(&d, "run_code", "{}", "c"));
}

test "plain output is the reply alone; a terminal gets the spinner and its cursor back" {
    for ([_]bool{ false, true }) |color| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = color, .width = 40 };
        var dummy: u8 = 0;
        d.poll = .{ .ctx = &dummy, .f = never };
        d.begin();
        const s = d.sink();
        s.progress.?(s.ctx, 3, 9);
        try s.thinking(s.ctx, "Let me think about this.");
        try s.text(s.ctx, "\n\nHello **there**, a reply long enough to wrap.");
        try d.end();
        const got = out.written();
        if (!color) {
            try std.testing.expectEqualStrings("Hello **there**, a reply long enough to wrap.\n", got);
            continue;
        }
        const hide = std.mem.indexOf(u8, got, "\x1b[?25l").?;
        try std.testing.expect(std.mem.lastIndexOf(u8, got, "\x1b[?25h").? > hide);
        try std.testing.expect(std.mem.indexOf(u8, got, "Thought") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "\x1b[1mthere") != null);
    }
}

test "tool text never reaches the terminal with control bytes; our colours and UTF-8 stay" {
    const evil = "a\x1b]52;c;QUJD\x07b\x1b[2Jc\xc2\x9bd\r e\xe6\x97\xa5 \xf0\x9f\x91\x8d";
    const clean = "abc e日 👍";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .width = 80, .gpa = std.testing.allocator };
    // the summary line (model-supplied command), a failed result, a non-diff edit result
    try d.sink().tool.?(d.sink().ctx, "{\"name\":\"run_code\",\"arguments\":{\"cmd\":\"" ++ "x\\u001b]0;t\\u0007y" ++ "\"}}", "", evil, false, 5);
    try d.sink().tool.?(d.sink().ctx, "{\"name\":\"write_file\",\"arguments\":{\"path\":\"a\"}}", "Edit a", evil, true, 5);
    try d.row(d.out, &d.steps.items[0]); // (as a click opens it)
    try d.body(d.out, &d.steps.items[0], 4);
    try d.expandLast();
    var bad: usize = 0;
    var i: usize = 0;
    const w = out.written();
    while (i < w.len) : (i += 1) {
        if (w[i] == 0x1b) { // only our own SGR colours: ESC [ digits/; m
            var j = i + 1;
            if (j < w.len and w[j] == '[') j += 1 else bad += 1;
            while (j < w.len and (std.ascii.isDigit(w[j]) or w[j] == ';')) j += 1;
            if (j < w.len and w[j] == 'm') i = j else bad += 1;
        } else if (w[i] == 7 or w[i] == '\r') bad += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
    try std.testing.expect(std.mem.indexOf(u8, w, clean) != null);
    try std.testing.expect(std.mem.indexOf(u8, w, theme.dim) != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "]0;t") != null); // the ESC went, the rest is plain text
    d.deinit();
}

test "the approval question is filtered too" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 100, .gpa = std.testing.allocator };
    const Ask = struct {
        fn f(_: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            return "n";
        }
    };
    var dummy: u8 = 0;
    d.ask = .{ .ctx = &dummy, .f = Ask.f };
    _ = try d.sink().approve.?(d.sink().ctx, "run_code", "{\"cmd\":\"ls\\u001b]52;c;QQ==\\u0007\"}", "c");
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 7) == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ls ]52") != null);
}

test "the question speaks of logins only for a command that has them" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator };
    defer d.deinit();
    const Seen = struct {
        text: []const u8 = "",
        block: bool = false,
        fn f(ctx: *anyopaque, p: *Panel) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.text = p.qs[0].text;
            s.block = std.mem.eql(u8, p.qs[0].block, "make\nclean");
        }
    };
    var seen: Seen = .{};
    d.panel = .{ .ctx = &seen, .f = Seen.f };
    const s = d.sink();
    const once = @import("../turn.zig").once;
    const ours = @import("../turn.zig").ours;
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expectEqualStrings("Run this?", seen.text);
    _ = try s.approve.?(s.ctx, "run_command", "{\"why\":\"x\",\"always\":\"git push\",\"logins\":true}", ours);
    try std.testing.expectEqualStrings("Run this?", seen.text);
    // what it is about stands in the question and not above it, once
    try s.diff.?(s.ctx, "make\nclean", "");
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(seen.block and out.written().len == 0);
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(!seen.block);
}

test "chat display: the words are the thread, the work between them is one line right under them" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const th: theme.Theme = .{};
    var d: Display = .{ .out = undefined, .io = std.testing.io, .color = true, .gpa = a };
    d.dock(&out.writer, &th);
    d.width = 100;
    defer d.deinit();
    const s = d.sink();
    try d.said("fix it\nplease");
    d.begin();
    try s.thinking(s.ctx, "Look first.");
    try s.text(s.ctx, "I'll look.");
    try d.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read a.zig, 7 lines", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "1 of 4 failed   late: False is not true\n-----\nb", false, 1);
    d.begin(); // a reply without a word goes on in the same line
    try d.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":\"{\\\"paths\\\":[\\\"b.zig\\\",\\\"c.zig\\\"]}\"}", "Read 2 files: b.zig, c.zig", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"ask_user\",\"arguments\":{\"questions\":[{\"question\":\"When: now?\",\"header\":\"Time\"}]}}", "Asked you a question", "Time: After 30 days (Recommended)\n", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\"}}", "Changed a.zig at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"write_file\"}", "Created b.zig, 2 lines", "@@ -1,0 +1,2 @@\n+a\n+b\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"write_file\"}", "Created c.zig, 1 line", "@@ -1,0 +1,1 @@\n+a\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "4 passed\nok", true, 1);
    d.begin();
    try s.text(s.ctx, "\nDone.\n\n");
    try d.end();
    try d.finished("took 41s   $0.09");
    try d.said("/stats");
    const vis = try a.alloc(u8, out.written().len);
    defer a.free(vis);
    try std.testing.expectEqualStrings(
        \\› fix it
        \\  please
        \\
        \\● I'll look.
        \\  Read 3 files, ran 1 command, 1 failed
        \\  When: now?  After 30 days
        \\
        \\● Changed a.zig   +1 -1
        \\     3 - x
        \\     3 + y
        \\
        \\● Created b.zig   +2
        \\     1 + a
        \\     2 + b
        \\
        \\● Created c.zig   +1
        \\     1 + a
        \\
        \\● Ran 1 command
        \\
        \\● Done.
        \\
        \\  took 41s   $0.09
        \\
        \\› /stats
        \\
    , live.strip(vis, out.written()));
}

test "a command and what comes of it are one thing, several of them too, and one that nothing came of is not there" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const note = struct {
        fn f(x: *Display, s: []const u8) !void {
            try x.gap(.note);
            try x.out.print("  {s}\n", .{s});
        }
    }.f;
    try d.finished("41s   $0.09");
    try d.sent("/config"); // looked at, and closed again
    try d.sent("/model");
    try note(&d, "Haiku answers now.");
    try d.sent("/providers");
    try d.sent("/clear");
    try note(&d, "New chat.");
    try d.sent("hello");
    try note(&d, "Stopped.");
    try d.sent("/usage");
    for ([_][]const u8{ "one", "two", "three" }) |x| try note(&d, x);
    try d.sent("/help");
    try d.gap(.page);
    try d.out.writeAll("  a page of its own\n");
    try d.sent("/commit");
    d.began();
    try d.sent("/config");
    const vis = try a.alloc(u8, out.written().len);
    defer a.free(vis);
    try std.testing.expectEqualStrings(
        \\  41s   $0.09
        \\
        \\› /model
        \\  Haiku answers now.
        \\› /clear
        \\  New chat.
        \\
        \\› hello
        \\
        \\  Stopped.
        \\
        \\› /usage
        \\  one
        \\  two
        \\  three
        \\
        \\› /help
        \\
        \\  a page of its own
        \\
        \\› /commit
        \\
    , live.strip(vis, out.written()));
}

test "a line opens with all that its step said, one for several into those, a change anew; and nothing once it is dropped" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true, .flows = true };
    defer d.deinit();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make all\\ntest\"}}", "Ran make all", "exit 2\n… 2 more lines (Ctrl+O)\nthree", false, 5);
    try s.tool_all.?(s.ctx, "one\ntwo\nthree\n[exit 2]");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a\"}}", "Changed a at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try s.tool_all.?(s.ctx, "Changed a at line 3.");
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read a, 2 lines", "", true, 5);
    try s.tool_all.?(s.ctx, "a, 2 lines:\nx\ny");
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "4 passed", true, 5);
    try s.tool_all.?(s.ctx, "ok\n[exit 0]");
    // two lines and a change; the second line was written twice, the second time in its place
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), Screen.block ++ "s;"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), Screen.block ++ "u;"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.written(), Screen.block ++ "\x07"));
    for ([_]struct { u32, Display.Whole, []const u8 }{
        .{ 1, .under, "Ran make all   exit 2      make all      test      one      two      three      [exit 2]" },
        .{ 3, .all, "● Changed a   +1 -1     3 - x     3 + y" },
        .{ 4, .under, "Read a, 2 lines    Ran make   4 passed" },
        .{ 5, .under, "a, 2 lines:      x      y" },
        .{ 6, .under, "ok      [exit 0]" },
        .{ 9, .gone, "" },
    }) |x| {
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(a);
        errdefer std.debug.print("step {d}\n", .{x[0]});
        try std.testing.expectEqual(x[1], try d.whole(a, x[0], &o));
        var b: [900]u8 = undefined;
        const bare = try a.dupe(u8, live.strip(&b, o.items));
        defer a.free(bare);
        for ([_][]const u8{ "s;5", "s;6", "\n", "\x07" }) |m| { // (what is left of the marks)
            const k = std.mem.replace(u8, bare, m, "", bare);
            @memset(bare[bare.len - k * m.len ..], ' ');
        }
        const flat = bare;
        try std.testing.expectEqualStrings(x[2], std.mem.trim(u8, flat, " "));
    }
}

test "a subagent leaves one line, at once when it is over, and a click opens its answer; a chat from before has the same" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = a, .flows = true, .width = 74 };
    defer d.deinit();
    d.docked = true;
    d.crew.gpa = a;
    try std.testing.expectEqualStrings("it was stuck on the same call", Display.whyShort(@import("../subagents/mates.zig").cut_off ++ "it was stuck on the same call. To let it finish\nmore"));
    d.crew.start();
    var two: [2]?*@import("../subagents/crew.zig").One = undefined;
    for (&two, [_][]const u8{ "Audit codecs", "Audit minis" }) |*x, n| {
        x.* = d.crew.add(n);
        d.crew.begin(x.*);
        x.*.?.from = std.math.maxInt(i64) / 2; // no time behind their lines, however slow the machine is
    }
    d.subOver(two[0], true, "All good.");
    d.subOver(two[1], false, @import("../subagents/mates.zig").cut_off ++ "No connection to a.org could be made (its certificate). To let it finish call task.");
    d.crew.over();
    const seen = try a.dupe(u8, out.written());
    defer a.free(seen);
    for ([_][]const u8{ "Finished \"Audit codecs\"", "Failed \"Audit minis\"   No connection to a.org could be made\n" }) |s| {
        errdefer std.debug.print("{s}\n", .{seen});
        try std.testing.expect(std.mem.indexOf(u8, seen, s) != null);
    }
    const s = d.sink();
    const call = "{\"name\":\"task\",\"arguments\":{\"title\":\"Audit codecs\",\"prompt\":\"p\"}}";
    try s.tool.?(s.ctx, call, "Subagent: Audit codecs, 3 steps", "All good.", true, 5);
    try std.testing.expectEqualStrings(seen, out.written()); // nothing is said twice
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(a);
    try std.testing.expect(try d.whole(a, d.step_id - 1, &o) == .under and std.mem.indexOf(u8, o.items, "All good.") != null);
    // as it is shown again later there is no row of it
    out.clearRetainingCapacity();
    try s.tool.?(s.ctx, call, "Subagent: Audit codecs, 3 steps", "All good.", true, 31_000);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Finished \"Audit codecs\"   31s\n") != null and std.mem.indexOf(u8, out.written(), "Ran") == null);
}

test "what stood over a question goes once it is answered, and what came of it has its usual place" {
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true, .flows = true };
    defer d.deinit();
    const s = d.sink();
    var x: Screen = .{ .gpa = a, .width = 60 };
    defer x.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(o: *std.Io.Writer.Allocating, y: *Screen, p: *std.ArrayList(u8), al: std.mem.Allocator, want: []const u8) !void {
            try y.add(o.written(), p);
            o.clearRetainingCapacity();
            var all: std.ArrayList(u8) = .empty;
            defer all.deinit(std.testing.allocator);
            try y.everything(&all);
            const b = try al.alloc(u8, all.items.len);
            try std.testing.expectEqualStrings(want, live.strip(b, all.items));
        }
    };
    d.begin();
    try s.text(s.ctx, "Now.");
    try d.end();
    try s.diff.?(s.ctx, "Run make", "");
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n\n● Run make\n");
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "4 passed", true, 5);
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n  Ran 1 command\n");
    try s.diff.?(s.ctx, "Change a.py", "@@ -3,1 +3,1 @@\n-x\n+y\n");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\"}", "Changed a.py at line 3.", "", true, 5);
    try s.diff.?(s.ctx, "Change b.py", "@@ -1,1 +1,1 @@\n-x\n+y\n");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\"}", "Not changed: b.py", "", false, 5);
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n  Ran 1 command\n\n● Changed a.py   +1 -1\n     3 - x\n     3 + y\n\n● 1 change not made\n");
}

test "what a running command prints shows in its last rows, a progress bar as it stands" {
    var peek: @import("../../../agent_tools/shell/shell.zig").Peek = .{};
    var d: Display = .{ .out = undefined, .io = std.testing.io, .color = true, .gpa = std.testing.allocator, .docked = true, .peek = &peek };
    const s = d.sink();
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    var q: [900]u8 = undefined;
    d.on = true;
    try s.tool_start.?(s.ctx, "Run make");
    const n = peek.begin();
    try std.testing.expectEqualStrings("", d.now(&b, &t, &q, 40).tail);
    peek.add(n, "one\ntwo\n\n10%\r50%\r\nfour\x1b[2Jx\n");
    try std.testing.expectEqualStrings("two\n50%\nfourx\n", d.now(&b, &t, &q, 40).tail);
    try std.testing.expectEqualStrings("Running make", d.now(&b, &t, &q, 40).what);
    try s.tool_start.?(s.ctx, "Checking a.py");
    try std.testing.expectEqualStrings("", d.now(&b, &t, &q, 40).tail);
}

test "a long command that asks is wrapped inside the margin" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator, .width = 40 };
    defer d.deinit();
    const s = d.sink();
    try s.diff.?(s.ctx, "Run mkdir -p lib && mv textutil.py lib/text.py && sed -i 's/textutil/lib.text/' test_text.py\necho aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "");
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, out.written(), "\n"), '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        try std.testing.expect(text.width(l) < 40);
        if (n > 0) try std.testing.expect(std.mem.startsWith(u8, l, "  "));
    }
    try std.testing.expect(n >= 5);
}

test "a step begins anew with what runs, not with its words: the same command twice is two, a file's next line is none" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .docked = true };
    defer d.deinit();
    const s = d.sink();
    const T = struct {
        /// Whether it began anew since the last look.
        fn anew(x: *Display) bool {
            defer x.st.since = 5;
            return x.st.since != 5;
        }
    };
    d.begin();
    try std.testing.expect(T.anew(&d));
    try s.thinking(s.ctx, "a");
    try std.testing.expect(T.anew(&d));
    try s.thinking(s.ctx, "b");
    try std.testing.expect(!T.anew(&d));
    s.writing.?(s.ctx, "write_file", "a.py", 1, 8);
    try std.testing.expect(T.anew(&d));
    s.writing.?(s.ctx, "write_file", "a.py", 12, 96);
    try std.testing.expect(!T.anew(&d));
    for (0..2) |_| {
        try s.tool_start.?(s.ctx, "Run make");
        try std.testing.expect(T.anew(&d));
        try s.tool_start.?(s.ctx, "Run make"); // (it asked for a host, and goes on)
        try std.testing.expect(!T.anew(&d));
        try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "", true, 5);
        _ = T.anew(&d);
    }
}

test "a change's title leaves out what its lines say themselves" {
    for ([_][2][]const u8{ .{ "Changed a.py at line 3", "Changed a.py" }, .{ "Changed a.py at lines 48, 1", "Changed a.py" }, .{ "Changed a.py: lines 3-5 replaced", "Changed a.py" }, .{ "Created b.py, 50 lines", "Created b.py" }, .{ "Wrote b.py", "Wrote b.py" } }) |x| try std.testing.expectEqualStrings(x[1], Display.bareName(x[0]));
}

test "in the terminal's own history too the work stands between the words it was done between" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const s = d.sink();
    for ([_][]const u8{ "First.\n", "Second.\n" }) |t| {
        d.begin();
        try s.text(s.ctx, t);
        try d.end();
        try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "", true, 1);
    }
    try d.finished("4s");
    var b: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("● First.\n  Ran 1 command\n\n● Second.\n  Ran 1 command\n\n  4s\n", live.strip(&b, out.written()));
}

test "a quick answer ends without a word, and what comes after it is no part of it" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const s = d.sink();
    for (0..2) |_| {
        d.begin();
        try s.text(s.ctx, "Hello.\n");
        try d.end();
        try d.finished("");
    }
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "", true, 1);
    try d.finished("stopped");
    var b: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("● Hello.\n\n● Hello.\n\n● Ran 1 command\n\n  stopped\n", live.strip(&b, out.written()));
}

test "a failure is grey while the reply runs; what is broken still as it ends turns red where it stands" {
    const a = std.testing.allocator;
    const Run = struct {
        d: Display,
        out: std.Io.Writer.Allocating,
        s: Screen,

        fn run(r: *@This(), cmd: []const u8, show: []const u8, ok: bool) !void {
            var b: [400]u8 = undefined;
            const k = r.d.sink();
            try k.tool.?(k.ctx, try std.fmt.bufPrint(&b, "{{\"name\":\"run_command\",\"arguments\":{{\"command\":\"{s}\"}}}}", .{cmd}), try std.fmt.bufPrint(b[300..], "Ran {s}", .{cmd}), show, ok, 1);
        }
        fn says(r: *@This(), t: []const u8) !void {
            r.d.begin();
            const k = r.d.sink();
            try k.text(k.ctx, t);
            try r.d.end();
        }
        /// All that stands there by now.
        fn seen(r: *@This()) ![]const u8 {
            try r.d.out.flush();
            if (!r.d.flows) return r.out.written();
            var past: std.ArrayList(u8) = .empty;
            defer past.deinit(a);
            try r.s.add(r.out.written(), &past);
            r.out.clearRetainingCapacity();
            return r.s.b.items;
        }
        /// The lines with red in them.
        fn red(r: *@This(), want: []const []const u8) !void {
            var it = std.mem.splitScalar(u8, try r.seen(), '\n');
            var n: usize = 0;
            while (it.next()) |l| if (std.mem.indexOf(u8, l, theme.bad) != null) {
                errdefer std.debug.print("{s}\n", .{l});
                try std.testing.expect(n < want.len and std.mem.indexOf(u8, l, want[n]) != null);
                n += 1;
            };
            errdefer std.debug.print("{s}\n", .{r.seen() catch ""});
            try std.testing.expectEqual(want.len, n);
        }
    };
    for ([_]bool{ true, false }) |own| for ([_]usize{ 148, 60 }) |cols| {
        var r: Run = .{ .d = undefined, .out = .init(a), .s = .{ .gpa = a, .width = cols } };
        defer r.out.deinit();
        defer r.s.deinit();
        r.d = .{ .out = &r.out.writer, .io = std.testing.io, .color = true, .width = cols, .gpa = a, .docked = true, .flows = own };
        defer r.d.deinit();
        try r.d.said("go");
        try r.run("pacman -Q tmux", "exit 1   config file could not be read", false);
        try r.says("No pacman here.\n");
        try r.run("python3 -m unittest", "1 of 4 failed   test_late: no", false);
        try r.run("make", "exit 2   a.c:3: expected ';'", false);
        try r.red(&.{});
        try r.says("I repair the test first.\n");
        try r.run("python3 -m unittest", "4 passed", true);
        // the terminal's own history keeps what was true when it was written there
        try r.red(if (own) &.{} else &.{"2 failed"});
        try r.says("The build is still broken.\n");
        const before = try a.dupe(u8, try r.seen());
        defer a.free(before);
        try r.d.finished("4s");
        try r.red(&.{"2 failed"});
        if (!own) continue;
        // the same words and rows, and once it is opened only what is broken is red
        var x: std.ArrayList(u8) = .empty;
        defer x.deinit(a);
        var b1: [4096]u8 = undefined;
        var b2: [4096]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, live.strip(&b1, try r.seen()), live.strip(&b2, before)));
        const id = for (r.d.steps.items) |s| {
            if (s.red) break s.group;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(try r.d.whole(a, id, &x) == .under);
        var it = std.mem.splitScalar(u8, x.items, '\n');
        while (it.next()) |l| try std.testing.expectEqual(std.mem.indexOf(u8, l, "Ran make") != null, std.mem.indexOf(u8, l, theme.bad) != null);
        // the next message has nothing to do with it
        try r.d.said("and now");
        try r.run("make", "", true);
        try r.d.finished("1s");
        try r.red(&.{"2 failed"});
    };
}

test "speed: it is the chat's own model's while it writes, and the reply's figure takes its place" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator };
    for ([_]bool{ false, true }) |own| {
        d.metered = own;
        d.meter = .{};
        d.rate = 71;
        for (0..30) |i| d.flowed(5, @intCast(1000 + i * 100));
        try std.testing.expectApproxEqAbs(@as(f64, if (own) 50 else 71), d.rate, 0.01);
    }
    d.seedMeters(100, 1000, 0); // a reply too short to measure: the last number stays
    try std.testing.expectApproxEqAbs(@as(f64, 50), d.rate, 0.01);
    d.seedMeters(100, 1000, 64);
    try std.testing.expectEqual(@as(f64, 64), d.rate);
}
