//! A whole reply as JSON, for OpenAI's and Anthropic's API.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const stream_decoder = @import("../../../engine/tokenizer/stream_decoder.zig");
pub const responses = @import("responses.zig");
const grammar_req = @import("../../../engine/text_generation/answer_format/grammar_req.zig");
const access = @import("../../access/access.zig");
const http = @import("../http.zig");
pub const model_id = http.model_id;
pub const startChunks = http.startChunks;
pub const ServerConfig = http.ServerConfig;
pub const parseToolCallAlloc = http.parseToolCallAlloc;
const peerOf = http.peerOf;
const hasHeader = http.hasHeader;
const headerValueIs = http.headerValueIs;

pub fn isValidJsonObject(alloc: std.mem.Allocator, raw: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}

/// Access for `req` from the socket's peer (docs/29): see access.zig.
pub fn verdict(cfg: ServerConfig, req: []const u8, fd: ?libc.fd_t) access.Verdict {
    return access.check(cfg.api_key, peerOf(cfg, fd), req);
}

/// JSON string contents; bytes that are not valid UTF-8 (a reply cut inside a character)
/// become U+FFFD.
pub fn appendJsonEscaped(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
                try out.appendSlice(alloc, s[i..][0..n]);
                i += n;
            } else {
                try out.appendSlice(alloc, "\\ufffd");
                i += 1;
            }
            continue;
        }
        i += 1;
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    var buf: [6]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch continue;
                    try out.appendSlice(alloc, esc);
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
}

/// Format decoded Qwen4 output stream into an OpenAI /v1/chat/completions JSON response.
pub fn formatOpenAiResponse(alloc: std.mem.Allocator, raw_model_output: []const u8) ![]u8 {
    return formatOpenAiResponseWithThinking(alloc, raw_model_output, false);
}

pub fn formatOpenAiResponseWithThinking(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool) ![]u8 {
    return formatOpenAiContent(alloc, raw_model_output, thinking, false);
}

fn formatOpenAiContent(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool, raw_reasoning: bool) ![]u8 {
    return formatOpenAiContentPol(alloc, raw_model_output, thinking, raw_reasoning, .{});
}

pub fn formatOpenAiContentPol(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool, raw_reasoning: bool, pol: grammar_req.ToolPolicy) ![]u8 {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        pol: grammar_req.ToolPolicy,
        text: std.ArrayList(u8) = .empty,
        think: std.ArrayList(u8) = .empty,
        tools: std.ArrayList([]u8) = .empty,
        fn cb(self: *@This(), ev: stream_decoder.Event) !void {
            switch (ev.kind) {
                .text => try self.text.appendSlice(self.alloc, ev.data),
                .thinking => try self.think.appendSlice(self.alloc, ev.data),
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.tools.items.len > 0) return;
                    try self.tools.append(self.alloc, try self.alloc.dupe(u8, ev.data));
                },
                .stop => {},
            }
        }
        fn deinit(self: *@This()) void {
            self.text.deinit(self.alloc);
            self.think.deinit(self.alloc);
            for (self.tools.items) |t| self.alloc.free(t);
            self.tools.deinit(self.alloc);
        }
    };

    var dec = stream_decoder.StreamDecoder.initWithThinking(alloc, thinking);
    defer dec.deinit();
    var ctx = Ctx{ .alloc = alloc, .pol = pol };
    defer ctx.deinit();
    try dec.feed(raw_model_output, &ctx, Ctx.cb);
    try dec.flush(&ctx, Ctx.cb);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const finish = if (ctx.tools.items.len > 0) "tool_calls" else if (http.reply_truncated or dec.cut_tool) "length" else "stop";
    startChunks();
    try out.print(alloc, "{{\"id\":\"chatcmpl-zinc-{x}\",\"object\":\"chat.completion\",\"created\":{d},\"model\":\"" ++ model_id ++ "\",\"choices\":[{{\"index\":0,\"message\":{{\"role\":\"assistant\",\"content\":\"", .{ http.reply_id, http.created_at });
    if (raw_reasoning and ctx.think.items.len > 0) {
        try out.appendSlice(alloc, "<think>");
        try appendJsonEscaped(alloc, &out, ctx.think.items);
        try out.appendSlice(alloc, "</think>");
    }
    try appendJsonEscaped(alloc, &out, ctx.text.items);
    try out.appendSlice(alloc, "\"");

    if (!raw_reasoning and ctx.think.items.len > 0) {
        try out.appendSlice(alloc, ",\"reasoning_content\":\"");
        try appendJsonEscaped(alloc, &out, ctx.think.items);
        try out.appendSlice(alloc, "\"");
    }

    if (ctx.tools.items.len > 0) {
        try out.appendSlice(alloc, ",\"tool_calls\":[");
        for (ctx.tools.items, 0..) |raw_tc, idx| {
            if (idx > 0) try out.append(alloc, ',');
            const tc = try parseToolCallAlloc(alloc, raw_tc);
            defer tc.deinit(alloc);
            var id_buf: [48]u8 = undefined;
            const call_id = std.fmt.bufPrint(&id_buf, "call_zinc_{x}_{d}", .{ responses.newId(), idx }) catch "call_zinc";
            try out.appendSlice(alloc, "{\"id\":\"");
            try out.appendSlice(alloc, call_id);
            try out.appendSlice(alloc, "\",\"type\":\"function\",\"function\":{\"name\":\"");
            try appendJsonEscaped(alloc, &out, tc.name);
            try out.appendSlice(alloc, "\",\"arguments\":\"");
            try appendJsonEscaped(alloc, &out, tc.arguments);
            try out.appendSlice(alloc, "\"}}");
        }
        try out.append(alloc, ']');
    }

    try out.appendSlice(alloc, "},\"finish_reason\":\"");
    try out.appendSlice(alloc, finish);
    try out.appendSlice(alloc, "\"}]}");
    return out.toOwnedSlice(alloc);
}

/// Format decoded Qwen4 output stream into an Anthropic /v1/messages JSON response.
pub fn formatAnthropicResponse(alloc: std.mem.Allocator, raw_model_output: []const u8) ![]u8 {
    return formatAnthropicResponseWithThinking(alloc, raw_model_output, false);
}

pub fn formatAnthropicResponseWithThinking(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool) ![]u8 {
    return formatAnthropicResponsePol(alloc, raw_model_output, thinking, .{});
}

pub fn formatAnthropicResponsePol(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool, pol: grammar_req.ToolPolicy) ![]u8 {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        pol: grammar_req.ToolPolicy,
        text: std.ArrayList(u8) = .empty,
        think: std.ArrayList(u8) = .empty,
        tools: std.ArrayList([]u8) = .empty,
        fn cb(self: *@This(), ev: stream_decoder.Event) !void {
            switch (ev.kind) {
                .text => try self.text.appendSlice(self.alloc, ev.data),
                .thinking => try self.think.appendSlice(self.alloc, ev.data),
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.tools.items.len > 0) return;
                    try self.tools.append(self.alloc, try self.alloc.dupe(u8, ev.data));
                },
                .stop => {},
            }
        }
        fn deinit(self: *@This()) void {
            self.text.deinit(self.alloc);
            self.think.deinit(self.alloc);
            for (self.tools.items) |t| self.alloc.free(t);
            self.tools.deinit(self.alloc);
        }
    };

    var dec = stream_decoder.StreamDecoder.initWithThinking(alloc, thinking);
    defer dec.deinit();
    var ctx = Ctx{ .alloc = alloc, .pol = pol };
    defer ctx.deinit();
    try dec.feed(raw_model_output, &ctx, Ctx.cb);
    try dec.flush(&ctx, Ctx.cb);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const stop_reason = if (ctx.tools.items.len > 0) "tool_use" else if (http.reply_truncated or dec.cut_tool) "max_tokens" else if (http.reply_stop != null) "stop_sequence" else "end_turn";
    startChunks();
    try out.print(alloc, "{{\"id\":\"msg_zinc_{x}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"" ++ model_id ++ "\",\"content\":[", .{http.reply_id});

    var first = true;
    if (ctx.think.items.len > 0) {
        try out.appendSlice(alloc, "{\"type\":\"thinking\",\"thinking\":\"");
        try appendJsonEscaped(alloc, &out, ctx.think.items);
        try out.appendSlice(alloc, "\",\"signature\":\"zinc\"}");
        first = false;
    }
    if (ctx.text.items.len > 0 or (ctx.think.items.len == 0 and ctx.tools.items.len == 0)) {
        if (!first) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"type\":\"text\",\"text\":\"");
        try appendJsonEscaped(alloc, &out, ctx.text.items);
        try out.appendSlice(alloc, "\"}");
        first = false;
    }
    for (ctx.tools.items, 0..) |raw_tc, idx| {
        if (!first) try out.append(alloc, ',');
        first = false;
        const tc = try parseToolCallAlloc(alloc, raw_tc);
        defer tc.deinit(alloc);
        var id_buf: [48]u8 = undefined;
        const call_id = std.fmt.bufPrint(&id_buf, "toolu_zinc_{x}_{d}", .{ responses.newId(), idx }) catch "toolu_zinc";
        try out.appendSlice(alloc, "{\"type\":\"tool_use\",\"id\":\"");
        try out.appendSlice(alloc, call_id);
        try out.appendSlice(alloc, "\",\"name\":\"");
        try appendJsonEscaped(alloc, &out, tc.name);
        try out.appendSlice(alloc, "\",\"input\":");
        try out.appendSlice(alloc, if (isValidJsonObject(alloc, tc.arguments)) tc.arguments else "{}");
        try out.append(alloc, '}');
    }

    try out.appendSlice(alloc, "],\"stop_reason\":\"");
    try out.appendSlice(alloc, stop_reason);
    try out.appendSlice(alloc, "\",\"stop_sequence\":");
    if (std.mem.eql(u8, stop_reason, "stop_sequence")) {
        try out.append(alloc, '"');
        try appendJsonEscaped(alloc, &out, http.reply_stop.?);
        try out.append(alloc, '"');
    } else try out.appendSlice(alloc, "null");
    try out.appendSlice(alloc, ",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}");
    return out.toOwnedSlice(alloc);
}

test "hasHeader and headerValueIs: any case, trimmed, exact value, request line skipped" {
    const hdrs = "POST /x HTTP/1.1\r\nHost: localhost\r\ncontent-length : 5\r\nX-Custom:\tVal\r\nExpect: 1\r\nExpect: 100-continue\r\nX-Time: 12:30\r\n\r\n";
    try std.testing.expect(hasHeader(hdrs, "Content-Length"));
    try std.testing.expect(hasHeader(hdrs, "x-custom"));
    try std.testing.expect(!hasHeader(hdrs, "Content")); // a prefix is not the header
    try std.testing.expect(!hasHeader(hdrs, "Missing"));
    try std.testing.expect(!hasHeader("X-Custom: v HTTP/1.1\r\nHost: x\r\n", "X-Custom")); // first line is the request line
    try std.testing.expect(!hasHeader("GET / HTTP/1.1\r\nGarbageLine\r\n", "GarbageLine")); // no colon
    try std.testing.expect(!hasHeader("", "Host"));
    try std.testing.expect(headerValueIs(hdrs, "x-custom", "val"));
    try std.testing.expect(headerValueIs(hdrs, "Expect", "100-Continue")); // second occurrence matches
    try std.testing.expect(headerValueIs(hdrs, "X-Time", "12:30")); // colons after the first are value
    try std.testing.expect(!headerValueIs(hdrs, "X-Custom", "Va"));
    try std.testing.expect(!headerValueIs(hdrs, "X-Custom", "Valx"));
    try std.testing.expect(headerValueIs("GET / HTTP/1.1\r\nX-Custom: Val", "X-Custom", "Val")); // no trailing CRLF
}

fn escapedForTest(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendJsonEscaped(alloc, &out, s);
    return alloc.dupe(u8, out.items);
}

test "appendJsonEscaped: escapes, valid UTF-8 passes, invalid bytes become U+FFFD, round-trips" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "", "" },
        .{ "plain", "plain" },
        .{ "\"\\\n\r\t", "\\\"\\\\\\n\\r\\t" },
        .{ "\x00\x01\x08\x0c\x1f\x7f", "\\u0000\\u0001\\u0008\\u000c\\u001f\x7f" },
        .{ "\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80", "\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80" }, // é € 😀 pass through
        .{ "\xff", "\\ufffd" },
        .{ "\x80\x80", "\\ufffd\\ufffd" }, // stray continuations, one replacement each
        .{ "\xe2\x82", "\\ufffd\\ufffd" }, // truncated sequence at the end
        .{ "\xc3(", "\\ufffd(" }, // bad continuation: only the lead byte is replaced
        .{ "\xc0\x80", "\\ufffd\\ufffd" }, // overlong encoding is invalid
    };
    for (cases) |c| {
        const got = try escapedForTest(a, c[0]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
    // appends to what is already there
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "<<");
    try appendJsonEscaped(a, &out, "a\"b");
    try std.testing.expectEqualStrings("<<a\\\"b", out.items);
    // round trip: quoting the escaped form parses back to the original (valid UTF-8 inputs)
    for ([_][]const u8{ "", "a\"b\\c\nd\x01\x1f", "h\xc3\xa9llo \xe2\x82\xac \xf0\x9f\x98\x80" }) |orig| {
        const esc = try escapedForTest(a, orig);
        defer a.free(esc);
        const quoted = try std.mem.concat(a, u8, &.{ "\"", esc, "\"" });
        defer a.free(quoted);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, quoted, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(orig, parsed.value.string);
    }
}
