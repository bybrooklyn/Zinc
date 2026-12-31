//! Tests of remote.zig.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const sampler = @import("../../../engine/text_generation/choosing_words/sampler.zig");
const turn = @import("../turn.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");
const remote = @import("remote.zig");
const Convo = remote.Convo;
const Remote = remote.Remote;
const Stream = remote.Stream;
const errorText = remote.errorText;
const str = remote.str;
const int = remote.int;
const num = remote.num;

test "the request carries the settings and the conversation" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = 1, .seed = 7, .max_tokens = 99 };
    r.params.top_k = 5;
    r.params.given |= sampler.SampleParams.given_top_k;
    r.params.presence_penalty = 1.5;
    r.params.given |= sampler.SampleParams.given_presence;
    const b = try r.body(a, &c);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, b, .{});
    try std.testing.expect(v.object.get("stream").?.bool);
    // a stable zinc_conversation rides every turn (warm shells + approvals persist)
    try std.testing.expect(v.object.get("zinc_conversation").?.string.len > 0);
    const conv1 = v.object.get("zinc_conversation").?.string;
    // the answer's 99 and the auto thinking budget: high, for a short message too
    try std.testing.expectEqual(@as(i64, 99 + think_level.high), v.object.get("max_tokens").?.integer);
    try std.testing.expect(v.object.get("thinking_budget") == null);
    c.think = .{ .tokens = 300 };
    const b2 = try r.body(a, &c);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, a, b2, .{});
    try std.testing.expectEqual(@as(i64, 399), v2.object.get("max_tokens").?.integer);
    try std.testing.expectEqualStrings(conv1, v2.object.get("zinc_conversation").?.string); // stable across turns
    try std.testing.expectEqual(@as(i64, 300), v2.object.get("thinking_budget").?.integer);
    try std.testing.expectEqual(@as(i64, 7), v.object.get("seed").?.integer);
    try std.testing.expectEqual(@as(i64, 5), v.object.get("top_k").?.integer);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), v.object.get("presence_penalty").?.float, 1e-9);
    try std.testing.expect(v.object.get("temperature") == null and v.object.get("top_p") == null); // only user-set fields go out
    try std.testing.expectEqualStrings("Bad", errorText(a, "{\"error\":{\"message\":\"Bad\"}}").?);
    // the conversation in it is Convo.write's, to the byte: the server knows it from the last turn
    for ([_]@TypeOf(c.think){ .auto, .off, .{ .tokens = 300 } }) |t| {
        c.think = t;
        try std.testing.expect(std.mem.endsWith(u8, try r.body(a, &c), (try c.toJson(a))[3..]));
    }
    // what is kept of it has the stored chat's mark, whatever the workspace is called
    try std.testing.expect(v.object.get("zinc_chat") == null);
    r.keptAs("c-1a2b");
    try std.testing.expectEqualStrings("c-1a2b", (try std.json.parseFromSliceLeaky(std.json.Value, a, try r.body(a, &c), .{})).object.get("zinc_chat").?.string);
    r.keptAs(null);
    // a subagent's conversation ends with its answer
    try std.testing.expect(v.object.get("zinc_once") == null);
    r.once = true;
    try std.testing.expect((try std.json.parseFromSliceLeaky(std.json.Value, a, try r.body(a, &c), .{})).object.get("zinc_once").?.bool);
    r.once = false;
    // the opt-in is on by default and off once the context proved too small for it
    try std.testing.expect(v.object.get("zinc_tools").?.bool);
    r.tools = false;
    const b3 = try r.body(a, &c);
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, b3, .{});
    try std.testing.expect(v3.object.get("zinc_tools") == null and v3.object.get("stream").?.bool);
    // repo instructions in the system text: the server must start the turn tainted
    try std.testing.expect(v3.object.get("zinc_project_instructions") == null);
    r.project_instructions = true;
    const b4 = try r.body(a, &c);
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, b4, .{});
    try std.testing.expect(v4.object.get("zinc_project_instructions").?.bool);
}

test "a stream that drops before [DONE] is an error" {
    const gpa = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    const sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n";
    try std.testing.expectEqual(@as(isize, sse.len), libc.write(fds[1], sse, sse.len));
    _ = libc.close(fds[1]);
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expectError(error.Server, s.run(fds[0]));
    try std.testing.expect(std.mem.indexOf(u8, r.err_msg, "cut off") != null);
}

test "B7: body() sends the resumed conversation id, not a nonce" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = "c-resumed-1" };
    const b = try r.body(a, &c);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, b, .{});
    try std.testing.expectEqualStrings("c-resumed-1", v.object.get("zinc_conversation").?.string);
    // the id is copied: the Chat frees its conv_id on /clear or /history N, and the
    // next turn must not send freed bytes (simulated: the source is overwritten)
    var src = "c-resumed-2".*;
    var r3: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &src };
    _ = try r3.body(a, &c);
    @memset(&src, 0xaa);
    const b3 = try r3.body(a, &c);
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, b3, .{});
    try std.testing.expectEqualStrings("c-resumed-2", v3.object.get("zinc_conversation").?.string);
    // with conv_id cleared (g5-headless-optional-clear.patch does it in Chat.newConversation),
    // the next turn names the newly resumed conversation
    r3.conv_id = "";
    r3.resumed_conv_id = "c-other";
    const b4 = try r3.body(a, &c);
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, b4, .{});
    try std.testing.expectEqualStrings("c-other", v4.object.get("zinc_conversation").?.string);
    // without a resumed id a per-process nonce is still minted and stable
    var r2: Remote = .{ .gpa = gpa, .port = 1 };
    const b2 = try r2.body(a, &c);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, a, b2, .{});
    try std.testing.expect(std.mem.startsWith(u8, v2.object.get("zinc_conversation").?.string, "chatremote-"));
}

test "json helpers, timings clamps, default answer budget, conv-id fallback" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // errorText: both shapes, and everything else is no message
    try std.testing.expectEqualStrings("oops", errorText(a, "{\"error\":\"oops\"}").?);
    try std.testing.expect(errorText(a, "{\"error\":42}") == null);
    try std.testing.expect(errorText(a, "{\"error\":{\"code\":1}}") == null);
    try std.testing.expect(errorText(a, "{}") == null);
    try std.testing.expect(errorText(a, "[1]") == null);
    try std.testing.expect(errorText(a, "{") == null);
    // str/int/num accept only their own JSON type (int also rejects negatives)
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"s\":\"x\",\"i\":5,\"f\":2.5,\"neg\":-1,\"b\":true}", .{});
    try std.testing.expectEqualStrings("x", str(v.object.get("s")).?);
    try std.testing.expect(str(v.object.get("i")) == null and str(null) == null);
    try std.testing.expectEqual(@as(u64, 5), int(v.object.get("i")).?);
    try std.testing.expect(int(v.object.get("neg")) == null and int(v.object.get("f")) == null and int(null) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 5), num(v.object.get("i")).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), num(v.object.get("f")).?, 1e-6);
    try std.testing.expect(num(v.object.get("b")) == null and num(v.object.get("s")) == null and num(null) == null);
    // timings: a negative count reads as 0, a negative time clamps to 0
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = a, .ev = .init(std.testing.allocator) };
    defer s.ev.deinit();
    const tv = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prompt_n\":-5,\"cache_n\":30,\"predicted_n\":7,\"prompt_ms\":-2.5,\"predicted_ms\":1.5}", .{});
    s.timings(tv.object);
    try std.testing.expectEqual(@as(usize, 30), s.stats.prompt);
    try std.testing.expectEqual(@as(usize, 30), s.stats.reused);
    try std.testing.expectEqual(@as(usize, 7), s.stats.tokens);
    try std.testing.expectEqual(@as(u64, 0), s.stats.prefill_ns);
    try std.testing.expectEqual(@as(u64, 1_500_000), s.stats.decode_ns);
    try std.testing.expectEqual(@as(usize, 37), s.stats.context);
    // the default answer budget is 128 Ki tokens when /max is unset
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    c.think = .off;
    var r2: Remote = .{ .gpa = gpa, .port = 1 };
    const bv = try std.json.parseFromSliceLeaky(std.json.Value, a, try r2.body(a, &c), .{});
    try std.testing.expectEqual(@as(i64, 131072), bv.object.get("max_tokens").?.integer);
    // a resumed id that does not fit the copy buffer falls back to a nonce;
    // one that exactly fits, and an empty one, follow the same rule
    var long_buf: [81]u8 = @splat('x');
    var fit_buf: [80]u8 = @splat('y');
    var r3: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &long_buf };
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r3.body(a, &c), .{});
    try std.testing.expect(std.mem.startsWith(u8, v3.object.get("zinc_conversation").?.string, "chatremote-"));
    try std.testing.expectEqual(@as(usize, 27), v3.object.get("zinc_conversation").?.string.len);
    var r4: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &fit_buf };
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r4.body(a, &c), .{});
    try std.testing.expectEqualStrings(&fit_buf, v4.object.get("zinc_conversation").?.string);
    var r5: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = "" };
    const v5 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r5.body(a, &c), .{});
    try std.testing.expect(std.mem.startsWith(u8, v5.object.get("zinc_conversation").?.string, "chatremote-"));
}

test "a complete stream delivers deltas, timings and the length flag" {
    const gpa = std.testing.allocator;
    const Acc = struct {
        text: std.ArrayList(u8) = .empty,
        think: std.ArrayList(u8) = .empty,
        fn putText(ctx: *anyopaque, t: []const u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.text.appendSlice(std.testing.allocator, t);
        }
        fn putThink(ctx: *anyopaque, t: []const u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.think.appendSlice(std.testing.allocator, t);
        }
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    var acc: Acc = .{};
    defer acc.text.deinit(gpa);
    defer acc.think.deinit(gpa);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    const sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n" ++
        "data: {\"timings\":{\"prompt_n\":10,\"cache_n\":30,\"predicted_n\":7,\"prompt_ms\":2.5,\"predicted_ms\":1000},\"choices\":[{\"delta\":{\"reasoning_content\":\"th\",\"content\":\"hi\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"!\"},\"finish_reason\":\"length\"}]}\n\n" ++
        "data: [DONE]\n\n";
    try std.testing.expectEqual(@as(isize, sse.len), libc.write(fds[1], sse, sse.len));
    _ = libc.close(fds[1]);
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &acc, .thinking = Acc.putThink, .text = Acc.putText, .stop = Acc.no }, .a = arena.allocator(), .ev = .init(std.testing.allocator) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    defer s.think.deinit(gpa);
    try s.run(fds[0]);
    try std.testing.expectEqualStrings("hi!", s.out.items);
    try std.testing.expectEqualStrings("th", s.think.items);
    try std.testing.expectEqualStrings("hi!", acc.text.items);
    try std.testing.expectEqualStrings("th", acc.think.items);
    try std.testing.expect(s.stats.truncated);
    try std.testing.expectEqual(@as(usize, 40), s.stats.prompt);
    try std.testing.expectEqual(@as(usize, 7), s.stats.tokens);
    try std.testing.expectEqual(@as(usize, 47), s.stats.context);
    try std.testing.expectEqual(@as(u64, 2_500_000), s.stats.prefill_ns);
}

test "stream refusals surface the server message (error event and HTTP status)" {
    const gpa = std.testing.allocator;
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    const cases = [_]struct { payload: []const u8, msg: []const u8 }{
        .{ .payload = "HTTP/1.1 200 OK\r\n\r\ndata: {\"error\":{\"message\":\"boom\"}}\n\n", .msg = "boom" },
        .{ .payload = "HTTP/1.1 500 Nope\r\n\r\n{\"error\":{\"message\":\"kaput\"}}", .msg = "kaput" },
        .{ .payload = "HTTP/1.1 403 Nope\r\n\r\nnot json", .msg = "does not let this chat in. Its key goes into" },
        .{ .payload = "HTTP/1.1 500 Nope\r\n\r\nnot json", .msg = "refused this and does not say why (500). /retry" },
        .{ .payload = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<!DOCTYPE html><title>Router</title>", .msg = "is not Zinc's server: it sent a web page (\"Router\")." },
    };
    for (cases) |cs| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        try std.testing.expectEqual(@as(isize, @intCast(cs.payload.len)), libc.write(fds[1], cs.payload.ptr, cs.payload.len));
        _ = libc.close(fds[1]);
        var r: Remote = .{ .gpa = gpa, .port = 1 };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(std.testing.allocator) };
        defer s.ev.deinit();
        try std.testing.expectError(error.Server, s.run(fds[0]));
        try std.testing.expect(std.mem.indexOf(u8, r.err_msg, cs.msg) != null);
        s.out.deinit(gpa);
        s.think.deinit(gpa);
        _ = libc.close(fds[0]);
    }
}

test "remote conversation ids are distinct and never the fallback" {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const x = Remote.convIdFmt(&b1, 0xffff_ffff_ffff_ffff);
    const y = Remote.convIdFmt(&b2, 1);
    try std.testing.expectEqual(@as(usize, 27), x.len);
    try std.testing.expect(!std.mem.eql(u8, x, y));
    try std.testing.expect(!std.mem.eql(u8, x, "chatremote-0") and !std.mem.eql(u8, y, "chatremote-0"));
}

test "a context-limit refusal drops the tools for that turn only" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4));
    const Srv = struct {
        seen: [3]bool = .{ false, false, false },
        fn run(s: *@This(), fd: libc.fd_t) void {
            const err = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"param\":\"messages\",\"message\":\"in other words\"}}";
            const ok = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n";
            for (0..3) |i| {
                const c = libc.accept(fd, null, null);
                if (c < 0) return;
                var buf: [16384]u8 = undefined;
                var got: usize = 0;
                while (true) {
                    var pfd = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
                    if (libc.poll(&pfd, 1, 200) <= 0) break;
                    const n = libc.read(c, buf[got..].ptr, buf.len - got);
                    if (n <= 0) break;
                    got += @intCast(n);
                }
                s.seen[i] = std.mem.indexOf(u8, buf[0..got], "zinc_tools") != null;
                const resp = if (i == 0) err else ok;
                _ = libc.write(c, resp.ptr, resp.len);
                _ = libc.close(c);
            }
        }
    };
    var srv: Srv = .{};
    const th = try std.Thread.spawn(.{}, Srv.run, .{ &srv, lfd });
    defer th.join();
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = std.mem.bigToNative(u16, addr.port), .ctx_warned = true };
    const sink: turn.Sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no };
    const r1 = try r.reply(&c, sink);
    gpa.free(r1.text);
    gpa.free(r1.reasoning);
    try std.testing.expect(r.tools); // back on for the next turn
    const r2 = try r.reply(&c, sink);
    gpa.free(r2.text);
    gpa.free(r2.reasoning);
    try std.testing.expect(srv.seen[0] and !srv.seen[1] and srv.seen[2]);
}

test "a stream that closes before any response says closed, not refused" {
    const gpa = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    _ = libc.close(fds[1]);
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expectError(error.Server, s.run(fds[0]));
    try std.testing.expect(std.mem.indexOf(u8, r.err_msg, "went away") != null);
}

test "a reply that mentions event: zinc is still text" {
    const gpa = std.testing.allocator;
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expect(!try s.event("data: {\"choices\":[{\"delta\":{\"content\":\"say event: zinc\"}}]}"));
    try std.testing.expectEqualStrings("say event: zinc", s.out.items);
    try std.testing.expect(Stream.isZincEvent("event: zinc\ndata: {}"));
    try std.testing.expect(!Stream.isZincEvent("data: event: zinc"));
}

test "remote: reading ahead never holds the chat, though nobody at the other end takes a byte" {
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4)); // it answers the door, and that is all
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = std.mem.bigToNative(u16, addr.port) };
    var c = Convo.init(std.testing.allocator);
    defer c.deinit();
    const long = try std.testing.allocator.alloc(u8, 16 << 20); // more than the sockets between them hold
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    try c.add(.{ .role = .user, .content = long });
    const now = @import("../screen/term.zig").nowMs;
    const t0 = now();
    try r.early(&c);
    try std.testing.expect(r.ahead != null);
    try r.early(&c); // one at a time
    r.settle(0, null);
    try std.testing.expect(r.ahead == null and now() - t0 < 5000);
    try std.testing.expectEqual(@as(usize, 1), c.msgs.items.len);
}

test "remote: reading ahead ends at once while it waits for a reply that does not come" {
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4));
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = std.mem.bigToNative(u16, addr.port) };
    var c = Convo.init(std.testing.allocator);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    try r.early(&c); // the request is small: it goes out whole, and the thread waits in recv
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    const t0 = @import("../screen/term.zig").nowMs();
    r.settle(0, null);
    try std.testing.expect(r.ahead == null and @import("../screen/term.zig").nowMs() - t0 < 5000);
}
