//! The three formats: what is sent, and what is read from a reply.
const std = @import("std");
const t = std.testing;
const Convo = @import("../../terminal_chat/convo.zig").Convo;
const prep = @import("prep.zig");
const Want = @import("want.zig").Want;
const Model = @import("../models/model.zig").Model;
const Entry = @import("../models/table.zig").Entry;
const got = @import("got.zig");
const as_chat = @import("as_chat.zig");
const as_messages = @import("as_messages.zig");
const as_responses = @import("as_responses.zig");
const Value = std.json.Value;

const tools =
    \\[{"type":"function","function":{"name":"read_file","description":"Read \"it\".","parameters":{"type":"object","properties":{"path":{"type":"string"}}}}}]
;

fn chat(a: std.mem.Allocator) !Convo {
    var c: Convo = .init(a);
    try c.setSystem("Be \"brief\".");
    try c.add(.{ .role = .user, .content = "look", .images = &.{.{ .b64 = "QUJD", .mime = "image/png\"x" }} });
    try c.add(.{ .role = .assistant, .content = "I look.", .reasoning = "not theirs", .calls = &.{ .{ .id = "0", .name = "read_file", .args = "{\"path\":\"a.png\"}" }, .{ .id = "1", .name = "read_file", .args = "{\"path\":\"b\"}" } } });
    try c.add(.{ .role = .tool, .content = "a picture", .call_id = "0", .images = &.{.{ .b64 = "REVG" }} });
    try c.add(.{ .role = .tool, .content = "b's text", .call_id = "1" });
    try c.add(.{ .role = .assistant, .content = "It is a cat." });
    try c.add(.{ .role = .user, .content = "thanks" });
    return c;
}

fn at(v: Value, path: []const u8) Value {
    var x = v;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |k| x = if (x == .array) x.array.items[std.fmt.parseInt(usize, k, 10) catch unreachable] else x.object.get(k) orelse return .null;
    return x;
}

fn is(v: Value, path: []const u8, want: []const u8) !void {
    const x = at(v, path);
    t.expect(x == .string) catch |e| {
        std.debug.print("{s} is no text\n", .{path});
        return e;
    };
    try t.expectEqualStrings(want, x.string);
}

fn sent(a: std.mem.Allocator, comptime F: type, x: *const Want) !Value {
    var out: std.Io.Writer.Allocating = .init(a);
    try F.send(a, &out.writer, x);
    return std.json.parseFromSliceLeaky(Value, a, out.written(), .{ .duplicate_field_behavior = .@"error" });
}

fn read(a: std.mem.Allocator, comptime F: type, events: []const []const u8) !struct { g: got.Got, r: F.Reader } {
    var g: got.Got = .init(a, got.quiet.sink);
    var r: F.Reader = .{};
    var ev: std.heap.ArenaAllocator = .init(t.allocator); // what an event leaves behind must not be needed later
    defer ev.deinit();
    g.ev = ev.allocator();
    for (events) |e| {
        const end = try r.event(&g, try ev.allocator().dupe(u8, e));
        _ = ev.reset(.free_all);
        if (end) break;
    }
    try g.flush();
    try r.finish(&g);
    return .{ .g = g, .r = r };
}

test "chat completions: the request" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const e: Entry = .{ .id = "x", .name = "X", .url = "", .echo = true };
    const m: Model = .{ .id = "m-1", .efforts = &.{ .low, .high }, .eyes = true };
    var x: Want = .{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "x/m-1", .eyes = true }), .tools = tools, .level = .{ .tokens = 8192 }, .params = .{ .temperature = 0.5, .given = 1 }, .chat = "c1" };
    const v = try sent(a, as_chat, &x);
    try is(v, "model", "m-1");
    try is(v, "reasoning_effort", "high");
    try is(v, "messages.0.role", "system");
    try is(v, "messages.0.content", "Be \"brief\".");
    try is(v, "messages.1.content.0.image_url.url", "data:image/pngx;base64,QUJD");
    try is(v, "messages.2.tool_calls.1.id", "z00001001");
    try is(v, "messages.2.reasoning_content", " "); // (echo: a call without thinking would be refused)
    try is(v, "messages.3.tool_call_id", "z00001000");
    try is(v, "messages.4.content", "b's text");
    try is(v, "messages.5.role", "user"); // the tool's picture, after all results
    try is(v, "messages.5.content.0.image_url.url", "data:image/png;base64,REVG");
    try is(v, "messages.6.content", "It is a cat.");
    try is(v, "tools.0.function.name", "read_file");
    try t.expect(at(v, "session_id") == .null and at(v, "max_tokens") == .null and at(v, "messages.2.reasoning") == .null and at(v, "temperature") != .null);
    // OpenRouter's own ways, and a turn without calls
    const o: Entry = .{ .id = "o", .name = "O", .url = "", .think = .openrouter };
    const cl: Model = .{ .id = "anthropic/claude", .efforts = &.{ .low, .high }, .can_off = true };
    x = .{ .model = &cl, .entry = &o, .talk = x.talk, .tools = tools, .no_calls = true, .chat = "c1", .max = 9, .level = .off };
    const w = try sent(a, as_chat, &x);
    try is(w, "reasoning.effort", "low");
    try is(w, "cache_control.type", "ephemeral");
    try is(w, "session_id", "c1");
    try t.expect(at(w, "tool_choice") == .null); // (Claude's cache would be lost)
    const no: Model = .{ .id = "open/large" };
    x.model = &no;
    try t.expect(at(try sent(a, as_chat, &x), "tool_choice") == .null); // an unknown server may refuse it
    x.entry = &.{ .id = "openai", .name = "OpenAI", .url = "" };
    try is(try sent(a, as_chat, &x), "tool_choice", "none");
    try t.expect(at(w, "messages.2.reasoning_content") == .null and at(w, "max_tokens").integer == 9 + 16384);
}

test "chat completions: a reply with thinking, two calls under one number, usage and cost" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const x = try read(a, as_chat, &.{
        "{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"hm \",\"reasoning\":\"hm \"}}]}",
        "{\"choices\":[{\"delta\":{\"reasoning_content\":\"yes\"}}]}",
        "{\"choices\":[{\"delta\":{\"content\":\"Look\"}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"pa\"}}]}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":1}\"}}]}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"b\",\"extra_content\":{\"google\":{\"thought_signature\":\"S\"}},\"function\":{\"name\":\"search\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":7,\"cost\":0.25,\"prompt_tokens_details\":{\"cached_tokens\":60,\"cache_write_tokens\":10}}}",
        "[DONE]",
        "{\"choices\":[{\"delta\":{\"content\":\" late\"}}]}",
    });
    try t.expectEqualStrings("Look", x.g.text.items);
    try t.expectEqualStrings("hm yes", x.g.think.items);
    try t.expect(x.g.done and x.g.end == .stop and x.g.parts.items.len == 2);
    try t.expectEqualStrings("{\"path\":1}", x.g.parts.items[0].args.items);
    try t.expectEqualStrings("search", x.g.parts.items[1].name);
    try t.expect(x.g.use.fresh == 30 and x.g.use.read == 60 and x.g.use.write == 10 and x.g.use.out == 7 and x.g.use.cost.? == 0.25);
    // and back it goes: the thinking under the name it came, the signature at its call
    var g = x.g;
    var c: Convo = .init(a);
    try c.add(.{ .role = .assistant, .content = "Look", .reasoning = "hm yes", .by = "p", .proof = g.proof.written(), .calls = &.{ .{ .id = "a", .name = "read_file", .args = "{}" }, .{ .id = "b", .name = "search", .args = "{}" } } });
    const e: Entry = .{ .id = "p", .name = "P", .url = "" };
    const m: Model = .{ .id = "m" };
    const v = try sent(a, as_chat, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "p" }) });
    try is(v, "messages.0.reasoning_content", "hm yes");
    try is(v, "messages.0.tool_calls.1.extra_content.google.thought_signature", "S");
    try t.expect(at(v, "messages.0.tool_calls.0.extra_content") == .null);
    const v2 = try sent(a, as_chat, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "p", .bare = 1 }) });
    try t.expect(at(v2, "messages.0.reasoning_content") == .null);
}

test "chat completions: sealed thinking comes together, and an error in the stream" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var x = try read(a, as_chat, &.{
        "{\"choices\":[{\"delta\":{\"reasoning\":\"A\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"index\":0,\"text\":\"A\"}]}}]}",
        "{\"choices\":[{\"delta\":{\"reasoning\":\"B\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"index\":0,\"text\":\"B\",\"signature\":null}]}}]}",
        "{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"index\":0,\"signature\":\"sig\"}]}}]}",
        "{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"index\":1,\"data\":\"zz\"}]}}]}",
    });
    const p = try std.json.parseFromSliceLeaky(Value, a, x.g.proof.written(), .{});
    try t.expectEqual(@as(usize, 2), at(p, "details").array.items.len);
    try is(p, "details.0.text", "AB");
    try is(p, "details.0.signature", "sig");
    try is(p, "field", "");
    const y = try read(a, as_chat, &.{"{\"id\":\"1\",\"error\":{\"code\":502,\"message\":\"Provider disconnected\"},\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}"});
    try t.expect(y.g.fault.?.status == 502 and std.mem.eql(u8, y.g.fault.?.say, "Provider disconnected"));
    const z = try read(a, as_chat, &.{"{\"choices\":[{\"delta\":{\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"mm\"}]},{\"type\":\"text\",\"text\":\"Oui\"}]},\"finish_reason\":\"length\"}]}"});
    try t.expect(std.mem.eql(u8, z.g.think.items, "mm") and std.mem.eql(u8, z.g.text.items, "Oui") and z.g.end == .length);
}

test "Messages: the request" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = .messages };
    const m: Model = .{ .id = "claude", .out = 128_000, .adaptive = true, .efforts = &.{ .low, .medium, .high }, .eyes = true };
    const talk = try prep.talk(a, &c, .{ .by = "x/claude", .eyes = true });
    const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = talk, .tools = tools, .level = .{ .tokens = 512 } });
    try is(v, "system", "Be \"brief\".");
    try is(v, "thinking.type", "adaptive");
    try is(v, "output_config.effort", "low");
    try is(v, "tools.0.input_schema.type", "object");
    try is(v, "messages.0.content.0.source.media_type", "image/pngx");
    try is(v, "messages.1.content.0.text", "I look.");
    try is(v, "messages.1.content.1.input.path", "a.png");
    try is(v, "messages.2.role", "user");
    try is(v, "messages.2.content.0.tool_use_id", "z00001000");
    try is(v, "messages.2.content.0.content.0.source.data", "REVG");
    try is(v, "messages.2.content.1.content.0.text", "b's text");
    try t.expect(at(v, "max_tokens").integer == 128_000 and at(v, "temperature") == .null);
    const old: Model = .{ .id = "claude-old", .out = 64_000, .budget = true, .can_off = true };
    const w = try sent(a, as_messages, &.{ .model = &old, .entry = &e, .talk = talk, .level = .auto });
    try t.expect(at(w, "thinking.budget_tokens").integer == 8192 and at(w, "output_config") == .null);
    const off = try sent(a, as_messages, &.{ .model = &old, .entry = &e, .talk = talk, .level = .off, .max = 500 });
    try is(off, "thinking.type", "disabled");
    try t.expect(at(off, "max_tokens").integer == 500);
}

test "the user's limit for an answer holds for its thinking too, in each format; another one leaves that room" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const talk = try prep.talk(a, &c, .{ .by = "x/m" });
    const thinks: Model = .{ .id = "m", .out = 64_000, .efforts = &.{ .low, .high }, .adaptive = true };
    const old: Model = .{ .id = "m", .out = 64_000, .budget = true };
    inline for (.{ as_chat, as_messages, as_responses }, .{ "max_tokens", "max_tokens", "max_output_tokens" }) |F, key| {
        const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = if (F == as_chat) .chat else if (F == as_messages) .messages else .responses };
        for ([_][2]usize{ .{ 4000, 4000 }, .{ 90_000, 64_000 }, .{ 20, 20 } }) |n|
            try t.expectEqual(@as(i64, @intCast(n[1])), at(try sent(a, F, &.{ .model = &thinks, .entry = &e, .talk = talk, .max = n[0], .whole = true }), key).integer);
        const free = at(try sent(a, F, &.{ .model = &thinks, .entry = &e, .talk = talk, .max = 20 }), key);
        try t.expect(free == .null or free.integer > 16_000);
        if (F == as_messages) for ([_]struct { usize, i64 }{ .{ 4000, 2000 }, .{ 500, 0 } }) |n| {
            const v = at(try sent(a, F, &.{ .model = &old, .entry = &e, .talk = talk, .max = n[0], .whole = true }), "thinking.budget_tokens");
            try t.expectEqual(n[1], if (v == .null) 0 else v.integer);
        };
    }
}

test "Messages: a request that wants no calls begins as the one before it, or the cache of the chat is lost" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = .messages };
    const m: Model = .{ .id = "claude", .out = 128_000, .adaptive = true };
    var one: std.Io.Writer.Allocating = .init(a);
    try as_messages.send(a, &one.writer, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "x/claude" }), .tools = tools });
    try c.add(.{ .role = .user, .content = "Write down what you need.", .aside = true });
    var two: std.Io.Writer.Allocating = .init(a);
    try as_messages.send(a, &two.writer, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "x/claude" }), .tools = tools, .no_calls = true });
    try t.expect(std.mem.startsWith(u8, two.written(), one.written()[0 .. one.written().len - 2])); // (but for its end, "]}")
}

test "Messages: Claude says while it thinks what about; others are asked for a summary" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const m: Model = .{ .id = "claude", .out = 128_000, .adaptive = true };
    const talk = try prep.talk(a, &c, .{ .by = "x/claude" });
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "https://api.anthropic.com/v1", "titles", true },
        .{ "https://api.anthropic.com.evil.example/v1", "summarized", false },
        .{ "https://api.minimax.io/anthropic/v1", "summarized", false },
    }) |x| {
        const e: Entry = .{ .id = "x", .name = "X", .url = x[0], .format = .messages };
        const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = talk, .tools = tools });
        try is(v, "thinking.display", x[1]);
        try t.expect((at(v, "tools.0.eager_input_streaming") != .null) == x[2]); // a call comes as it is written
        var beta = false; // without it the API refuses titles
        for (try @import("../connection/conn.zig").headers(a, &e, "k")) |h| beta = beta or std.mem.eql(u8, h.name, "anthropic-beta");
        try t.expectEqual(x[2], beta);
    }
    // it has begun to think: that is told at once, before there is a word of it
    const S = struct {
        n: usize = 0,
        said: usize = 0,
        fn think(ctx: *anyopaque, b: []const u8) anyerror!void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.n += 1;
            x.said += b.len;
        }
    };
    var seen: S = .{};
    var sink = got.quiet.sink;
    sink.ctx = &seen;
    sink.thinking = S.think;
    var g: got.Got = .init(a, sink);
    g.ev = a;
    var r: as_messages.Reader = .{};
    _ = try r.event(&g, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}");
    try t.expect(seen.n == 1 and seen.said == 0);
    _ = try r.event(&g, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\"}}");
    _ = try r.event(&g, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Comparing the two locks.\\n\"}}");
    try t.expect(seen.n == 2 and std.mem.eql(u8, g.think.items, "Comparing the two locks.\n"));
}

test "Messages: a call that failed is said to have failed" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Convo = .init(a);
    try c.add(.{ .role = .user, .content = "build it" });
    try c.add(.{ .role = .assistant, .content = "", .calls = &.{ .{ .id = "0", .name = "run_command", .args = "{}" }, .{ .id = "1", .name = "run_command", .args = "{}" } } });
    try c.add(.{ .role = .tool, .content = "no", .call_id = "0", .step = .{ .sum = "", .show = "", .ok = false, .ms = 1 } });
    try c.add(.{ .role = .tool, .content = "yes", .call_id = "1", .step = .{ .sum = "", .show = "", .ok = true, .ms = 1 } });
    const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = .messages };
    const v = try sent(a, as_messages, &.{ .model = &.{ .id = "claude" }, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "x/claude" }), .tools = tools });
    try t.expect(at(v, "messages.2.content.0.is_error").bool and at(v, "messages.2.content.1.is_error") == .null);
}

test "Messages: a chat with pauses is kept for an hour, and the price knows it" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const m: Model = .{ .id = "claude-opus-5-6", .adaptive = true };
    const talk = try prep.talk(a, &c, .{ .by = "x/claude" });
    for ([_][]const u8{ "https://api.anthropic.com/v1", "https://claude.example/v1" }) |url| for ([_]bool{ true, false }) |hour| {
        const e: Entry = .{ .id = "x", .name = "X", .url = url, .format = .messages };
        const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = talk, .tools = tools, .hour = hour });
        try t.expect(at(v, "cache_control") == .null); // (no top-level mark: Anthropic's are on blocks)
        // the text and the tools before it have a mark of their own, as long as the chat's: a subagent and the next chat begin with them
        if (url[8] == 'a') {
            try is(v, "system.0.text", "Be \"brief\".");
            try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, at(v, "system.0.cache_control"), .{}), try std.json.Stringify.valueAlloc(a, at(v, "messages.4.content.0.cache_control"), .{}));
            if (hour) try is(v, "messages.4.content.0.cache_control.ttl", "1h") else try t.expect(at(v, "messages.4.content.0.cache_control.ttl") == .null);
        } else {
            try is(v, "system", "Be \"brief\".");
            try t.expect(at(v, "messages.4.content.0.cache_control") == .null);
        }
    };
    const x = try read(a, as_messages, &.{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"cache_read_input_tokens\":7,\"cache_creation_input_tokens\":300,\"cache_creation\":{\"ephemeral_5m_input_tokens\":100,\"ephemeral_1h_input_tokens\":200},\"output_tokens\":1}}}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":9}}",
        "{\"type\":\"message_stop\"}",
    });
    try t.expect(x.g.use.write == 300 and x.g.use.hour == 200 and x.g.use.read == 7 and x.g.use.out == 9);
}

test "Messages: rolling marks cache the conversation, four at most, and no other endpoint gets them" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Convo = .init(a);
    try c.setSystem("Be brief.");
    for ([_][]const u8{ "one", "two", "three", "four", "five" }) |s| {
        try c.add(.{ .role = .user, .content = s });
        try c.add(.{ .role = .assistant, .content = "ok" });
    }
    const talk = try prep.talk(a, &c, .{ .by = "x/claude" });
    const m: Model = .{ .id = "claude" };
    for ([_][]const u8{ "https://api.anthropic.com/v1", "https://claude.example/v1" }) |url| {
        const e: Entry = .{ .id = "x", .name = "X", .url = url, .format = .messages };
        const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = talk });
        try t.expect(at(v, "cache_control") == .null);
        if (std.mem.startsWith(u8, url, "https://api.anthropic.com/")) {
            // the three newest user ends, with the system: four
            try is(v, "system.0.cache_control.type", "ephemeral");
            try t.expect(at(v, "messages.0.content.0.cache_control") == .null);
            try t.expect(at(v, "messages.2.content.0.cache_control") == .null);
            try is(v, "messages.4.content.0.text", "three");
            try is(v, "messages.4.content.0.cache_control.type", "ephemeral");
            try is(v, "messages.6.content.0.cache_control.type", "ephemeral");
            try is(v, "messages.8.content.0.text", "five");
            try is(v, "messages.8.content.0.cache_control.type", "ephemeral");
            try t.expect(at(v, "messages.9.content.0.cache_control") == .null);
        } else {
            try is(v, "system", "Be brief.");
            try t.expect(at(v, "messages.8.content.0.cache_control") == .null);
        }
    }
    // tool results: the last result of a marked message carries the mark, its text untouched
    var d = try chat(a);
    const e: Entry = .{ .id = "x", .name = "X", .url = "https://api.anthropic.com/v1", .format = .messages };
    const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &d, .{ .by = "x/claude" }) });
    try is(v, "messages.2.content.1.content.0.text", "b's text");
    try is(v, "messages.2.content.1.cache_control.type", "ephemeral");
    try t.expect(at(v, "messages.2.content.0.cache_control") == .null);
    try is(v, "messages.4.content.0.text", "thanks");
    try is(v, "messages.4.content.0.cache_control.type", "ephemeral");
}

test "Messages: another effort in the middle is one more message, and all before it stays" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const conn = @import("../connection/conn.zig");
    for ([_]struct { []const u8, []const u8, bool, []const u8 }{
        .{ "https://api.anthropic.com/v1", "claude-opus-5-6", true, "medium" },
        .{ "https://api.anthropic.com/v1", "claude-opus-5", true, "high" },
        .{ "https://api.anthropic.com/v1", "claude-sonnet-5", false, "high" },
        .{ "https://api.anthropic.com/v1", "claude-opus-4-8", false, "high" },
        .{ "https://api.anthropic.com/v1", "claude-sonnet-4-20250514", false, "high" },
        .{ "https://claude.example/v1", "claude-opus-5-6", false, "medium" },
    }) |x| {
        const c: conn.Conn = .{ .io = t.io, .wire = undefined, .entry = .{ .id = "x", .name = "X", .url = x[0], .format = .messages }, .model = .{ .id = x[1], .adaptive = true, .efforts = &.{ .low, .medium, .high } }, .by = "x/c" };
        try t.expect(c.steady() == x[2] and std.mem.eql(u8, as_messages.usual(x[1]), x[3]));
        var cv: Convo = .init(a);
        var last: []const u8 = "";
        // auto, then low, still low, then auto again
        for ([_]@import("../../../engine/text_generation/thinking/think_level.zig").Level{ .auto, .{ .tokens = 512 }, .{ .tokens = 512 }, .auto }, 0..) |l, i| {
            try cv.add(.{ .role = .user, .content = "go on" });
            try cv.meet("x/c", tools, c.effort(l), c.usual());
            var out: std.Io.Writer.Allocating = .init(a);
            try as_messages.send(a, &out.writer, &.{ .model = &c.model, .entry = &c.entry, .talk = try prep.talk(a, &cv, .{ .by = "x/c" }), .tools = tools, .level = l, .began = if (c.steady()) cv.first("x/c").?.effort else null });
            const s = out.written();
            try t.expectEqual(i == 2 or (i > 0 and x[2]), i > 0 and std.mem.startsWith(u8, s, last[0 .. last.len - 2]));
            const v = try std.json.parseFromSliceLeaky(Value, a, s, .{});
            if (x[2]) {
                try t.expect(at(v, "output_config") == .null);
                if (i > 0) try is(v, "messages.2.output_config.effort", "low");
                if (i == 3) try is(v, "messages.7.output_config.effort", x[3]);
                try t.expectEqual(([_]usize{ 1, 4, 6, 9 })[i], at(v, "messages").array.items.len);
            } else if (i == 1) try is(v, "output_config.effort", "low");
            last = s;
            try cv.add(.{ .role = .assistant, .content = "Yes.", .by = "x/c" });
        }
    }
}

test "Messages: a reply goes back word for word when it has thinking" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var x = try read(a, as_messages, &.{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":90,\"cache_creation_input_tokens\":5,\"output_tokens\":1}}}",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
        "{\"type\":\"ping\"}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"I \\\"see\\\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"Eq+/=\"}}",
        "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Now.\"}}",
        "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read_file\",\"input\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\"}}",
        "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"a\\\"}\"}}",
        "{\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"list\",\"input\":{}}}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":42}}",
        "{\"type\":\"message_stop\"}",
    });
    try t.expect(x.g.done and x.g.end == .stop and x.g.parts.items.len == 2);
    try t.expect(x.g.use.fresh == 10 and x.g.use.read == 90 and x.g.use.write == 5 and x.g.use.out == 42);
    try t.expectEqualStrings("I \"see\"", x.g.think.items);
    var c: Convo = .init(a);
    try c.add(.{ .role = .assistant, .content = "Now.", .by = "p", .proof = x.g.proof.written(), .calls = &.{ .{ .id = "toolu_1", .name = "read_file", .args = "{\"path\":\"a\"}" }, .{ .id = "toolu_2", .name = "list", .args = "" } } });
    try c.add(.{ .role = .tool, .content = "x", .call_id = "toolu_2" });
    try c.add(.{ .role = .tool, .content = "y", .call_id = "toolu_1" });
    const e: Entry = .{ .id = "p", .name = "P", .url = "", .format = .messages };
    const m: Model = .{ .id = "claude", .adaptive = true };
    const v = try sent(a, as_messages, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "p" }) });
    try is(v, "messages.0.content.0.signature", "Eq+/=");
    try is(v, "messages.0.content.0.thinking", "I \"see\"");
    try is(v, "messages.0.content.2.input.path", "a");
    try t.expect(at(v, "messages.0.content").array.items.len == 4 and at(v, "messages.0.content.3.input").object.count() == 0);
    try is(v, "messages.1.content.0.content.0.text", "y"); // by their ids, not their order
    const f = try read(a, as_messages, &.{"{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"});
    try t.expectEqualStrings("overloaded_error", f.g.fault.?.word);
}

test "Responses: the request, with a key and on a plan" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c = try chat(a);
    const m: Model = .{ .id = "gpt", .efforts = &.{ .low, .medium, .xhigh }, .eyes = true };
    const talk = try prep.talk(a, &c, .{ .by = "x/gpt", .eyes = true });
    const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = .responses };
    const v = try sent(a, as_responses, &.{ .model = &m, .entry = &e, .talk = talk, .tools = tools, .level = .{ .tokens = 32768 }, .chat = "c1", .max = 5, .params = .{ .temperature = 1, .given = 1 } });
    try is(v, "instructions", "Be \"brief\".");
    try is(v, "reasoning.effort", "xhigh");
    try is(v, "prompt_cache_key", "c1");
    try is(v, "tools.0.name", "read_file");
    try is(v, "input.0.content.0.image_url", "data:image/pngx;base64,QUJD");
    try is(v, "input.1.content.0.text", "I look.");
    try is(v, "input.2.arguments", "{\"path\":\"a.png\"}");
    try is(v, "input.4.output.0.image_url", "data:image/png;base64,REVG");
    try is(v, "input.5.output", "b's text");
    try t.expect(at(v, "store").bool == false and at(v, "stream").bool and at(v, "input.2.namespace") == .null);
    // the plan's route takes tools only in a namespace, and refuses most fields
    const p: Entry = .{ .id = "chatgpt", .name = "ChatGPT", .url = "", .format = .responses, .plan = true };
    const w = try sent(a, as_responses, &.{ .model = &m, .entry = &p, .talk = talk, .tools = tools, .chat = "c1", .max = 5, .seed = 3, .params = .{ .temperature = 1, .top_p = 1, .given = 3 } });
    try is(w, "tools.0.type", "namespace");
    try is(w, "tools.0.tools.0.name", "read_file");
    try is(w, "input.2.namespace", "zinc");
    for (w.object.keys()) |k| {
        for ([_][]const u8{ "model", "store", "stream", "reasoning", "tools", "instructions", "input" }) |ok| {
            if (std.mem.eql(u8, k, ok)) break;
        } else return error.TestUnexpectedResult;
    }
}

test "Responses: a model that thinks and shows nothing of it yet is said to think, not waited for" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const S = struct {
        var n: usize = 0;
        fn thinks(_: *anyopaque, _: []const u8) anyerror!void {
            n += 1;
        }
    };
    S.n = 0;
    var k = got.quiet.sink;
    k.thinking = S.thinks;
    var g: got.Got = .init(ar.allocator(), k);
    var r: as_responses.Reader = .{};
    _ = try r.event(&g, "{\"type\":\"response.created\",\"response\":{}}");
    try t.expectEqual(@as(usize, 0), S.n);
    _ = try r.event(&g, "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\"}}");
    try t.expect(S.n == 1 and !g.begun()); // (so a line that breaks now is asked again)
}

test "Responses: a reply, and back it goes as it was" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var x = try read(a, as_responses, &.{
        "{\"type\":\"response.created\",\"response\":{}}",
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\"}}",
        "{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"First\"}",
        "{\"type\":\"response.reasoning_summary_part.added\"}",
        "{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"then\"}",
        "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"gAAA\"}}",
        "{\"type\":\"response.output_text.delta\",\"delta\":\"Ok\"}",
        "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"id\":\"msg_1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Ok\"}]}}",
        "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read_file\",\"namespace\":\"zinc\",\"arguments\":\"\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"delta\":\"{\\\"path\"}",
        "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"delta\":\"\\\":\\\"a\\\"}\"}",
        "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read_file\",\"namespace\":\"zinc\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":50,\"input_tokens_details\":{\"cached_tokens\":20},\"output_tokens\":9}}}",
    });
    try t.expect(x.g.done and x.g.parts.items.len == 1 and x.g.use.fresh == 30 and x.g.use.read == 20);
    try t.expectEqualStrings("First\n\nthen", x.g.think.items);
    try t.expectEqualStrings("{\"path\":\"a\"}", x.g.parts.items[0].args.items);
    try t.expectEqualStrings("call_1", x.g.parts.items[0].id);
    var c: Convo = .init(a);
    try c.add(.{ .role = .assistant, .content = "Ok", .by = "p", .proof = x.g.proof.written(), .calls = &.{.{ .id = "call_1", .name = "read_file", .args = "{\"path\":\"a\"}" }} });
    const e: Entry = .{ .id = "p", .name = "P", .url = "", .format = .responses, .plan = true };
    const m: Model = .{ .id = "gpt" };
    const v = try sent(a, as_responses, &.{ .model = &m, .entry = &e, .talk = try prep.talk(a, &c, .{ .by = "p" }) });
    try is(v, "input.0.encrypted_content", "gAAA");
    try is(v, "input.2.namespace", "zinc");
    try is(v, "input.3.output", "Not run.");
    const f = try read(a, as_responses, &.{"{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"Limit\"}}}"});
    try t.expectEqualStrings("subscription_sharing_usage_limit_exceeded", f.g.fault.?.word);
    const l = try read(a, as_responses, &.{"{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}"});
    try t.expect(l.g.end == .length and l.g.done);
}

test "a safety system's stop in each format, and a no in the model's own words" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const F = @import("../connection/fault.zig").Fault;
    const x = [_]F{
        (try read(a, as_messages, &.{ "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Well\"}}", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"It could enable harm.\"}},\"usage\":{\"output_tokens\":18}}", "{\"type\":\"message_stop\"}" })).g.fault.?,
        (try read(a, as_chat, &.{ "{\"provider\":\"Anthropic\",\"choices\":[{\"delta\":{\"content\":\"Well\"}}]}", "{\"provider\":\"Anthropic\",\"choices\":[{\"delta\":{\"refusal\":\"It could enable harm.\"},\"finish_reason\":\"content_filter\"}]}", "[DONE]" })).g.fault.?,
        (try read(a, as_responses, &.{ "{\"type\":\"response.refusal.delta\",\"delta\":\"It could enable harm.\"}", "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"}}}" })).g.fault.?,
    };
    for (x) |f| try t.expect(f.kind == .refused and std.mem.eql(u8, f.say, "It could enable harm."));
    try t.expect(std.mem.eql(u8, x[0].why, "cyber") and std.mem.eql(u8, x[1].from, "Anthropic") and x[2].why.len == 0);
    // without a reason, and Google's word
    const none = (try read(a, as_messages, &.{ "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":null,\"explanation\":null}}}", "{\"type\":\"message_stop\"}" })).g.fault.?;
    try t.expect(none.kind == .refused and none.say.len == 0 and none.why.len == 0);
    try t.expectEqualStrings("SAFETY", (try read(a, as_chat, &.{"{\"choices\":[{\"delta\":{},\"finish_reason\":\"SAFETY\"}]}"})).g.fault.?.why);
    // the model itself said no: that is its answer
    for ([_]got.Got{
        (try read(a, as_chat, &.{ "{\"choices\":[{\"delta\":{\"refusal\":\"I would \"}}]}", "{\"choices\":[{\"delta\":{\"refusal\":\"rather not.\"},\"finish_reason\":\"stop\"}]}" })).g,
        (try read(a, as_responses, &.{ "{\"type\":\"response.refusal.delta\",\"delta\":\"I would rather not.\"}", "{\"type\":\"response.completed\",\"response\":{}}" })).g,
    }) |y| {
        var g = y;
        try g.flush();
        try t.expect(g.fault == null and g.done);
        try t.expectEqualStrings("I would rather not.", g.text.items);
    }
    // broken from inside: DeepSeek's words for it, OpenRouter's error beside the answer
    try t.expect((try read(a, as_chat, &.{"{\"choices\":[{\"delta\":{\"content\":\"H\"},\"finish_reason\":\"insufficient_system_resource\"}]}"})).g.fault.?.kind == .busy);
    try t.expect((try read(a, as_chat, &.{"{\"choices\":[{\"delta\":{\"content\":\"H\"},\"finish_reason\":\"aborted\"}]}"})).g.fault.?.kind == .unended);
    try t.expect((try read(a, as_chat, &.{"{\"choices\":[{\"finish_reason\":\"error\",\"error\":{\"code\":502,\"message\":\"m\"}}]}"})).g.fault.?.kind == .busy);
}

test "a provider that counts more tokens than there are does not end the program" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    var g: got.Got = .init(ar.allocator(), got.quiet.sink);
    var r: as_messages.Reader = .{};
    const n = "9223372036854775807";
    _ = try r.event(&g, "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":" ++ n ++ ",\"cache_read_input_tokens\":" ++ n ++ ",\"cache_creation_input_tokens\":" ++ n ++ ",\"output_tokens\":" ++ n ++ "}}}");
    for (0..4) |_| _ = try r.event(&g, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"a\",\"estimated_tokens\":" ++ n ++ "}}");
    try t.expect(g.use.all() + g.use.out + g.wrote() < 1 << 60);
}

test "chat completions: a video and a sound go native; Messages and Responses write neither" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Convo = .init(a);
    try c.setSystem("Be brief.");
    try c.add(.{ .role = .user, .content = "watch and listen", .videos = &.{.{ .b64 = "QUJD", .mime = "video/mp4" }}, .audios = &.{.{ .b64 = "REVG", .mime = "audio/wav" }} });
    const talk = try prep.talk(a, &c, .{ .by = "x/m", .video = true, .audio = true });
    const m: Model = .{ .id = "m", .video = true, .audio = true };
    const ec: Entry = .{ .id = "x", .name = "X", .url = "", .format = .chat };
    const v = try sent(a, as_chat, &.{ .model = &m, .entry = &ec, .talk = talk });
    try is(v, "messages.1.content.0.type", "video_url");
    try is(v, "messages.1.content.0.video_url.url", "data:video/mp4;base64,QUJD");
    try is(v, "messages.1.content.1.type", "input_audio");
    try is(v, "messages.1.content.1.input_audio.data", "REVG");
    try is(v, "messages.1.content.1.input_audio.format", "wav");
    try is(v, "messages.1.content.2.text", "watch and listen");
    inline for (.{ as_messages, as_responses }) |F| {
        const e: Entry = .{ .id = "x", .name = "X", .url = "", .format = if (F == as_messages) .messages else .responses };
        var out: std.Io.Writer.Allocating = .init(a);
        try F.send(a, &out.writer, &.{ .model = &m, .entry = &e, .talk = talk });
        try t.expect(std.mem.indexOf(u8, out.written(), "video_url") == null and std.mem.indexOf(u8, out.written(), "input_audio") == null);
        try t.expect(std.mem.indexOf(u8, out.written(), "QUJD") == null and std.mem.indexOf(u8, out.written(), "REVG") == null); // (their bytes do not go)
    }
}
