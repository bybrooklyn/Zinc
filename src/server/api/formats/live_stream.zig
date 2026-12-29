//! A reply sent while it is written, as each API wants its events.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const stream_decoder = @import("../../../engine/tokenizer/stream_decoder.zig");
pub const responses = @import("responses.zig");
pub const stops = @import("../../../engine/text_generation/choosing_words/stops.zig");
const zstats = @import("../status/stats.zig");
const grammar_req = @import("../../../engine/text_generation/answer_format/grammar_req.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
pub const shutdown = @import("../../../operating_systems/shutdown.zig");
const chat_usage = @import("usage.zig").Chat;
const reqlog = @import("../status/reqlog.zig");
const fallbacks = @import("../status/fallbacks.zig");
const http = @import("../http.zig");
const reply_json = @import("reply_json.zig");
const request_settings = @import("../request_settings.zig");
const prompt_tokens_zig = @import("../prompt_tokens.zig");
const keep_waiting = @import("../keep_waiting.zig");
pub const model_id = http.model_id;
pub const startChunks = http.startChunks;
pub const chunkHead = http.chunkHead;
pub const roleChunk = http.roleChunk;
const noteRate = http.noteRate;
const cutShort = http.cutShort;
pub const KeepAlive = http.KeepAlive;
const setHook = http.setHook;
pub const parseToolCallAlloc = http.parseToolCallAlloc;
const isValidJsonObject = reply_json.isValidJsonObject;
pub const appendJsonEscaped = reply_json.appendJsonEscaped;
pub const writeAll = http.writeAll;
pub const tickSse = keep_waiting.tickSse;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const Prompt = prompt_tokens_zig.Prompt;
const writeSseHeaders = http.writeSseHeaders;
const checkConnection = http.checkConnection;
pub const owes = http.owes;

pub fn streamLiveResponses(fd: libc.fd_t, alloc: std.mem.Allocator, lm: *engine.Session, tok: *const bpe.Tokenizer, prompt: Prompt, gp: ReqGenParams, namespaces: []const []const u8) !void {
    if (!prompt.headers_sent) try writeSseHeaders(fd);
    const Sink = struct {
        fd: libc.fd_t,
        pub fn write(self: @This(), data: []const u8) !void {
            try writeAll(self.fd, data);
        }
    };
    const Em = responses.Emitter(Sink);
    const Live = struct {
        em: Em,
        tok: *const bpe.Tokenizer,
        dec: stream_decoder.StreamDecoder,
        filt: stops.StopFilter = .{ .stops = &.{} },
        safe: std.ArrayList(u8) = .empty,
        end_think: ?u32 = null,
        reasoning: usize = 0,
        ended: bool = false, // single_call: a second call arrived; end there
        out_started: std.atomic.Value(bool) = .init(false), // an output item has begun (F5)
        fn onEvent(self: *@This(), ev: stream_decoder.Event) !void {
            self.out_started.store(true, .release);
            if (ev.kind == .tool_call) {
                if (self.em.pol.no_tools) return;
                if (self.em.pol.single_call and self.em.calls > 0) {
                    self.ended = true;
                    return;
                }
            }
            try self.em.onEvent(ev);
        }
        fn onToken(self: *@This(), id: u32) !void {
            if (self.end_think) |e| {
                if (id == e) self.end_think = null else self.reasoning += 1;
            }
            if (shutdown.requested()) return error.ShuttingDown;
            var tmp: std.ArrayList(u8) = .empty;
            defer tmp.deinit(self.em.alloc);
            try self.tok.appendDecodedTokenMarked(self.em.alloc, &tmp, id);
            try self.filt.push(self.em.alloc, tmp.items, &self.safe);
            try self.dec.feed(self.safe.items, self, onEvent);
            if (self.filt.hit != null or self.ended) return error.StopSequence;
            try tickSse(self.em.sink.?.fd, .responses);
            try checkConnection(self.em.sink.?.fd);
        }
    };
    var live: Live = .{
        .em = .{ .alloc = alloc, .sink = .{ .fd = fd }, .tools = http.request_tools, .namespaces = namespaces, .id = responses.newId(), .model = model_id, .pol = .{ .no_tools = gp.no_tools, .single_call = gp.single_call } },
        .tok = tok,
        .dec = stream_decoder.StreamDecoder.initWithThinking(alloc, prompt.thinking),
        .filt = .{ .stops = gp.stops },
        .end_think = if (prompt.thinking) tok.special_to_id.get("</think>") else null,
    };
    defer live.em.deinit();
    defer live.dec.deinit();
    defer live.filt.deinit(alloc);
    defer live.safe.deinit(alloc);
    const ka: KeepAlive = .{ .fd = fd, .api = .responses, .resp_id = live.em.id, .seq = &live.em.seq, .out_started = &live.out_started };
    setHook(lm, &ka);
    defer lm.st.chunk_hook = null;
    try live.em.begin();
    var meas: engine.Session.GenerationUsage = .{ .begin_ns = engine.Session.monoNs() };
    lm.generation_usage = &meas;
    defer lm.generation_usage = null;
    defer logUsage(meas, prompt.ids.len, lm);
    const produced = try lm.generateStream(alloc, prompt.ids, gp.max_tokens, tok.special_to_id.get("<|im_end|>"), gp.sample, &live, Live.onToken);
    live.em.truncated = cutShort(lm) and !live.ended;
    // a trailing second call (in the held-back tail) still ends it; the flag is moot now
    try live.dec.feed(live.filt.rest(), &live, Live.onEvent);
    try live.dec.flush(&live, Live.onEvent);
    owes(live.em.calls > 0);
    const final = try live.em.finish(.{ .input = prompt.ids.len, .cached = lm.reused_tokens, .output = produced, .reasoning = live.reasoning });
    alloc.free(final);
}

/// The request line's figures from a reply's usage (reqlog.zig).
pub fn logUsage(u: engine.Session.GenerationUsage, total: usize, lm: *const engine.Session) void {
    noteRate(u); // every API path: the thinking time cap reads it
    const c = ChatTimings.cachedOf(lm);
    if (lm.runner == null) reqlog.source(lm.reuse_src); // serial serving; the scheduler's lane sets it
    const ms = std.time.ns_per_ms;
    reqlog.timings(total -| c.reused, c.reused, @as(f64, @floatFromInt(u.prompt_ns)) / ms, u.tokens, @as(f64, @floatFromInt(u.work_ns)) / ms);
}

/// llama.cpp's timings, plus restored_n/restore_ms (of cache_n, tokens read back from a
/// saved conversation) and total_ms (request in to reply done: a UI notifies on it).
pub const ChatTimings = struct {
    prompt_n: usize,
    cache_n: usize,
    prompt_ms: f64,
    predicted_n: usize,
    predicted_ms: f64,
    restored_n: usize,
    restore_ms: f64,
    total_ms: f64,
    ttft_ms: ?f64,
    fallbacks: fallbacks.Json(.names), // what made it slower or less exact than it could be

    pub const Cached = struct { reused: usize = 0, restored: usize = 0, restore_ns: u64 = 0 };

    pub fn cachedOf(lm: *const engine.Session) Cached {
        return .{ .reused = lm.reused_tokens, .restored = lm.restored_tokens, .restore_ns = lm.restore_ns };
    }

    pub fn measure(usage: engine.Session.GenerationUsage, total: usize, c: Cached) ChatTimings {
        const ms = std.time.ns_per_ms;
        const t: ChatTimings = .{
            .prompt_n = total -| c.reused,
            .cache_n = c.reused,
            .prompt_ms = @as(f64, @floatFromInt(usage.prompt_ns)) / ms,
            .predicted_n = usage.tokens,
            .predicted_ms = @as(f64, @floatFromInt(usage.work_ns)) / ms,
            .restored_n = c.restored,
            .restore_ms = @as(f64, @floatFromInt(c.restore_ns)) / ms,
            .total_ms = if (usage.begin_ns == 0) 0 else @as(f64, @floatFromInt(engine.Session.monoNs() -| usage.begin_ns)) / ms,
            .ttft_ms = if (usage.ttftNs()) |ns| @as(f64, @floatFromInt(ns)) / ms else null,
            .fallbacks = .{ .set = fallbacks.ofReply() },
        };
        zstats.record(t.prompt_n, t.cache_n, t.prompt_ms, t.predicted_n, t.predicted_ms, t.ttft_ms);
        return t;
    }
};

pub fn streamLiveOpenAi(fd: libc.fd_t, alloc: std.mem.Allocator, lm: *engine.Session, tok: *const bpe.Tokenizer, prompt: Prompt, gp: ReqGenParams) !void {
    startChunks();
    if (!prompt.headers_sent) try writeSseHeaders(fd);
    const ka: KeepAlive = .{ .fd = fd, .api = .openai };
    setHook(lm, &ka);
    defer lm.st.chunk_hook = null;
    const prompt_ids = prompt.ids;
    const stop_id = tok.special_to_id.get("<|im_end|>");

    const LiveCtx = struct {
        fd: libc.fd_t,
        alloc: std.mem.Allocator,
        tok: *const bpe.Tokenizer,
        dec: stream_decoder.StreamDecoder,
        filt: stops.StopFilter = .{ .stops = &.{} },
        safe: std.ArrayList(u8) = .empty,
        tool_idx: usize = 0,
        pol: grammar_req.ToolPolicy = .{},
        ended: bool = false, // single_call: a second call arrived; end there
        chunk_end: []const u8,
        lm: *engine.Session,
        prompt_len: usize,
        timings_per_token: bool,
        raw_reasoning: bool,
        reasoning_open: bool = false,
        end_think: ?u32, // null: not thinking (any more)
        reasoning: usize = 0,

        fn emitTiming(self: *@This()) !void {
            const stats = ChatTimings.measure(self.lm.generation_usage.?.*, self.prompt_len, ChatTimings.cachedOf(self.lm));
            const id_buf = try std.fmt.allocPrint(self.alloc, "chatcmpl-zinc-{x}", .{http.reply_id});
            defer self.alloc.free(id_buf);
            const record = try std.json.Stringify.valueAlloc(self.alloc, .{ .id = id_buf, .object = "chat.completion.chunk", .created = http.created_at, .model = model_id, .choices = [0]u32{}, .timings = stats }, .{});
            defer self.alloc.free(record);
            try writeAll(self.fd, "data: ");
            try writeAll(self.fd, record);
            try writeAll(self.fd, "\n\n");
        }

        fn emitText(self: *@This(), field: []const u8, text: []const u8) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.alloc);
            try buf.appendSlice(self.alloc, chunkHead());
            try buf.appendSlice(self.alloc, "\"choices\":[{\"index\":0,\"delta\":{\"");
            try buf.appendSlice(self.alloc, field);
            try buf.appendSlice(self.alloc, "\":\"");
            try appendJsonEscaped(self.alloc, &buf, text);
            try buf.appendSlice(self.alloc, "\"},\"finish_reason\":null}]");
            try buf.appendSlice(self.alloc, self.chunk_end);
            try writeAll(self.fd, buf.items);
        }

        fn closeReasoning(self: *@This()) !void {
            if (!self.reasoning_open) return;
            self.reasoning_open = false;
            try self.emitText("content", "</think>");
        }
        fn onEvent(self: *@This(), ev: stream_decoder.Event) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.alloc);
            switch (ev.kind) {
                .thinking => {
                    if (!self.raw_reasoning) return self.emitText("reasoning_content", ev.data);
                    if (!self.reasoning_open) {
                        try self.emitText("content", "<think>");
                        self.reasoning_open = true;
                    }
                    try self.emitText("content", ev.data);
                },
                .text => {
                    try self.closeReasoning();
                    try self.emitText("content", ev.data);
                },
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.tool_idx > 0) {
                        self.ended = true;
                        return;
                    }
                    try self.closeReasoning();
                    const tc = try parseToolCallAlloc(self.alloc, ev.data);
                    defer tc.deinit(self.alloc);
                    var hbuf: [384]u8 = undefined;
                    const head = std.fmt.bufPrint(&hbuf, "{s}\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_zinc_{x}_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"", .{ chunkHead(), self.tool_idx, responses.newId(), self.tool_idx }) catch return;
                    self.tool_idx += 1;
                    reqlog.tool();
                    try buf.appendSlice(self.alloc, head);
                    try appendJsonEscaped(self.alloc, &buf, tc.name);
                    try buf.appendSlice(self.alloc, "\",\"arguments\":\"");
                    try appendJsonEscaped(self.alloc, &buf, tc.arguments);
                    try buf.appendSlice(self.alloc, "\"}}]},\"finish_reason\":null}]");
                    try buf.appendSlice(self.alloc, self.chunk_end);
                    try writeAll(self.fd, buf.items);
                },
                .stop => {},
            }
        }
        fn onToken(self: *@This(), id: u32) !void {
            if (self.end_think) |e| {
                if (id == e) self.end_think = null else self.reasoning += 1;
            }
            if (shutdown.requested()) return error.ShuttingDown;
            var tmp: std.ArrayList(u8) = .empty;
            defer tmp.deinit(self.alloc);
            try self.tok.appendDecodedTokenMarked(self.alloc, &tmp, id);
            try self.filt.push(self.alloc, tmp.items, &self.safe);
            try self.dec.feed(self.safe.items, self, onEvent);
            if (self.filt.hit != null or self.ended) return error.StopSequence;
            if (self.timings_per_token) try self.emitTiming();
            try tickSse(self.fd, .openai);
            try checkConnection(self.fd);
        }
    };

    const chunk_end = if (gp.include_usage) ",\"usage\":null}\n\n" else "}\n\n";
    const role = try roleChunk(alloc, chunk_end);
    defer alloc.free(role);
    try writeAll(fd, role);
    var ctx = LiveCtx{
        .fd = fd,
        .alloc = alloc,
        .tok = tok,
        .dec = stream_decoder.StreamDecoder.initWithThinking(alloc, prompt.thinking),
        .filt = .{ .stops = gp.stops },
        .chunk_end = chunk_end,
        .lm = lm,
        .prompt_len = prompt_ids.len,
        .timings_per_token = gp.timings_per_token,
        .raw_reasoning = gp.raw_reasoning,
        .end_think = if (prompt.thinking) tok.special_to_id.get("</think>") else null,
        .pol = .{ .no_tools = gp.no_tools, .single_call = gp.single_call },
    };
    defer ctx.filt.deinit(alloc);
    defer ctx.safe.deinit(alloc);
    defer ctx.dec.deinit();
    var usage: engine.Session.GenerationUsage = .{ .begin_ns = engine.Session.monoNs() };
    lm.generation_usage = &usage;
    defer lm.generation_usage = null;
    defer logUsage(usage, prompt_ids.len, lm);
    if (lm.generateStream(alloc, prompt_ids, gp.max_tokens, stop_id, gp.sample, &ctx, LiveCtx.onToken)) |_| {
        http.reply_truncated = cutShort(lm);
    } else |err| {
        if (err != error.StopSequence) return err;
        http.reply_truncated = false;
    }
    try ctx.dec.feed(ctx.filt.rest(), &ctx, LiveCtx.onEvent);
    try ctx.dec.flush(&ctx, LiveCtx.onEvent);
    try ctx.closeReasoning();
    // a choices-less chunk only for clients that asked for one (llama.cpp's web UI sends
    // timings_per_token for its tokens/s)
    if (gp.include_usage or gp.timings_per_token) try ctx.emitTiming();

    const finish = if (ctx.tool_idx > 0) "tool_calls" else if (http.reply_truncated or ctx.dec.cut_tool) "length" else "stop";
    owes(ctx.tool_idx > 0);
    const chunk_head = chunkHead();
    var end_buf: [512]u8 = undefined;
    const end_msg = try std.fmt.bufPrint(&end_buf, "{s}\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]{s}", .{ chunk_head, finish, chunk_end });
    try writeAll(fd, end_msg);
    if (gp.include_usage) {
        const u = chat_usage.of(prompt_ids.len, lm.reused_tokens, usage.tokens, ctx.reasoning);
        const usage_msg = try std.fmt.bufPrint(&end_buf, "{s}\"choices\":[],\"usage\":{f},\"decode_time_ns\":{d}}}\n\n", .{ chunk_head, std.json.fmt(u, .{}), usage.decodeNs() });
        try writeAll(fd, usage_msg);
    }
    try writeAll(fd, "data: [DONE]\n\n");
}

pub fn streamLiveAnthropic(fd: libc.fd_t, alloc: std.mem.Allocator, lm: *engine.Session, tok: *const bpe.Tokenizer, prompt: Prompt, gp: ReqGenParams) !void {
    startChunks();
    if (!prompt.headers_sent) try writeSseHeaders(fd);
    const ka: KeepAlive = .{ .fd = fd, .api = .anthropic };
    setHook(lm, &ka);
    defer lm.st.chunk_hook = null;
    // SDK stream helpers read usage from message_start, then message_delta's (which has the
    // input figures too: what the cache served is known only after the prefill)
    var ms_buf: [512]u8 = undefined;
    try writeAll(fd, std.fmt.bufPrint(&ms_buf, "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_zinc_{x}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"" ++ model_id ++ "\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{{\"input_tokens\":0,\"output_tokens\":0}}}}}}\n\n", .{http.reply_id}) catch unreachable);

    const prompt_ids = prompt.ids;
    const stop_id = tok.special_to_id.get("<|im_end|>");

    const LiveAnt = struct {
        fd: libc.fd_t,
        alloc: std.mem.Allocator,
        tok: *const bpe.Tokenizer,
        dec: stream_decoder.StreamDecoder,
        filt: stops.StopFilter = .{ .stops = &.{} },
        safe: std.ArrayList(u8) = .empty,
        block_idx: usize = 0,
        open: enum { none, thinking, text } = .none,
        saw_tool: bool = false,
        pol: grammar_req.ToolPolicy = .{},
        ended: bool = false, // single_call: a second call arrived; end there

        /// End the open thinking or text block, if any.
        fn close(self: *@This()) !void {
            if (self.open == .none) return;
            var b: [160]u8 = undefined;
            if (self.open == .thinking) { // clients expect a signature to hand back on later turns
                try writeAll(self.fd, std.fmt.bufPrint(&b, "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"signature_delta\",\"signature\":\"zinc\"}}}}\n\n", .{self.block_idx}) catch unreachable);
            }
            try writeAll(self.fd, std.fmt.bufPrint(&b, "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{self.block_idx}) catch unreachable);
            self.block_idx += 1;
            self.open = .none;
        }

        fn onEvent(self: *@This(), ev: stream_decoder.Event) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.alloc);
            switch (ev.kind) {
                .thinking, .text => {
                    const want: @TypeOf(self.open) = if (ev.kind == .thinking) .thinking else .text;
                    if (want == .text and self.open != .text and std.mem.trim(u8, ev.data, " \t\r\n").len == 0) return;
                    if (self.open != want) {
                        try self.close();
                        try buf.print(self.alloc, "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":", .{self.block_idx});
                        try buf.appendSlice(self.alloc, if (want == .thinking) "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" else "{\"type\":\"text\",\"text\":\"\"}}\n\n");
                        self.open = want;
                    }
                    try buf.print(self.alloc, "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":", .{self.block_idx});
                    try buf.appendSlice(self.alloc, if (want == .thinking) "{\"type\":\"thinking_delta\",\"thinking\":\"" else "{\"type\":\"text_delta\",\"text\":\"");
                    try appendJsonEscaped(self.alloc, &buf, ev.data);
                    try buf.appendSlice(self.alloc, "\"}}\n\n");
                    try writeAll(self.fd, buf.items);
                },
                .tool_call => {
                    if (self.pol.no_tools) return;
                    if (self.pol.single_call and self.saw_tool) {
                        self.ended = true;
                        return;
                    }
                    try self.close();
                    reqlog.tool();
                    self.saw_tool = true;
                    const tc = try parseToolCallAlloc(self.alloc, ev.data);
                    defer tc.deinit(self.alloc);
                    const safe_args = if (isValidJsonObject(self.alloc, tc.arguments)) tc.arguments else "{}";
                    var ib: [16]u8 = undefined;
                    const is = std.fmt.bufPrint(&ib, "{d}", .{self.block_idx}) catch "0";
                    try buf.appendSlice(self.alloc, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":");
                    try buf.appendSlice(self.alloc, is);
                    try buf.appendSlice(self.alloc, ",\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_zinc_");
                    try buf.print(self.alloc, "{x}_{s}", .{ responses.newId(), is });
                    try buf.appendSlice(self.alloc, "\",\"name\":\"");
                    try appendJsonEscaped(self.alloc, &buf, tc.name);
                    try buf.appendSlice(self.alloc, "\",\"input\":{}}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":");
                    try buf.appendSlice(self.alloc, is);
                    try buf.appendSlice(self.alloc, ",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"");
                    try appendJsonEscaped(self.alloc, &buf, safe_args);
                    try buf.appendSlice(self.alloc, "\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":");
                    try buf.appendSlice(self.alloc, is);
                    try buf.appendSlice(self.alloc, "}\n\n");
                    try writeAll(self.fd, buf.items);
                    self.block_idx += 1;
                },
                .stop => {},
            }
        }
        fn onToken(self: *@This(), id: u32) !void {
            if (shutdown.requested()) return error.ShuttingDown;
            var tmp: std.ArrayList(u8) = .empty;
            defer tmp.deinit(self.alloc);
            try self.tok.appendDecodedTokenMarked(self.alloc, &tmp, id);
            try self.filt.push(self.alloc, tmp.items, &self.safe);
            try self.dec.feed(self.safe.items, self, onEvent);
            if (self.filt.hit != null or self.ended) return error.StopSequence;
            try tickSse(self.fd, .anthropic);
            try checkConnection(self.fd);
        }
    };

    var ctx = LiveAnt{ .fd = fd, .alloc = alloc, .tok = tok, .dec = stream_decoder.StreamDecoder.initWithThinking(alloc, prompt.thinking), .filt = .{ .stops = gp.stops }, .pol = .{ .no_tools = gp.no_tools, .single_call = gp.single_call } };
    defer ctx.filt.deinit(alloc);
    defer ctx.safe.deinit(alloc);
    defer ctx.dec.deinit();
    var meas: engine.Session.GenerationUsage = .{ .begin_ns = engine.Session.monoNs() };
    lm.generation_usage = &meas;
    defer lm.generation_usage = null;
    defer logUsage(meas, prompt_ids.len, lm);
    const produced = try lm.generateStream(alloc, prompt_ids, gp.max_tokens, stop_id, gp.sample, &ctx, LiveAnt.onToken);
    http.reply_truncated = cutShort(lm) and !ctx.ended;
    try ctx.dec.feed(ctx.filt.rest(), &ctx, LiveAnt.onEvent);
    try ctx.dec.flush(&ctx, LiveAnt.onEvent);
    try ctx.close();

    const stop_reason = if (ctx.saw_tool) "tool_use" else if (http.reply_truncated or ctx.dec.cut_tool) "max_tokens" else if (ctx.filt.hit != null) "stop_sequence" else "end_turn";
    owes(ctx.saw_tool);
    var end: std.ArrayList(u8) = .empty;
    defer end.deinit(alloc);
    const u: AntUsage = .{ .u = .{ .input = prompt_ids.len, .cached = lm.reused_tokens, .output = produced } };
    try end.print(alloc, "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\",\"stop_sequence\":", .{stop_reason});
    if (ctx.filt.hit != null and std.mem.eql(u8, stop_reason, "stop_sequence")) {
        try end.append(alloc, '"');
        try appendJsonEscaped(alloc, &end, ctx.filt.hit.?);
        try end.append(alloc, '"');
    } else try end.appendSlice(alloc, "null");
    try end.print(alloc, "}},\"usage\":{f}}}\n\nevent: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n", .{u});
    try writeAll(fd, end.items);
}

/// Anthropic usage: input_tokens are the ones not read from a cache.
pub const AntUsage = struct {
    u: responses.Usage,
    pub fn format(a: AntUsage, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"input_tokens\":{d},\"cache_read_input_tokens\":{d},\"output_tokens\":{d}}}", .{ a.u.input -| a.u.cached, a.u.cached, a.u.output });
    }
};
