//! Ids, created and the signs of life of a reply.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const responses = @import("formats/responses.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const ctl = @import("../../engine/tokenizer/ctl.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const http = @import("http.zig");
const reply_json = @import("formats/reply_json.zig");
const reply_stream = @import("formats/reply_stream.zig");
const live_stream = @import("formats/live_stream.zig");
const request_settings = @import("request_settings.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const failure_zig = @import("status/failure.zig");
const keep_waiting = @import("keep_waiting.zig");
const http_stream_test = @import("http_stream_test.zig");
const model_id = http.model_id;
const ServerConfig = http.ServerConfig;
const nowMs = http.nowMs;
const KeepAlive = http.KeepAlive;
const keepAlive = http.keepAlive;
pub const formatOpenAiResponse = reply_json.formatOpenAiResponse;
pub const formatAnthropicResponse = reply_json.formatAnthropicResponse;
pub const resetEarlyHeaders = keep_waiting.resetEarlyHeaders;
pub const noteAdmitted = keep_waiting.noteAdmitted;
pub const earlyHeadersSent = keep_waiting.earlyHeadersSent;
pub const maybeEarlyHeaders = keep_waiting.maybeEarlyHeaders;
pub const maybeKeepAlive = keep_waiting.maybeKeepAlive;
pub const tickJson = keep_waiting.tickJson;
pub const formatOpenAiSse = reply_stream.formatOpenAiSse;
pub const formatAnthropicSse = reply_stream.formatAnthropicSse;
const sendHttp = http.sendHttp;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const Prompt = prompt_tokens_zig.Prompt;
const bufferedHook = http.bufferedHook;
pub const reportChatFailure = failure_zig.reportChatFailure;
const handleRequest = http.handleRequest;
pub const streamLiveResponses = live_stream.streamLiveResponses;
const owes = http.owes;
const expectSocketResponse = http_stream_test.expectSocketResponse;
const socketResponse = http_stream_test.socketResponse;

test "streamed requests with a forced tool are constrained too" {
    const alloc = std.testing.allocator;
    var tok = try @import("../../engine/text_generation/answer_format/grammar_fixture.zig").tokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const cfg: ServerConfig = .{ .loaded_model = &session, .tokenizer = &tok, .max_tokens = 150 };
    const body = ",\"stream\":true,\"chat_template_kwargs\":{\"enable_thinking\":false},\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]," ++
        "\"tools\":[{\"name\":\"read_file\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"path\":{\"enum\":[\"a\"]}},\"required\":[\"path\"]}}]}";
    try expectSocketResponse(alloc, cfg, "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{\"tool_choice\":{\"type\":\"tool\",\"name\":\"read_file\"}" ++ body, "200 OK", "\"name\":\"read_file\",\"input\":{}}");
    try expectSocketResponse(alloc, cfg, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"tool_choice\":\"required\"" ++ body, "200 OK", "\"arguments\":\"{\\\"path\\\": \\\"a\\\"}\"");
}

test "every reply gets its own id; one stream shares it" {
    const alloc = std.testing.allocator;
    const raw = ctl.marked("hello<|im_end|>");
    const a = try formatOpenAiSse(alloc, raw);
    defer alloc.free(a);
    const b = try formatOpenAiSse(alloc, raw);
    defer alloc.free(b);
    const ida = try idOf(alloc, a);
    defer alloc.free(ida);
    const idb = try idOf(alloc, b);
    defer alloc.free(idb);
    try std.testing.expect(!std.mem.eql(u8, ida, idb));
    try std.testing.expectEqual(@as(usize, std.mem.count(u8, a, ida)), countOpenAiIds(a, ida));
    const ant1 = try formatAnthropicSse(alloc, raw);
    defer alloc.free(ant1);
    const ant2 = try formatAnthropicSse(alloc, raw);
    defer alloc.free(ant2);
    const ma = try idOf(alloc, ant1);
    defer alloc.free(ma);
    const mb = try idOf(alloc, ant2);
    defer alloc.free(mb);
    try std.testing.expect(!std.mem.eql(u8, ma, mb));
    const o1 = try formatOpenAiResponse(alloc, raw);
    defer alloc.free(o1);
    const o2 = try formatOpenAiResponse(alloc, raw);
    defer alloc.free(o2);
    const oa = try idOf(alloc, o1);
    defer alloc.free(oa);
    const ob = try idOf(alloc, o2);
    defer alloc.free(ob);
    try std.testing.expect(!std.mem.eql(u8, oa, ob));
    const an1 = try formatAnthropicResponse(alloc, raw);
    defer alloc.free(an1);
    const an2 = try formatAnthropicResponse(alloc, raw);
    defer alloc.free(an2);
    const aa = try idOf(alloc, an1);
    defer alloc.free(aa);
    const ab = try idOf(alloc, an2);
    defer alloc.free(ab);
    try std.testing.expect(!std.mem.eql(u8, aa, ab));
}

fn idOf(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, s, "\"id\":\"") orelse return error.NoId;
    const start = at + "\"id\":\"".len;
    const end = std.mem.indexOfScalarPos(u8, s, start, '"') orelse return error.NoId;
    return a.dupe(u8, s[start..end]);
}

fn countOpenAiIds(s: []const u8, id: []const u8) usize {
    _ = id;
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "\"id\":\"chatcmpl-zinc-")) |at| {
        n += 1;
        i = at + 1;
    }
    return n;
}

test "model list carries created" {
    const alloc = std.testing.allocator;
    http.started_s.store(1700000000, .monotonic);
    defer http.started_s.store(0, .monotonic);
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const r = try handleRequest(alloc, .{ .loaded_model = &session }, "GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(r.body);
    const v = try std.json.parseFromSlice(std.json.Value, alloc, r.body, .{});
    defer v.deinit();
    const item = v.value.object.get("data").?.array.items[0];
    try std.testing.expectEqual(@as(i64, 1700000000), item.object.get("created").?.integer);
    const one = try handleRequest(alloc, .{ .loaded_model = &session }, "GET /v1/models/" ++ model_id ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(one.body);
    const v2 = try std.json.parseFromSlice(std.json.Value, alloc, one.body, .{});
    defer v2.deinit();
    try std.testing.expectEqual(@as(i64, 1700000000), v2.value.object.get("created").?.integer);
}

test "keepalive: early headers + whitespace keep-alive, then valid JSON; fast sendHttp unchanged" {
    const alloc = std.testing.allocator;
    keep_waiting.test_early200 = true; // ZINC_EARLY_200=1
    defer keep_waiting.test_early200 = null;
    defer resetEarlyHeaders();
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    defer _ = libc.close(fds[0]);
    // arm early headers (200 JSON, no Content-Length), then a due keep-alive
    try maybeEarlyHeaders(fds[0], 0);
    try maybeKeepAlive(fds[0]);
    try std.testing.expect(earlyHeadersSent());
    sendHttp(fds[0], "200 OK", "application/json", "{\"x\":1}");
    var buf: [1024]u8 = undefined;
    const n: usize = @intCast(libc.read(fds[1], &buf, buf.len));
    const wire = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"));
    const body = wire[(std.mem.indexOf(u8, wire, "\r\n\r\n") orelse return error.MissingHeaders) + 4 ..];
    try std.testing.expect(std.mem.startsWith(u8, body, " "));
    var v = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, body, " \r\n\t"), .{});
    defer v.deinit();
    try std.testing.expectEqual(@as(i64, 1), v.value.object.get("x").?.integer);
    // after headers, sendHttp writes the body only (no second status line)
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "HTTP/1.1"));
    // fast path: fresh state, sendHttp is byte-identical to before (status+CL+body)
    resetEarlyHeaders();
    sendHttp(fds[0], "200 OK", "application/json", "{\"y\":2}");
    const n2: usize = @intCast(libc.read(fds[1], &buf, buf.len));
    try std.testing.expectEqualSlices(u8, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"y\":2}", buf[0..n2]);
}

test "keepalive: after early headers an error is a 200 error JSON body, no second status line" {
    const alloc = std.testing.allocator;
    keep_waiting.test_early200 = true;
    defer keep_waiting.test_early200 = null;
    defer resetEarlyHeaders();
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    defer _ = libc.close(fds[0]);
    try maybeEarlyHeaders(fds[0], 0);
    try std.testing.expect(earlyHeadersSent());
    reportChatFailure(fds[0], .openai, error.InvalidRequest, false, null);
    resetEarlyHeaders();
    var buf: [1024]u8 = undefined;
    const n: usize = @intCast(libc.read(fds[1], &buf, buf.len));
    const wire = buf[0..n];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "HTTP/1.1"));
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 OK"));
    const body = wire[(std.mem.indexOf(u8, wire, "\r\n\r\n") orelse return error.MissingHeaders) + 4 ..];
    var v = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, body, " \r\n\t"), .{});
    defer v.deinit();
    try std.testing.expect(std.mem.indexOf(u8, body, "invalid_request_error") != null);
}

test "keepalive: ZINC_EARLY_200 off (unset or 0): no early headers, no whitespace, byte-identical to main" {
    keep_waiting.test_early200 = false; // unset and 0 both read as off (early200On)
    defer keep_waiting.test_early200 = null;
    defer resetEarlyHeaders();
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    defer _ = libc.close(fds[0]);
    // ticks due and early headers asked for: nothing goes out, sendHttp stays main's bytes
    try maybeEarlyHeaders(fds[0], 0);
    try tickJson(fds[0]);
    try std.testing.expect(!earlyHeadersSent());
    sendHttp(fds[0], "200 OK", "application/json", "{\"x\":1}");
    var buf: [1024]u8 = undefined;
    const n: usize = @intCast(libc.read(fds[1], &buf, buf.len));
    try std.testing.expectEqualSlices(u8, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"x\":1}", buf[0..n]);
}

test "keepalive review: a prefill chunk before admission still notices a client that left" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: the socketpair is loopback TCP, where a close is a FIN, as a half-close is
    // lane's ping hook ran before admission: the buffered hook must still check
    // the connection (main's behaviour) even though it sends no bytes pre-admission.
    defer resetEarlyHeaders();
    http.eof_means_gone = true; // as connection() sets it; macOS' poll says nothing of a hangup when asked for nothing
    defer http.eof_means_gone = false;
    noteAdmitted(false);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    _ = libc.close(fds[1]); // peer gone: the next chunk check must fail
    try std.testing.expectError(error.ClientDisconnected, bufferedHook(@ptrCast(&fds[0])));
}

test "keepalive review: a tool-loop step tick still notices a client that left" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: the socketpair is loopback TCP, where a close is a FIN, as a half-close is
    // Out.tick runs pre-admission on the ping path: checkConnection must not be
    // skipped just because tickJson sends nothing yet.
    defer resetEarlyHeaders();
    http.eof_means_gone = true; // as connection() sets it; macOS' poll says nothing of a hangup when asked for nothing
    defer http.eof_means_gone = false;
    noteAdmitted(false);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    _ = libc.close(fds[1]); // peer gone
    const Ctx = struct {
        fd: libc.fd_t,
        stream: bool = false,
        fn tick(ctx: *anyopaque) anyerror!void {
            try tickJson(@as(*const @This(), @ptrCast(@alignCast(ctx))).fd);
        }
    };
    var c: Ctx = .{ .fd = fds[0] };
    try std.testing.expectError(error.ClientDisconnected, Ctx.tick(@ptrCast(&c)));
}

test "keepalive: not admitted yet: no early 200, so a memory refusal keeps 503/529 + Retry-After" {
    // flag on, interval due, but lane.run has not seen admission (queued for memory)
    keep_waiting.test_early200 = true;
    defer keep_waiting.test_early200 = null;
    defer resetEarlyHeaders();
    noteAdmitted(false);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    defer _ = libc.close(fds[0]);
    try tickJson(fds[0]); // the queued request's ping hook: only checks the connection
    try std.testing.expect(!earlyHeadersSent());
    reportChatFailure(fds[0], .anthropic, error.MemoryBusy, false, null);
    var buf: [1024]u8 = undefined;
    const got = buf[0..@intCast(libc.read(fds[1], &buf, buf.len))];
    try std.testing.expectStringStartsWith(got, "HTTP/1.1 529");
    try std.testing.expect(std.mem.indexOf(u8, got, "Retry-After: 10\r\n") != null);
}

test {
    _ = @import("agent/agent.zig");
    _ = @import("agent/capture.zig");
    _ = @import("agent/harness_test.zig");
    _ = @import("agent/agent_input.zig");
    _ = @import("agent/agent_api.zig");
    _ = @import("agent/tools_http.zig");
    _ = @import("agent/agent_http_test.zig");
    _ = @import("../../engine/text_generation/many_chats/halt_test.zig");
    _ = @import("../chat_history/forget_test.zig");
    _ = @import("grammar_http_test.zig");
    _ = @import("../access/api_guard_test.zig");
    _ = @import("../../engine/text_generation/many_chats/guard_skip_test.zig");
    _ = @import("vision_http_test.zig");
    _ = @import("../access/http_proxy_test.zig");
    _ = @import("../../engine/text_generation/many_chats/model_queue_test.zig");
}

/// accept with CLOEXEC set (accept4 is Linux-only; elsewhere accept + fcntl).
pub fn acceptCloexec(fd: libc.fd_t) libc.fd_t {
    if (@import("builtin").os.tag == .linux) return libc.accept4(fd, null, null, libc.SOCK.CLOEXEC);
    const c = libc.accept(fd, null, null);
    if (c >= 0) _ = libc.fcntl(c, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
    return c;
}

test "live emitters: tool_choice none drops the call, single_call ends at the second" {
    const alloc = std.testing.allocator;
    var tok = try @import("../../engine/text_generation/answer_format/grammar_fixture.zig").tokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const Run = struct {
        fn responses(fd: libc.fd_t, a: std.mem.Allocator, lm: *engine.Session, t: *const bpe.Tokenizer, p: Prompt, gp: ReqGenParams) !void {
            return streamLiveResponses(fd, a, lm, t, p, gp, &.{});
        }
    };
    const head = "{\"chat_template_kwargs\":{\"enable_thinking\":false},\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],";
    const tools = "\"tools\":[{\"name\":\"read_file\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"path\":{\"enum\":[\"a\"]}},\"required\":[\"path\"]}}]}";
    const forced = "\"stream\":true,\"tool_choice\":\"required\",\"max_tokens\":400," ++ tools;
    const none_req = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ "\"tool_choice\":\"none\",\"stream\":true,\"max_tokens\":400," ++ tools;
    const single_req = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ "\"parallel_tool_calls\":false,\"stream\":true,\"max_tokens\":400," ++ tools;
    const ant_single = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ "\"tool_choice\":{\"type\":\"auto\",\"disable_parallel_tool_use\":true},\"stream\":true,\"max_tokens\":400," ++ tools;
    const resp_tools = "\"tools\":[{\"type\":\"function\",\"name\":\"read_file\",\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"enum\":[\"a\"]}},\"required\":[\"path\"]}}]";
    const resp_single = "POST /v1/responses HTTP/1.1\r\nHost: localhost\r\n\r\n{\"input\":\"hi\",\"parallel_tool_calls\":false,\"stream\":true,\"max_output_tokens\":400," ++ resp_tools ++ "}";
    const Cfg = ServerConfig;
    const cfg: Cfg = .{ .loaded_model = &session, .tokenizer = &tok, .max_tokens = 400 };
    _ = Run.responses;
    { // the forced reply really carries a call on this path (control)
        const body = try socketResponse(alloc, cfg, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ forced);
        defer alloc.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\":") != null);
    }
    { // none: no call anywhere; grammar is off for none, so the reply is plain text
        const body = try socketResponse(alloc, cfg, none_req);
        defer alloc.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\":") == null);
        // plain text to the token cap or EOS: never a tool finish
        try std.testing.expect(std.mem.indexOf(u8, body, "\"finish_reason\":\"tool_calls\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"finish_reason\":\"stop\"") != null or std.mem.indexOf(u8, body, "\"finish_reason\":\"length\"") != null);
    }
    { // each live emitter with single_call: at most one call (the grammar-forced reply
        // carries one; an unconstrained parallel call is capped/stopped at the second)
        const openai_forced_single = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ "\"stream\":true,\"tool_choice\":\"required\",\"parallel_tool_calls\":false,\"max_tokens\":400," ++ tools;
        const body = try socketResponse(alloc, cfg, openai_forced_single);
        defer alloc.free(body);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"tool_calls\":["));
        try std.testing.expect(std.mem.indexOf(u8, body, "\"finish_reason\":\"tool_calls\"") != null);
        const plain = try socketResponse(alloc, cfg, single_req); // only a guarantee: <= 1 call
        defer alloc.free(plain);
        try std.testing.expect(std.mem.count(u8, plain, "\"tool_calls\":[") <= 1);
        const ant_forced = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ head ++ "\"stream\":true,\"tool_choice\":{\"type\":\"any\",\"disable_parallel_tool_use\":true},\"max_tokens\":400," ++ tools;
        const ant = try socketResponse(alloc, cfg, ant_forced);
        defer alloc.free(ant);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, ant, "\"tool_use\"")); // the call + stop_reason
        try std.testing.expect(std.mem.indexOf(u8, ant, "\"stop_reason\":\"tool_use\"") != null);
        const ant_auto = try socketResponse(alloc, cfg, ant_single);
        defer alloc.free(ant_auto);
        try std.testing.expect(std.mem.count(u8, ant_auto, "\"tool_use\"") <= 2);
        const resp_forced = "POST /v1/responses HTTP/1.1\r\nHost: localhost\r\n\r\n{\"input\":\"hi\",\"tool_choice\":\"required\",\"parallel_tool_calls\":false,\"stream\":true,\"max_output_tokens\":400," ++ resp_tools ++ "}";
        const resp = try socketResponse(alloc, cfg, resp_forced);
        defer alloc.free(resp);
        // one event per done line (the SSE frame repeats the type name)
        try std.testing.expect(std.mem.count(u8, resp, "\"type\":\"response.function_call_arguments.done\"") <= 1);
        try std.testing.expect(std.mem.indexOf(u8, resp, "function_call") != null or std.mem.indexOf(u8, resp, "\"status\":\"completed\"") != null);
        const resp_auto = try socketResponse(alloc, cfg, resp_single);
        defer alloc.free(resp_auto);
        try std.testing.expect(std.mem.count(u8, resp_auto, "\"type\":\"response.function_call_arguments.done\"") <= 1);
    }
    { // whichever API it is, streamed or not: whoever got a call comes back with its result, so the server is needed
        defer owes(false);
        const resp_all = "{\"input\":\"hi\",\"reasoning\":{\"effort\":\"none\"},\"tool_choice\":\"required\",\"max_output_tokens\":400," ++ resp_tools;
        const ant_all = head ++ "\"tool_choice\":{\"type\":\"any\"},\"max_tokens\":400," ++ tools[0 .. tools.len - 1];
        const oai_all = head ++ "\"tool_choice\":\"required\",\"max_tokens\":400," ++ tools[0 .. tools.len - 1];
        inline for (.{ .{ "/v1/chat/completions", oai_all }, .{ "/v1/messages", ant_all }, .{ "/v1/responses", resp_all } }) |x| inline for (.{ ",\"stream\":true}", "}" }) |end| {
            owes(false);
            const got = try socketResponse(alloc, cfg, "POST " ++ x[0] ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ x[1] ++ end);
            defer alloc.free(got);
            errdefer std.debug.print("{s} {s}: {s}\n", .{ x[0], end, got });
            try std.testing.expect(std.mem.indexOf(u8, got, "read_file") != null);
            try std.testing.expect(nowMs() < http.owed_ms.load(.monotonic));
        };
    }
}

// (e-pause-3, F5) A paused Responses stream: before output it may say in_progress;
// after output started that would carry an empty output list, so it gets a comment.
test "keep-alive: Responses is in_progress before output, a comment after (F5)" {
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    defer _ = libc.close(fds[1]);
    const testing = std.testing;
    var started = std.atomic.Value(bool).init(false);
    var seq: usize = 0;
    const ka: KeepAlive = .{ .fd = fds[0], .api = .responses, .resp_id = 0x1234, .seq = &seq, .out_started = &started };
    // Read one frame, bounded by poll: never block forever on a length guess.
    const drain = struct {
        fn read(fd: libc.fd_t) ![]u8 {
            const buf = try testing.allocator.alloc(u8, 512);
            var got: usize = 0;
            while (!std.mem.endsWith(u8, buf[0..got], "\n\n")) {
                var pfd = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
                if (libc.poll(&pfd, 1, 2000) <= 0) return error.Timeout;
                const r = libc.read(fd, buf.ptr + got, buf.len - got);
                if (r <= 0) return error.Closed;
                got += @intCast(r);
            }
            return buf[0..got];
        }
    }.read;
    try keepAlive(@ptrCast(@constCast(&ka)));
    const a = try drain(fds[1]);
    defer testing.allocator.free(a.ptr[0..512]);
    try testing.expect(std.mem.indexOf(u8, a, "response.in_progress") != null);
    try testing.expect(std.mem.endsWith(u8, a, "\"output\":[]}}\n\n"));
    started.store(true, .release);
    try keepAlive(@ptrCast(@constCast(&ka)));
    const b = try drain(fds[1]);
    defer testing.allocator.free(b.ptr[0..512]);
    try testing.expectEqualStrings(": keep-alive\n\n", b);
}
