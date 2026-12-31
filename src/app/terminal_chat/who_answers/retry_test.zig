//! What /retry and /undo do after a request that broke (repl.zig, `Failed`).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const saved = @import("../saved_chats/saved.zig");
const rig = @import("../coding/coder_test.zig");
const Rig = rig.Rig;
const says = rig.says;
const testing = std.testing;
const io = testing.io;

const write = struct {
    fn f(comptime path: []const u8, comptime text: []const u8) []const u8 {
        return rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"" ++ text ++ "\\\"}" }});
    }
}.f;
const refused = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{\"error\":{\"message\":\"no such thing\"}}";

fn start(g: *Rig, replies: []const []const u8) !void {
    try g.init(replies);
    g.k.mode = .auto;
}

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
        return error.TestExpectedEqual;
    }
}

test "retry: a message the server went away over is asked again, and the exchange before it stays" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), "gone", says("because") });
    defer g.deinit();
    try g.c.send("make a");
    try testing.expect(try g.c.line("why?"));
    try has(g.out.written(), "/retry asks again");
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try has(g.s.seen.items[3], "why?");
    try testing.expectEqualStrings("because", g.c.convo.last().?.content);
    try testing.expectEqual(@as(usize, 6), g.c.convo.msgs.items.len);
    try testing.expect(try g.c.line("/undo")); // that exchange alone
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "retry: after a drop in the middle it goes on, and what was done stays" {
    var g: Rig = undefined;
    const cut = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"Now I\"}}]}\n\n";
    try start(&g, &.{ comptime write("a", "1"), comptime write("b", "2"), cut, comptime write("c", "3"), says("done") });
    defer g.deinit();
    try testing.expect(try g.c.line("make all"));
    try has(g.out.written(), "cut off in the middle");
    try testing.expect(try g.c.line("/retry"));
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "1", "2", "3" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
    try has(g.s.seen.items[3], "Created b, 1 line.");
    try testing.expect(try g.c.line("/undo")); // it is one exchange
    for ([_][]const u8{ "a", "b", "c" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
}

test "retry: a finished exchange that is tried anew comes back whole when nothing answers" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), "gone", comptime write("b", "2"), says("two") });
    defer g.deinit();
    try g.c.send("make it");
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expectEqualStrings("one", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("/retry")); // and now it is there
    try testing.expectError(error.FileNotFound, g.file("a"));
    try testing.expectEqualStrings("2", try g.file("b"));
}

test "retry: a refused message is out of the next one's way; /retry sends it, /undo drops only it" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), refused, says("two"), refused, says("again"), refused });
    defer g.deinit();
    try g.c.send("make a");
    try testing.expect(try g.c.line("first try"));
    try testing.expect(try g.c.line("something else"));
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[3], "first try") == null);
    try testing.expect(try g.c.line("second try") and try g.c.line("/retry"));
    try has(g.s.seen.items[5], "second try");
    try testing.expectEqualStrings("again", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("third try"));
    const n = g.c.convo.msgs.items.len;
    try testing.expect(try g.c.line("/undo"));
    try has(g.out.written(), "Took back: \"third try\"");
    try testing.expectEqual(n, g.c.convo.msgs.items.len);
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "retry: what got no answer is still asked again after /compact, and what was done stays" {
    const account = "They want the files a and b; a is made, with 1 in it, and b is still to be written.";
    var g: Rig = undefined;
    try start(&g, &.{ says("hello"), comptime write("a", "1"), refused, says(account), comptime write("b", "2"), says("done"), refused, says(account), says("because") });
    defer g.deinit();
    g.r.n_ctx = 65536;
    try testing.expect(try g.c.line("hi") and try g.c.line("make a and b")); // it broke in the middle
    try testing.expect(try g.c.line("/compact") and try g.c.line("/retry"));
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ "1", "2" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
    try testing.expectEqualStrings("done", g.c.convo.last().?.content);
    // a message that was refused, and is in no summary
    try testing.expect(try g.c.line("and why?") and try g.c.line("/compact") and try g.c.line("/retry"));
    try testing.expectEqualStrings("because", g.c.convo.last().?.content);
    try has(g.s.seen.items[8], "and why?");
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ "1", "2" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
}

test "retry: a chat that /undo brings back after /clear still knows what got no answer" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), refused, says("because") });
    defer g.deinit();
    try testing.expect(try g.c.line("make a"));
    try testing.expect(try g.c.line("/clear") and try g.c.line("/undo"));
    try testing.expect(g.c.failed == .here);
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a")); // what was done stays
    try testing.expectEqualStrings("because", g.c.convo.last().?.content);
}

test "retry: an exchange that broke off in a chat before this one goes on, and nothing of it goes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (not seen to end there yet)
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), "gone", says("so it does") });
    defer g.deinit();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var st: Store = .{ .io = io, .dir = try t.dir.realPathFileAlloc(io, ".", g.ar.allocator()), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    g.c.store = &st;
    try testing.expect(try g.c.line("make a"));
    const id = try g.ar.allocator().dupe(u8, g.c.conv_id.?);
    try saved.resumeFrom(&g.c, id);
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    const from = std.mem.indexOf(u8, g.s.seen.items[1], "\"messages\"").?;
    try std.testing.expect(std.mem.endsWith(u8, g.s.seen.items[2], g.s.seen.items[1][from..])); // the same request, with its step
}

const Seen = struct {
    text: [64]u8 = undefined,
    n: usize = 0,
    fresh: usize = 0,
    stop_at: i64 = 0, // the user breaks in then (term.nowMs)
    said: [2000]u8 = undefined, // in the live line
    said_n: usize = 0,

    fn put(ctx: *anyopaque, b: []const u8) anyerror!void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        @memcpy(s.text[s.n..][0..b.len], b);
        s.n += b.len;
    }
    fn nothing(_: *anyopaque, _: []const u8) anyerror!void {}
    fn no(ctx: *anyopaque) bool {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        return s.stop_at > 0 and @import("../screen/term.zig").nowMs() >= s.stop_at;
    }
    fn told(ctx: *anyopaque, t: []const u8) anyerror!void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        s.said_n += (std.fmt.bufPrint(s.said[s.said_n..], "{s}\n", .{t}) catch return).len;
    }
    fn again(ctx: *anyopaque, _: []const u8) anyerror!void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        s.n = 0;
        s.fresh += 1;
    }
    fn sink(s: *Seen) @import("../turn.zig").Sink {
        return .{ .ctx = s, .thinking = nothing, .text = put, .stop = no, .again = again };
    }
};
const half = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"Now I\"}}]}\n\n";
const stopping = "{\"error\":{\"type\":\"server_shutting_down\",\"code\":\"server_shutting_down\",\"message\":\"the server is shutting down\"}}";
const tool = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nevent: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"t\",\"name\":\"web_search\",\"summary\":\"x\"}\n\n";

test "retry: a dropped request is asked again by itself, twice at most, and never once a tool of it ran" {
    for ([_]struct { []const []const u8, ?[]const u8, usize }{
        .{ &.{ "gone", half, says("here") }, "here", 3 },
        .{ &.{ "gone", "gone", "gone", says("too late") }, null, 3 },
        // the server stops in the middle, says so to the next request, and is there again
        .{ &.{ half ++ "data: " ++ stopping ++ "\n\ndata: [DONE]\n\n", "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n\r\n" ++ stopping, says("here") }, "here", 3 },
        .{ &.{ tool, says("twice") }, null, 1 },
        .{ &.{ refused, says("twice") }, null, 1 },
    }) |x| {
        var g: Rig = undefined;
        try start(&g, x[0]);
        defer g.deinit();
        g.r.patience_ms = 1000;
        try g.c.convo.add(.{ .role = .user, .content = "hi" });
        var s: Seen = .{};
        if (g.r.reply(&g.c.convo, s.sink())) |r_| {
            var r = r_;
            defer r.deinit(testing.allocator);
            try testing.expectEqualStrings(x[1].?, r.text);
            try testing.expectEqualStrings(x[1].?, s.text[0..s.n]);
            try testing.expectEqual(@as(usize, 1), s.fresh);
        } else |e| try testing.expect(e == error.Server and x[1] == null);
        try testing.expectEqual(x[2], g.s.seen.items.len);
    }
}

test "retry: a server that restarts is waited for, one that was never there is not" {
    const libc = @import("../../../operating_systems/pc.zig").c;
    const Remote = @import("remote.zig").Remote;
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(fd);
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(0, libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
    var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
    try testing.expectEqual(0, libc.getsockname(fd, @ptrCast(&sa), &len)); // nobody listens there yet
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    var c: @import("../convo.zig").Convo = .init(testing.allocator);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = testing.allocator, .port = std.mem.bigToNative(u16, sa.port), .patience_ms = 5000 };
    var s: Seen = .{};
    { // (macOS does not answer for a port that is taken and not listened on: this one is given back)
        const gone = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        defer _ = libc.close(gone);
        var other = sa;
        other.port = 0;
        try testing.expectEqual(0, libc.bind(gone, @ptrCast(&other), len));
        try testing.expectEqual(0, libc.getsockname(gone, @ptrCast(&other), &len));
        r.port = std.mem.bigToNative(u16, other.port);
    }
    const t0 = @import("../screen/term.zig").nowMs();
    try testing.expectError(error.Server, r.reply(&c, s.sink()));
    // (Windows asks a closed port again for 2 s before it says that nobody is there)
    const once: i64 = if (@import("builtin").os.tag == .windows) 4000 else 1000;
    try testing.expect(@import("../screen/term.zig").nowMs() - t0 < once);
    r.last.prompt = 10; // it has answered before
    r.port = std.mem.bigToNative(u16, sa.port);
    var script: rig.Script = .{ .fd = fd, .port = r.port, .replies = &.{says("back")}, .a = ar.allocator() };
    const T = struct {
        fn later(x: *rig.Script) void {
            std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};
            _ = libc.listen(x.fd, 4);
            x.serve();
        }
    };
    const th = try std.Thread.spawn(.{}, T.later, .{&script});
    defer th.join();
    var got = try r.reply(&c, s.sink());
    defer got.deinit(testing.allocator);
    try testing.expectEqualStrings("back", got.text);
}

test "retry: an empty answer, a server that breaks or a page of somebody else leave the message in the chat" {
    for ([_][]const u8{
        says(""),
        "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n\r\n{\"error\":{\"message\":\"kaput\"}}",
        "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/html\r\n\r\n<html><title>Oops</title></html>",
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {{{\n\ndata: [DONE]\n\n",
    }) |broken| {
        var g: Rig = undefined;
        try start(&g, &.{ says("one"), broken, says("two") });
        defer g.deinit();
        try g.c.send("first");
        try testing.expect(try g.c.line("the second one"));
        try testing.expectEqual(@as(usize, 3), g.c.convo.msgs.items.len);
        try testing.expect(try g.c.line("and a third")); // without /retry: the model reads both
        try has(g.s.seen.items[2], "the second one");
        try has(g.s.seen.items[2], "and a third");
    }
    var g: Rig = undefined; // refused for what is in it: every message after it would be, too
    try start(&g, &.{ says("one"), refused, says("two") });
    defer g.deinit();
    try g.c.send("first");
    try testing.expect(try g.c.line("a bad one"));
    try testing.expect(try g.c.line("and a third"));
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[2], "a bad one") == null);
}

test "retry: a server that is too busy is asked again when it says so, and the wait is told" {
    const busy = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nRetry-After: 10\r\n\r\n{\"error\":{\"type\":\"overloaded\",\"message\":\"the model is busy; retry later\"}}";
    const pulse = @import("pulse.zig");
    pulse.second_ms = 3;
    defer pulse.second_ms = 1000;
    for ([_]bool{ true, false }) |helps| {
        var g: Rig = undefined;
        try start(&g, if (helps) &.{ busy, busy, says("here") } else &.{ busy, busy, busy, busy, busy, busy, says("too late") });
        defer g.deinit();
        g.r.patience_ms = 1000;
        try g.c.convo.add(.{ .role = .user, .content = "hi" });
        var s: Seen = .{};
        var sink = s.sink();
        sink.tool_start = Seen.told;
        if (g.r.reply(&g.c.convo, sink)) |r_| {
            var r = r_;
            defer r.deinit(testing.allocator);
            try testing.expect(helps);
            try testing.expectEqualStrings("here", r.text);
        } else |e| {
            try testing.expect(e == error.Server and !helps and g.s.seen.items.len == 6);
            try has(g.r.err_msg, "the model is busy");
        }
        try has(s.said[0..s.said_n], " is busy with other chats. Trying again in 10 s");
    }
}

test "retry: a server that hangs ends in a sentence, and Esc does not wait for it" {
    const pulse = @import("pulse.zig");
    pulse.ask_ms = 50;
    pulse.hang_ms = 400;
    defer pulse.ask_ms = 2000;
    defer pulse.hang_ms = 90_000;
    for ([_]bool{ false, true }) |esc| {
        var g: Rig = undefined;
        try start(&g, &.{"hang"}); // (it takes one connection at a time: how it is it does not say either)
        defer g.deinit();
        try g.c.convo.add(.{ .role = .user, .content = "hi" });
        var s: Seen = .{ .stop_at = if (esc) @import("../screen/term.zig").nowMs() + 120 else 0 };
        const t0 = @import("../screen/term.zig").nowMs();
        if (g.r.reply(&g.c.convo, s.sink())) |r_| {
            var r = r_;
            defer r.deinit(testing.allocator);
            try testing.expect(esc and r.stats.interrupted and @import("../screen/term.zig").nowMs() - t0 < 350);
        } else |e| {
            try testing.expect(!esc and e == error.Server);
            try has(g.r.err_msg, "Zinc's server hangs: nothing has come from it for");
        }
    }
}

test "retry: a server that does not even read the message can be broken off" {
    if (win) return error.SkipZigTest;
    const libc = @import("../../../operating_systems/pc.zig").c;
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(fd);
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(0, libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
    var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
    try testing.expectEqual(0, libc.getsockname(fd, @ptrCast(&sa), &len));
    try testing.expectEqual(0, libc.listen(fd, 4)); // (taken by the system, read by nobody)
    var c: @import("../convo.zig").Convo = .init(testing.allocator);
    defer c.deinit();
    const long = try c.arena.allocator().alloc(u8, 24 << 20);
    @memset(long, 'x');
    try c.add(.{ .role = .user, .content = long });
    var r: @import("remote.zig").Remote = .{ .gpa = testing.allocator, .port = std.mem.bigToNative(u16, sa.port) };
    const now = @import("../screen/term.zig").nowMs;
    var s: Seen = .{ .stop_at = now() + 600 };
    var got = try r.reply(&c, s.sink());
    defer got.deinit(testing.allocator);
    try testing.expect(got.stats.interrupted and now() - s.stop_at < 300);
}

test "retry: an empty answer is said, and asked again" {
    var g: Rig = undefined;
    try start(&g, &.{ says("one"), says(""), says("two") });
    defer g.deinit();
    g.c.info.model = "Big Model";
    try g.c.send("first");
    try testing.expect(try g.c.line("why?"));
    try has(g.out.written(), "Big Model sent an empty answer. /retry asks again.");
    try testing.expect(try g.c.line("/retry"));
    try has(g.s.seen.items[2], "why?");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.s.seen.items[2], "why?"));
    try testing.expectEqualStrings("two", g.c.convo.last().?.content);
}

test "retry: an answer that was cut says how long it got, not how long it might have been" {
    var g: Rig = undefined;
    const cut = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Half of\"},\"finish_reason\":\"length\"}],\"timings\":{\"prompt_n\":3,\"cache_n\":0,\"predicted_n\":57,\"prompt_ms\":1,\"predicted_ms\":9}}\n\ndata: [DONE]\n\n";
    try start(&g, &.{ cut, cut });
    defer g.deinit();
    try g.c.send("tell me all");
    try has(g.out.written(), "Cut off after 57 tokens. /retry goes on.");
    try testing.expect(try g.c.line("/max 57"));
    try g.c.send("more");
    try has(g.out.written(), "/max auto allows longer ones");
}

test "retry: counts that no server can mean do not end the program" {
    var g: Rig = undefined;
    const most = "9223372036854775807";
    const odd = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"fine\"},\"finish_reason\":\"stop\"}],\"timings\":{\"prompt_n\":" ++ most ++ ",\"cache_n\":" ++ most ++ ",\"predicted_n\":" ++ most ++ ",\"prompt_ms\":-1e300,\"predicted_ms\":1e300}}\n\ndata: [DONE]\n\n";
    try start(&g, &.{ odd, says("and on") });
    defer g.deinit();
    try g.c.send("one");
    try testing.expectEqualStrings("fine", g.c.convo.last().?.content);
}

test "retry: an answer that was cut goes on, and the old name does so too" {
    var g: Rig = undefined;
    const cut = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Half of\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n";
    try start(&g, &.{ cut, cut, says("it.") });
    defer g.deinit();
    try testing.expect(try g.c.line("/continue"));
    try has(g.out.written(), "Nothing was cut off.");
    try testing.expect(try g.c.line("tell me all"));
    try testing.expect(try g.c.line("/retry"));
    try has(g.s.seen.items[1], "go on from exactly where you stopped");
    try testing.expect(try g.c.line("/continue"));
    try has(g.s.seen.items[2], "go on from exactly where you stopped");
    try testing.expectEqualStrings("it.", g.c.convo.last().?.content);
}

test "a chat read with /load follows the rules of this folder" {
    var g: Rig = undefined;
    try start(&g, &.{ says("hello"), says("yes") });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "old.json", .data = "{\"messages\":[{\"role\":\"system\",\"content\":\"OTHER\"},{\"role\":\"user\",\"content\":\"before\"},{\"role\":\"assistant\",\"content\":\"was\"}]}" });
    try testing.expect(try g.c.line(try std.fmt.allocPrint(a, "/load {s}/old.json", .{g.k.project.root})));
    try testing.expect(try g.c.line("go on"));
    const b = g.s.seen.items[0];
    try has(b, "RULES");
    try has(b, "before");
    try testing.expect(std.mem.indexOf(u8, b, "OTHER") == null);
}

test "a command that is none says what was meant" {
    var g: Rig = undefined;
    try start(&g, &.{});
    defer g.deinit();
    for ([_][2][]const u8{ .{ "/hlep", "No /hlep. Did you mean /help?" }, .{ "/frobnicate", "No /frobnicate. / shows all commands." }, .{ "/jobs 9", "No job 9" }, .{ "/help all", "/repetition" } }) |x| {
        g.out.clearRetainingCapacity();
        g.k.jobs = null;
        try testing.expect(try g.c.line(x[0]));
        if (!std.mem.startsWith(u8, x[0], "/jobs")) try has(g.out.written(), x[1]);
    }
    g.c.coder = null; // no project
    g.out.clearRetainingCapacity();
    try testing.expect(try g.c.line("/review"));
    try has(g.out.written(), "/review needs a project.");
}

/// The user presses Esc so many ms after a message.
const Esc = struct {
    at: i64,

    fn in(ms: i64) Esc {
        return .{ .at = @import("../screen/term.zig").nowMs() + ms };
    }
    fn now(ctx: *anyopaque) bool {
        const e: *Esc = @ptrCast(@alignCast(ctx));
        return @import("../screen/term.zig").nowMs() >= e.at;
    }
};

test "retry: Esc while the chat is shortened is no fault, and leaves it as it was" {
    var g: Rig = undefined;
    try start(&g, &.{ says("hello"), "hang" });
    defer g.deinit();
    try g.c.send("one");
    var esc: Esc = .in(150);
    g.c.disp.poll = .{ .ctx = &esc, .f = Esc.now };
    try testing.expect(try g.c.line("/compact"));
    try has(g.out.written(), "Stopped. The chat stays as it was.");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "Could not") == null);
    try testing.expectEqual(@as(usize, 2), g.c.convo.msgs.items.len);
}

test "retry: Esc ends a hook that does not come to its end; the message is kept for /retry" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no hook runs there
    var g: Rig = undefined;
    try start(&g, &.{ says("hello"), says("again") });
    defer g.deinit();
    const root = g.k.project.root;
    const hook = @import("../extensions/hooks.zig").Hook;
    g.c.disp.docked = true;
    defer g.c.disp.docked = false;
    // before the message goes out
    g.c.hooks = .{ .root = root, .dir = g.undo_dir, .all = &[_]hook{.{ .event = .UserPromptSubmit, .command = "sleep 20" }} };
    var esc: Esc = .in(400);
    g.c.disp.poll = .{ .ctx = &esc, .f = Esc.now };
    try testing.expect(try g.c.line("one"));
    try testing.expect(@import("../screen/term.zig").nowMs() - esc.at < 1500 and g.s.seen.items.len == 0 and g.c.convo.msgs.items.len == 0);
    var b: [128]u8 = undefined;
    var t: [64]u8 = undefined;
    var q: [64]u8 = undefined;
    try testing.expectEqualStrings("Your hook runs: sleep 20", g.c.disp.now(&b, &t, &q, 80).what);
    g.c.disp.poll = null;
    g.c.hooks.all = &.{};
    try testing.expect(try g.c.line("/retry"));
    try has(g.s.seen.items[0], "\"one\"");
    // at the end of the answer, which stays
    g.c.hooks.all = &[_]hook{.{ .event = .Stop, .command = "sleep 20" }};
    esc = .in(400);
    g.c.disp.poll = .{ .ctx = &esc, .f = Esc.now };
    try testing.expect(try g.c.line("two"));
    try testing.expect(@import("../screen/term.zig").nowMs() - esc.at < 1500);
    try testing.expectEqualStrings("again", g.c.convo.last().?.content);
    try testing.expect(g.c.failed == .none);
}
