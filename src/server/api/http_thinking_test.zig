//! Thinking kept apart from the answer, in whole replies and in streams.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const bpe = @import("../../engine/tokenizer/bpe.zig");
const ctl = @import("../../engine/tokenizer/ctl.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
const chat_usage = @import("formats/usage.zig").Chat;
const http = @import("http.zig");
const reply_json = @import("formats/reply_json.zig");
const reply_stream = @import("formats/reply_stream.zig");
const live_stream = @import("formats/live_stream.zig");
const request_settings = @import("request_settings.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const http_sampling_test = @import("http_sampling_test.zig");
const http_stream_test = @import("http_stream_test.zig");
const formatOpenAiResponseWithThinking = reply_json.formatOpenAiResponseWithThinking;
const formatAnthropicResponseWithThinking = reply_json.formatAnthropicResponseWithThinking;
const formatOpenAiSseWithThinking = reply_stream.formatOpenAiSseWithThinking;
const formatAnthropicSseWithThinking = reply_stream.formatAnthropicSseWithThinking;
const reasoningTokens = http.reasoningTokens;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const Prompt = prompt_tokens_zig.Prompt;
const handleRequest = http.handleRequest;
pub const streamLiveResponses = live_stream.streamLiveResponses;
pub const streamLiveOpenAi = live_stream.streamLiveOpenAi;
pub const streamLiveAnthropic = live_stream.streamLiveAnthropic;
const dispatch = http.dispatch;
const connection = http.connection;
const fixtureTokenizer = http_sampling_test.fixtureTokenizer;
const expectSocketResponse = http_stream_test.expectSocketResponse;

/// For http_sched_test.zig.
pub const testConnection = connection;

pub const testDispatch = dispatch;

test {
    _ = @import("../../engine/text_generation/many_chats/slots.zig");
    _ = @import("../../engine/text_generation/many_chats/scheduler.zig");
    _ = @import("../../engine/text_generation/many_chats/http_sched_test.zig");
    _ = @import("status/fallbacks.zig");
    _ = @import("../../engine/text_generation/many_chats/kv_fit_sched_test.zig");
    _ = @import("prefix_http_test.zig");
    _ = @import("agent/sys_prompt.zig");
    _ = @import("agent/prompt_srv.zig");
    _ = @import("agent/turn_mode.zig");
    _ = @import("agent/turn_mode_test.zig");
    _ = @import("agent/runtime_info.zig");
    _ = @import("../../engine/prompt_processing/warm_prompt.zig");
    _ = @import("status/stats.zig");
    _ = @import("status/ctx_limit.zig");
    _ = @import("settings/setup_web.zig");
    _ = @import("zinc_api_test.zig");
    _ = @import("../access/access.zig");
    _ = @import("../access/peer_uid.zig");
    _ = @import("../chat_history/conv_store.zig");
    _ = @import("../chat_history/conv_io.zig");
    _ = @import("settings/settings_api.zig");
    _ = @import("agent/mcp_secrets.zig");
    _ = @import("settings/idle_api_test.zig");
    _ = @import("../chat_history/conv_api.zig");
    _ = @import("../chat_history/conv_turn.zig");
    _ = @import("../chat_history/draft.zig");
    _ = @import("../chat_history/compact.zig");
    _ = @import("../chat_history/compact_ledger.zig");
    _ = @import("../chat_history/compact_run.zig");
    _ = @import("../chat_history/compact_test.zig");
    _ = @import("../chat_history/compact_eval_test.zig");
    _ = @import("../chat_history/compact_sched_test.zig");
    _ = @import("../../app/commands/eval/compaction.zig");
    _ = @import("../chat_history/conv_live.zig");
    _ = @import("../chat_history/conv_ids.zig");
    _ = @import("../chat_history/conv_tools.zig");
    _ = @import("../chat_history/conv_tools_test.zig");
    _ = @import("../chat_history/conv_http_test.zig");
    _ = @import("../../engine/text_generation/one_step/spec_test.zig");
    _ = @import("../../engine/prompt_processing/warm_prompt_test.zig");
    _ = @import("ctl_test.zig");
    _ = @import("ctl_http_test.zig");
    _ = @import("../../engine/tokenizer/ctl_cases.zig");
}

test "Prefilled thinking separates reasoning from answers in both JSON and SSE formats" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        format: *const fn (std.mem.Allocator, []const u8, bool) anyerror![]u8,
        reasoning_field: []const u8,
        answer_field: []const u8,
    }{
        .{ .format = formatOpenAiResponseWithThinking, .reasoning_field = "reasoning_content", .answer_field = "content" },
        .{ .format = formatOpenAiSseWithThinking, .reasoning_field = "reasoning_content", .answer_field = "content" },
        .{ .format = formatAnthropicResponseWithThinking, .reasoning_field = "thinking", .answer_field = "text" },
        .{ .format = formatAnthropicSseWithThinking, .reasoning_field = "thinking", .answer_field = "text" },
    };
    for (cases) |case| {
        const reasoning = try std.fmt.allocPrint(alloc, "\"{s}\":\"private\"", .{case.reasoning_field});
        defer alloc.free(reasoning);
        const answer = try std.fmt.allocPrint(alloc, "\"{s}\":\"answer\"", .{case.answer_field});
        defer alloc.free(answer);

        const output = try case.format(alloc, ctl.marked("private</think>answer<|im_end|>"), true);
        defer alloc.free(output);
        try std.testing.expect(std.mem.indexOf(u8, output, reasoning) != null);
        try std.testing.expect(std.mem.indexOf(u8, output, answer) != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "private"));

        const interrupted = try case.format(alloc, ctl.marked("private<|im_end|>ignored</think>answer"), true);
        defer alloc.free(interrupted);
        try std.testing.expect(std.mem.indexOf(u8, interrupted, reasoning) != null);
        try std.testing.expect(std.mem.indexOf(u8, interrupted, "ignored") == null);
        try std.testing.expect(std.mem.indexOf(u8, interrupted, answer) == null);

        const off = try case.format(alloc, "answer", false);
        defer alloc.free(off);
        try std.testing.expect(std.mem.indexOf(u8, off, answer) != null);
    }
}

test "chat returns structured 400 errors for invalid thinking controls" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, message: []const u8 }{
        .{ .body = "{\"chat_template_kwargs\":false}", .message = "chat_template_kwargs" },
        .{ .body = "{\"reasoning_effort\":\"unknown\"}", .message = "reasoning_effort" },
        .{ .body = "{\"enable_thinking\":0}", .message = "enable_thinking" },
        .{ .body = "{\"chat_template_kwargs\":{\"preserve_thinking\":\"true\"}}", .message = "preserve_thinking" },
        .{ .body = "{\"enable_thinking\":true,\"reasoning_effort\":\"off\"}", .message = "conflicting thinking settings" },
        .{ .body = "{\"enable_thinking\":false,\"chat_template_kwargs\":{\"reasoning_effort\":\"low\"}}", .message = "conflicting thinking settings" },
        .{ .body = "{\"reasoning_effort\":\"high\",\"chat_template_kwargs\":{\"reasoning_effort\":\"xhigh\"}}", .message = "conflicting thinking settings" },
    };
    for (cases) |case| {
        const req = try std.mem.concat(alloc, u8, &.{ "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n", case.body });
        defer alloc.free(req);
        const result = try handleRequest(alloc, .{}, req);
        defer alloc.free(result.body);
        try std.testing.expectEqualStrings("400 Bad Request", result.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.body, .{});
        defer parsed.deinit();
        const failure = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("invalid_request_error", failure.get("type").?.string);
        try std.testing.expect(std.mem.indexOf(u8, failure.get("message").?.string, case.message) != null);
    }

    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    try expectSocketResponse(alloc, .{ .loaded_model = &session, .tokenizer = &tok }, "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "{\"stream\":true,\"thinking\":{\"type\":\"disabled\"},\"enable_thinking\":true}", "400 Bad Request", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"conflicting thinking settings\"}}");
}

test "model placement reports expert projections and requires local authorized access" {
    const alloc = std.testing.allocator;
    const request = "GET /v1/model/placement HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const unavailable = try handleRequest(alloc, .{}, request);
    defer alloc.free(unavailable.body);
    try std.testing.expectEqualStrings("503 Service Unavailable", unavailable.status);
    const forbidden = try handleRequest(alloc, .{}, "GET /v1/model/placement HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.com\r\n\r\n");
    defer alloc.free(forbidden.body);
    try std.testing.expectEqualStrings("403 Forbidden", forbidden.status);
    const unauthorized = try handleRequest(alloc, .{ .api_key = "key", .test_peer = .other }, request);
    defer alloc.free(unauthorized.body);
    try std.testing.expectEqualStrings("401 Unauthorized", unauthorized.status);

    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var slots = try Slots.init(alloc, &model, .{}, 1, 0);
    defer slots.deinit();
    const result = try handleRequest(alloc, .{ .slots = &slots, .model_file_bytes = engine.testdata.model.len }, request);
    defer alloc.free(result.body);
    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expectEqualStrings("application/json", result.content_type);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, engine.testdata.model.len), root.get("file_bytes").?.integer);
    const experts = root.get("experts").?.array.items;
    try std.testing.expectEqual(model.layers.len * (model.cfg.num_experts + 1), experts.len);
    const shared = experts[model.cfg.num_experts].object;
    try std.testing.expect(shared.get("shared").?.bool);
    try std.testing.expect(shared.get("expert").? == .null);
    const first = experts[0].object;
    try std.testing.expectEqual(@as(i64, 0), first.get("expert").?.integer);
    try std.testing.expectEqualStrings("cpu", first.get("placement").?.string);
    const tensors = first.get("tensors").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tensors.len);
    var bytes: i64 = 0;
    for (tensors, [_][]const u8{ "gate", "up", "down" }) |tensor, proj| {
        try std.testing.expectEqualStrings(proj, tensor.object.get("proj").?.string);
        try std.testing.expectEqualStrings("bf16", tensor.object.get("layout").?.string);
        try std.testing.expectEqual(@as(i64, 16), tensor.object.get("bits").?.integer);
        bytes += tensor.object.get("bytes").?.integer;
    }
    try std.testing.expectEqual(bytes, first.get("bytes").?.integer);
}

test "live OpenAI and Anthropic streams start inside prefilled thinking" {
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gen = try session.generate(alloc, &ids, 4, null, .{});
    defer alloc.free(gen);
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    for (gen, [_][]const u8{ "private", "</think>", "answer", "<|endoftext|>" }) |id, piece| {
        try std.testing.expectEqualStrings("Z", vocab[id]);
        vocab[id] = piece;
    }
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{ .{ "</think>", gen[1] }, .{ "<|endoftext|>", gen[3] } });
    defer tok.deinit();

    for ([_]struct {
        stream: *const fn (libc.fd_t, std.mem.Allocator, *engine.Session, *const bpe.Tokenizer, Prompt, ReqGenParams) anyerror!void,
        reasoning: []const u8,
        answer: []const u8,
    }{
        .{ .stream = streamLiveOpenAi, .reasoning = "\"reasoning_content\":\"private\"", .answer = "\"content\":\"answer\"" },
        .{ .stream = streamLiveAnthropic, .reasoning = "\"thinking\":\"private\"", .answer = "\"text\":\"answer\"" },
    }) |case| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        {
            defer _ = libc.close(fds[0]);
            try case.stream(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = true }, .{ .max_tokens = 4, .sample = .{}, .include_usage = true });
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = libc.read(fds[1], &buf, buf.len);
            if (n <= 0) break;
            try out.appendSlice(alloc, buf[0..@intCast(n)]);
        }
        try std.testing.expect(std.mem.indexOf(u8, out.items, case.reasoning) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.items, case.answer) != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "private"));
        if (case.stream == streamLiveOpenAi) {
            const head = "\"choices\":[],\"usage\":";
            const at = std.mem.indexOf(u8, out.items, head) orelse return error.MissingUsage;
            const start = std.mem.lastIndexOf(u8, out.items[0..at], "data: ").? + "data: ".len;
            const end = std.mem.indexOfScalarPos(u8, out.items, at, '\n').?;
            const chunk = try std.json.parseFromSlice(struct {
                usage: chat_usage,
                decode_time_ns: u64,
            }, alloc, out.items[start..end], .{ .ignore_unknown_fields = true });
            defer chunk.deinit();
            try std.testing.expectEqual(ids.len, chunk.value.usage.prompt_tokens);
            try std.testing.expectEqual(gen.len, chunk.value.usage.completion_tokens);
            try std.testing.expectEqual(ids.len + gen.len, chunk.value.usage.total_tokens);
            try std.testing.expectEqual(@as(usize, 1), chunk.value.usage.completion_tokens_details.reasoning_tokens);
            try std.testing.expectEqual(session.reused_tokens, chunk.value.usage.prompt_tokens_details.cached_tokens);
            try std.testing.expect(chunk.value.decode_time_ns > 0);
            try std.testing.expectEqualStrings("\n\ndata: [DONE]\n\n", out.items[end..]);
        }
    }
}

test "responses usage reports reasoning tokens; thinking off reports 0" {
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gen = try session.generate(alloc, &ids, 4, null, .{});
    defer alloc.free(gen);
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    for (gen, [_][]const u8{ "private", "ENDTHINK_TOKEN", "answer", "<|endoftext|>" }) |id, piece| vocab[id] = piece;
    var tok2 = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{.{ "</think>", gen[1] }});
    defer tok2.deinit();
    // buffered: the helper counts tokens before </think>
    try std.testing.expectEqual(@as(usize, 1), reasoningTokens(&tok2, gen, true));
    try std.testing.expectEqual(@as(usize, 0), reasoningTokens(&tok2, gen, false));
    // live + buffered end to end: streamLiveResponses with thinking on
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    {
        defer _ = libc.close(fds[0]);
        try streamLiveResponses(fds[0], alloc, &session, &tok2, .{ .ids = &ids, .thinking = true }, .{ .max_tokens = 4, .sample = .{} }, &.{});
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = libc.read(fds[1], &buf, buf.len);
        if (n <= 0) break;
        try out.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    // the final response carries usage; read its numbers directly
    const rat = std.mem.lastIndexOf(u8, out.items, "\"reasoning_tokens\":") orelse return error.NoFinal;
    const rstart = rat + "\"reasoning_tokens\":".len;
    const reasoning_tok = std.fmt.parseInt(i64, out.items[rstart..][0 .. std.mem.indexOfScalar(u8, out.items[rstart..], '}') orelse return error.NoFinal], 10) catch return error.NoFinal;
    const oat = std.mem.lastIndexOf(u8, out.items[0..rat], "\"output_tokens\":") orelse return error.NoFinal;
    const ostart = oat + "\"output_tokens\":".len;
    const output_tok = std.fmt.parseInt(i64, out.items[ostart..][0 .. std.mem.indexOfScalar(u8, out.items[ostart..], ',') orelse return error.NoFinal], 10) catch return error.NoFinal;
    try std.testing.expect(reasoning_tok > 0);
    try std.testing.expect(reasoning_tok <= output_tok);
    try std.testing.expectEqual(@as(i64, 1), reasoning_tok);
    // thinking off: 0
    var fds2: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds2));
    defer _ = libc.close(fds2[1]);
    {
        defer _ = libc.close(fds2[0]);
        try streamLiveResponses(fds2[0], alloc, &session, &tok2, .{ .ids = &ids, .thinking = false }, .{ .max_tokens = 4, .sample = .{} }, &.{});
    }
    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(alloc);
    while (true) {
        const n = libc.read(fds2[1], &buf, buf.len);
        if (n <= 0) break;
        try out2.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    try std.testing.expect(std.mem.indexOf(u8, out2.items, "\"reasoning_tokens\":0}") != null);
}
