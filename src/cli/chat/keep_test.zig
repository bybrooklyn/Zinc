//! A provider keeps what it has read of a chat, and reading it again costs a fifth as much or
//! less; the newest Claude also ties its thinking to all that stood before it. So a chat's
//! requests go on from each other: what was sent once is not changed any more.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const rig = @import("coder_test.zig");
const calls = rig.calls;
const says = rig.says;
const has = rig.has;
const Two = @import("who_test.zig").Two;
const trim = @import("trim.zig");
const shorten = @import("shorten.zig");

/// `next` begins as `last` did, with the same tools: a request to OpenAI's chat completions.
fn goesOn(a: std.mem.Allocator, last: []const u8, next: []const u8) !void {
    var v: [2]std.json.Value = undefined;
    for (&v, [_][]const u8{ last, next }) |*x, s| x.* = try std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
    const text = struct {
        fn f(al: std.mem.Allocator, x: ?std.json.Value) ![]const u8 {
            return std.json.Stringify.valueAlloc(al, x orelse .null, .{});
        }
    }.f;
    try t.expectEqualStrings(try text(a, v[0].object.get("tools")), try text(a, v[1].object.get("tools")));
    const m = v[0].object.get("messages").?.array.items;
    const n = v[1].object.get("messages").?.array.items;
    try t.expect(n.len > m.len);
    for (m, n[0..m.len]) |x, y| try t.expectEqualStrings(try text(a, x), try text(a, y));
}

/// 60 KB of lines, each file with its own.
fn long(s: *Two, name: []const u8) !void {
    const all = try s.g.ar.allocator().alloc(u8, 60_000);
    for (all, 0..) |*b, i| b.* = if (i % 60 == 59) '\n' else name[0];
    try s.g.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = all });
}

test "keep: /compact with a model that calls a tool all the same: it is told again, and nothing is run" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .body = comptime says("a.txt has one line.") },
        .{ .body = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"notes.md\\\",\\\"content\\\":\\\"x\\\"}" }}) },
        .{ .body = comptime says("The user asked what a.txt holds. It has one line, and nothing is left to do.") },
    });
    defer s.deinit();
    try s.connect();
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    s.g.k.mode = .auto;
    try t.expect(try s.g.c.line("/max 40"));
    try s.g.c.send("what is in a.txt?");
    try has(s.f.seen.items[0].body, "\"max_tokens\":40,");
    try t.expect(try s.g.c.line("/compact"));
    for (s.f.seen.items[1..]) |x| try t.expect(std.mem.indexOf(u8, x.body, "max_tokens") == null); // (its own account is not cut)
    try t.expectEqual(@as(usize, 3), s.f.seen.items.len);
    try has(s.f.seen.items[2].body, "Not run. No tool now");
    try has(s.g.out.written(), "Shortened: ");
    const m = s.g.c.convo.msgs.items;
    try t.expect(m.len == 2 and std.mem.endsWith(u8, m[1].content, "nothing is left to do."));
    try t.expectError(error.FileNotFound, s.g.tmp.dir.access(t.io, "notes.md", .{}));
}

test "keep: a look at Zinc's own model takes nothing from the chat with a provider's" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{ says("Yes, it is."), says("x") }, &.{
        .{ .body = comptime calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"b\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"c\\\"}" } }) },
        .{ .body = comptime says("I have read them.") },
        .{ .body = comptime says("Here again.") },
    });
    defer s.deinit();
    try s.connect();
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    for ([_][]const u8{ "a", "b", "c" }) |n| try long(&s, n);
    try s.g.c.send("read a, b and c");
    try t.expect(try s.g.c.line("/model zinc"));
    // what the box does while the user reads (loop.zig, `room`): the card is small
    try t.expect(try trim.run(&s.g.c, trim.idle));
    try t.expect(!shorten.soon(&s.g.c)); // (it has not even read it)
    try t.expect(s.g.r.last.context < 30_000);
    try s.g.c.send("is it a nice day?");
    try t.expect(try s.g.c.line("/model at-x/big"));
    try t.expect(s.g.r.last.context > 35_000); // (as much as goes to it)
    try s.g.c.send("and now?");
    try t.expectEqual(@as(usize, 3), s.f.seen.items.len);
    try goesOn(s.g.ar.allocator(), s.f.seen.items[1].body, s.f.seen.items[2].body);
}

test "keep: a model used here for the first time changes nothing for the one that was here before" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = comptime says("One.") }, .{ .body = comptime says("Two.") }, .{ .body = comptime says("Three.") }, .{ .body = comptime says("Four.") } });
    defer s.deinit();
    const a = s.g.ar.allocator();
    try s.connect();
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("one");
    _ = try s.w.s.use("at-x", .{ .id = "new", .name = "New One", .ctx = 100_000 });
    try t.expect(try s.g.c.line("/model at-x/new"));
    try s.g.c.send("two");
    try t.expect(try s.g.c.line("/model at-x/big"));
    try s.g.c.send("three");
    try goesOn(a, s.f.seen.items[0].body, s.f.seen.items[2].body);
    // another chat may give it subagents; and what the user sets holds at once
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[2].body, "at-x/new") == null);
    try t.expect(try s.g.c.line("/system Be brief."));
    try s.g.c.send("four");
    try has(s.f.seen.items[3].body, "Be brief.");
    try has(s.f.seen.items[3].body, "at-x/new");
}

test "keep: /think says what comes of it, and what it costs where it costs" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":60000,\"completion_tokens\":1000}}\n\n" ++ comptime says("One.") }, .{ .body = comptime says("Two.") } });
    defer s.deinit();
    try s.connect();
    for ([_][]const u8{ "anthropic/big", "other" }) |id| {
        _ = try s.w.s.use("at-x", .{ .id = id, .name = "Big One", .ctx = 100_000, .efforts = &.{ .low, .high }, .price = .{ .in = 4, .out = 20, .read = 0.2, .write = 5 } });
        try t.expect(try s.g.c.line(if (id[0] == 'a') "/model at-x/anthropic/big" else "/model at-x/other"));
        @constCast(s.w.now.load(.acquire).?).away = true; // (the test's provider is on this computer)
        const n = s.g.out.written().len;
        try t.expect(try s.g.c.line("/think high"));
        try has(s.g.out.written()[n..], "Thinking: high");
        try t.expect(std.mem.indexOf(u8, s.g.out.written()[n..], "anew") == null); // nothing is there to read
        try s.g.c.send("one");
        s.g.r.last.context = 61_000;
        const k = s.g.out.written().len;
        try t.expect(try s.g.c.line("/think auto"));
        try has(s.g.out.written()[k..], "Thinking: Big One decides");
        try t.expectEqual(id[0] == 'a', std.mem.indexOf(u8, s.g.out.written()[k..], "Big One reads this chat anew for that: about $0.3") != null);
    }
}

test "keep: a login that is new in the project does not change what went out before; whoever comes later does not get it" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = comptime says("One.") }, .{ .body = comptime says("Two.") }, .{ .body = comptime says("Three.") }, .{ .body = comptime says("Four.") }, .{ .body = comptime says("Five.") }, .{ .body = comptime says("Six.") } });
    defer s.deinit();
    const a = s.g.ar.allocator();
    try s.connect();
    for ([_][]const u8{ "new", "big" }) |id| {
        _ = try s.w.s.use("at-x", .{ .id = id, .name = "N", .ctx = 100_000 });
        @constCast((try s.w.conn(if (id[0] == 'n') "at-x/new" else "at-x/big")).?).away = true;
    }
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("the sign is zebra-zebra-77");
    try s.g.tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "API_KEY=zebra-zebra-77\n" });
    try s.g.c.send("again: zebra-zebra-77");
    try s.g.c.send("three");
    const b = s.f.seen.items;
    try has(b[0].body, "the sign is zebra-zebra-77");
    try goesOn(a, b[0].body, b[1].body);
    try goesOn(a, b[1].body, b[2].body);
    try has(b[2].body, "again: [held back: a login]");
    try s.w.use(&s.g.r, "at-x/new"); // (/model would make it anew, and it is on this computer then)
    try s.g.c.changed();
    try s.g.c.send("four: lion-lion-lion-88");
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[3].body, "zebra") == null);
    // what only that one was told is held back from the first one, and it stays so
    try s.g.tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "API_KEY=zebra-zebra-77\nB_KEY=lion-lion-lion-88\n" });
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    for ([_][]const u8{ "five", "six" }) |x| try s.g.c.send(x);
    for ([_]usize{ 2, 4 }, [_]usize{ 4, 5 }) |i, k| {
        try goesOn(a, s.f.seen.items[i].body, s.f.seen.items[k].body);
        try t.expect(std.mem.indexOf(u8, s.f.seen.items[k].body, "lion") == null);
    }
}

/// Two requests of one chat, in any format: the same text and tools, and `next` goes on from `last`.
fn begins(a: std.mem.Allocator, last: []const u8, next: []const u8) !void {
    const x = (try std.json.parseFromSliceLeaky(std.json.Value, a, last, .{})).object;
    const y = (try std.json.parseFromSliceLeaky(std.json.Value, a, next, .{})).object;
    for ([_][]const u8{ "system", "instructions", "tools" }) |k| try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, x.get(k) orelse .null, .{}), try std.json.Stringify.valueAlloc(a, y.get(k) orelse .null, .{}));
    const key = if (x.get("input") != null) "input" else "messages";
    const m = x.get(key).?.array.items;
    const n = y.get(key).?.array.items;
    try t.expect(n.len > m.len);
    for (m, n[0..m.len]) |p, q| try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, p, .{}), try std.json.Stringify.valueAlloc(a, q, .{}));
}

const theirs = struct {
    const chat = says("Yes.");
    const messages = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Yes.\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
    const responses = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Yes.\"}\n\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Yes.\"}]}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":2,\"output_tokens\":4}}}\n\n";
};

test "keep: a model knows which one it is and how it is set to think; /think and /model change nothing that was sent" {
    if (win) return error.SkipZigTest;
    inline for (.{ "chat", "messages", "responses" }) |f| {
        const yes: @import("../providers/fake.zig").Answer = .{ .body = @field(theirs, f) };
        var s: Two = undefined;
        try s.init(&.{ says("One."), says("Two."), says("Three."), says("Four.") }, &.{ yes, yes, yes, yes, yes });
        defer s.deinit();
        const a = s.g.ar.allocator();
        const c = &s.g.c;
        const f_ = &s.f.seen;
        const own = &s.g.s.seen;
        try s.w.s.connect(.{ .id = "at-x", .name = "Friend", .url = s.f.url("/v1"), .key = .none, .format = @field(@import("../providers/table.zig").Format, f) });
        _ = try s.w.s.use("at-x", .{ .id = "big", .name = "Big One", .ctx = 100_000, .efforts = &.{ .low, .high }, .adaptive = true });
        _ = try s.w.s.use("at-x", .{ .id = "new", .name = "New One", .ctx = 100_000 });
        // Zinc's own: set before the first message, it stands in the text; later behind a message
        _ = try c.line("/think low");
        try c.send("one");
        try has(own.items[0], "You run on Qwen4, on this computer, and your thinking is set to low, 512 tokens at most.");
        try t.expect(std.mem.indexOf(u8, own.items[0], "From here on") == null);
        _ = try c.line("/think auto");
        try c.send("two");
        try begins(a, own.items[0], own.items[1]);
        try has(own.items[1], "two\\n\\n[From here on you run on Qwen4, on this computer, and your thinking is set to auto, by the message.]\"");
        try c.send("three");
        try begins(a, own.items[1], own.items[2]);
        try has(own.items[2], "three\""); // (once is enough)
        // a provider's: in its text, and behind the message, for the chat above is another's
        try t.expect(try c.line("/model at-x/big"));
        try c.send("four");
        try t.expectEqual(@as(usize, 2), std.mem.count(u8, f_.items[0].body, "ou run on Big One, on this computer, and your thinking is set to auto, by the message."));
        _ = try c.line("/think high");
        try c.send("five");
        try begins(a, f_.items[0].body, f_.items[1].body);
        try has(f_.items[1].body, "five\\n\\n[From here on you run on Big One, on this computer, and your thinking is set to high.]");
        try t.expect(try c.line("/model at-x/new"));
        try c.send("six");
        try has(f_.items[2].body, "six\\n\\n[From here on you run on New One, on this computer.]"); // (it cannot be told how much to think)
        // each comes back to what it had
        try t.expect(try c.line("/model at-x/big"));
        try c.send("seven");
        try begins(a, f_.items[1].body, f_.items[3].body);
        try has(f_.items[3].body, "seven\\n\\n[From here on you run on Big One, ");
        try t.expect(try c.line("/model zinc"));
        try c.send("eight");
        try begins(a, own.items[2], own.items[3]);
        try has(own.items[3], "eight\\n\\n[From here on you run on Qwen4, on this computer, and your thinking is set to high, 8192 tokens at most.]");
    }
}

test "keep: a subagent is told of itself, not of the chat's model" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    const other = comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"look\\\",\\\"model\\\":\\\"at-x/big\\\"}" }});
    const same = comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"look\\\"}" }});
    try s.init(&.{ other, says("ok"), same, says("found"), says("ok") }, &.{.{ .body = comptime says("found") }});
    defer s.deinit();
    try s.connect();
    try s.g.c.changed();
    s.press = &.{"\r"};
    try s.g.c.send("one");
    const its = s.f.seen.items[0].body;
    try has(its, "You run on Big One, on this computer.");
    try t.expect(std.mem.indexOf(u8, its, "ou run on Qwen4") == null);
    _ = try s.g.c.line("/think low");
    try s.g.c.send("two");
    // the same model: the chat's text, which it has read, and behind the task what holds now
    const own = s.g.s.seen.items;
    try has(own[3], "RULES\\n\\nYou run on Qwen4, on this computer, and your thinking is set to auto, by the message.");
    try has(own[3], "You run on Qwen4, on this computer, and your thinking is set to low, 512 tokens at most.\"");
}
