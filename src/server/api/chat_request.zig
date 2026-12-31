//! A chat request, from its JSON to its reply.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const responses = @import("formats/responses.zig");
const think_req = @import("formats/think_req.zig");
pub const repeat_guard = @import("../../engine/text_generation/choosing_words/repeat_guard.zig");
pub const placement = @import("../../engine/text_generation/many_chats/placement.zig");
const moe = @import("../../engine/experts/choosing/moe.zig");
pub const stops = @import("../../engine/text_generation/choosing_words/stops.zig");
const zstats = @import("status/stats.zig");
const ctx_limit = @import("status/ctx_limit.zig");
const setup_web = @import("settings/setup_web.zig");
const chat_resp = @import("../../engine/tokenizer/chat_resp.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const ctl = @import("../../engine/tokenizer/ctl.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const tools_http = @import("agent/tools_http.zig");
const access = @import("../access/access.zig");
const turn_mode = @import("agent/turn_mode.zig");
const capture_mod = @import("agent/capture.zig");
const friendly = @import("status/friendly_err.zig");
const embed_http = @import("formats/embed_http.zig");
const count_tokens = @import("formats/count_tokens.zig");
const chat_usage = @import("formats/usage.zig").Chat;
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const fallbacks = @import("status/fallbacks.zig");
const http = @import("http.zig");
const headers = @import("headers.zig");
const server_state = @import("status/server_state.zig");
const routes_zig = @import("routes.zig");
pub const verdict = http.verdict;
pub const formatOpenAiContentPol = http.formatOpenAiContentPol;
pub const formatAnthropicResponsePol = http.formatAnthropicResponsePol;
pub const armWire = http.armWire;
pub const tickJson = http.tickJson;
pub const formatOpenAiSsePol = http.formatOpenAiSsePol;
pub const formatAnthropicSsePol = http.formatAnthropicSsePol;
pub const paramError = http.paramError;
pub const applySample = http.applySample;
pub const genParams = http.genParams;
pub const withImagesFit = http.withImagesFit;
pub const promptIdsCapped = http.promptIdsCapped;
pub const ChatFailure = http.ChatFailure;
pub const logUsage = http.logUsage;
pub const ChatTimings = http.ChatTimings;
pub const AntUsage = http.AntUsage;
const model_id = http.model_id;
const noteForeignModel = http.noteForeignModel;
const ui_html = http.ui_html;
const startChunks = http.startChunks;
pub const ServerConfig = http.ServerConfig;
pub const constrain = http.constrain;
pub const unconstrain = http.unconstrain;
pub const reseed = http.reseed;
const time = http.time;
pub const thinkClock = http.thinkClock;
const cutShort = http.cutShort;
pub const hasModel = http.hasModel;
pub const sessionFor = http.sessionFor;
pub const frontFit = http.frontFit;
pub const doneWith = http.doneWith;
pub const peerOf = http.peerOf;
const ownerOf = http.ownerOf;
const refusal = http.refusal;
pub const streamOf = headers.streamOf;
const reasoningTokens = http.reasoningTokens;
const checkConnection = http.checkConnection;
pub const Response = http.Response;
pub const requestPath = headers.requestPath;
const getRoute = headers.getRoute;
const jsonResponse = routes_zig.jsonResponse;
pub const contextSize = server_state.contextSize;
const gpuState = server_state.gpuState;
const engineStats = server_state.engineStats;
const hasVision = server_state.hasVision;
const props = server_state.props;
const slotsResponse = server_state.slotsResponse;
pub const tokenize = routes_zig.tokenize;
pub const chatApi = routes_zig.chatApi;
const idleRoute = routes_zig.idleRoute;
const zincRoutes = routes_zig.zincRoutes;
const owes = http.owes;

pub fn bufferedHook(ctx: *anyopaque) anyerror!void {
    // prefill chunks of a buffered reply: early headers + whitespace keep-alives
    const f: *const libc.fd_t = @ptrCast(@alignCast(ctx));
    try tickJson(f.*);
}

fn bufferedStop(ctx: *anyopaque) anyerror!void {
    const f: *const libc.fd_t = @ptrCast(@alignCast(ctx));
    try checkConnection(f.*);
}

fn generateBuffered(fd: ?libc.fd_t, lm: *engine.Session, alloc: std.mem.Allocator, prompt: []const u32, max_tokens: usize, stop_id: ?u32, sample: sampler.SampleParams, tok: ?*const bpe.Tokenizer, stop_list: []const []const u8) ![]u32 {
    const Buffer = struct {
        fd: ?libc.fd_t,
        alloc: std.mem.Allocator,
        tok: ?*const bpe.Tokenizer,
        filt: stops.StopFilter,
        safe: std.ArrayList(u8) = .empty,
        tmp: std.ArrayList(u8) = .empty,
        ids: std.ArrayList(u32) = .empty,

        fn onToken(self: *@This(), id: u32) !void {
            if (shutdown.requested()) return error.ShuttingDown; // broken off, not a short reply
            if (self.fd) |f| {
                try tickJson(f);
                try checkConnection(f);
            }
            try self.ids.append(self.alloc, id);
            // with stop strings, watch the text and end at the first one
            if (self.tok == null or self.filt.stops.len == 0) return;
            self.tmp.clearRetainingCapacity();
            try self.tok.?.appendDecodedToken(self.alloc, &self.tmp, id);
            try self.filt.push(self.alloc, self.tmp.items, &self.safe);
            if (self.filt.hit != null) return error.StopSequence;
        }
    };
    if (fd) |f| {
        armWire(f); // kept after return: the reply's sendHttp sees early headers
        try checkConnection(f);
    }
    // a long prefill notices a client that left between chunks, not only at the first token,
    // and sends early headers + whitespace keep-alives (tickJson) while it runs
    var hook_fd = fd orelse -1;
    if (fd != null) lm.st.chunk_hook = .{ .ctx = @ptrCast(&hook_fd), .f = bufferedHook, .stop = bufferedStop };
    defer if (fd != null) {
        lm.st.chunk_hook = null;
    };
    var buffer = Buffer{ .fd = fd, .alloc = alloc, .tok = tok, .filt = .{ .stops = stop_list } };
    defer buffer.ids.deinit(alloc);
    defer buffer.filt.deinit(alloc);
    defer buffer.safe.deinit(alloc);
    defer buffer.tmp.deinit(alloc);
    _ = try lm.generateStream(alloc, prompt, max_tokens, stop_id, sample, &buffer, Buffer.onToken);
    if (fd) |f| {
        try tickJson(f);
        try checkConnection(f);
    }
    return buffer.ids.toOwnedSlice(alloc);
}

/// `text` up to the earliest stop string (the stop string is not part of the reply);
/// a marked decode's marks are skipped, as the live StopFilter skips them.
pub fn cutAtStop(alloc: std.mem.Allocator, text: []const u8, stop_list: []const []const u8) ![]const u8 {
    const c = try stops.cut(alloc, stop_list, text);
    http.reply_stop = c.hit;
    return text[0..c.end];
}

pub fn handleRequest(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8) !Response {
    return handleRequestWithSocket(alloc, cfg, req, null, null) catch |err| {
        return refused(alloc, chatApi(req) orelse return err, err);
    };
}

/// What `api`'s client is told when its request failed with `err`.
pub fn refused(alloc: std.mem.Allocator, api: chat.Api, err: anyerror) !Response {
    const f = ChatFailure.fromError(api, err, frontFit());
    return .{ .status = f.status, .content_type = "application/json", .body = try alloc.dupe(u8, f.body) };
}

/// A /v1 chat body as serveRequestInner parsed it (root: the object, else null).
const Body = struct { root: ?std.json.Value };

pub fn objectOf(root: ?std.json.Value) ?std.json.ObjectMap {
    const r = root orelse return null;
    return if (r == .object) r.object else null;
}

/// `parsed`: the chat body already parsed (null: parsed here, when the route needs it).
pub fn handleRequestWithSocket(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: ?libc.fd_t, parsed: ?Body) !Response {
    const v = verdict(cfg, req, fd);
    if (v != .ok) {
        const r = refusal(v, req);
        return .{ .status = r.status, .content_type = "application/json", .body = try alloc.dupe(u8, r.body) };
    }
    var t_arena = std.heap.ArenaAllocator.init(alloc);
    defer t_arena.deinit();
    const doc: ?std.json.Value = if (parsed) |b| b.root else if (chatApi(req) != null) turn_mode.bodyJson(t_arena.allocator(), req) else null;
    const turn = turn_mode.classifyWith(req, doc);
    const feats = turn_mode.features(turn);
    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse req.len;
    const req_line = req[0..line_end];

    if (try idleRoute(alloc, cfg, req_line)) |r| return r;
    const who = access.caller(cfg.api_key, peerOf(cfg, fd), req);
    if (try zincRoutes(alloc, cfg, req, who)) |r| return r;
    // a keyless remote caller (a tailnet browser) gets the model folder's name, not the host path
    if (getRoute(req_line, "/props")) return props(alloc, cfg, who.peer == .loopback or who.peer == .owner or who.keyed);
    if (getRoute(req_line, "/slots")) return slotsResponse(alloc, cfg);
    if (getRoute(req_line, "/zinc/stats")) return .{ .status = "200 OK", .content_type = "application/json", .body = try zstats.json(alloc, engineStats(cfg)) };
    if (getRoute(req_line, "/zinc/setup/status")) return .{ .status = "200 OK", .content_type = "application/json", .body = try setup_web.status(alloc, hasModel(cfg)) };
    if (std.mem.startsWith(u8, req_line, "POST ") and std.mem.startsWith(u8, requestPath(req_line), "/zinc/setup/")) {
        const body = if (std.mem.indexOf(u8, req, "\r\n\r\n")) |o| req[o + 4 ..] else "";
        const route = requestPath(req_line)["/zinc/setup/".len..];
        const r: ?setup_web.Reply = if (std.mem.eql(u8, route, "start")) setup_web.start(body, hasModel(cfg)) else if (std.mem.eql(u8, route, "finish")) setup_web.finish(body, hasModel(cfg)) else null;
        if (r) |x| return .{ .status = x.status, .content_type = "application/json", .body = try alloc.dupe(u8, x.body) };
    }
    if (std.mem.startsWith(u8, req_line, "POST ") and std.mem.eql(u8, requestPath(req_line), "/tokenize")) return tokenize(alloc, cfg, req);
    if (std.mem.startsWith(u8, req_line, "POST ") and std.mem.eql(u8, requestPath(req_line), count_tokens.path)) return count_tokens.handle(alloc, cfg, req);
    if (std.mem.startsWith(u8, req_line, "POST ") and std.mem.eql(u8, requestPath(req_line), "/v1/embeddings")) return embed_http.handleEmbeddings(alloc, cfg, req);
    if (std.mem.startsWith(u8, req_line, "POST ")) if (try embed_http.handleCancel(alloc, requestPath(req_line), ownerOf(cfg, req, fd))) |r| return r;
    if (try tools_http.route(alloc, cfg, req)) |r| return r;

    if (getRoute(req_line, "/health")) {
        // up or not, and which model: the rest counts and times other people's chats
        if (access.keylessGuest(who)) return .{ .status = "200 OK", .content_type = "application/json", .body = try std.fmt.allocPrint(alloc, "{{\"status\":\"{s}\",\"engine\":\"zinc\",\"model\":\"{s}\",\"model_loaded\":{}}}", .{ if (gpuState(cfg).degraded()) "degraded" else "ok", model_id, cfg.model_path != null }) };
        var pre_buf: [512]u8 = undefined;
        const st = http.started_s.load(.monotonic);
        const r = http.last_rate.load(.monotonic);
        const mapped = std.mem.eql(u8, cfg.experts_mode, "mapped") and !@import("../../operating_systems/os.zig").darwin;
        var mode_buf: [48]u8 = undefined;
        // how the experts stay in RAM: locked, cgroup, ram or mapped
        const mode = if (cfg.experts_mode.len == 0) "" else try std.fmt.bufPrint(&mode_buf, "\"experts\":\"{s}\",", .{cfg.experts_mode});
        const pre = try std.fmt.bufPrint(&pre_buf, "\"pid\":{d},\"uptime_s\":{d},\"waiting\":{d},\"last_tok_s\":{d}.{d},{s}{s}{s}{s}", .{ libc.getpid(), if (st > 0) time(null) - st else 0, http.model_waiters.load(.monotonic), r / 10, r % 10, mode, if (mapped) "\"experts_warning\":\"" else "", if (mapped) engine.placement.not_resident else "", if (mapped) "\"," else "" });
        const ctx_json = try @import("../chat_history/compact.zig").json(alloc, cfg.compact, contextSize(cfg));
        defer alloc.free(ctx_json);
        const gs = gpuState(cfg);
        var gpu_buf: [256]u8 = undefined;
        const gpu_json = if (gs.error_name) |en| try std.fmt.bufPrint(&gpu_buf, ",\"gpu\":\"{s}\",\"gpu_error\":\"{s}\",\"degraded\":true", .{ gs.state, en }) else try std.fmt.bufPrint(&gpu_buf, ",\"gpu\":\"{s}\"", .{gs.state});
        const worse = try std.json.Stringify.valueAlloc(alloc, fallbacks.Json(.lines){ .set = fallbacks.now(if (cfg.slots) |sl| sl.anyIn4() else false) }, .{});
        defer alloc.free(worse);
        const pre2 = try std.fmt.allocPrint(alloc, "{s}{s}{s},\"fallbacks\":{s},", .{ pre, ctx_json, gpu_json, worse });
        defer alloc.free(pre2);
        // while the experts move into RAM: "warming" (requests are served, slower) and progress
        const warm = try engine.warm.json(alloc);
        defer alloc.free(warm);
        const state: []const u8 = if (gs.degraded()) "degraded" else if (warm.len > 0) "warming" else "ok";
        const head = "{{\"status\":\"{s}\",\"engine\":\"zinc\",\"model\":\"{s}\",\"model_loaded\":{},\"tensors\":{d},{s}{s}";
        // the slots' figures as of their last request: read without the model lock
        if (cfg.slots) |sl| {
            const fields = try sl.report(alloc);
            defer alloc.free(fields);
            const more = if (cfg.scheduler) |s| try s.report(alloc) else if (sl.settings.prefixes) |pc| try pc.json(alloc) else try alloc.dupe(u8, "");
            defer alloc.free(more);
            const mem = if (cfg.governor) |g| try g.json(alloc) else null;
            defer if (mem) |m| alloc.free(m);
            const mem_pre = if (mem != null) "\"memory\":" else "";
            const body = try std.fmt.allocPrint(alloc, head ++ "{s}{s}{s}{s}{s}{s}}}", .{ state, model_id, cfg.model_path != null, cfg.tensors_loaded, pre2, warm, mem_pre, mem orelse "", if (mem != null) "," else "", fields, if (more.len > 0) "," else "", more });
            return .{ .status = "200 OK", .content_type = "application/json", .body = body };
        }
        const reuses = if (cfg.loaded_model) |lm| lm.prefix_reuses else 0;
        const toks = if (cfg.loaded_model) |lm| lm.tokens_generated else 0;
        const loads = if (cfg.loaded_model) |lm| lm.disk_loads else 0;
        const body = try std.fmt.allocPrint(alloc, head ++ "\"prefix_reuses\":{d},\"disk_cache_loads\":{d},\"tokens_generated\":{d}}}", .{
            state, model_id, cfg.model_path != null, cfg.tensors_loaded, pre2, warm, reuses, loads, toks,
        });
        return .{ .status = "200 OK", .content_type = "application/json", .body = body };
    }
    if (cfg.ui_dir == null and cfg.ui_bundle == null and (getRoute(req_line, "/") or getRoute(req_line, "/index.html"))) {
        return .{ .status = "200 OK", .content_type = "text/html; charset=utf-8", .body = try alloc.dupe(u8, ui_html) };
    }
    if (getRoute(req_line, "/v1/models/" ++ model_id)) {
        const item = .{ .id = model_id, .object = "model", .owned_by = "zinc", .created = http.started_s.load(.monotonic) };
        return jsonResponse(alloc, item);
    }
    if (std.mem.startsWith(u8, req_line, "GET /v1/models/")) {
        // any name maps to the one served model (see modelServed)
        const item = .{ .id = model_id, .object = "model", .owned_by = "zinc", .created = http.started_s.load(.monotonic) };
        return jsonResponse(alloc, item);
    }
    if (getRoute(req_line, "/v1/models")) {
        const loaded = hasModel(cfg);
        const item = .{
            .id = model_id,
            .object = "model",
            .owned_by = "zinc",
            .created = http.started_s.load(.monotonic),
            .status = .{ .value = "loaded" },
            .path = if (who.peer == .loopback or who.peer == .owner or who.keyed) cfg.model_path orelse "" else std.fs.path.basename(cfg.model_path orelse ""),
            .context_length = contextSize(cfg),
            .architecture = .{ .input_modalities = if (hasVision(cfg))
                @as([]const []const u8, &.{ "text", "image" })
            else
                @as([]const []const u8, &.{"text"}) },
        };
        const items = [_]@TypeOf(item){item};
        return jsonResponse(alloc, .{ .object = "list", .data = items[0..@intFromBool(loaded)], .models = [0]u32{} });
    }
    const path = std.mem.cutScalar(u8, req_line, ' ');
    if (path) |method| {
        const target = std.mem.sliceTo(method[1], ' ');
        if (std.mem.eql(u8, method[0], "GET") and std.mem.eql(u8, std.mem.sliceTo(target, '?'), "/v1/model/placement")) {
            const body = if (cfg.slots) |sl|
                try placement.format(alloc, sl.model, sl.settings.gpu, cfg.model_file_bytes, false, moe.bf16Down())
            else if (cfg.loaded_model) |lm|
                try placement.format(alloc, lm.model, lm.st.gpu, cfg.model_file_bytes, lm.st.bf16_experts, moe.bf16Down())
            else
                return .{
                    .status = "503 Service Unavailable",
                    .content_type = "application/json",
                    .body = try friendly.noModelBody(alloc),
                };
            return .{ .status = "200 OK", .content_type = "application/json", .body = body };
        }
    }
    if (chatApi(req_line)) |api| {
        const api_now = api;
        const body_off = std.mem.indexOf(u8, req, "\r\n\r\n");
        const req_body = if (body_off) |o| req[o + 4 ..] else "";
        const req_root = objectOf(doc);
        var gp = genParams(req_root, cfg.max_tokens, cfg.default_sample);
        var tools_arena = std.heap.ArenaAllocator.init(alloc);
        defer tools_arena.deinit();
        startChunks();
        noteForeignModel(req_root);
        if (paramError(req_root)) |e| return e;
        if (cfg.tokenizer == null or !hasModel(cfg)) {
            if (req_root) |root| _ = try chat.thinkingControls(api, root);
        }
        if (!hasModel(cfg)) return .{
            .status = "503 Service Unavailable",
            .content_type = "application/json",
            .body = try friendly.noModelBody(alloc),
        };
        http.request_tools = toolsValue(tools_arena.allocator(), api_now, req_root);
        defer http.request_tools = null;
        var stop_buf: [stops.max_stops][]const u8 = undefined;
        if (req_root) |r| gp.stops = stops.parse(r, &stop_buf) catch |e| {
            const f = ChatFailure.fromError(api, e, null);
            return .{ .status = f.status, .content_type = "application/json", .body = try alloc.dupe(u8, f.body) };
        };
        http.reply_stop = null;
        defer http.reply_stop = null;
        http.reply_usage = .{};

        var usage: responses.Usage = .{};
        var measurements: engine.Session.GenerationUsage = .{ .begin_ns = engine.Session.monoNs() };
        var cached: ChatTimings.Cached = .{};
        var thinking = false;
        const raw_out = if (cfg.tokenizer) |tok| blk: {
            var prompt = try promptIdsCapped(alloc, tok, api, req_body, cfg.chat, @max(contextSize(cfg), 1));
            defer prompt.deinit(alloc);
            if (cfg.capture_dir) |cd| if (cfg.io) |cio| blk2: {
                var ca = std.heap.ArenaAllocator.init(alloc);
                defer ca.deinit();
                capture_mod.capture(cio, ca.allocator(), cd, req, prompt.rendered);
                break :blk2 {};
            };
            thinking = prompt.thinking;
            // /v1: a client sending any sampling field gets no injected defaults;
            // one sending none gets default_sample over the mode defaults
            gp.sample = applySample(gp.sample, cfg.default_sample, prompt.thinking, http.request_tools != null, feats);
            var vis = try withImagesFit(alloc, cfg, tok, &prompt, null);
            defer if (vis) |*o| o.deinit(alloc);
            if (try ctx_limit.budget(req_root, prompt.ids.len, contextSize(cfg))) |b| gp.max_tokens = @min(gp.max_tokens, b);
            const lm = try sessionFor(cfg, prompt.ids, if (vis) |o| o.images else &.{});
            defer doneWith(cfg);
            defer lm.images = &.{};
            reseed(cfg, lm, gp.seed);
            lm.stops = .{ .tok = tok, .list = gp.stops };
            defer lm.stops = .{};
            const active = try constrain(alloc, cfg, lm, tok, api, req_root, prompt.thinking);
            defer unconstrain(alloc, lm, active);
            var think = try think_req.budgetFor(tools_arena.allocator(), tok, req_root, prompt.thinking, turn, thinkClock());
            lm.think = if (think) |*b| b else null;
            defer lm.think = null;
            const stop_id = tok.special_to_id.get("<|im_end|>");
            lm.generation_usage = &measurements;
            defer lm.generation_usage = null;
            lm.once = gp.once;
            lm.background = gp.background;
            lm.chat = gp.chat;
            defer lm.once = false;
            defer lm.background = false;
            lm.guard_repeat = feats.repeat_guard;
            lm.guard_skip = repeat_guard.toolSpan(tok);
            defer lm.guard_repeat = false;
            const gen_ids = try generateBuffered(fd, lm, alloc, prompt.ids, gp.max_tokens, stop_id, gp.sample, tok, gp.stops);
            defer alloc.free(gen_ids);
            usage = .{ .input = prompt.ids.len, .cached = lm.reused_tokens, .output = gen_ids.len, .reasoning = reasoningTokens(tok, gen_ids, prompt.thinking), .truncated = cutShort(lm) };
            http.reply_usage = usage;
            cached = ChatTimings.cachedOf(lm);
            logUsage(measurements, prompt.ids.len, lm);
            http.reply_truncated = cutShort(lm);
            const text = try tok.decodeMarked(alloc, gen_ids);
            errdefer alloc.free(text);
            const cut = try cutAtStop(alloc, text, gp.stops);
            // a looping reply ends as at max_tokens (finish length); no loop note on an API turn
            if (cut.len == text.len) break :blk text;
            const result = try alloc.dupe(u8, cut);
            alloc.free(text);
            break :blk result;
        } else blk: {
            const lm = try sessionFor(cfg, &.{1}, &.{});
            defer doneWith(cfg);
            reseed(cfg, lm, gp.seed);
            const gen_ids = try generateBuffered(fd, lm, alloc, &.{1}, @min(gp.max_tokens, 16), null, gp.sample, null, &.{});
            defer alloc.free(gen_ids);
            break :blk try std.fmt.allocPrint(alloc, "generated {d} tokens (pass --tokenizer tokenizer.json to decode text)" ++ ctl.mark ++ "<|im_end|>", .{gen_ids.len});
        };
        defer alloc.free(raw_out);
        owes(!gp.no_tools and std.mem.indexOf(u8, raw_out, ctl.mark ++ "<tool_call>") != null);

        if (api == .responses) {
            const ns = chat_resp.namespaces(tools_arena.allocator(), req_root orelse .empty) catch &.{};
            return .{ .status = "200 OK", .content_type = "application/json", .body = try responses.formatPol(alloc, raw_out, thinking, http.request_tools, ns, usage, .{ .no_tools = gp.no_tools, .single_call = gp.single_call }) };
        }
        if (api == .openai) {
            if (streamOf(doc)) return .{ .status = "200 OK", .content_type = "text/event-stream", .body = try formatOpenAiSsePol(alloc, raw_out, thinking, .{ .no_tools = gp.no_tools, .single_call = gp.single_call }) };
            const base = try formatOpenAiContentPol(alloc, raw_out, thinking, gp.raw_reasoning, .{ .no_tools = gp.no_tools, .single_call = gp.single_call });
            defer alloc.free(base);
            const stats = ChatTimings.measure(measurements, usage.input, cached);
            const data = try std.json.Stringify.valueAlloc(alloc, .{
                .timings = stats,
                .usage = chat_usage.of(usage.input, usage.cached, measurements.tokens, usage.reasoning),
            }, .{});
            defer alloc.free(data);
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try std.mem.concat(alloc, u8, &.{ base[0 .. base.len - 1], ",", data[1..] }),
            };
        }
        if (streamOf(doc)) return .{ .status = "200 OK", .content_type = "text/event-stream", .body = try formatAnthropicSsePol(alloc, raw_out, thinking, .{ .no_tools = gp.no_tools, .single_call = gp.single_call }) };
        const ant = try formatAnthropicResponsePol(alloc, raw_out, thinking, .{ .no_tools = gp.no_tools, .single_call = gp.single_call });
        defer alloc.free(ant);
        const zero = "{\"input_tokens\":0,\"output_tokens\":0}}";
        std.debug.assert(std.mem.endsWith(u8, ant, zero));
        return .{ .status = "200 OK", .content_type = "application/json", .body = try std.fmt.allocPrint(alloc, "{s}{f}}}", .{ ant[0 .. ant.len - zero.len], AntUsage{ .u = usage } }) };
    }
    return .{
        .status = "404 Not Found",
        .content_type = "application/json",
        .body = try alloc.dupe(u8, "{\"error\":{\"message\":\"not found\"}}"),
    };
}

/// The request's tools as one JSON array (Responses tools flattened), for typing call arguments.
/// Every entry the prompt renders (chat.encode) is here too: prompt and grammar agree.
/// (The tool-loop path strips/replaces server entries in agent_api.prepare instead.)
pub fn toolsValue(arena: std.mem.Allocator, api: chat.Api, root: ?std.json.ObjectMap) ?std.json.Value {
    const r = root orelse return null;
    const list = chat.requestTools(arena, api, r) catch return null;
    return .{ .array = std.json.Array.fromOwnedSlice(arena, arena.dupe(std.json.Value, list) catch return null) };
}
