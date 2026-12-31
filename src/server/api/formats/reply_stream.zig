//! A whole reply as a stream of events, for OpenAI's and Anthropic's API.
const std = @import("std");
const stream_decoder = @import("../../../engine/tokenizer/stream_decoder.zig");
pub const responses = @import("responses.zig");
const grammar_req = @import("../../../engine/text_generation/answer_format/grammar_req.zig");
const reqlog = @import("../status/reqlog.zig");
const http = @import("../http.zig");
const reply_json = @import("reply_json.zig");
const live_stream = @import("live_stream.zig");
pub const model_id = http.model_id;
const startChunks = http.startChunks;
const chunkHead = http.chunkHead;
const roleChunk = http.roleChunk;
const parseToolCallAlloc = http.parseToolCallAlloc;
pub const appendJsonEscaped = reply_json.appendJsonEscaped;
pub const AntUsage = live_stream.AntUsage;

/// Format decoded Qwen4 output stream into OpenAI SSE chunks (data: {...}\n\n ... data: [DONE]\n\n).
pub fn formatOpenAiSse(alloc: std.mem.Allocator, raw_model_output: []const u8) ![]u8 {
    return formatOpenAiSseWithThinking(alloc, raw_model_output, false);
}

pub fn formatOpenAiSseWithThinking(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool) ![]u8 {
    return formatOpenAiSsePol(alloc, raw_model_output, thinking, .{});
}

pub fn formatOpenAiSsePol(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool, pol: grammar_req.ToolPolicy) ![]u8 {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        pol: grammar_req.ToolPolicy,
        out: std.ArrayList(u8) = .empty,
        tool_idx: usize = 0,
        fn cb(self: *@This(), ev: stream_decoder.Event) !void {
            switch (ev.kind) {
                .thinking => {
                    try self.out.appendSlice(self.alloc, chunkHead());
                    try self.out.appendSlice(self.alloc, "\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, ev.data);
                    try self.out.appendSlice(self.alloc, "\"},\"finish_reason\":null}]}\n\n");
                },
                .text => {
                    try self.out.appendSlice(self.alloc, chunkHead());
                    try self.out.appendSlice(self.alloc, "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, ev.data);
                    try self.out.appendSlice(self.alloc, "\"},\"finish_reason\":null}]}\n\n");
                },
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.tool_idx > 0) return;
                    const tc = try parseToolCallAlloc(self.alloc, ev.data);
                    defer tc.deinit(self.alloc);
                    var buf: [384]u8 = undefined;
                    const head = std.fmt.bufPrint(&buf, "{s}\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_zinc_{x}_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"", .{ chunkHead(), self.tool_idx, responses.newId(), self.tool_idx }) catch return;
                    self.tool_idx += 1;
                    reqlog.tool();
                    try self.out.appendSlice(self.alloc, head);
                    try appendJsonEscaped(self.alloc, &self.out, tc.name);
                    try self.out.appendSlice(self.alloc, "\",\"arguments\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, tc.arguments);
                    try self.out.appendSlice(self.alloc, "\"}}]},\"finish_reason\":null}]}\n\n");
                },
                .stop => {},
            }
        }
    };

    var dec = stream_decoder.StreamDecoder.initWithThinking(alloc, thinking);
    defer dec.deinit();
    var ctx = Ctx{ .alloc = alloc, .pol = pol };
    errdefer ctx.out.deinit(alloc);
    startChunks();
    const role = try roleChunk(alloc, "}\n\n");
    defer alloc.free(role);
    try ctx.out.appendSlice(alloc, role);
    try dec.feed(raw_model_output, &ctx, Ctx.cb);
    try dec.flush(&ctx, Ctx.cb);

    const finish = if (ctx.tool_idx > 0) "tool_calls" else if (http.reply_truncated or dec.cut_tool) "length" else "stop";
    try ctx.out.appendSlice(alloc, chunkHead());
    try ctx.out.appendSlice(alloc, "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"");
    try ctx.out.appendSlice(alloc, finish);
    try ctx.out.appendSlice(alloc, "\"}]}\n\ndata: [DONE]\n\n");
    return ctx.out.toOwnedSlice(alloc);
}

/// Format decoded Qwen4 output stream into Anthropic Messages SSE events.
pub fn formatAnthropicSse(alloc: std.mem.Allocator, raw_model_output: []const u8) ![]u8 {
    return formatAnthropicSseWithThinking(alloc, raw_model_output, false);
}

pub fn formatAnthropicSseWithThinking(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool) ![]u8 {
    return formatAnthropicSsePol(alloc, raw_model_output, thinking, .{});
}

pub fn formatAnthropicSsePol(alloc: std.mem.Allocator, raw_model_output: []const u8, thinking: bool, pol: grammar_req.ToolPolicy) ![]u8 {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        pol: grammar_req.ToolPolicy,
        out: std.ArrayList(u8) = .empty,
        block_idx: usize = 0,
        saw_tool: bool = false,
        fn cb(self: *@This(), ev: stream_decoder.Event) !void {
            var idx_buf: [16]u8 = undefined;
            const idx_s = std.fmt.bufPrint(&idx_buf, "{d}", .{self.block_idx}) catch "0";
            switch (ev.kind) {
                .thinking => {
                    try self.out.appendSlice(self.alloc, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, ev.data);
                    try self.out.appendSlice(self.alloc, "\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"delta\":{\"type\":\"signature_delta\",\"signature\":\"zinc\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, "}\n\n");
                    self.block_idx += 1;
                },
                .text => {
                    try self.out.appendSlice(self.alloc, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"delta\":{\"type\":\"text_delta\",\"text\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, ev.data);
                    try self.out.appendSlice(self.alloc, "\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, "}\n\n");
                    self.block_idx += 1;
                },
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.saw_tool) return;
                    reqlog.tool();
                    self.saw_tool = true;
                    const tc = try parseToolCallAlloc(self.alloc, ev.data);
                    defer tc.deinit(self.alloc);
                    try self.out.appendSlice(self.alloc, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_zinc_");
                    try self.out.print(self.alloc, "{x}_{s}", .{ responses.newId(), idx_s });
                    try self.out.appendSlice(self.alloc, "\",\"name\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, tc.name);
                    try self.out.appendSlice(self.alloc, "\",\"input\":{}}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, ",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"");
                    try appendJsonEscaped(self.alloc, &self.out, tc.arguments);
                    try self.out.appendSlice(self.alloc, "\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":");
                    try self.out.appendSlice(self.alloc, idx_s);
                    try self.out.appendSlice(self.alloc, "}\n\n");
                    self.block_idx += 1;
                },
                .stop => {},
            }
        }
    };

    var dec = stream_decoder.StreamDecoder.initWithThinking(alloc, thinking);
    defer dec.deinit();
    var ctx = Ctx{ .alloc = alloc, .pol = pol };
    errdefer ctx.out.deinit(alloc);
    startChunks();
    try ctx.out.print(alloc, "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_zinc_{x}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"" ++ model_id ++ "\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{{\"input_tokens\":0,\"output_tokens\":0}}}}}}\n\n", .{http.reply_id});
    try dec.feed(raw_model_output, &ctx, Ctx.cb);
    try dec.flush(&ctx, Ctx.cb);

    const stop_reason = if (ctx.saw_tool) "tool_use" else if (http.reply_truncated or dec.cut_tool) "max_tokens" else if (http.reply_stop != null) "stop_sequence" else "end_turn";
    try ctx.out.print(alloc, "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\",\"stop_sequence\":{f}}},\"usage\":{f}}}\n\nevent: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n", .{
        stop_reason, std.json.fmt(if (std.mem.eql(u8, stop_reason, "stop_sequence")) http.reply_stop else null, .{}), AntUsage{ .u = http.reply_usage },
    });
    return ctx.out.toOwnedSlice(alloc);
}
