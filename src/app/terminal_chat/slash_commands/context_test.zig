//! /context: every part of a request in its place, against the server's own count.
const std = @import("std");
const context = @import("context.zig");
const convo = @import("../convo.zig");
const shorten = @import("../saved_chats/shorten.zig");
const Remote = @import("../who_answers/remote.zig").Remote;
const Chat = @import("../repl.zig").Chat;
const Rig = @import("../coding/coder_test.zig").Rig;
const t = std.testing;

const Bed = struct {
    ar: std.heap.ArenaAllocator,
    r: Remote,
    out: std.Io.Writer.Allocating,
    c: Chat,

    fn init(b: *Bed) void {
        b.ar = .init(t.allocator);
        b.r = .{ .gpa = t.allocator, .port = 0, .n_ctx = 65536 };
        b.out = .init(t.allocator);
        b.c = Chat.init(t.allocator, t.io, .{ .remote = &b.r }, &b.out.writer, false);
    }

    fn deinit(b: *Bed) void {
        b.c.deinit();
        b.out.deinit();
        b.ar.deinit();
    }

    /// An exchange with two steps, thinking, a hook, and a command of the user's after it.
    fn fill(b: *Bed) !void {
        const c = &b.c;
        c.instructions = .{ .text = "[Instructions from /p/AGENTS.md]\nUse tabs.\n\n[Instructions from /p/sub/CLAUDE.md]\nNo emoji." };
        try c.setSystemText("be brief");
        const long: [4000]u8 = @splat('x');
        try c.convo.add(.{ .role = .user, .content = "fix the test" ++ convo.hook_mark ++ "it is Monday" });
        try c.convo.add(.{ .role = .assistant, .content = "I look.", .reasoning = "one two three", .calls = &.{
            .{ .id = "a", .name = "read_file", .args = "{\"path\":\"src/a.zig\"}" },
            .{ .id = "b", .name = "run_command", .args = "{\"command\":\"cargo test\"}" },
        } });
        try c.convo.add(.{ .role = .tool, .content = &long, .call_id = "a" });
        try c.convo.add(.{ .role = .tool, .content = &long, .brief = "ok, 3 tests", .call_id = "b" });
        try c.convo.add(.{ .role = .assistant, .content = "", .reasoning = "gone from the request", .mute = true, .calls = &.{
            .{ .id = "a", .name = "edit_file", .args = "{\"path\":\"src/a.zig\",\"old\":\"x\",\"new\":\"y\"}" },
            .{ .id = "d", .name = "mcp__github__get_issue", .args = "{\"n\":1}" },
        } });
        try c.convo.add(.{ .role = .tool, .content = "Changed src/a.zig at line 1.", .call_id = "a" });
        try c.convo.add(.{ .role = .tool, .content = "It breaks.", .call_id = "d" });
        try c.convo.add(.{ .role = .assistant, .content = "**Fixed.** The test passes.\nAnd more." });
        c.counted = c.convo.msgs.items.len;
        try c.convo.add(.{ .role = .user, .aside = true, .content = convo.ran_mark ++ "$ git status\nclean" });
    }
};

test "context: what is sent stands in its part, all of it and once" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    try b.fill();
    const l = try context.pieces(b.ar.allocator(), &b.c);
    const Want = struct { context.Part, []const u8, []const u8 };
    const want = [_]Want{
        .{ .own, "your system prompt", "be brief" },
        .{ .project, "AGENTS.md", "[Instructions from /p/AGENTS.md]\nUse tabs.\n\n" },
        .{ .project, "CLAUDE.md", "[Instructions from /p/sub/CLAUDE.md]\nNo emoji." },
        .{ .messages, "message: fix the test", "fix the test" },
        .{ .results, "your hooks", convo.hook_mark ++ "it is Monday" },
        .{ .answers, "answer: I look.", "I look." },
        .{ .thinking, "thinking", "one two three" },
        .{ .files, "src/a.zig", "{\"path\":\"src/a.zig\"}" },
        .{ .commands, "cargo test", "{\"command\":\"cargo test\"}" },
        .{ .files, "src/a.zig", b.c.convo.msgs.items[2].content },
        .{ .commands, "cargo test", "ok, 3 tests" }, // the brief, not the output
        .{ .changes, "src/a.zig", "{\"path\":\"src/a.zig\",\"old\":\"x\",\"new\":\"y\"}" }, // (no thinking: it is mute)
        .{ .results, "github get_issue", "{\"n\":1}" },
        .{ .changes, "src/a.zig", "Changed src/a.zig at line 1." }, // an id used twice: the later call
        .{ .results, "github get_issue", "It breaks." },
        .{ .answers, "answer: Fixed. The test passes.", "**Fixed.** The test passes.\nAnd more." },
        .{ .commands, "!git status", convo.ran_mark ++ "$ git status\nclean" },
    };
    try t.expectEqual(want.len, l.len);
    for (want, l) |w, x| {
        try t.expectEqual(w[0], x.part);
        try t.expectEqualStrings(w[1], x.name);
        try t.expectEqualStrings(w[2], x.text);
        try t.expectEqual(w[0] == .commands and w[1][0] == '!', x.new); // only what came after the last reply
    }
}

test "context: a skill, a plan and a summary are not the user's words" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    const c = &b.c;
    try c.convo.add(.{ .role = .user, .content = convo.sum_mark ++ "They want a push." });
    try c.convo.add(.{ .role = .user, .content = "/notes 1.2" ++ convo.skill_mark ++ "Write notes." ++ convo.plan_on });
    try c.convo.add(.{ .role = .user, .content = convo.notes_mark ++ "so far" });
    const l = try context.pieces(b.ar.allocator(), c);
    const want = [_]struct { context.Part, []const u8 }{ .{ .summary, "the summary of the earlier chat" }, .{ .messages, "message: /notes 1.2" }, .{ .skills, "skill notes" }, .{ .zinc, "Zinc's instructions" }, .{ .thinking, "thinking" } };
    try t.expectEqual(want.len, l.len);
    var n: usize = 0;
    for (want, l) |w, x| {
        try t.expectEqual(w[0], x.part);
        try t.expectEqualStrings(w[1], x.name);
        n += x.text.len;
    }
    var all: usize = 0;
    for (c.convo.msgs.items) |m| all += m.content.len;
    try t.expectEqual(all, n); // nothing twice, nothing left out
}

test "context: the rest up to the server's count is its own part, and an old count is not used" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    try b.fill();
    const a = b.ar.allocator();
    b.r.last = .{ .prompt = 2900, .tokens = 100, .context = 3000 };
    const v = try context.view(a, &b.c);
    var sum: usize = 0;
    for (v.rows, 0..) |r, i| {
        sum += r.n;
        if (i > 0) try t.expect(v.rows[i - 1].n >= r.n);
    }
    try t.expect(v.known and !v.exact and v.trimmed and v.fewer == 0);
    try t.expectEqual(3000 + context.about((convo.ran_mark ++ "$ git status\nclean").len), v.used); // and what came after it
    try t.expectEqual(v.used, sum + v.server);
    try t.expectEqualStrings("src/a.zig", v.largest[0].name);
    // it counted less than the parts have: that is said, not hidden
    b.r.last = .{ .prompt = 40, .tokens = 10, .context = 50 };
    const w = try context.view(a, &b.c);
    try t.expect(w.known and w.server == 0 and w.fewer == sum - w.used);
    // after a trim, or with an exchange taken back, the count is for another chat
    b.r.last = .{ .prompt = 2900, .tokens = 100, .context = 2000 };
    try t.expect(!(try context.view(a, &b.c)).known);
    b.r.last.context = 3000;
    _ = b.c.convo.pop();
    _ = b.c.convo.pop();
    const u = try context.view(a, &b.c);
    try t.expect(!u.known and u.server == 0 and u.fewer == 0);
}

test "context: the server counts all texts in one request; without it their length does" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g: Rig = undefined; // (its rules, which model it is and the tools are the first three texts)
    try g.init(&.{ "{\"counts\":[1,0,2,3,4]}", "{\"counts\":[7]}", "{\"error\":{}}" });
    defer g.deinit();
    try g.c.convo.add(.{ .role = .user, .content = "one \"two\"" });
    try g.c.convo.add(.{ .role = .assistant, .content = "three" });
    const v = try context.view(a, &g.c);
    try t.expect(v.exact and !v.known);
    try t.expectEqual(@as(usize, 10), v.used);
    for (v.rows, [_][]const u8{ "Zinc's answers", "Your messages", "The tools", "Zinc's instructions" }) |r, n| try t.expectEqualStrings(n, r.name);
    try t.expectEqual(@as(usize, 1), g.s.seen.items.len);
    try t.expect(std.mem.startsWith(u8, g.s.seen.items[0], "{\"texts\":[\"RULES\",\"You run on Zinc's own model") and std.mem.endsWith(u8, g.s.seen.items[0], ",\"one \\\"two\\\"\",\"three\"]}"));
    const self = @import("../who_answers/self.zig").in(g.c.convo.system);
    // an answer with too few counts, one without any, and nobody there
    for (0..3) |i| {
        if (i == 2) g.r.port = 1;
        const w = try context.view(a, &g.c);
        try t.expect(!w.exact and w.used == context.about(5) + context.about(self.len) + context.about(g.r.project.len) + context.about(9) + context.about(5));
    }
}

test "context: when the chat is shortened is what shorten.zig says" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    b.r.last.context = 1234;
    for ([_]usize{ 0, 6 }) |n| {
        while (b.c.convo.msgs.items.len < n) try b.c.convo.add(.{ .role = .user, .content = "x" });
        for ([_]usize{ 8192, 65536, 1 << 20 }) |limit| {
            b.r.n_ctx = limit;
            const at = context.shortenedAt(&b.c, limit).?;
            try t.expectEqual(@as(usize, 1234), b.r.last.context);
            b.r.last.context = at;
            try t.expect(shorten.soon(&b.c) or shorten.due(&b.c));
            b.r.last.context = at - 1;
            try t.expect(!shorten.soon(&b.c) and !shorten.due(&b.c));
            b.r.last.context = 1234;
        }
    }
}

test "context: an empty chat and a full one are drawn" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    try t.expect(try b.c.line("/context"));
    try t.expect(std.mem.indexOf(u8, b.out.written(), "Free room") != null);
    try t.expect(std.mem.indexOf(u8, b.out.written(), "Largest") == null);
    b.out.clearRetainingCapacity();
    try b.fill();
    b.r.last = .{ .prompt = 2900, .tokens = 100, .context = 3000 };
    try t.expect(try b.c.line("/context"));
    for ([_][]const u8{ "2.9K of 64K", "Files read", "Added by the server", "Largest pieces", "src/a.zig", "/compact shortens it now." }) |x| {
        errdefer std.debug.print("no \"{s}\" in:\n{s}\n", .{ x, b.out.written() });
        try t.expect(std.mem.indexOf(u8, b.out.written(), x) != null);
    }
}

test "context: a picture counts by its size" {
    var b: Bed = undefined;
    b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="; // 1 x 1
    try b.c.convo.add(.{ .role = .user, .content = "look", .images = &.{ .{ .b64 = dot }, .{ .b64 = "QUJD" } } });
    const l = try context.pieces(a, &b.c);
    try t.expect(l.len == 3 and l[1].part == .pictures);
    try t.expectEqual(@as(usize, 8 * 8 + 2), l[1].n); // the model sees at least 256 x 256
    try t.expectEqual(@as(usize, 4098), l[2].n); // one that cannot be read: at most this
}
