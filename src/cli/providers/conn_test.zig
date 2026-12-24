//! Whole replies from a fake provider: streams in pieces, waits, refusals, a stop.
const std = @import("std");
const t = std.testing;
const io = t.io;
const Convo = @import("../chat/convo.zig").Convo;
const fake = @import("fake.zig");
const Fake = fake.Fake;
const Screen = fake.Screen;
const conn = @import("conn.zig");
const Conn = conn.Conn;
const wire = @import("wire.zig");
const table = @import("table.zig");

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
    fn reply(s: *Set) !@import("../chat/turn.zig").Reply {
        return s.c.reply(t.allocator, &s.convo, .{ .bare = &s.bare }, s.screen.sink(), &s.said);
    }
    fn fails(s: *Set, want: []const u8) !void {
        try t.expectError(error.Server, s.reply());
        t.expect(std.mem.indexOf(u8, s.said.text(), want) != null) catch |e| {
            std.debug.print("{s}\n", .{s.said.text()});
            return e;
        };
        try t.expect(std.mem.indexOf(u8, s.said.text(), "sk-the-key-1") == null);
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
    try t.expect(std.mem.startsWith(u8, s.screen.said.items, "Xprov wants a pause. Trying again in 7 s\nXprov is busy. Trying again in 5 s\n"));
    try t.expectEqual(@as(usize, 5), s.f.seen.items.len);
}

test "refusals in plain words, without the key" {
    const E = struct { []const u8, []const u8, []const u8 };
    for ([_]E{
        .{ "401 Unauthorized", "{\"error\":{\"message\":\"Bad key sk-the-key-1\"}}", "Xprov does not take this key. /providers sets a new one. It says: Bad key (the key)" },
        .{ "402 Payment Required", "{\"error\":{\"message\":\"no money\"}}", "The credit at Xprov is used up: https://x.example/pay" },
        .{ "429 Too Many Requests", "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"q\"}}", "The credit at Xprov is used up" },
        .{ "404 Not Found", "{\"error\":{\"message\":\"gone\"}}", "Xprov has no Model M (any more). /model picks another one." },
        .{ "400 Bad Request", "{\"error\":{\"message\":\"This model's maximum context length is 9000 tokens\"}}", "longer than Model M takes. /compact" },
        .{ "400 Bad Request", "<html>", "Xprov refused the request (400)." },
        .{ "302 Found", "", "refused the request (302)" }, // the key goes to no other address
    }) |x| {
        var s: Set = undefined;
        try s.init(&.{.{ .status = x[0], .body = x[1], .kind = "application/json", .extra = if (x[0][0] == '3') "Location: http://127.0.0.1:1/\r\n" else "" }});
        defer s.deinit();
        try s.fails(x[2]);
        try t.expectEqual(@as(usize, 1), s.f.seen.items.len);
    }
    var s: Set = undefined;
    try s.init(&.{.{ .status = "429 Too Many Requests", .extra = "Retry-After: 7200\r\n" }}); // hours: told, not waited for
    defer s.deinit();
    try s.fails("a pause of 121 minutes");
    s.c.entry.url = "http://127.0.0.1:1/v1";
    try s.fails("Xprov does not answer at 127.0.0.1:1. Is it running?");
}

test "its own thinking refused after a change: once more without, and none from then on" {
    var s: Set = undefined;
    try s.init(&.{
        .{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}" },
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
    try s.init(&.{ .{ .body = call, .hang = true }, .{ .body = call, .cut = true } });
    defer s.deinit();
    s.screen.stop_at = 5;
    const t0 = wire.ms(io);
    var r = try s.reply();
    defer r.deinit(t.allocator);
    try t.expect(r.stats.interrupted and r.calls.len == 0 and r.proof.len == 0 and wire.ms(io) - t0 < 5000);
    try t.expectEqualStrings("Hello wor", r.text);
    try t.expect(r.stats.prompt == 0 and r.stats.context == 2); // ("hi": nobody counted)
    s.screen.stopped.store(false, .release);
    s.screen.stop_at = 999;
    try s.fails("cut off in the middle");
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
    const hold: @import("hold.zig").Hold = .of(a, io, s.c.root);
    const p = try @import("prep.zig").talk(a, &s.convo, .{ .by = "x/m", .hold = &hold });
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
    const back = try @import("prep.zig").talk(s.ar.allocator(), &s.convo, .{ .by = "x/m" });
    try t.expectEqualStrings("{}", back.items[1].model.calls[0].args);
    if (s.reply()) |x| {
        var y = x;
        y.deinit(t.allocator);
    } else |e| try t.expect(e == error.Server); // the event is not taken, and nothing breaks
}
