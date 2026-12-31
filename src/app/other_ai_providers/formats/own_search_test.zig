//! Anthropic's own search, on replies of claude-haiku-5-5 as they came on 25 December 2026 (what is
//! encrypted in them is cut short): what the user sees of it, what goes back, what it costs.
const std = @import("std");
const t = std.testing;
const io = t.io;
const convo_zig = @import("../../terminal_chat/convo.zig");
const Convo = convo_zig.Convo;
const turn = @import("../../terminal_chat/turn.zig");
const fake = @import("../connection/fake.zig");
const conn = @import("../connection/conn.zig");
const wire = @import("../connection/wire.zig");
const as_messages = @import("as_messages.zig");
const own_search = @import("own_search.zig");
const has = std.mem.indexOf;

const direct = @embedFile("../testdata/search.sse");
const coded = @embedFile("../testdata/search_code.sse");
const beside = @embedFile("../testdata/search_beside.sse");
const late = @embedFile("../testdata/search_late.sse");

const tools =
    \\[{"type":"function","function":{"name":"run_command","description":"Run it.","parameters":{"type":"object"}}},{"type":"function","function":{"name":"web_search","description":"Zinc's.","parameters":{"type":"object","properties":{"query":{"type":"string"}}}}}]
;

const Set = struct {
    ar: std.heap.ArenaAllocator,
    f: fake.Fake,
    w: wire.Wire,
    c: conn.Conn,
    screen: fake.Screen,
    steps: std.ArrayList(u8) = .empty,
    convo: Convo,
    bare: usize = 0,
    sources: usize = 0,
    said: conn.Said = .{},
    was: []const u8,
    stats: turn.Stats = .{},

    fn init(s: *Set, answers: []const fake.Answer) !void {
        s.* = .{ .ar = .init(t.allocator), .f = undefined, .w = .init(t.allocator, io), .c = undefined, .screen = undefined, .convo = .init(t.allocator), .was = as_messages.home };
        const a = s.ar.allocator();
        s.f = .{ .a = a, .answers = answers };
        s.screen = .{ .a = a };
        try s.f.start();
        as_messages.home = s.f.url("/");
        s.c = .{ .io = io, .wire = &s.w, .entry = .{ .id = "anthropic", .name = "Anthropic", .url = s.f.url("/v1"), .format = .messages }, .model = .{ .id = "claude-haiku-5-5", .adaptive = true, .price = .{ .in = 1, .out = 5, .read = 0.1, .write = 1.25 } }, .by = "anthropic/claude-haiku-5-5", .key = "sk-the-key-1" };
        try s.convo.setSystem("Be brief.");
        try s.convo.add(.{ .role = .user, .content = "What is the newest Zig?" });
        conn.pause_ms = 1;
    }
    fn deinit(s: *Set) void {
        as_messages.home = s.was;
        own_search.again();
        s.f.stop();
        s.w.deinit();
        s.convo.deinit();
        s.ar.deinit();
    }
    /// One more reply, and into the chat with it.
    fn reply(s: *Set) !convo_zig.Msg {
        const F = struct {
            fn tool(ctx: *anyopaque, call: []const u8, sum: []const u8, show: []const u8, ok: bool, _: i64) anyerror!void {
                const x: *fake.Screen = @ptrCast(@alignCast(ctx));
                const me: *Set = @alignCast(@fieldParentPtr("screen", x));
                try me.steps.print(x.a, "{s}{s}{s}\n", .{ sum, if (ok) "" else " | ", if (ok) "" else show });
                try t.expect(try std.json.validate(x.a, call));
            }
        };
        var sink = s.screen.sink();
        sink.tool = F.tool;
        s.screen.text = .empty;
        s.steps = .empty;
        var r = try s.c.reply(t.allocator, &s.convo, .{ .bare = &s.bare, .tools = tools, .search = true, .sources = &s.sources }, sink, &s.said);
        defer r.deinit(t.allocator);
        s.stats = r.stats;
        try s.convo.add(.{ .role = .assistant, .content = r.text, .reasoning = r.reasoning, .calls = r.calls, .by = r.by, .proof = r.proof, .searched = r.searched });
        return s.convo.msgs.items[s.convo.msgs.items.len - 1];
    }

    fn sent(s: *Set, i: usize) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, s.ar.allocator(), s.f.seen.items[i].body, .{ .duplicate_field_behavior = .@"error" });
    }
};

fn at(v: std.json.Value, path: []const u8) std.json.Value {
    var x = v;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |k| x = if (x == .array) x.array.items[std.fmt.parseInt(usize, k, 10) catch unreachable] else x.object.get(k) orelse return .null;
    return x;
}

/// The blocks of a stream, put together as Anthropic's own documents say, and nothing of Zinc's in it.
fn blocks(a: std.mem.Allocator, stream: []const u8) ![]const std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    var it = std.mem.splitSequence(u8, stream, "\ndata: ");
    _ = it.next();
    while (it.next()) |l| {
        const o = try std.json.parseFromSliceLeaky(std.json.Value, a, std.mem.sliceTo(l, '\n'), .{});
        const k = o.object.get("type").?.string;
        if (std.mem.eql(u8, k, "content_block_start")) try out.append(a, o.object.get("content_block").?);
        if (!std.mem.eql(u8, k, "content_block_delta")) continue;
        const b = &out.items[@intCast(o.object.get("index").?.integer)].object;
        const d = o.object.get("delta").?.object;
        const kind = d.get("type").?.string;
        for ([_][3][]const u8{ .{ "text_delta", "text", "text" }, .{ "thinking_delta", "thinking", "thinking" }, .{ "signature_delta", "signature", "signature" } }) |x| if (std.mem.eql(u8, kind, x[0])) {
            try b.put(a, x[1], .{ .string = try std.mem.concat(a, u8, &.{ b.get(x[1]).?.string, d.get(x[2]).?.string }) });
        };
        if (std.mem.eql(u8, kind, "input_json_delta")) try b.put(a, "input", try std.json.parseFromSliceLeaky(std.json.Value, a, d.get("partial_json").?.string, .{}));
        if (std.mem.eql(u8, kind, "citations_delta")) try b.getPtr("citations").?.array.append(d.get("citation").?);
    }
    return out.items;
}

/// The same content, whatever the order of its fields.
fn same(x: std.json.Value, y: std.json.Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .object => |o| {
            if (o.count() != y.object.count()) return false;
            var it = o.iterator();
            while (it.next()) |e| if (!same(e.value_ptr.*, y.object.get(e.key_ptr.*) orelse return false)) return false;
            return true;
        },
        .array => |l| {
            if (l.items.len != y.array.items.len) return false;
            for (l.items, y.array.items) |p, q| if (!same(p, q)) return false;
            return true;
        },
        .string => |s| return std.mem.eql(u8, s, y.string),
        else => return std.meta.eql(x, y),
    }
}

fn goesBack(a: std.mem.Allocator, stream: []const u8, content: std.json.Value) !void {
    const want = try blocks(a, stream);
    try t.expectEqual(want.len, content.array.items.len);
    for (want, content.array.items) |x, y| t.expect(same(x, y)) catch |e| {
        std.debug.print("came: {f}\nsent: {f}\n", .{ std.json.fmt(x, .{}), std.json.fmt(y, .{}) });
        return e;
    };
}

test "own search: a step with its pages, numbers in the answer, what they are under it, a cent, and all of it goes back as it came" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{ .{ .body = direct, .pieces = 700 }, .{ .body = direct }, .{ .body = direct } });
    defer s.deinit();
    const a = s.ar.allocator();
    s.sources = 7; // Zinc's own search has found some before
    const m = try s.reply();
    try t.expectEqualStrings("Searched the web for Zig language newest stable release\n", s.steps.items);
    try t.expectEqualStrings("Searching the web\nSearching the web for Zig language newest stable release\n", s.screen.said.items);
    try t.expect(has(u8, m.content, "Stable release: 0.17 [13], dated") != null and has(u8, m.content, "0.17.1 (Beta) [9], dated") != null);
    try t.expect(std.mem.endsWith(u8, m.content, "\n\nSources:\n\n- [13] [Zig (programming language) - Wikiwand](https://www.wikiwand.com/en/Zig_%28programming_language%29)\n- [9] [Zig (programming language)](https://en.wikipedia.org/wiki/Zig_%28programming_language%29)"));
    try t.expectEqualStrings(s.screen.text.items, m.content); // (it is all on the screen)
    try t.expectEqual(@as(usize, 16), s.sources);
    const l = @import("searches.zig").read(a, m.searched);
    try t.expect(l.len == 1 and l[0].s.len == 9 and l[0].id.len == 0);
    try t.expect(std.mem.startsWith(u8, try l[0].whole(a), "[8] Programming Language Executive Summary: Zig\nhttps://medium.com/"));
    // the chat is as long as what was read once, though it was read a second time after the search
    try t.expectEqual(@as(usize, 14_268), s.stats.prompt);
    try t.expectApproxEqAbs(@as(f64, 0.01 + (6 + 14_262 * 1.25 + 6_228 * 0.1 + 1_223 * 5) / 1e6), s.stats.cost, 1e-9);

    try s.convo.add(.{ .role = .user, .content = "And before that?" });
    const again = try s.reply();
    const q = try s.sent(1);
    try goesBack(a, direct, at(q, "messages.1.content"));
    try t.expect(has(u8, again.content, "0.17 [13], dated") != null and s.sources == 16); // the same page, the same number
    // in the request: Anthropic's, with what goes for its second computer, and Zinc's for when it fails
    try t.expectEqualStrings("web_search_20260318", at(q, "tools.1.type").string);
    try t.expect(at(q, "tools.1.allowed_callers") == .null and at(q, "tools.1.description") == .null);
    try t.expectEqualStrings("web_search_zinc", at(q, "tools.2.name").string);
    try t.expect(has(u8, at(q, "system.0.text").string, "that is Anthropic's computer") != null);

    // another provider's model gets the words, with the pages; Haiku 4.5 has no code that could search
    var other = s.c;
    other.by = "x/y";
    other.model.id = "claude-haiku-4-5-20251001";
    try s.convo.add(.{ .role = .user, .content = "Sure?" });
    s.c = other;
    _ = try s.reply();
    const p = try s.sent(2);
    try t.expect(has(u8, s.f.seen.items[2].body, "srvtoolu_") == null and has(u8, at(p, "messages.1.content.0.text").string, "- [9] [Zig (programming language)](https://en") != null);
    try t.expectEqualStrings("direct", at(p, "tools.1.allowed_callers.0").string);
    try t.expectEqualStrings("Be brief.", at(p, "system.0.text").string);
}

test "own search: beside a command of Zinc's it runs with the next request, and is dropped when the user said something first" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{ .{ .body = beside }, .{ .body = late }, .{ .body = direct }, .{ .body = beside }, .{ .body = direct } });
    defer s.deinit();
    const a = s.ar.allocator();
    const m = try s.reply();
    try t.expect(m.calls.len == 1 and std.mem.eql(u8, m.calls[0].name, "run_command") and s.steps.items.len == 0);
    try s.convo.add(.{ .role = .tool, .content = "0.17.1", .call_id = m.calls[0].id });
    _ = try s.reply();
    const q = try s.sent(1);
    try goesBack(a, beside, at(q, "messages.1.content"));
    try t.expect(at(q, "messages").array.items.len == 3 and at(q, "messages.2.content").array.items.len == 1);
    // its question was in the reply before
    try t.expect(std.mem.startsWith(u8, s.steps.items, "Could not search the web: Claude wrote the search in a wrong form | "));
    try t.expect(has(u8, s.steps.items, "Searched the web for Zig latest stable release 2025\n") != null);
    try s.convo.add(.{ .role = .user, .content = "thanks" });
    _ = try s.reply();
    const p = try s.sent(2);
    try goesBack(a, beside, at(p, "messages.1.content"));
    try goesBack(a, late, at(p, "messages.3.content"));
    try t.expect(at(p, "container") == .null);

    try s.convo.add(.{ .role = .user, .content = "once more" });
    const n = try s.reply();
    try s.convo.add(.{ .role = .tool, .content = "0.17.1", .call_id = n.calls[0].id });
    try s.convo.add(.{ .role = .user, .content = "be quick", .aside = true });
    _ = try s.reply();
    const o = at(try s.sent(4), "messages");
    const last = o.array.items[o.array.items.len - 3];
    try t.expect(at(last, "content").array.items.len == 1);
    try t.expectEqualStrings("tool_use", at(last, "content.0.type").string);
}

test "own search: from code every search is a step, and a command on Anthropic's computer says where it ran" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{ .{ .body = coded }, .{ .body = direct } });
    defer s.deinit();
    const m = try s.reply();
    try t.expect(std.mem.startsWith(u8, s.steps.items, "Searched the web for Rust latest stable release version date\nSearched the web for Go latest stable release version date\nSearched the web for Zig latest stable release version date\nRan on Anthropic's computer, not here: cat > /tmp/compare_releases.py"));
    try t.expect(has(u8, m.content, "Sources:") == null and std.mem.startsWith(u8, s.screen.said.items, "Searching the web\n"));
    try t.expectApproxEqAbs(@as(f64, 0.03), s.stats.cost - s.c.model.cost(.{ .fresh = 10, .write = 3162, .read = 27_993, .out = 2744 }), 1e-9);
    try s.convo.add(.{ .role = .user, .content = "ok" });
    _ = try s.reply();
    const q = try s.sent(1);
    try goesBack(s.ar.allocator(), coded, at(q, "messages.1.content"));
    try t.expect(at(q, "container") == .null); // (one that is over is refused after some days)
}

test "own search: a pause of Anthropic's is none for the user, also when the line breaks behind it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const cut = has(u8, direct, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2").?;
    const stop = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\",\"container\":{\"id\":\"container_9\"}},\"usage\":{\"input_tokens\":6,\"cache_creation_input_tokens\":9000,\"cache_read_input_tokens\":6228,\"output_tokens\":50,\"server_tool_use\":{\"web_search_requests\":1}}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    const paused = try std.mem.concat(t.allocator, u8, &.{ direct[0..cut], stop });
    defer t.allocator.free(paused);
    var s: Set = undefined;
    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(t.allocator);
    try rest.appendSlice(t.allocator, direct[0..has(u8, direct, "event: content_block_start").?]);
    try rest.appendSlice(t.allocator, direct[cut..]);
    for (2..8) |i| for (rest.items, 0..) |*b, j| { // the blocks of a new reply are counted from nothing
        if (b.* == '0' + @as(u8, @intCast(i)) and std.mem.endsWith(u8, rest.items[0..j], "\"index\":")) b.* -= 2;
    };
    try s.init(&.{ .{ .body = paused }, .{ .mute = true }, .{ .body = rest.items }, .{ .body = direct } });
    defer s.deinit();
    const m = try s.reply();
    try t.expectEqual(@as(usize, 3), s.f.seen.items.len);
    try t.expectEqualStrings("Searched the web for Zig language newest stable release\n", s.steps.items);
    try t.expect(std.mem.startsWith(u8, m.content, "**Zig 0.17**") and has(u8, m.content, "Stable release: 0.17 [6], dated") != null);
    const q = try s.sent(2);
    const last = at(q, "messages.1");
    try t.expect(at(last, "content").array.items.len == 2 and at(q, "messages").array.items.len == 2);
    try t.expectEqualStrings("container_9", at(q, "container").string);
    try t.expectApproxEqAbs(@as(f64, 0.02), s.stats.cost - s.c.model.cost(.{ .fresh = 12, .write = 9000 + 14_262, .read = 2 * 6228, .out = 1273 }), 1e-9);
    try s.convo.add(.{ .role = .user, .content = "ok" });
    _ = try s.reply();
    try goesBack(s.ar.allocator(), direct, at(try s.sent(3), "messages.1.content"));
}

test "own search: where the account has it switched off Zinc searches, and says so once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const no = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Web search is not enabled for this organization.\"}}";
    var s: Set = undefined;
    try s.init(&.{ .{ .status = "400 Bad Request", .kind = "application/json", .body = no }, .{ .body = beside } });
    defer s.deinit();
    _ = try s.reply();
    const q = try s.sent(1);
    try t.expect(at(q, "tools").array.items.len == 2);
    try t.expectEqualStrings("web_search", at(q, "tools.1.name").string);
    try t.expectEqualStrings("Zinc's.", at(q, "tools.1.description").string);
    try t.expectEqualStrings("Be brief.", at(q, "system.0.text").string);
    var b: [8]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, s.c.little(&b), "Web search is switched off for your Anthropic account") and s.c.little(&b).len == 0);
}

test "own search: Zinc's takes over under its usual name, and Claude sees its own word for it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const body = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}\n\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"web_search_zinc\",\"input\":{}}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"zig\\\"}\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
    var s: Set = undefined;
    try s.init(&.{ .{ .body = body }, .{ .body = direct } });
    defer s.deinit();
    const m = try s.reply();
    try t.expectEqualStrings("web_search", m.calls[0].name);
    try s.convo.add(.{ .role = .tool, .content = "[1] x", .call_id = m.calls[0].id });
    _ = try s.reply();
    try t.expectEqualStrings("web_search_zinc", at(try s.sent(1), "messages.1.content.0.name").string);
    var b: [8]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, s.c.little(&b), "Anthropic's web search gave an error"));
}
