//! Whole replies from a fake provider: streams in pieces, waits, refusals, a stop.
const std = @import("std");
const t = std.testing;
const io = t.io;
const Convo = @import("../../terminal_chat/convo.zig").Convo;
const fake = @import("fake.zig");
const Fake = fake.Fake;
const Screen = fake.Screen;
const conn = @import("conn.zig");
const Conn = conn.Conn;
const wire = @import("wire.zig");
const table = @import("../models/table.zig");

const hello = "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"stop\"}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":100}}\n\ndata: [DONE]\n\n";

const Set = struct {
    ar: std.heap.ArenaAllocator,
    f: Fake,
    w: wire.Wire,
    c: Conn,
    screen: Screen,
    convo: Convo,
    bare: usize = 0,
    said: conn.Said = .{},

    fn init(s: *Set, answers: []const fake.Answer) !void {
        s.* = .{ .ar = .init(t.allocator), .f = undefined, .w = .init(t.allocator, io), .c = undefined, .screen = undefined, .convo = .init(t.allocator) };
        const a = s.ar.allocator();
        s.f = .{ .a = a, .answers = answers };
        s.screen = .{ .a = a };
        try s.f.start();
        s.c = .{ .io = io, .wire = &s.w, .entry = .{ .id = "x", .name = "Xprov", .url = s.f.url("/v1"), .credit = "https://x.example/pay" }, .model = .{ .id = "m", .name = "Model M", .ctx = 9000, .price = .{ .in = 2, .out = 10 } }, .by = "x/m", .key = "sk-the-key-1" };
        try s.convo.add(.{ .role = .user, .content = "hi" });
        conn.pause_ms = 1;
    }
    fn deinit(s: *Set) void {
        s.f.stop();
        s.w.deinit();
        s.convo.deinit();
        s.ar.deinit();
    }
    fn reply(s: *Set) !@import("../../terminal_chat/turn.zig").Reply {
        return s.c.reply(t.allocator, &s.convo, .{ .bare = &s.bare }, s.screen.sink(), &s.said);
    }
    fn fails(s: *Set, want: []const u8) !void {
        try t.expectError(error.Server, s.reply());
        const all = try s.said.told(s.ar.allocator());
        t.expect(std.mem.indexOf(u8, all, want) != null) catch |e| {
            std.debug.print("{s}\n", .{all});
            return e;
        };
        try t.expect(std.mem.indexOf(u8, all, "sk-the-key-1") == null);
    }
};

test "a reply comes in pieces, with its key in the header and what it cost" {
    var s: Set = undefined;
    try s.init(&.{.{ .path = "/v1/chat/completions", .body = hello, .pieces = 7 }});
    defer s.deinit();
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expectEqualStrings("Hello", r.text);
    try t.expectEqualStrings("Hello", s.screen.text.items);
    try t.expectEqualStrings("x/m", r.by);
    try t.expect(r.stats.context == 1100 and r.stats.limit == 9000 and !r.stats.interrupted);
    try t.expectApproxEqAbs(@as(f64, 0.003), r.stats.cost, 1e-9);
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[0].head, "Bearer sk-the-key-1") != null);
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[0].body, "sk-the-key-1") == null);
}

test "busy, asked to wait, then an answer; the wait is told" {
    var s: Set = undefined;
    try s.init(&.{
        .{ .status = "429 Too Many Requests", .extra = "Retry-After: 7\r\n", .body = "{\"error\":{\"message\":\"slow down\"}}" },
        .{ .body = "" },
        .{ .status = "503 Service Unavailable" },
        .{ .body = "data: {\"error\":{\"code\":529,\"message\":\"Overloaded\"}}\n\n" }, // said inside a good answer
        .{ .body = hello },
    });
    defer s.deinit();
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expectEqualStrings("Hello", r.text);
    try t.expect(std.mem.startsWith(u8, s.screen.said.items, "Xprov wants a pause. Trying again in 7 s\nXprov sent nothing. Trying again in 1 s\nXprov is busy. Trying again in 5 s\n"));
    try t.expectEqual(@as(usize, 5), s.f.seen.items.len);
}

test "a pause: who wants it is named, also behind the provider, and the reason is written down without the key" {
    var s: Set = undefined;
    try s.init(&.{
        .{ .status = "429 Too Many Requests", .extra = "Retry-After: 3\r\n", .body = "{\"error\":{\"code\":429,\"message\":\"Provider returned error\",\"metadata\":{\"provider_name\":\"Mistral\",\"raw\":\"tokens per minute, sk-the-key-1\"}}}" },
        .{ .body = hello },
    });
    defer s.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = s.ar.allocator();
    s.c.log = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "pauses.log" });
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expect(std.mem.startsWith(u8, s.screen.said.items, "Mistral (through Xprov) wants a pause. Trying again in 3 s\n"));
    const l = try tmp.dir.readFileAlloc(io, "pauses.log", a, .limited(9999));
    try t.expect(std.mem.indexOf(u8, l, "status 429  waits 3 s (they asked for it)  from \"Mistral\"") != null and std.mem.endsWith(u8, l, "tokens per minute, (the key)\n"));
}

test "errors in plain words, without the key, and nothing is asked twice in vain" {
    const E = struct { []const u8, []const u8, []const u8 };
    for ([_]E{
        .{ "401 Unauthorized", "{\"error\":{\"message\":\"Bad key sk-the-key-1\"}}", "Xprov does not take this key. /providers sets a new one. Xprov says: Bad key (the key)" },
        .{ "403 Forbidden", "{\"error\":{\"message\":\"n\",\"type\":\"permission_error\"}}", "Xprov does not let this key use Model M. /providers sets another key" },
        .{ "402 Payment Required", "{\"error\":{\"message\":\"no money\"}}", "There is no credit left at Xprov. /model picks another model, credit is added here: https://x.example/pay" },
        .{ "429 Too Many Requests", "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"q\"}}", "There is no credit left at Xprov." },
        .{ "429 Too Many Requests", "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"q\",\"details\":{\"error_code\":\"enforced_spend_limit_reached\"}}}", "A limit for spending at Xprov is reached. /model picks another model, the limit is changed here: https://x.example/pay" },
        .{ "404 Not Found", "{\"error\":{\"message\":\"model gone\"}}", "Xprov has no Model M, or not for you. /model picks another one." },
        .{ "400 Bad Request", "{\"error\":{\"message\":\"This model's maximum context length is 9000 tokens\"}}", "longer than Model M takes. /compact" },
        .{ "400 Bad Request", "{\"error\":{\"message\":\"pictures are not supported, AKIAIOSFODNN7EXAMPLE\",\"code\":\"unsupported_parameter\"}}", "Xprov does not take something in this request. /model picks another model. Xprov says: pictures are not supported, [held back: a login]" },
        .{ "400 Bad Request", "<html>", "Xprov sent an error that Zinc does not know (400)." },
        .{ "418 Teapot", "{\"error\":{\"message\":\"I am\\na teapot\"}}", "does not know (418). /retry asks again. Xprov says: I am a teapot" },
        .{ "200 OK", "{\"error\":{\"message\":\"boom\",\"type\":\"strange\"}}", "Xprov sent an error that Zinc does not know. /retry asks again. Xprov says: boom" }, // good by its status alone
        .{ "302 Found", "", "sends Zinc to another address, where it does not go with your chat and key." },
        .{ "200 OK", "<!DOCTYPE html><html><head><title>Sign in to Cafe</title></head></html>", "A web page came back instead of an answer from Xprov: from a proxy, a firewall or the sign-in of this network. Open a page in your browser to see it, then /retry. The page is called \"Sign in to Cafe\"." },
        .{ "403 Forbidden", "<html><title>Blocked</title></html>", "The page is called \"Blocked\"." },
        .{ "403 Forbidden", "{\"error\":{\"code\":403,\"message\":\"flagged\",\"metadata\":{\"reasons\":[\"self_harm\"],\"provider_name\":\"OpenAI\"}}}", "OpenAI's safety system (asked through Xprov) stopped this before an answer. OpenAI says: flagged This is a decision of theirs" },
    }) |x| {
        var s: Set = undefined;
        try s.init(&.{.{ .status = x[0], .body = x[1], .kind = "application/json", .extra = if (x[0][0] == '3') "Location: http://127.0.0.1:1/\r\n" else "" }});
        defer s.deinit();
        try s.fails(x[2]);
        try t.expectEqual(@as(usize, 1), s.f.seen.items.len);
    }
    var r: Set = undefined; // a reason, and no sentence
    try r.init(&.{.{ .body = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"PROHIBITED_CONTENT\"}]}\n\n" }});
    defer r.deinit();
    try r.fails("stopped this before an answer. The reason Xprov gives: PROHIBITED CONTENT.");
    var s: Set = undefined;
    try s.init(&.{ .{ .status = "429 Too Many Requests", .extra = "Retry-After: 7200\r\n" }, .{ .status = "500 Internal Server Error", .extra = "x-should-retry: false\r\n" } }); // hours: told, not waited for
    defer s.deinit();
    try s.fails("a pause of 121 minutes");
    try s.fails("Xprov is overloaded or down. /retry");
    try t.expectEqual(@as(usize, 2), s.f.seen.items.len);
    s.c.entry.url = "http://127.0.0.1:1/v1";
    try s.fails("Xprov does not answer at 127.0.0.1:1. Is it running?");
}

const Format = table.Format;
/// How a reply begins in each format, and how a whole one goes.
fn begins(f: Format) []const u8 {
    return switch (f) {
        .chat => "data: {\"choices\":[{\"delta\":{\"content\":\"Hal\",\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"run_command\",\"arguments\":\"{}\"}}]}}]}\n\n",
        .messages => "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Hal\"}}\n\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"a\",\"name\":\"run_command\",\"input\":{}}}\n\n",
        .responses => "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hal\"}\n\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"id\":\"f\",\"call_id\":\"a\",\"name\":\"run_command\",\"arguments\":\"{}\"}}\n\n",
    };
}
fn whole(f: Format) []const u8 {
    return switch (f) {
        .chat => hello,
        .messages => "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Hello\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
        .responses => "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hello\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n",
    };
}
/// An error of the kind `word` as each format sends it in the middle.
fn inside(comptime f: Format, comptime word: []const u8) []const u8 {
    return switch (f) {
        .chat => "data: {\"error\":{\"code\":\"" ++ word ++ "\",\"message\":\"It says so.\"}}\n\n",
        .messages => "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"" ++ word ++ "\",\"message\":\"It says so.\"}}\n\n",
        .responses => "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"" ++ word ++ "\",\"message\":\"It says so.\"}}}\n\n",
    };
}

test "in the middle of an answer, each kind in each format: asked again only where that can help" {
    const Kind = @import("fault.zig").Kind;
    inline for (.{ Format.chat, Format.messages, Format.responses }) |f| {
        inline for (.{
            .{ Kind.refused, "content_policy_violation", "stopped this answer in the middle: it is not finished." },
            .{ Kind.key, "authentication_error", "does not take this key" },
            .{ Kind.credit, "insufficient_quota", "no credit left" },
            .{ Kind.long, "context_length_exceeded", "/compact" },
            .{ Kind.model, "model_not_found", "/model picks another one" },
            .{ Kind.input, "unsupported_parameter", "does not take something" },
            .{ Kind.unknown, "never_seen", "does not know" },
        }) |x| {
            var s: Set = undefined;
            try s.init(&.{.{ .body = comptime begins(f) ++ inside(f, x[1]) }});
            defer s.deinit();
            s.c.entry.format = f;
            try s.fails(x[2]);
            try t.expect(s.said.kind == x[0] and s.said.begun and s.f.seen.items.len == 1);
            try t.expect(std.mem.indexOf(u8, s.said.more(), "It says so.") != null);
        }
        // busy, too often, broken off and ended without its end: up to twice more, then told
        inline for (.{ "overloaded_error", "rate_limit_exceeded", "", "cut" }, .{ "overloaded or down, also the third time", "asked too often", "broke off in the middle, also the third time", "broke off in the middle, also the third time" }) |w, want| {
            const bad: fake.Answer = .{ .body = comptime begins(f) ++ if (w.len > 3) inside(f, w) else "", .cut = w.len == 3 };
            var s: Set = undefined;
            try s.init(&.{ bad, bad, .{ .body = comptime whole(f) }, bad, bad, bad });
            defer s.deinit();
            s.c.entry.format = f;
            s.c.away = true;
            var r = try s.reply();
            defer r.deinit(t.allocator);
            try t.expectEqualStrings("Hello", r.text); // nothing of the broken ones, and none of their calls
            try t.expect(r.calls.len == 0 and s.screen.voids == 2 and s.f.seen.items.len == 3);
            try s.fails(want);
            try t.expectEqual(@as(usize, 6), s.f.seen.items.len);
        }
    }
    // on this computer once more
    var s: Set = undefined;
    try s.init(&.{ .{ .body = comptime begins(.chat), .cut = true }, .{ .body = hello }, .{ .body = comptime begins(.chat) }, .{ .body = comptime begins(.chat) } });
    defer s.deinit();
    var r = try s.reply();
    r.deinit(t.allocator);
    try s.fails("also the second time");
    try t.expectEqual(@as(usize, 4), s.f.seen.items.len);
}

test "a network that is away for a while: it is waited for, minutes long, and then said" {
    var s: Set = undefined;
    const away: fake.Answer = .{ .mute = true };
    try s.init(&.{ away, away, away, away, away, away, .{ .body = hello } });
    defer s.deinit();
    s.c.away = true;
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expectEqualStrings("Hello", r.text);
    try t.expect(s.f.seen.items.len == 7 and s.screen.voids == 0);
    try t.expect(std.mem.indexOf(u8, s.screen.said.items, "Xprov does not answer. Trying again in 15 s") != null);
    s.c.entry.url = "http://127.0.0.1:1/v1";
    try s.fails("Xprov does not answer at 127.0.0.1:1, for five minutes now. Is there a network? /retry goes on.");
}

test "a line that breaks in the middle of the safe handshake is tried again before the certificate is blamed" {
    var s: Set = undefined;
    try s.init(&.{});
    defer s.deinit();
    s.f.shut = true;
    s.c.entry.url = try std.fmt.allocPrint(s.ar.allocator(), "https://127.0.0.1:{d}/v1", .{s.f.port});
    try s.fails("No safe connection to 127.0.0.1");
    try t.expect(s.f.came.load(.acquire) >= 4);
    try t.expect(std.mem.indexOf(u8, s.screen.said.items, "Xprov could not be reached safely. Trying again in 5 s") != null);
}

test "a dead line is known by its silence where the provider is never silent, and by a sleep of this computer" {
    const hour = struct {
        var n: std.atomic.Value(usize) = .init(0);
        fn f(_: std.Io) i64 {
            return if (n.fetchAdd(1, .monotonic) < 5) 0 else 3_600_000;
        }
    };
    defer conn.beat_ms = 90_000;
    defer wire.wake_ms = 15_000;
    const real = wire.slept;
    defer wire.slept = real;
    for ([_]bool{ true, false }) |beats| {
        var s: Set = undefined;
        try s.init(&.{ .{ .body = comptime begins(.messages), .hang = true }, .{ .body = comptime whole(.messages) } });
        defer s.deinit();
        s.c.away = true;
        s.c.entry.format = .messages;
        s.c.entry.beats = beats;
        if (beats) conn.beat_ms = 100 else {
            conn.beat_ms = 90_000;
            wire.wake_ms = 100;
            wire.slept = hour.f;
        }
        const t0 = wire.ms(io);
        var r = try s.reply();
        defer r.deinit(t.allocator);
        try t.expectEqualStrings("Hello", r.text);
        try t.expect(s.screen.voids == 1 and s.f.seen.items.len == 2 and wire.ms(io) - t0 < 10_000);
    }
}

test "in the middle of a beta: an account that may not use it is asked without, from then on" {
    const m = @import("../formats/as_messages.zig");
    var s: Set = undefined;
    try s.init(&.{
        .{ .status = "400 Bad Request", .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Unexpected value(s) `thinking-display-titles-2026-12-01` for the `anthropic-beta` header.\"}}" },
        .{ .body = comptime whole(.messages) },
        .{ .body = comptime whole(.messages) },
    });
    defer s.deinit();
    const home = m.home;
    m.home = s.f.url("/");
    defer m.home = home;
    defer m.titledAgain();
    s.c.entry.format = .messages;
    s.c.model.adaptive = true;
    for (0..2) |_| {
        var r = try s.reply();
        r.deinit(t.allocator);
    }
    const seen = s.f.seen.items;
    try t.expectEqual(@as(usize, 3), seen.len);
    try t.expect(std.mem.indexOf(u8, seen[0].head, "anthropic-beta") != null and std.mem.indexOf(u8, seen[0].body, "\"titles\"") != null);
    for (seen[1..]) |x| try t.expect(std.mem.indexOf(u8, x.head, "anthropic-beta") == null and std.mem.indexOf(u8, x.body, "\"summarized\"") != null);
}

test "ollama: what its server answers for a model of the cloud, in words that say what to do" {
    const E = struct { []const u8, []const u8, []const u8, usize }; // status, body, what the user reads, how often it is asked
    for ([_]E{
        .{ "401 Unauthorized", "{\"error\":\"unauthorized\",\"signin_url\":\"https://ollama.com/connect?name=x&key=y\"}", "Ollama wants you to sign in for its cloud models: run ollama signin in a terminal, then /retry.", 1 },
        .{ "403 Forbidden", "{\"error\":\"ollama cloud is disabled: remote model is unavailable\"}", "Ollama's cloud is turned off in the settings of Ollama on this computer.", 1 },
        .{ "402 Payment Required", "{\"error\":{\"message\":\"this model requires a subscription\"}}", "does not have this model, or its limit is reached. /model picks another one, your plan is here: https://ollama.com/settings Ollama Cloud says: this model requires a subscription", 1 },
        .{ "429 Too Many Requests", "{\"error\":{\"message\":\"you have reached your weekly usage limit\"}}", "or its limit is reached.", 1 },
        .{ "503 Service Unavailable", "{\"error\":{\"message\":\"busy\"}}", "Ollama Cloud is overloaded or down", 6 },
        .{ "404 Not Found", "{\"error\":{\"message\":\"model not found\",\"type\":\"not_found_error\"}}", "Ollama Cloud has no Model M", 1 },
    }) |x| {
        var s: Set = undefined;
        try s.init(&.{.{ .status = x[0], .body = x[1], .kind = "application/json", .stays = true }});
        defer s.deinit();
        s.c.entry.id = "ollama";
        s.c.entry.name = "Ollama";
        s.c.model.host = "ollama.com";
        s.c.key = "";
        s.c.allowed = true;
        try s.fails(x[2]);
        try t.expectEqual(x[3], s.f.seen.items.len);
    }
    // its server is there and does not reach the cloud: like a network that is away
    var s: Set = undefined;
    try s.init(&.{ .{ .status = "502 Bad Gateway", .body = "{\"error\":\"dial tcp: lookup ollama.com: no such host\"}" }, .{ .body = hello } });
    defer s.deinit();
    s.c.entry.id = "ollama";
    s.c.model.host = "ollama.com";
    s.c.allowed = true;
    var r = try s.reply();
    r.deinit(t.allocator);
    try t.expectEqualStrings("Ollama Cloud does not answer. Trying again in 2 s\n", s.screen.said.items);
}

test "who is waited for is said at once, before anything comes" {
    var s: Set = undefined;
    try s.init(&.{.{ .hang = true }});
    defer s.deinit();
    const Stops = struct {
        fn soon(x: *Set) void {
            for (0..400) |_| {
                if (x.screen.who_n.load(.acquire) > 0) break;
                fake.nap(5);
            }
            x.screen.stopped.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stops.soon, .{&s});
    var r = try s.reply();
    th.join();
    r.deinit(t.allocator);
    try t.expectEqualStrings("Xprov", s.screen.who[0..s.screen.who_n.load(.acquire)]);
}

test "a refusal is asked once, its calls do not run, and what it cost is counted" {
    inline for (.{ Format.chat, Format.messages, Format.responses }) |f| {
        const end = switch (f) {
            .chat => "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":100}}\n\ndata: [DONE]\n\n",
            .messages => "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"No.\"}},\"usage\":{\"input_tokens\":1000,\"output_tokens\":100}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
            .responses => "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"},\"usage\":{\"input_tokens\":1000,\"output_tokens\":100}}}\n\n",
        };
        for ([_]bool{ true, false }) |mid| {
            var s: Set = undefined;
            try s.init(&.{.{ .body = if (mid) comptime begins(f) ++ end else end }});
            defer s.deinit();
            s.c.entry.format = f;
            s.c.away = true;
            try s.fails(if (mid) "Xprov's safety system stopped this answer in the middle" else "Xprov's safety system stopped this before an answer.");
            try t.expect(s.said.kind == .refused and s.said.begun == mid and s.f.seen.items.len == 1);
            try t.expectApproxEqAbs(@as(f64, 0.003), s.said.cost, 1e-9);
            try t.expect(std.mem.indexOf(u8, s.said.more(), if (f == .messages) "Xprov says: No." else "gives no reason") != null);
        }
    }
}

test "its own thinking refused after a change: once more without, and none from then on" {
    var s: Set = undefined;
    try s.init(&.{
        .{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\",\"type\":\"invalid_request_error\"}}" },
        .{ .body = hello },
        .{ .body = hello },
    });
    defer s.deinit();
    try s.convo.add(.{ .role = .assistant, .content = "a", .reasoning = "deep", .by = "x/m", .proof = "{\"field\":\"reasoning\"}" });
    try s.convo.add(.{ .role = .user, .content = "more" });
    for (0..2) |_| {
        var r = try s.reply();
        r.deinit(t.allocator);
    }
    try t.expect(s.bare == 3 and s.f.seen.items.len == 3);
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[0].body, "deep") != null);
    for (s.f.seen.items[1..]) |x| try t.expect(std.mem.indexOf(u8, x.body, "deep") == null);
}

test "a stop keeps what came and hangs up; a stream that breaks says so" {
    var s: Set = undefined;
    const call = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello wor\",\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\"}}]}}]}\n\n";
    try s.init(&.{ .{ .body = call, .hang = true }, .{ .body = call, .cut = true }, .{ .body = call, .cut = true } });
    defer s.deinit();
    s.screen.stop_at = 5;
    const t0 = wire.ms(io);
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expect(r.stats.interrupted and r.calls.len == 0 and r.proof.len == 0 and wire.ms(io) - t0 < 5000);
    try t.expectEqualStrings("Hello wor", r.text);
    try t.expect(r.stats.prompt == 0 and r.stats.context == 3); // ("hi": nobody counted)
    s.screen.stopped.store(false, .release);
    s.screen.stop_at = 999;
    try s.fails("broke off in the middle");
}

test "a reply that is stopped or breaks off costs what it had written, thinking that nobody saw too" {
    // Claude says 3 when it begins, and the whole count only at the end
    const begin = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1000,\"output_tokens\":3}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Looking.\\n\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\",\"estimated_tokens\":1500}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\",\"estimated_tokens\":null}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\",\"estimated_tokens\":500}}\n\n";
    const T = struct {
        fn later(x: *Screen) void {
            while (x.wrote.load(.acquire) < 2000) fake.nap(5);
            x.stopped.store(true, .release);
        }
    };
    var s: Set = undefined;
    try s.init(&.{ .{ .body = begin, .hang = true }, .{ .body = begin, .cut = true }, .{ .body = begin, .cut = true } });
    defer s.deinit();
    s.c.entry.format = .messages;
    s.c.model.price = .{ .in = 10, .out = 100 };
    const th = try std.Thread.spawn(.{}, T.later, .{&s.screen});
    var r = try s.reply();
    defer r.deinit(t.allocator);
    th.join();
    try t.expect(r.stats.interrupted and r.stats.tokens == 2000 and r.stats.prompt == 1000);
    try t.expectApproxEqAbs(@as(f64, 0.21), r.stats.cost, 1e-9);
    s.screen.stopped.store(false, .release);
    try s.fails("broke off in the middle");
    try t.expectApproxEqAbs(@as(f64, 0.42), s.said.cost, 1e-9);
}

test "a reply that is stopped is counted at the length that the model's tokens have shown" {
    const head = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n";
    const line = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"0123456789012345678901234567890123456789\"}}\n\n";
    const lines = comptime blk: {
        var s: []const u8 = "";
        for (0..50) |_| s = s ++ line;
        break :blk s;
    };
    const T = struct {
        fn later(x: *Screen) void {
            while (x.wrote.load(.acquire) < 800) fake.nap(5);
            x.stopped.store(true, .release);
        }
    };
    var s: Set = undefined;
    try s.init(&.{
        // 2,000 bytes in 1,000 tokens, 300 more in thinking
        .{ .body = head ++ lines ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1300,\"output_tokens_details\":{\"thinking_tokens\":300}}}\n\ndata: {\"type\":\"message_stop\"}\n\n" },
        .{ .body = head ++ lines, .hang = true },
    });
    defer s.deinit();
    s.c.entry.format = .messages;
    var r = try s.reply();
    try t.expectEqual(@as(usize, 1300), r.stats.tokens);
    r.deinit(t.allocator);
    const th = try std.Thread.spawn(.{}, T.later, .{&s.screen});
    r = try s.reply();
    defer r.deinit(t.allocator);
    th.join();
    try t.expectEqual(@as(usize, 824), r.stats.tokens); // (2,000 * 1,400 / 3,400: with what it began at)
}

test "a stop ends a wait, too" {
    var s: Set = undefined;
    try s.init(&.{.{ .status = "503 Service Unavailable", .extra = "Retry-After: 100\r\n" }});
    defer s.deinit();
    conn.pause_ms = 1000;
    const T = struct {
        fn later(x: *Screen) void {
            fake.nap(150);
            x.stopped.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, T.later, .{&s.screen});
    defer th.join();
    try t.expectError(error.Interrupted, s.reply());
}

test "logins stay on this computer, unless the provider is on it, too" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "API_KEY=zebra-zebra-77\n" });
    var s: Set = undefined;
    try s.init(&.{.{ .body = hello }});
    defer s.deinit();
    const a = s.ar.allocator();
    s.c.root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try s.convo.add(.{ .role = .user, .content = "it is zebra-zebra-77" });
    var r = try s.reply();
    r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[0].body, "zebra-zebra-77") != null); // 127.0.0.1
    try t.expect(!s.c.far());
    const hold: @import("../keep_private/hold.zig").Hold = .of(a, io, s.c.root);
    const p = try @import("../formats/prep.zig").talk(a, &s.convo, .{ .by = "x/m", .hold = &hold });
    try t.expect(std.mem.indexOf(u8, p.items[p.items.len - 1].user.text, "zebra") == null);
}

test "arguments nested past any sense are refused, and the chat goes on" {
    // a call as the audit made it: 200,000 brackets, which ended the program in std's writer
    const a = std.heap.page_allocator;
    const n = 200_000;
    const open = try a.alloc(u8, n);
    @memset(open, '[');
    const shut = try a.alloc(u8, n);
    @memset(shut, ']');
    const args = try std.mem.concat(a, u8, &.{ "{\\\"a\\\":", open, shut, "}" });
    const head = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read_file\",\"arguments\":";
    const tail = "}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n";
    var s: Set = undefined;
    try s.init(&.{
        .{ .body = try std.mem.concat(a, u8, &.{ head, "\"", args, "\"", tail }) }, // as text, the usual way
        .{ .body = try std.mem.concat(a, u8, &.{ head, "{\"a\":", open, shut, "}", tail }) }, // as an object
    });
    defer s.deinit();
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expect(r.calls.len == 1 and r.calls[0].args.len < 100);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, s.ar.allocator(), r.calls[0].args, .{});
    try s.convo.add(.{ .role = .assistant, .content = "", .calls = r.calls, .by = r.by, .proof = r.proof });
    const back = try @import("../formats/prep.zig").talk(s.ar.allocator(), &s.convo, .{ .by = "x/m" });
    try t.expectEqualStrings("{}", back.items[1].model.calls[0].args);
    if (s.reply()) |x| {
        var y = x;
        y.deinit(t.allocator);
    } else |e| try t.expect(e == error.Server); // the event is not taken, and nothing breaks
}
