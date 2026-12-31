//! What a client is told when a chat request fails, in its API's own form.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const chat = @import("../../../engine/tokenizer/chat.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const friendly = @import("friendly_err.zig");
const http = @import("../http.zig");
const writeAll = http.writeAll;
pub const sendHttp = http.sendHttp;
const sendHttpWith = http.sendHttpWith;

pub const ChatFailure = struct {
    status: []const u8,
    body: []const u8,

    pub fn init(api: chat.Api, comptime status: []const u8, comptime openai_type: []const u8, comptime anthropic_type: []const u8, comptime message: []const u8) ChatFailure {
        return .{
            .status = status,
            .body = switch (api) {
                // OpenAI: type invalid_request_error, the specific reason in code
                .openai => if (comptime std.mem.eql(u8, openai_type, "context_length_exceeded"))
                    "{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"" ++ openai_type ++ "\",\"param\":\"messages\",\"message\":\"" ++ message ++ "\"}}"
                else
                    "{\"error\":{\"type\":\"" ++ openai_type ++ "\",\"message\":\"" ++ message ++ "\"}}",
                .responses => "{\"error\":{\"type\":\"" ++ openai_type ++ "\",\"message\":\"" ++ message ++ "\"}}",
                .anthropic => "{\"type\":\"error\",\"error\":{\"type\":\"" ++ anthropic_type ++ "\",\"message\":\"" ++ message ++ "\"}}",
            },
        };
    }

    /// A prompt over `most` tokens (0: not known); `help` is ours. Anthropic's clients get
    /// Anthropic's words and nothing after them: Claude Code reads the numbers.
    fn tooLong(api: chat.Api, most: usize, help: []const u8) ChatFailure {
        const buf = &http.refusal_body_buf;
        var b: [96]u8 = undefined;
        const over = friendly.overText(most, &b);
        const body = switch (api) {
            .openai, .responses => std.fmt.bufPrint(buf, "{{\"error\":{{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"param\":\"messages\",\"message\":\"{s}: {s}\"}}}}", .{ over, help }),
            .anthropic => std.fmt.bufPrint(buf, "{{\"type\":\"error\",\"error\":{{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"{s}\",\"help\":\"{s}\"}}}}", .{ over, help }),
        } catch return init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "prompt is too long");
        return .{ .status = "400 Bad Request", .body = body };
    }

    pub fn shuttingDown(api: chat.Api) ChatFailure {
        return init(api, "503 Service Unavailable", "server_shutting_down", "overloaded_error", "the server is shutting down (Ctrl+C): retry in a moment, or start it again with `zn serve`");
    }

    /// A 400 with a message known at run time (a plain invalid_request_error).
    fn invalid(api: chat.Api, msg: []const u8) ChatFailure {
        const head = if (api == .anthropic) "{\"type\":\"error\",\"error\"" else "{\"error\"";
        const body = std.fmt.bufPrint(&http.refusal_body_buf, "{s}:{{\"type\":\"invalid_request_error\",\"message\":\"{s}\"}}}}", .{ head, msg }) catch unreachable; // (all short)
        return .{ .status = "400 Bad Request", .body = body };
    }

    pub fn fromError(api: chat.Api, err: anyerror, fit: ?usize) ChatFailure {
        return fromErrorMode(api, err, fit, .api);
    }

    fn fromErrorMode(api: chat.Api, err: anyerror, fit: ?usize, mode: @import("../agent/turn_mode.zig").Mode) ChatFailure {
        return switch (err) {
            error.InvalidRequest => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "could not read messages (text content only)"),
            error.InvalidChatTemplateKwargs => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "expected an object or null for chat_template_kwargs"),
            error.InvalidEnableThinking => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "expected true, false or null for enable_thinking"),
            error.InvalidPreserveThinking => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "expected true, false or null for preserve_thinking"),
            error.InvalidReasoningEffort => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "invalid reasoning_effort"),
            error.ConflictingThinkingSettings => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "conflicting thinking settings"),
            error.UnsupportedContent => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "unsupported content: images must be base64 data (no remote URLs); no audio or files"),
            error.PreviousResponseUnsupported => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "previous_response_id is not supported: Zinc keeps no response state; send the whole conversation in input"),
            error.NoVision => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "this server was started without the vision encoder"),
            error.InvalidImage, error.BadImage => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "the image could not be decoded (PNG, JPEG or WebP, base64)"),
            error.ImageTooLarge => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "the image is too large (at most 8192 pixels a side, 16.7 million in all)"),
            error.InvalidToolArguments => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "tool call arguments must be a JSON object"),
            error.UnsupportedRole => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "unsupported message role"),
            error.EmptyPrompt => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "prompt contains no tokens"),
            error.ContextTooLong => tooLong(api, friendly.size.most, friendly.tooLongText(mode)),
            error.InvalidContextLimit => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "max_context must be a whole number from 1 to the server's context (n_ctx in /props)"),
            error.ContextTooLargeForVram, error.AttentionNotInVram => tooLong(api, if (err == error.AttentionNotInVram) 0 else @import("../../../engine/attention/sparse/attn_dev.zig").last_vram_fit orelse 0, friendly.vramRefusedText(err, mode)),
            // `fit` is this request's own (Session.last_fit), never a global another
            // thread's decide() may have reset since: generic text when null
            error.ContextTooLargeForMemory => tooLong(api, fit orelse 0, friendly.kvRefusedText(fit, mode, &engine.kv_room.refusal_buf)),
            error.OutOfMemory => init(api, "500 Internal Server Error", "server_error", "api_error", "not enough memory for this request: free some RAM (close other apps), or start the server with --lite (a smaller footprint); `zn doctor` shows what this machine can hold"),
            error.InvalidResponseFormat => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "unsupported response_format, tool_choice or tool schema"),
            error.UnsupportedServerTool => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "zinc runs only the web_search and web_fetch server tools"),
            error.ZincToolsUnsupportedHere => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "zinc_tools (all built-ins) is not available on /v1/messages or /v1/responses: use /v1/chat/completions, or a web_search/web_fetch server-tool entry"),
            error.BadMaxUses => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "max_uses: a non-negative integer"),
            error.BadDomains => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "allowed_domains or blocked_domains (not both): bare domains, * only in a path"),
            error.UnsupportedN => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "n above 1 is not supported: one choice per request"),
            error.InvalidMaxTokens => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "max_tokens must be a positive integer"),
            error.TooManyStops => init(api, "400 Bad Request", "invalid_request_error", "invalid_request_error", "at most 8 stop strings"),
            // a plain invalid_request_error: not tooLong, whose body says context_length_exceeded
            error.InvalidSampling => invalid(api, http.sampling_fault),
            error.ShuttingDown => shuttingDown(api),
            error.RequestCancelled => init(api, "499 Client Closed Request", "cancelled", "cancelled", "request cancelled"),
            // waited past the queue timeout for KV room other requests held (kv_share.zig)
            error.MemoryBusy => if (api == .anthropic)
                init(api, "529 Overloaded", "", "overloaded_error", "the model's memory is held by other requests; retry in a moment")
            else
                init(api, "503 Service Unavailable", "overloaded", "", "the model's memory is held by other requests; retry in a moment"),
            // the model's row of scores held no number (scheduler.sound)
            error.BadLogits => init(api, "500 Internal Server Error", "bad_logits", "api_error", "the model's numbers went wrong, so the reply was ended: send it again; if it happens again, restart the server (zn stop) and run `zn doctor`"),
            // a GPU round failed and the reply could not be resumed (engine/text_generation/many_chats/replay.zig): retryable
            error.GpuOom => if (api == .anthropic)
                init(api, "529 Overloaded", "", "overloaded_error", "the GPU ran out of memory mid-reply (another program may be using it) and the reply could not be resumed; retry in a moment")
            else
                init(api, "503 Service Unavailable", "gpu_out_of_memory", "", "the GPU ran out of memory mid-reply (another program may be using it) and the reply could not be resumed; retry in a moment"),
            error.GpuSyncFailed, error.GpuTransferFailed, error.GpuLaunchFailed, error.GpuGraphFailed, error.GpuEventFailed, error.GpuDead => if (api == .anthropic)
                init(api, "529 Overloaded", "", "overloaded_error", "the GPU failed mid-reply and the reply could not be resumed; the server now runs on the CPU: retry")
            else
                init(api, "503 Service Unavailable", "gpu_failed", "", "the GPU failed mid-reply and the reply could not be resumed; the server now runs on the CPU: retry"),
            else => init(api, "500 Internal Server Error", "server_error", "api_error", "chat generation failed: retry next moment; if it keeps failing, `zn doctor` names the problem and its fix"),
        };
    }
};

/// What a client is told about `err`, without the HTTP around it (the C ABI's sentence).
pub fn failureText(arena: std.mem.Allocator, err: anyerror, fit: ?usize) []const u8 {
    const f = ChatFailure.fromError(.openai, err, fit);
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, f.body, .{ .allocate = .alloc_always }) catch return @errorName(err);
    const m = (v.object.get("error") orelse return @errorName(err)).object.get("message") orelse return @errorName(err);
    return m.string;
}

pub fn reportChatFailure(fd: libc.fd_t, api: chat.Api, err: anyerror, streaming: bool, fit: ?usize) void {
    reportChatFailureMode(fd, api, err, streaming, fit, .api);
}

pub fn reportChatFailureMode(fd: libc.fd_t, api: chat.Api, err: anyerror, streaming: bool, fit: ?usize, mode: @import("../agent/turn_mode.zig").Mode) void {
    std.debug.print("{s}: {s}\n", .{ switch (api) {
        .openai => "/v1/chat/completions",
        .anthropic => "/v1/messages",
        .responses => "/v1/responses",
    }, @errorName(err) });
    if (err == error.ClientDisconnected or err == error.SocketWriteFailed) return;

    const failure = ChatFailure.fromErrorMode(api, err, fit, mode);
    if (!streaming) {
        if (err == error.MemoryBusy or err == error.GpuOom or err == error.GpuSyncFailed or err == error.GpuTransferFailed or err == error.GpuLaunchFailed or err == error.GpuGraphFailed or err == error.GpuEventFailed or err == error.GpuDead) return sendHttpWith(fd, failure.status, "application/json", "Retry-After: 10\r\n", failure.body);
        sendHttp(fd, failure.status, "application/json", failure.body);
        return;
    }
    var buf: [http.refusal_body_buf.len + 256]u8 = undefined;
    if (api == .responses) { // response.error is {code, message}: unwrap {"error":{"type":..}}
        const inner = failure.body["{\"error\":{\"type\"".len .. failure.body.len - 1];
        const ev = std.fmt.bufPrint(&buf, "event: response.failed\ndata: {{\"type\":\"response.failed\",\"response\":{{\"status\":\"failed\",\"error\":{{\"code\"{s}}}}}\n\n", .{inner}) catch unreachable;
        writeAll(fd, ev) catch {};
        return;
    }
    const event = std.fmt.bufPrint(&buf, "{s}data: {s}\n\n{s}", .{
        if (api == .anthropic) "event: error\n" else "",
        failure.body,
        if (api == .openai) "data: [DONE]\n\n" else "",
    }) catch unreachable;
    writeAll(fd, event) catch {};
}

test "a failed Responses stream: response.error is {code, message}" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no AF_UNIX socketpair
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[1]);
    reportChatFailure(fds[0], .responses, error.InvalidRequest, true, null);
    _ = std.c.close(fds[0]);
    var buf: [1024]u8 = undefined;
    const n: usize = @intCast(std.c.read(fds[1], &buf, buf.len));
    const line = buf[std.mem.indexOf(u8, buf[0..n], "data: ").? + 6 .. std.mem.lastIndexOf(u8, buf[0..n], "\n\n").?];
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
    defer v.deinit();
    const e = v.value.object.get("response").?.object.get("error").?.object;
    try std.testing.expectEqualStrings("invalid_request_error", e.get("code").?.string);
    try std.testing.expect(e.get("message") != null and e.get("error") == null);
}

test "RequestCancelled formats Anthropic and Responses streaming and buffered replies" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no AF_UNIX socketpair
    // Anthropic streaming cancel -> event: error with type "cancelled"
    {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        reportChatFailure(fds[0], .anthropic, error.RequestCancelled, true, null);
        _ = std.c.close(fds[0]);
        var buf: [1024]u8 = undefined;
        const n: usize = @intCast(std.c.read(fds[1], &buf, buf.len));
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "event: error\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "\"type\":\"cancelled\"") != null);
    }
    // Responses streaming cancel -> event: response.failed with code "cancelled"
    {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        reportChatFailure(fds[0], .responses, error.RequestCancelled, true, null);
        _ = std.c.close(fds[0]);
        var buf: [1024]u8 = undefined;
        const n: usize = @intCast(std.c.read(fds[1], &buf, buf.len));
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "event: response.failed\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "\"code\":\"cancelled\"") != null);
    }
    // Buffered cancel for both Anthropic and Responses -> 499 Client Closed Request
    for ([_]chat.Api{ .anthropic, .responses }) |api| {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        reportChatFailure(fds[0], api, error.RequestCancelled, false, null);
        _ = std.c.close(fds[0]);
        var buf: [1024]u8 = undefined;
        const n: usize = @intCast(std.c.read(fds[1], &buf, buf.len));
        try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 499 Client Closed Request"));
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "\"cancelled\"") != null);
    }
}

test "a request that waited past the bound for memory: 503, 529 to Anthropic, Retry-After" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no AF_UNIX socketpair
    for ([_]chat.Api{ .openai, .anthropic }) |api| {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        reportChatFailure(fds[0], api, error.MemoryBusy, false, null);
        _ = std.c.close(fds[0]);
        var buf: [1024]u8 = undefined;
        const got = buf[0..@intCast(std.c.read(fds[1], &buf, buf.len))];
        try std.testing.expectStringStartsWith(got, if (api == .anthropic) "HTTP/1.1 529" else "HTTP/1.1 503");
        try std.testing.expect(std.mem.indexOf(u8, got, "Retry-After: 10\r\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "overloaded") != null);
    }
}

test "item 6: API error bodies never mention zn chat or /undo; harness text may" {
    const api_ctx = ChatFailure.fromErrorMode(.openai, error.ContextTooLong, null, .api);
    try std.testing.expect(std.mem.indexOf(u8, api_ctx.body, "in zinc") == null and std.mem.indexOf(u8, api_ctx.body, "/undo") == null);
    const api_kv = ChatFailure.fromErrorMode(.openai, error.ContextTooLargeForMemory, 4096, .api);
    try std.testing.expect(std.mem.indexOf(u8, api_kv.body, "4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_kv.body, "in zinc") == null and std.mem.indexOf(u8, api_kv.body, "/undo") == null and std.mem.indexOf(u8, api_kv.body, "/clear") == null);
    const har = ChatFailure.fromErrorMode(.openai, error.ContextTooLong, null, .harness);
    try std.testing.expect(std.mem.indexOf(u8, har.body, "/undo") != null);
    const nm = try friendly.noModelBody(std.testing.allocator);
    defer std.testing.allocator.free(nm);
    try std.testing.expect(std.mem.indexOf(u8, nm, "zn serve --model") != null);
}
