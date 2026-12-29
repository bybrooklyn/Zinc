//! Which address leads to what.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const chat = @import("../../engine/tokenizer/chat.zig");
const think_req = @import("formats/think_req.zig");
pub const repeat_guard = @import("../../engine/text_generation/choosing_words/repeat_guard.zig");
pub const stops = @import("../../engine/text_generation/choosing_words/stops.zig");
const ctx_limit = @import("status/ctx_limit.zig");
const chat_resp = @import("../../engine/tokenizer/chat_resp.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const agent = @import("agent/agent.zig");
const agent_api = @import("agent/agent_api.zig");
const access = @import("../access/access.zig");
const conv_store = @import("../chat_history/conv_store.zig");
const conv_api = @import("../chat_history/conv_api.zig");
const conv_turn = @import("../chat_history/conv_turn.zig");
const settings_api = @import("settings/settings_api.zig");
const prompt_srv = @import("agent/prompt_srv.zig");
const warm_prompt = @import("../../engine/prompt_processing/warm_prompt.zig");
const turn_mode = @import("agent/turn_mode.zig");
const capture_mod = @import("agent/capture.zig");
const friendly = @import("status/friendly_err.zig");
const reqlog = @import("status/reqlog.zig");
const http = @import("http.zig");
const headers = @import("headers.zig");
const server_state = @import("status/server_state.zig");
const chat_request = @import("chat_request.zig");
pub const verdict = http.verdict;
pub const resetEarlyHeaders = http.resetEarlyHeaders;
pub const paramError = http.paramError;
pub const applySample = http.applySample;
pub const genParams = http.genParams;
pub const planImages = http.planImages;
pub const tooManyWith = http.tooManyWith;
pub const encodeImages = http.encodeImages;
pub const ImageProgress = http.ImageProgress;
pub const wantsProgress = http.wantsProgress;
pub const promptIdsCapped = http.promptIdsCapped;
pub const ChatFailure = http.ChatFailure;
pub const reportChatFailure = http.reportChatFailure;
pub const streamLiveResponses = http.streamLiveResponses;
pub const streamLiveOpenAi = http.streamLiveOpenAi;
pub const streamLiveAnthropic = http.streamLiveAnthropic;
pub const serveStatic = http.serveStatic;
pub const serveFileDownload = http.serveFileDownload;
pub const ServerConfig = http.ServerConfig;
pub const constrain = http.constrain;
pub const unconstrain = http.unconstrain;
pub const reseed = http.reseed;
pub const thinkClock = http.thinkClock;
pub const nowMs = http.nowMs;
pub const hasModel = http.hasModel;
pub const sessionFor = http.sessionFor;
pub const frontFit = http.frontFit;
pub const doneWith = http.doneWith;
pub const peerOf = http.peerOf;
const no_key_body = http.no_key_body;
pub const sendHttp = http.sendHttp;
pub const sendHttpWith = http.sendHttpWith;
pub const streamOf = headers.streamOf;
const writeSseHeaders = http.writeSseHeaders;
pub const Response = http.Response;
pub const requestPath = headers.requestPath;
pub const contextSize = server_state.contextSize;
pub const visionOf = server_state.visionOf;
const objectOf = chat_request.objectOf;
const handleRequestWithSocket = chat_request.handleRequestWithSocket;
pub const toolsValue = chat_request.toolsValue;

pub fn jsonResponse(alloc: std.mem.Allocator, value: anytype) !Response {
    return .{
        .status = "200 OK",
        .content_type = "application/json",
        .body = try std.json.Stringify.valueAlloc(alloc, value, .{}),
    };
}

pub fn tokenize(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8) !Response {
    if (cfg.tokenizer) |tok| valid: {
        const body = std.mem.indexOf(u8, req, "\r\n\r\n") orelse break :valid;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, req[body + 4 ..], .{}) catch break :valid;
        defer parsed.deinit();
        if (parsed.value != .object) break :valid;
        // several texts at once: only how many tokens each has (`zn chat`'s /context)
        if (parsed.value.object.get("texts")) |l| {
            if (l != .array) break :valid;
            const counts = try alloc.alloc(usize, l.array.items.len);
            defer alloc.free(counts);
            for (l.array.items, counts) |s, *n| {
                if (s != .string or !std.unicode.utf8ValidateSlice(s.string)) break :valid;
                const ids = try tok.encode(alloc, s.string);
                defer alloc.free(ids);
                n.* = ids.len;
            }
            return jsonResponse(alloc, .{ .counts = counts });
        }
        const content = parsed.value.object.get("content") orelse break :valid;
        if (content != .string or !std.unicode.utf8ValidateSlice(content.string)) break :valid;
        const ids = try tok.encode(alloc, content.string);
        defer alloc.free(ids);
        return jsonResponse(alloc, .{ .tokens = ids });
    } else return .{
        .status = "503 Service Unavailable",
        .content_type = "application/json",
        .body = try alloc.dupe(u8, "{\"error\":{\"message\":\"No tokenizer loaded\"}}"),
    };
    return .{
        .status = "400 Bad Request",
        .content_type = "application/json",
        .body = try alloc.dupe(u8, "{\"error\":{\"message\":\"Expected a content string\"}}"),
    };
}

pub fn chatApi(req: []const u8) ?chat.Api {
    const routes = [_]struct { []const u8, chat.Api }{
        .{ "POST /v1/chat/completions", .openai },
        .{ "POST /v1/messages", .anthropic },
        .{ "POST /v1/responses", .responses },
    };
    for (routes) |r| {
        // a query string may follow (Claude Code sends /v1/messages?beta=true)
        if (std.mem.startsWith(u8, req, r[0]) and req.len > r[0].len and (req[r[0].len] == ' ' or req[r[0].len] == '?')) return r[1];
    }
    return null;
}

/// /zinc/pause, /zinc/resume, /zinc/power (idle_api.zig).
pub fn idleRoute(alloc: std.mem.Allocator, cfg: ServerConfig, line: []const u8) !?Response {
    const method = std.mem.sliceTo(line, ' ');
    const target = std.mem.sliceTo(line[@min(line.len, method.len + 1)..], ' ');
    const r = try @import("settings/idle_api.zig").handle(alloc, cfg.governor, method, std.mem.sliceTo(target, '?')) orelse return null;
    return .{ .status = r.status, .content_type = "application/json", .body = r.body };
}

/// /zinc/conversations (all but generating), /zinc/settings, /zinc/admin, /zinc/mcp.
pub fn zincRoutes(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, who: access.Caller) !?Response {
    const io = cfg.io orelse return null;
    const line = req[0 .. std.mem.indexOf(u8, req, "\r\n") orelse req.len];
    const method = std.mem.sliceTo(line, ' ');
    const target = std.mem.sliceTo(line[@min(line.len, method.len + 1)..], ' ');
    if (!std.mem.startsWith(u8, target, "/zinc/")) return null;
    const body = if (std.mem.indexOf(u8, req, "\r\n\r\n")) |o| req[o + 4 ..] else "";
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    if (cfg.conv_store) |st| {
        if (std.mem.eql(u8, method, "POST")) if (conv_api.split(std.mem.sliceTo(target, '?'))) |sp| if (std.mem.eql(u8, sp.rest, "/stop"))
            return try jsonResponse(alloc, .{ .stopped = conv_turn.stop(sp.id) });
        if (std.mem.eql(u8, method, "POST")) if (conv_api.split(std.mem.sliceTo(target, '?'))) |sp| if (std.mem.eql(u8, sp.rest, "/answer-now"))
            return try jsonResponse(alloc, .{ .answer_now = conv_turn.answerNow(sp.id) });
        if (std.mem.eql(u8, method, "DELETE")) if (conv_api.split(std.mem.sliceTo(target, '?'))) |sp| if (sp.rest.len == 0 and conv_store.validId(sp.id)) {
            const forget = @import("../chat_history/forget.zig");
            if (!forget.quiet(io, sp.id)) return .{ .status = "409 Conflict", .content_type = "application/json", .body = try alloc.dupe(u8, "{\"error\":{\"message\":\"a reply is being written in this conversation\"}}") };
            const mine = forget.of(a, cfg.tokenizer, st, sp.id) catch null; // (before it is gone; none: no such chat, said below)
            const r = (try conv_api.handle(a, st, method, target, body)).?;
            const m = mine orelse return .{ .status = r.status, .content_type = r.content_type, .body = try alloc.dupe(u8, r.body) };
            @import("../chat_history/compact_run.zig").forget(sp.id);
            return try jsonResponse(alloc, .{ .deleted = sp.id, .states = try forget.states(a, cfg, &m) });
        };
        if (try conv_api.handle(a, st, method, target, body)) |r| return .{ .status = r.status, .content_type = r.content_type, .body = try alloc.dupe(u8, r.body) };
    }
    const path = std.mem.sliceTo(target, '?');
    if (cfg.home) |h| if (try settings_api.handle(a, io, h, method, path, body, cfg.restart, who)) |r| {
        // a new prompt, tools switch or thinking level: warm the prefix new chats start with
        if (std.mem.eql(u8, method, "PUT") and std.mem.eql(u8, path, "/zinc/settings") and r.status[0] == '2') warm_prompt.kick(cfg);
        return .{ .status = r.status, .content_type = "application/json", .body = try alloc.dupe(u8, r.body) };
    };
    if (try prompt_srv.handle(a, cfg, method, path)) |r| return .{ .status = r.status, .content_type = "application/json", .body = try alloc.dupe(u8, r.body) };
    return null;
}

pub fn serveRequest(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: libc.fd_t) void {
    resetEarlyHeaders();
    reqlog.begin(req);
    http.reply_truncated = false;
    defer reqlog.end(http.reply_truncated);
    serveRequestInner(alloc, cfg, req, fd);
}

fn serveRequestInner(alloc: std.mem.Allocator, cfg: ServerConfig, req_in: []const u8, fd: libc.fd_t) void {
    // API turn (/v1/*): classify once (turn_mode.zig); harness features gate on it below.
    // The plain /v1 path renders the client's body as sent: no Zinc prompt, no runtime block.
    const api = chatApi(req_in);
    const req = req_in;
    var t_arena = std.heap.ArenaAllocator.init(alloc);
    defer t_arena.deinit();
    // a /v1 chat body is parsed once here, read-only, for the checks and the routing below
    // (connection() bounded its size and values; a refused peer never got this far)
    const doc: ?std.json.Value = if (api != null) turn_mode.bodyJson(t_arena.allocator(), req) else null;
    const turn = turn_mode.classifyWith(req, doc);
    const feats = turn_mode.features(turn);
    // a Tailscale device without the key chats; Zinc's tools and harness mode need it
    if (api != null and (turn.mode == .harness or turn.tools == .all)) switch (access.toolsVerdict(cfg.api_key, peerOf(cfg, fd), req)) {
        .ok => {},
        .no_key => return sendHttp(fd, "403 Forbidden", "application/json", no_key_body),
        else => {
            const f = ChatFailure.init(api.?, "401 Unauthorized", "authentication_error", "authentication_error", "from a Tailscale device, Zinc's tools and harness mode need the API key");
            return sendHttp(fd, f.status, "application/json", f.body);
        },
    };
    if (api) |a| if (paramError(objectOf(doc))) |e| return reportChatFailure(fd, a, e, false, null);
    if (api == .openai and hasModel(cfg) and cfg.tokenizer != null and verdict(cfg, req, fd) == .ok and agent.wantsTurn(cfg, turn)) return agent.serve(alloc, cfg, req, fd);
    if (api != null and hasModel(cfg) and cfg.tokenizer != null and verdict(cfg, req, fd) == .ok and agent_api.wantsWith(t_arena.allocator(), cfg, turn, doc, api.?)) return agent_api.serve(alloc, cfg, req, fd, api.?);
    if (api != null and hasModel(cfg) and cfg.tokenizer != null and
        verdict(cfg, req, fd) == .ok and streamOf(doc))
    {
        const tok = cfg.tokenizer.?;
        const api_now = api.?;
        const body_off = std.mem.indexOf(u8, req, "\r\n\r\n");
        const req_body = if (body_off) |o| req[o + 4 ..] else "";
        var tools_arena = std.heap.ArenaAllocator.init(alloc);
        defer tools_arena.deinit();
        const req_root = objectOf(doc);
        http.request_tools = toolsValue(tools_arena.allocator(), api_now, req_root);
        defer http.request_tools = null;
        var prompt = promptIdsCapped(alloc, tok, api.?, req_body, cfg.chat, @max(contextSize(cfg), 1)) catch |err| {
            reportChatFailure(fd, api.?, err, false, null);
            return;
        };
        defer prompt.deinit(alloc);
        if (cfg.capture_dir) |cd| if (cfg.io) |cio| blk2: {
            var ca = std.heap.ArenaAllocator.init(alloc);
            defer ca.deinit();
            capture_mod.capture(cio, ca.allocator(), cd, req, prompt.rendered);
            break :blk2 {};
        };
        var plan = planImages(alloc, cfg, tok, &prompt) catch |err| {
            reportChatFailure(fd, api.?, err, false, null);
            return;
        };
        defer if (plan) |*p| p.deinit(alloc);
        // too long is a 400 before the stream starts (the UI shows no error chunk)
        if (plan) |p| if (tooManyWith(cfg, &prompt, p)) {
            reportChatFailure(fd, api_now, error.ContextTooLong, false, null);
            return;
        };
        // an encode takes seconds (minutes on the CPU): headers first, then progress
        var prog: ImageProgress = .{ .ka = .{ .fd = fd, .api = api_now }, .progress = api_now == .openai and wantsProgress(req_root), .t0 = nowMs() };
        if (plan) |p| if (p.work() > 0) {
            writeSseHeaders(fd) catch return;
            prompt.headers_sent = true;
            prog.total = visionOf(cfg).?.c.depth * p.ones.len;
            ImageProgress.f(&prog) catch return; // at once: the client sees the stream start
        };
        const hs = prompt.headers_sent;
        const hook: ?engine.Hook = if (hs) .{ .ctx = &prog, .f = ImageProgress.layer } else null;
        var vis: ?engine.vision_input.Out = if (plan) |*p| encodeImages(alloc, cfg, tok, &prompt, p, hook) catch |err| {
            reportChatFailure(fd, api.?, err, hs, null);
            return;
        } else null;
        defer if (vis) |*o| o.deinit(alloc);
        const room = ctx_limit.budget(req_root, prompt.ids.len, contextSize(cfg)) catch |err| {
            reportChatFailure(fd, api.?, err, hs, null);
            return;
        };
        const lm = sessionFor(cfg, prompt.ids, if (vis) |o| o.images else &.{}) catch |err| {
            reportChatFailure(fd, api.?, err, hs, null);
            return;
        };
        defer doneWith(cfg);
        defer lm.images = &.{};
        if (prompt.ids.len == 0 or prompt.ids.len >= lm.max_context) {
            friendly.size = .{ .prompt = prompt.ids.len, .most = lm.max_context - 1 };
            reportChatFailure(fd, api.?, if (prompt.ids.len == 0) error.EmptyPrompt else error.ContextTooLong, hs, null);
            return;
        }
        var gp = genParams(req_root, cfg.max_tokens, cfg.default_sample);
        gp.sample = applySample(gp.sample, cfg.default_sample, prompt.thinking, http.request_tools != null, feats);
        if (room) |b| gp.max_tokens = @min(gp.max_tokens, b);
        var stop_buf: [stops.max_stops][]const u8 = undefined;
        if (req_root) |r| gp.stops = stops.parse(r, &stop_buf) catch |err| {
            reportChatFailure(fd, api.?, err, hs, null);
            return;
        };
        reseed(cfg, lm, gp.seed);
        lm.stops = .{ .tok = tok, .list = gp.stops };
        defer lm.stops = .{};
        const active = constrain(alloc, cfg, lm, tok, api_now, req_root, prompt.thinking) catch |err| {
            reportChatFailure(fd, api_now, err, hs, lm.last_fit);
            return;
        };
        defer unconstrain(alloc, lm, active);
        var think = think_req.budgetFor(tools_arena.allocator(), tok, req_root, prompt.thinking, turn, thinkClock()) catch |err| {
            reportChatFailure(fd, api_now, err, hs, lm.last_fit);
            return;
        };
        lm.think = if (think) |*b| b else null;
        defer lm.think = null;
        lm.once = gp.once;
        lm.chat = gp.chat;
        defer lm.once = false;
        lm.guard_repeat = feats.repeat_guard; // a looping reply ends with finish length
        lm.guard_skip = repeat_guard.toolSpan(tok); // a tool call's body is never cut
        defer lm.guard_repeat = false;
        // Both stream handlers write headers before any fallible generation work.
        (switch (api.?) {
            .openai => streamLiveOpenAi(fd, alloc, lm, tok, prompt, gp),
            .anthropic => streamLiveAnthropic(fd, alloc, lm, tok, prompt, gp),
            .responses => streamLiveResponses(fd, alloc, lm, tok, prompt, gp, chat_resp.namespaces(tools_arena.allocator(), req_root orelse .empty) catch &.{}),
        }) catch |err| reportChatFailure(fd, api.?, err, true, lm.last_fit);
        return;
    }
    if (conv_turn.route(req)) |r| if (verdict(cfg, req, fd) == .ok) return conv_turn.serve(alloc, cfg, req, fd, r.kind, r.id);
    if (@import("../chat_history/draft.zig").route(req)) |id| if (verdict(cfg, req, fd) == .ok) return @import("../chat_history/draft.zig").serve(alloc, cfg, req, fd, id);
    if (std.mem.startsWith(u8, req, "GET ")) if (conv_api.split(std.mem.sliceTo(requestPath(req), '?'))) |sp| if (std.mem.eql(u8, sp.rest, "/stream") and verdict(cfg, req, fd) == .ok)
        return conv_turn.follow(fd, sp.id);
    if (serveStatic(alloc, cfg, req, fd)) return;
    // B7 (C9): stream /zinc/files downloads instead of holding the file in RAM
    if (serveFileDownload(alloc, cfg, req, fd)) return;
    const resp = handleRequestWithSocket(alloc, cfg, req, fd, .{ .root = doc }) catch |err| {
        if (api) |route| reportChatFailure(fd, route, err, false, frontFit()) else {
            std.debug.print("zn serve: {s}\n", .{@errorName(err)});
            sendHttp(fd, "500 Internal Server Error", "application/json", "{\"error\":{\"type\":\"server_error\",\"message\":\"internal error: the request failed (see the server log)\"}}");
        }
        return;
    };
    defer alloc.free(resp.body);
    if (resp.extra.len > 0) sendHttpWith(fd, resp.status, resp.content_type, resp.extra, resp.body) else sendHttp(fd, resp.status, resp.content_type, resp.body);
}
