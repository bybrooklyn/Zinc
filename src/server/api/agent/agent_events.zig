//! A turn with tools, sent as it happens.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../http.zig");
const reqlog = @import("../status/reqlog.zig");
const fallbacks = @import("../status/fallbacks.zig");
const stream_decoder = @import("../../../engine/tokenizer/stream_decoder.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const zstats = @import("../status/stats.zig");
const chat_usage = @import("../formats/usage.zig").Chat;
pub const stops = @import("../../../engine/text_generation/choosing_words/stops.zig");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const agent = @import("agent.zig");
pub const loop = agent.loop;
const live_call = @import("../../live_call.zig");

/// Between the layers that read a picture: a keep-alive, and the end when the client left.
pub const Looking = struct {
    sink: loop.Sink,

    pub fn layer(ctx: *anyopaque) anyerror!void {
        const l: *Looking = @ptrCast(@alignCast(ctx));
        try @import("../../../operating_systems/shutdown.zig").chunkCheck(ctx);
        try l.sink.tick.?(l.sink.ctx);
    }
};

/// Between prefill chunks: a keep-alive, and how far it is.
pub const Reading = struct {
    sink: loop.Sink,
    lm: *const engine.Session,
    total: usize,
    said: usize = 0,
    fd: ?libc.fd_t = null,

    /// /stop, or the client gone, inside a chunk.
    pub fn look(ctx: *anyopaque) anyerror!void {
        const r: *Reading = @ptrCast(@alignCast(ctx));
        if (r.sink.isStopped()) return error.ClientDisconnected;
        if (r.fd) |f| try http.checkConnection(f);
    }

    pub fn chunk(ctx: *anyopaque) anyerror!void {
        const r: *Reading = @ptrCast(@alignCast(ctx));
        try r.sink.tick.?(r.sink.ctx);
        const at = if (r.lm.read_at > 0) r.lm.read_at else r.lm.st.pos;
        if (at <= r.said or at >= r.total) return;
        r.said = at;
        try r.sink.send(.{ .reading = .{ .done = at, .total = r.total } });
    }
};

pub const Live = struct {
    a: std.mem.Allocator,
    tok: *const bpe.Tokenizer,
    dec: stream_decoder.StreamDecoder,
    sink: loop.Sink,
    fd: ?libc.fd_t,
    ids: std.ArrayList(u32) = .empty,
    calls: std.ArrayList([]const u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    filt: stops.StopFilter,
    safe: std.ArrayList(u8) = .empty,
    end_think: ?u32 = null,
    reasoning: usize = 0,
    call_n: usize = 0, // tokens of the call being written
    writing: ?*live_call.Writing = null, // the web chat's view of it
    call_ids: std.ArrayList([]const u8) = .empty, // per call of `calls`, "" when not shown

    fn ping(ctx: *anyopaque) anyerror!void {
        const s: *loop.Sink = @ptrCast(@alignCast(ctx));
        try s.tick.?(s.ctx);
    }

    pub fn onToken(l: *Live, id: u32) !void {
        if (l.end_think) |e| {
            if (id == e) l.end_think = null else l.reasoning += 1;
        }
        // a silent stretch (a tool-call body is held until it ends): the sink's own tick,
        // at most once an interval -- a comment or ping on a stream, early headers then
        // whitespace for a buffered reply (Out.tick); never http.tickJson on a stream
        if (l.fd) |f| if (l.sink.tick != null and http.wireDue(f)) try ping(@ptrCast(&l.sink));
        try l.ids.append(l.a, id);
        l.text.clearRetainingCapacity();
        try l.tok.appendDecodedTokenMarked(l.a, &l.text, id);
        try l.filt.push(l.a, l.text.items, &l.safe);
        try l.dec.feed(l.safe.items, l, onEvent);
        if (l.dec.mode == .tool_call) {
            if (l.writing) |w| try w.feed(l.dec.tool_buf.items);
            if (l.call_n % 8 == 0) try l.sink.send(.{ .writing = .{ .tokens = l.call_n, .body = l.dec.tool_buf.items } });
            l.call_n += 1;
        } else l.call_n = 0;
        if (l.filt.hit != null) return error.StopSequence;
        if (l.sink.isStopped()) return error.StopSequence; // /stop: the loop cancels what follows
        if (shutdown.requested()) return error.ShuttingDown; // broken off: no client may take the half for the whole
        if (l.fd) |f| try http.checkConnection(f);
    }

    pub fn onEvent(l: *Live, ev: stream_decoder.Event) !void {
        switch (ev.kind) {
            .thinking => try l.sink.send(.{ .reasoning = ev.data }),
            .text => try l.sink.send(.{ .content = ev.data }),
            .tool_call => {
                try l.calls.append(l.a, try l.a.dupe(u8, ev.data));
                try l.call_ids.append(l.a, if (l.writing) |w| try w.done(ev.data) else "");
            },
            .stop => {},
        }
    }
};

const Timings = struct { prompt_n: usize = 0, cache_n: usize = 0, prompt_ms: f64 = 0, predicted_n: usize = 0, predicted_ms: f64 = 0, ttft_ms: ?f64 = null, fallbacks: fallbacks.Json(.names) = .{ .set = .{} } };

/// The turn's figures in llama.cpp's shape: prefill and decode over all steps; cache_n is
/// what the first step reused (later steps reuse everything by construction).
fn timingsOf(r: *const loop.Outcome) Timings {
    var t: Timings = .{ .fallbacks = .{ .set = fallbacks.ofReply() } };
    for (r.gens, 0..) |g, i| {
        if (i == 0) t.cache_n = g.reused;
        if (i == 0) if (g.ttft_ns) |ns| {
            t.ttft_ms = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
        };
        t.prompt_n += g.prompt -| g.reused;
        t.predicted_n += g.produced;
        t.prompt_ms += @as(f64, @floatFromInt(g.prompt_ns)) / std.time.ns_per_ms;
        t.predicted_ms += @as(f64, @floatFromInt(g.work_ns)) / std.time.ns_per_ms;
    }
    zstats.record(t.prompt_n, t.cache_n, t.prompt_ms, t.predicted_n, t.predicted_ms, t.ttft_ms);
    reqlog.timings(t.prompt_n, t.cache_n, t.prompt_ms, t.predicted_n, t.predicted_ms);
    reqlog.round(r.round.decode_ms, r.round.execute_ms, r.round.prefill_ms, r.round.next_token_ms);
    zstats.recordRound(.{ .decode_ms = r.round.decode_ms, .execute_ms = r.round.execute_ms, .prefill_ms = r.round.prefill_ms, .next_token_ms = r.round.next_token_ms });
    return t;
}

/// The turn as one reply: the first prompt, and every reply's own tokens (not the tools' results).
fn usageOf(r: *const loop.Outcome) chat_usage {
    var produced: usize = 0;
    var reasoning: usize = 0;
    for (r.gens) |g| {
        produced += g.produced;
        reasoning += g.reasoning;
    }
    const first: loop.Gen = if (r.gens.len > 0) r.gens[0] else .{ .prompt = 0, .reused = 0, .produced = 0 };
    return .of(first.prompt, first.reused, produced, reasoning);
}

const choice_open = "\"choices\":[{\"index\":0,\"delta\":";

/// What is known of a call before its end: the tool, its first parameter once that is
/// whole (a file's name, before the text for it), and the lines of the last one so far.
pub const Written = struct {
    name: []const u8 = "",
    what: []const u8 = "",
    lines: usize = 0,

    pub fn of(body: []const u8) Written {
        var w: Written = .{};
        const f = "<function=";
        const at = (std.mem.indexOf(u8, body, f) orelse return w) + f.len;
        const end = std.mem.indexOfScalarPos(u8, body, at, '>') orelse return w;
        w.name = body[at..end];
        const p = "<parameter=";
        const one = std.mem.indexOfPos(u8, body, end, p) orelse return w;
        const last = std.mem.lastIndexOf(u8, body, "\n" ++ p) orelse one;
        const text = (std.mem.indexOfPos(u8, body, last, ">\n") orelse return w) + 2;
        w.lines = std.mem.count(u8, body[text..], "\n") + @intFromBool(body.len > text);
        const from = (std.mem.indexOfPos(u8, body, one, ">\n") orelse return w) + 2;
        const to = std.mem.indexOfPos(u8, body, from, "\n</parameter>") orelse return w;
        const s = body[from..to];
        if (s.len <= 200 and std.unicode.utf8ValidateSlice(s) and std.mem.indexOfScalar(u8, s, '\n') == null) w.what = s;
        return w;
    }
};

/// The HTTP side of the sink.
pub const Out = struct {
    alloc: std.mem.Allocator,
    fd: libc.fd_t,
    stream: bool,
    calls: usize = 0,
    usage: bool = false, // stream_options.include_usage
    timings: bool = false, // and llama.cpp's timings chunk
    raw: bool = false, // reasoning_format "none": reasoning inline as <think>...</think>
    think_open: bool = false,
    headers: bool = false,
    zinc_events: bool = false,

    fn head(o: *Out) !void {
        if (o.headers or !o.stream) return;
        o.headers = true;
        try http.writeSseHeaders(o.fd);
        const role = try http.roleChunk(o.alloc, "}\n\n");
        defer o.alloc.free(role);
        try http.writeAll(o.fd, role);
    }

    pub fn text(o: *Out, field: []const u8, s: []const u8) !void {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(o.alloc);
        try b.appendSlice(o.alloc, http.chunkHead());
        try b.appendSlice(o.alloc, choice_open);
        try b.print(o.alloc, "{{\"{s}\":\"", .{field});
        try http.appendJsonEscaped(o.alloc, &b, s);
        try b.appendSlice(o.alloc, "\"},\"finish_reason\":null}]}\n\n");
        try http.writeAll(o.fd, b.items);
    }

    fn closeThink(o: *Out) !void {
        if (!o.think_open) return;
        o.think_open = false;
        try o.text("content", "</think>");
    }

    pub fn sink(o: *Out) loop.Sink {
        // approval asks ride the zinc events: a streamed opt-in turn can ask.
        return .{ .ctx = o, .f = f, .tick = tick, .can_ask = o.stream and o.zinc_events };
    }

    pub fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const o: *Out = @ptrCast(@alignCast(ctx));
        if (!o.stream) return;
        try o.head();
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(o.alloc);
        switch (ev) {
            .reasoning => |s| {
                if (!o.raw) return o.text("reasoning_content", s);
                if (!o.think_open) try o.text("content", "<think>");
                o.think_open = true;
                return o.text("content", s);
            },
            .content => |s| {
                try o.closeThink();
                return o.text("content", s);
            },
            .round_start, .round_end => {},
            // zinc's extension: only for a client that opted in to every built-in
            .zinc => |z| if (o.zinc_events) try b.print(o.alloc, "event: zinc\ndata: {s}\n\n", .{z}) else return,
            .reading => |x| if (o.zinc_events) try b.print(o.alloc, "event: zinc\ndata: {{\"type\":\"reading\",\"done\":{d},\"total\":{d}}}\n\n", .{ x.done, x.total }) else return,
            .writing => |x| if (o.zinc_events) {
                const c = Written.of(x.body);
                const rec = try std.json.Stringify.valueAlloc(o.alloc, .{ .type = "writing", .name = c.name, .what = c.what, .lines = c.lines, .tokens = x.tokens }, .{});
                defer o.alloc.free(rec);
                try b.print(o.alloc, "event: zinc\ndata: {s}\n\n", .{rec});
            } else return,
            .step, .answer_now, .zinc_progress => return,
            .client_call => |c| {
                try o.closeThink();
                try b.appendSlice(o.alloc, http.chunkHead());
                try b.appendSlice(o.alloc, choice_open);
                try b.print(o.alloc, "{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_zinc_{x}_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"", .{ o.calls, http.freshSeed(null), o.calls });
                try http.appendJsonEscaped(o.alloc, &b, c.name);
                try b.appendSlice(o.alloc, "\",\"arguments\":\"");
                try http.appendJsonEscaped(o.alloc, &b, c.arguments);
                try b.appendSlice(o.alloc, "\"}}]},\"finish_reason\":null}]}\n\n");
                o.calls += 1;
                reqlog.tool();
            },
        }
        try http.writeAll(o.fd, b.items);
    }

    pub fn tick(ctx: *anyopaque) anyerror!void {
        const o: *Out = @ptrCast(@alignCast(ctx));
        try http.checkConnection(o.fd);
        if (!o.stream) {
            try http.tickJson(o.fd);
            return;
        }
        try o.head();
        try http.writeAll(o.fd, ": keep-alive\n\n");
    }

    pub fn end(o: *Out, r: *const loop.Outcome) !void {
        var b: [512]u8 = undefined;
        try o.head();
        try o.closeThink();
        const t = timingsOf(r);
        if (o.timings) {
            const rid = try std.fmt.allocPrint(o.alloc, "chatcmpl-zinc-{x}", .{http.reply_id});
            defer o.alloc.free(rid);
            const rec = try std.json.Stringify.valueAlloc(o.alloc, .{ .id = rid, .object = "chat.completion.chunk", .created = http.created_at, .model = http.model_id, .choices = [0]u32{}, .timings = t }, .{});
            defer o.alloc.free(rec);
            try http.writeAll(o.fd, "data: ");
            try http.writeAll(o.fd, rec);
            try http.writeAll(o.fd, "\n\n");
        }
        try http.writeAll(o.fd, http.chunkHead());
        try http.writeAll(o.fd, choice_open);
        try http.writeAll(o.fd, try std.fmt.bufPrint(&b, "{{}},\"finish_reason\":\"{s}\"}}]}}\n\n", .{r.finish()}));
        if (o.usage) {
            try http.writeAll(o.fd, try std.fmt.bufPrint(&b, "{s}\"choices\":[],\"usage\":{f}}}\n\n", .{ http.chunkHead(), std.json.fmt(usageOf(r), .{}) }));
        }
        try http.writeAll(o.fd, "data: [DONE]\n\n");
    }

    pub fn reply(o: *Out, r: *const loop.Outcome) !void {
        const a = o.alloc;
        var calls: std.ArrayList(struct { id: []const u8, type: []const u8 = "function", function: loop.Call }) = .empty;
        defer calls.deinit(a);
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |x| a.free(x);
            ids.deinit(a);
        }
        for (r.client_calls, 0..) |c, i| {
            try ids.append(a, try std.fmt.allocPrint(a, "call_zinc_{x}_{d}", .{ http.freshSeed(null), i }));
            try calls.append(a, .{ .id = ids.items[i], .function = c });
        }
        const content = if (o.raw and r.reasoning.len > 0) try std.mem.concat(a, u8, &.{ "<think>", r.reasoning, "</think>", r.content }) else r.content;
        defer if (content.ptr != r.content.ptr) a.free(content);
        const msg: struct { role: []const u8 = "assistant", content: []const u8, reasoning_content: ?[]const u8 = null, tool_calls: ?@TypeOf(calls.items) = null } = .{
            .content = content,
            .reasoning_content = if (r.reasoning.len > 0 and !o.raw) r.reasoning else null,
            .tool_calls = if (calls.items.len > 0) calls.items else null,
        };
        const rid2 = try std.fmt.allocPrint(a, "chatcmpl-zinc-{x}", .{http.reply_id});
        defer a.free(rid2);
        const doc = try std.json.Stringify.valueAlloc(a, .{
            .id = rid2,
            .object = "chat.completion",
            .created = http.created_at,
            .model = http.model_id,
            .choices = .{.{ .index = 0, .message = msg, .finish_reason = r.finish() }},
            .usage = usageOf(r),
            .timings = timingsOf(r),
            .content_parts = r.content_parts,
            .zinc_tools = r.steps,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(doc);
        http.sendHttp(o.fd, "200 OK", "application/json", doc);
    }
};
