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
    try std.testing.expectEqualStrings("Reading…", d.now(&b, &t, &q, 40).what);
    try std.testing.expectEqual([2]usize{ 4096, 8400 }, d.now(&b, &t, &q, 40).read);
    try s.thinking(s.ctx, "The test fails.\nSo ");
    const n = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("The test fails.\nSo\n", n.thought);
    s.writing.?(s.ctx, "write_file", "a/b.py", 1, 8);
    s.writing.?(s.ctx, "write_file", "a/b.py", 12, 96);
    const w = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("Writing…", w.what);
    try std.testing.expectEqualStrings("", w.thought);
    try std.testing.expectEqual(@as(usize, 97), w.tokens);
    d.counted(120); // the server's own count
    s.writing.?(s.ctx, "run_command", "", 1, 8);
    try std.testing.expectEqual(@as(usize, 128), d.now(&b, &t, &q, 40).tokens);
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
    try std.testing.expectEqualStrings("Can I run this?", seen.text);
    _ = try s.approve.?(s.ctx, "run_command", "{\"why\":\"x\",\"always\":\"git push\",\"logins\":true}", ours);
    try std.testing.expectEqualStrings("Can I run this?", seen.text);
    // what it is about stands in the question and not above it, once
    try s.diff.?(s.ctx, "make\nclean", "");
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(seen.block and out.written().len == 0);
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(!seen.block);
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
    try std.testing.expectEqualStrings("Building…", d.now(&b, &t, &q, 40).what);
    try s.tool_start.?(s.ctx, "Checking a.py");
    try std.testing.expectEqualStrings("", d.now(&b, &t, &q, 40).tail);
}

test "live line: a shell line is said in plain words, by the program it ends up running" {
    var b: [192]u8 = undefined;
    const tail = "/home/u/.claude/projects/P/768fb8b1-3de9-4a5b-9c9d-0123456789ab.jsonl";
    for ([_][2][]const u8{
        .{ "make", "Running make" },
        .{ "cat MEMORY.md", "Reading MEMORY.md" },
        .{ "head -20 src/a.zig", "Reading src/a.zig" },
        .{ "grep -rn needle src", "Searching for needle" },
        .{ "rg 'hello world' .", "Searching for hello world" },
        .{ "git status --short", "Checking git" },
        .{ "git -C repo log --oneline -3", "Checking git" },
        .{ "git push", "Running git push" },
        .{ "ls -la", "Listing ." },
        .{ "cd repo && cat MEMORY.md", "Reading MEMORY.md" },
        .{ "F=/home/u/x FOO=1 make", "Running make" },
        .{ "cd x; FOO=1 make test 2>&1 | tail -5", "Running make test" },
        .{ "for i in 1 2 3; do grep needle f; done", "Searching for needle" },
        .{ "for i in $(seq 1 60); do sleep 1; done", "Running sleep 1 s" },
        .{ "for i in 1 2 3; do sleep 30; grep needle f; done", "Searching for needle" },
        .{ "sleep 30", "Running sleep 30 s" },
        .{ "timeout 20 python3 -m unittest tests.test_store", "Running python3 -m unittest" },
        .{ "sudo -n make test", "Running make test" },
        .{ "curl -s https://a.org/b", "Fetching a.org/b" },
        .{ "tail -20 /home/u/.claude/projects/P/768fb8b1-3de9-4a5b-9c9d-0123456789ab.jsonl", "Running tail on 768fb8b1….jsonl" },
    }) |x| {
        const got = Display.plainTask(&b, x[0]);
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], got });
        try std.testing.expectEqualStrings(x[1], got);
    }
    // the assignment in the screenshot, with the file it tails
    const cmd = try std.fmt.bufPrint(&b, "F={s} tail -f {s}", .{ tail, tail });
    try std.testing.expectEqualStrings("Running tail on 768fb8b1….jsonl", Display.plainTask(&b, cmd));
}

test "live line: the steps stand over it while a turn runs, and fold into the count when it speaks" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator, .docked = true };
    defer d.deinit();
    const s = d.sink();
    var above: [1200]u8 = undefined;
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    var q: [900]u8 = undefined;
    const tail = "/home/u/.claude/projects/P/768fb8b1-3de9-4a5b-9c9d-0123456789ab.jsonl";
    d.begin();
    try std.testing.expectEqualStrings("", d.stepsAbove(&above, 80));
    try s.tool_start.?(s.ctx, "Reading MEMORY.md");
    try std.testing.expectEqualStrings("Reading…", d.now(&b, &t, &q, 80).what); // (the live line says one word)
    try std.testing.expectEqualStrings("", d.stepsAbove(&above, 80));
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":{\"path\":\"MEMORY.md\"}}", "Read MEMORY.md, 3 lines", "", true, 5);
    try std.testing.expectEqualStrings("Read 1 file\n", d.stepsAbove(&above, 80));
    var run: [300]u8 = undefined;
    try s.tool_start.?(s.ctx, try std.fmt.bufPrint(&run, "Run F={s} tail -n 20 {s}", .{ tail, tail }));
    try std.testing.expectEqualStrings("Running…", d.now(&b, &t, &q, 80).what);
    try std.testing.expectEqualStrings("Read 1 file\nRunning tail on 768fb8b1….jsonl\n", d.stepsAbove(&above, 80)); // (the running command over the line, while it runs)
    var sum: [300]u8 = undefined;
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"tail\"}}", try std.fmt.bufPrint(&sum, "Ran F={s} tail -n 20 {s}", .{ tail, tail }), "", true, 5);
    try std.testing.expectEqualStrings("Read 1 file, ran 1 command\n", d.stepsAbove(&above, 80));
    // (the turn speaks: the steps are gone, and the usual count stands in their place)
    out.clearRetainingCapacity();
    try s.text(s.ctx, "Done.\n");
    try std.testing.expectEqualStrings("", d.stepsAbove(&above, 80));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Read 1 file, ran 1 command") != null);
}

test "live line: a command runs over it by name and under it by one word; waiting on its job the same" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator, .docked = true };
    defer d.deinit();
    const s = d.sink();
    var above: [1200]u8 = undefined;
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    var q: [900]u8 = undefined;
    d.begin();
    try s.tool_start.?(s.ctx, "Run zig build");
    try std.testing.expectEqualStrings("Building…", d.now(&b, &t, &q, 80).what);
    try std.testing.expectEqualStrings("Running zig build\n", d.stepsAbove(&above, 80));
    try s.tool_start.?(s.ctx, "Run zig test");
    try std.testing.expectEqualStrings("Testing…", d.now(&b, &t, &q, 80).what);
    try std.testing.expectEqualStrings("Running zig test\n", d.stepsAbove(&above, 80));
    // waiting on a background job is told as its command again, never as a job waited for
    try s.tool_start.?(s.ctx, "Waiting for job 1: zig build");
    try std.testing.expectEqualStrings("Building…", d.now(&b, &t, &q, 80).what);
    try std.testing.expect(std.mem.indexOf(u8, d.now(&b, &t, &q, 80).what, "Waiting") == null);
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
