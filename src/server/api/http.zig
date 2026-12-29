//! The HTTP server: accepts connections, routes requests, and formats the OpenAI, Anthropic
//! and Responses replies. One thread a connection; the per-request state is threadlocal.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const stream_decoder = @import("../../engine/tokenizer/stream_decoder.zig");
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const tool_call = @import("formats/tool_call.zig");
pub const responses = @import("formats/responses.zig");
const think_req = @import("formats/think_req.zig");
const repeat_guard = @import("../../engine/text_generation/choosing_words/repeat_guard.zig");
const placement = @import("../../engine/text_generation/many_chats/placement.zig");
const moe = @import("../../engine/experts/choosing/moe.zig");
pub const stops = @import("../../engine/text_generation/choosing_words/stops.zig");
const zstats = @import("status/stats.zig");
const ledger = @import("../../engine/memory_planner/mem.zig");
const ctx_limit = @import("status/ctx_limit.zig");
const setup_web = @import("settings/setup_web.zig");
const chat_resp = @import("../../engine/tokenizer/chat_resp.zig");
const grammar_req = @import("../../engine/text_generation/answer_format/grammar_req.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const ctl = @import("../../engine/tokenizer/ctl.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
pub const Scheduler = @import("../../engine/text_generation/many_chats/scheduler.zig").Scheduler;
pub const Governor = @import("../../engine/memory_planner/governor.zig").Governor;
const Image = @import("../../engine/chats/session.zig").Image;
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const tools_mod = @import("../../agent_tools/tools.zig");
const beneath = @import("../../agent_tools/files/beneath.zig");
const agent = @import("agent/agent.zig");
const agent_api = @import("agent/agent_api.zig");
const tools_http = @import("agent/tools_http.zig");
const access = @import("../access/access.zig");
const peer_uid = @import("../access/peer_uid.zig");
const conv_store = @import("../chat_history/conv_store.zig");
const conv_api = @import("../chat_history/conv_api.zig");
const conv_turn = @import("../chat_history/conv_turn.zig");
const settings_api = @import("settings/settings_api.zig");
const prompt_srv = @import("agent/prompt_srv.zig");
const warm_prompt = @import("../../engine/prompt_processing/warm_prompt.zig");
const turn_mode = @import("agent/turn_mode.zig");
const capture_mod = @import("agent/capture.zig");
const friendly = @import("status/friendly_err.zig");
const embed = @import("../../agent_tools/document_search/embed.zig");
pub const embed_http = @import("formats/embed_http.zig");
const count_tokens = @import("formats/count_tokens.zig");
const chat_usage = @import("formats/usage.zig").Chat;
pub const request_cancel = @import("status/request_cancel.zig");
const model_queue = @import("model_queue.zig");
const reply_json = @import("formats/reply_json.zig");
const reply_stream = @import("formats/reply_stream.zig");
const live_stream = @import("formats/live_stream.zig");
const request_settings = @import("request_settings.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const failure_zig = @import("status/failure.zig");
const json_limits = @import("json_limits.zig");
const serve_files = @import("../web_page/serve_files.zig");
pub const keep_waiting = @import("keep_waiting.zig");
const http_thinking_test = @import("http_thinking_test.zig");
const http_wire_test = @import("http_wire_test.zig");
pub const verdict = reply_json.verdict;
pub const appendJsonEscaped = reply_json.appendJsonEscaped;
pub const formatOpenAiResponse = reply_json.formatOpenAiResponse;
pub const formatOpenAiContentPol = reply_json.formatOpenAiContentPol;
pub const formatAnthropicResponse = reply_json.formatAnthropicResponse;
pub const formatAnthropicResponsePol = reply_json.formatAnthropicResponsePol;
pub const keepalive_interval_ms = keep_waiting.keepalive_interval_ms;
pub const armWire = keep_waiting.armWire;
pub const resetEarlyHeaders = keep_waiting.resetEarlyHeaders;
pub const noteAdmitted = keep_waiting.noteAdmitted;
pub const earlyHeadersSent = keep_waiting.earlyHeadersSent;
const noteWire = keep_waiting.noteWire;
pub const wireDue = keep_waiting.wireDue;
pub const maybeEarlyHeaders = keep_waiting.maybeEarlyHeaders;
pub const maybeKeepAlive = keep_waiting.maybeKeepAlive;
pub const tickJson = keep_waiting.tickJson;
pub const tickSse = keep_waiting.tickSse;
pub const formatOpenAiSse = reply_stream.formatOpenAiSse;
pub const formatOpenAiSsePol = reply_stream.formatOpenAiSsePol;
pub const formatAnthropicSse = reply_stream.formatAnthropicSse;
pub const formatAnthropicSsePol = reply_stream.formatAnthropicSsePol;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const chatMark = request_settings.chatMark;
const paramError = request_settings.paramError;
pub const applySample = request_settings.applySample;
pub const parseGenParams = request_settings.parseGenParams;
pub const genParams = request_settings.genParams;
pub const Prompt = prompt_tokens_zig.Prompt;
const planImages = prompt_tokens_zig.planImages;
pub const withImages = prompt_tokens_zig.withImages;
pub const withImagesFit = prompt_tokens_zig.withImagesFit;
pub const lengthWithImages = prompt_tokens_zig.lengthWithImages;
const tooManyWith = prompt_tokens_zig.tooManyWith;
pub const withImagesHook = prompt_tokens_zig.withImagesHook;
const encodeImages = prompt_tokens_zig.encodeImages;
const ImageProgress = prompt_tokens_zig.ImageProgress;
const wantsProgress = prompt_tokens_zig.wantsProgress;
pub const promptIdsCapped = prompt_tokens_zig.promptIdsCapped;
pub const promptIds = prompt_tokens_zig.promptIds;
const ChatFailure = failure_zig.ChatFailure;
pub const reportChatFailure = failure_zig.reportChatFailure;
pub const reportChatFailureMode = failure_zig.reportChatFailureMode;
pub const streamLiveResponses = live_stream.streamLiveResponses;
const logUsage = live_stream.logUsage;
const ChatTimings = live_stream.ChatTimings;
pub const streamLiveOpenAi = live_stream.streamLiveOpenAi;
pub const streamLiveAnthropic = live_stream.streamLiveAnthropic;
pub const AntUsage = live_stream.AntUsage;
const maxValues = json_limits.maxValues;
const jsonShape = json_limits.jsonShape;
pub const lockModel = model_queue.lockModel;
pub const unlockModel = model_queue.unlockModel;
pub const waitForModel = model_queue.waitForModel;
const serveStatic = serve_files.serveStatic;
const serveFileDownload = serve_files.serveFileDownload;
pub const testConnection = http_thinking_test.testConnection;
pub const testDispatch = http_thinking_test.testDispatch;
const acceptCloexec = http_wire_test.acceptCloexec;

pub const model_id = "qwen4-35b-a3b";

/// Every model name a client may send is answered by the one served model:
/// generic OpenAI clients, `zn pi --model x`, hermes, Claude Code's tiers
/// (`claude-*` and `[1m]` variants) all map to it. A foreign name is logged
/// once, never rejected (main accepted any name before the launcher branch).
pub fn modelServed(name: []const u8) bool {
    _ = name;
    return true;
}

var foreign_model_logged: std.atomic.Value(bool) = .init(false);

fn noteForeignModel(root: ?std.json.ObjectMap) void {
    const obj = root orelse return;
    const m = obj.get("model") orelse return;
    if (m != .string) return;
    if (!std.mem.eql(u8, m.string, model_id) and !std.mem.startsWith(u8, m.string, "claude-") and
        !foreign_model_logged.swap(true, .acq_rel))
    {
        std.debug.print("zn serve: model {f} mapped to {s} (only model served)\n", .{ std.json.fmt(m.string[0..@min(m.string.len, 80)], .{}), model_id });
    }
}
const static_ui = @import("../web_page/static_ui.zig");
const ui_embed = @import("../web_page/ui_embed.zig");
const ui_html = @embedFile("../web_page/ui.html");

/// The reply being formatted hit its token limit (set from the session after generation;
/// per connection thread).
pub threadlocal var reply_truncated: bool = false;
/// The stop string a buffered reply ended at (Anthropic stop_sequence).
pub threadlocal var reply_stop: ?[]const u8 = null;
/// The token counts of the buffered reply being formatted (Anthropic SSE usage).
pub threadlocal var reply_usage: responses.Usage = .{};
/// `created` of the reply in progress (unix seconds; one value for all its chunks).
pub threadlocal var created_at: i64 = 0;
/// This reply's id suffix (minted with `created_at`; 0 = not minted).
pub threadlocal var reply_id: u64 = 0;

pub fn startChunks() void {
    created_at = time(null);
    reply_id = responses.newId();
}
threadlocal var head_buf: [160]u8 = undefined;

/// An OpenAI chunk up to its `"model"` and a comma: data: {"id":..,"object":..,"created":..,"model":..,
pub fn chunkHead() []const u8 {
    if (created_at == 0) startChunks();
    return std.fmt.bufPrint(&head_buf, "data: {{\"id\":\"chatcmpl-zinc-{x}\",\"object\":\"chat.completion.chunk\",\"created\":{d},\"model\":\"" ++ model_id ++ "\",", .{ reply_id, created_at }) catch unreachable;
}

/// The first chunk of a stream: the assistant role (`tail`: "}\n\n" or ",\"usage\":null}\n\n").
pub fn roleChunk(alloc: std.mem.Allocator, tail: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"\"}},\"finish_reason\":null}}]{s}", .{ chunkHead(), tail });
}

pub const ServerConfig = struct {
    host: [4]u8 = .{ 127, 0, 0, 1 },
    /// A second address to listen on (the Tailscale one, from `zn setup`).
    extra_host: ?[4]u8 = null,
    /// The peer class every request gets (tests); null: from the socket.
    test_peer: ?access.Peer = null,
    /// Optional peer address bytes for tests distinguishing two Tailscale/remote peers.
    test_peer_addr: ?[16]u8 = null,
    port: u16 = 8080,
    /// Chat UI files: a directory (`--ui`) wins over a bundle compiled in; neither, the built-in page.
    ui_dir: ?std.Io.Dir = null,
    ui_bundle: ?*const ui_embed.Bundle = null,
    /// Written with our pid once listening (`zn status` / `zn stop`); the caller removes it.
    pid_file: ?[:0]const u8 = null,
    model_path: ?[]const u8 = null,
    tensors_loaded: usize = 0,
    model_file_bytes: u64 = 0,
    /// One session for every request (tests), unless `slots` is set.
    loaded_model: ?*engine.Session = null,
    /// A session per conversation (serve): each request goes to the one it continues.
    slots: ?*Slots = null,
    /// Serves the slots' requests together (continuous batching) instead of one at a time.
    scheduler: ?*Scheduler = null,
    /// The memory governor (serve): its state goes in /health as "memory".
    governor: ?*Governor = null,
    tokenizer: ?*const bpe.Tokenizer = null,
    max_tokens: usize = 256,
    default_sample: sampler.SampleParams = .{ .temperature = 1.0, .top_p = 0.95, .top_k = 20, .presence_penalty = 1.5, .given = sampler.SampleParams.given_temperature | sampler.SampleParams.given_top_p | sampler.SampleParams.given_top_k | sampler.SampleParams.given_presence },
    chat: chat.Options = .{},
    /// The vision encoder, when the model has one and it loaded (images are refused without).
    vision: ?*const engine.vision.Vision = null,
    /// Images are resized to at most this many pixels (--image-max-pixels).
    image_max_pixels: ?usize = null, // null: vision_input.sizes decides
    /// The last few encoded images (chats resend theirs every turn).
    image_cache: ?*engine.vision_input.Cache = null,
    /// Or loaded on the first image (serve's default): images are announced from the config.
    vision_lazy: ?*engine.vision_lazy.Lazy = null,
    /// The vision tower's weights kept in VRAM (when serve found room).
    vision_resident: ?*const engine.vision_gpu.Resident = null,
    /// With io, connections get their own threads and generation takes `model_lock`,
    /// so health checks and model lists answer while a long prompt is prefilled.
    io: ?std.Io = null,
    /// The whole request (headers and body) must arrive within this, or it gets 408.
    read_timeout_ms: u32 = 60_000,
    /// A chat request waits this long for the model before 503 (Anthropic: 529) + Retry-After.
    queue_timeout_ms: u32 = 600_000,
    /// Peers other than loopback and Tailscale need it (`Authorization: Bearer` or `x-api-key`).
    api_key: ?[]const u8 = null,
    /// The seed of a request that gives none (tests fix it).
    fresh_seed: *const fn (?std.Io) u64 = freshSeed,
    /// Enforce response_format, tool schemas and tool_choice (off: --no-grammar).
    grammar: bool = true,
    /// The vocab trie for that (serve builds it); null: each constrained request builds one.
    grammar_vocab: ?*const grammar_req.Vocab = null,
    /// Where the experts live (load.experts_mode), for /zinc/stats; "" unknown.
    experts_mode: []const u8 = "",
    /// zn's own tools (docs/29); null: none, every request as before.
    tools: ?*const tools_mod.Runtime = null,
    /// Stored conversations (/zinc/conversations); null: those routes are 404.
    conv_store: ?*conv_store.Store = null,
    /// $HOME, for config.json, settings.json and mcp.json (/zinc/settings, admin, mcp).
    home: ?[]const u8 = null,
    /// POST /zinc/admin/restart (serve re-execs itself); null: 501.
    restart: settings_api.Restart = null,
    /// Seeded from the environment when serving (ZINC_CAPTURE_DIR, capture.zig); null in tests
    /// that do not set it. Empty: no capture.
    capture_dir: ?[]const u8 = null,
    /// This computer for the system prompt's runtime block (runtime_info.machine); "" none.
    machine: []const u8 = "",
    /// Conversation compaction (compact.zig); `at` 0 turns it off.
    compact: @import("../chat_history/compact.zig").Opts = .{},
    /// Each generation's time caps (--gen-timeout, --gen-idle): sessionFor sets them.
    gen_limit: engine.gen_limit.Limit = .secs(engine.gen_limit.default_timeout_s, engine.gen_limit.default_idle_s),
    /// Optional CPU embedding encoder (direct or lazy on first /v1/embeddings or hybrid RAG call).
    embed_model: ?*const embed.Model = null,
    embed_lazy: ?*embed.Lazy = null,
    /// Optional local directory root exposed read-only to POST /zinc/rag/search (confined via beneath).
    rag_dir: ?[]const u8 = null,
};

/// Set the request's constraint on `lm`, if it asks for one; `unconstrain` after.
pub fn constrain(alloc: std.mem.Allocator, cfg: ServerConfig, lm: *engine.Session, tok: *const bpe.Tokenizer, api: chat.Api, root: ?std.json.ObjectMap, thinking: bool) !?*grammar_req.Active {
    if (!cfg.grammar) return null;
    const eos = lm.model.cfg.eos_token_id;
    const tools = if (request_tools) |t| t.array.items else &.{};
    const a = try grammar_req.start(alloc, tok, cfg.grammar_vocab, lm.model.cfg.vocab_size, api, root, tools, thinking, .{ tok.special_to_id.get("<|im_end|>") orelse eos, eos }) orelse return null;
    lm.constraint = &a.c;
    return a;
}

pub fn unconstrain(alloc: std.mem.Allocator, lm: *engine.Session, a: ?*grammar_req.Active) void {
    lm.constraint = null;
    if (a) |x| x.deinit(alloc);
}

/// Sampling is per request: every chat request reseeds the session's PRNG, from its `seed`
/// (the same seed, prompt and settings give the same reply) or else from fresh entropy, so
/// a reply never depends on what other clients asked before. Sampling settings are read
/// from each request over the server defaults; nothing carries over.
pub fn reseed(cfg: ServerConfig, lm: *engine.Session, seed: ?u64) void {
    lm.prng = .init(seed orelse cfg.fresh_seed(cfg.io));
}

var seed_counter: std.atomic.Value(u64) = .init(0);

/// For /health (zn status): when serve started; the last reply's decode tok/s x 10 (also
/// the API thinking time cap's rate, thinkClock).
pub var started_s: std.atomic.Value(i64) = .init(0);
var last_rate: std.atomic.Value(u32) = .init(0);
extern "c" fn time(t: ?*i64) i64;

pub fn noteRate(u: engine.Session.GenerationUsage) void {
    const ns = u.decodeNs();
    if (u.tokens < 2 or ns == 0) return;
    last_rate.store(@intFromFloat(@as(f64, @floatFromInt(u.tokens - 1)) * 1e10 / @as(f64, @floatFromInt(ns))), .monotonic);
}

/// An API turn's thinking time cap (think_req.TimeCap) at the last measured rate.
pub fn thinkClock() think_req.TimeCap {
    return .{ .seconds = think_req.seconds(), .rate_x10 = last_rate.load(.monotonic) };
}

/// A reply cut at max_tokens or by the repeat guard: the API's length / max_tokens.
pub fn cutShort(lm: *const engine.Session) bool {
    return lm.truncated or lm.looping;
}

pub fn freshSeed(io: ?std.Io) u64 {
    var b: [8]u8 = undefined;
    if (io) |i| {
        i.random(&b);
        return @bitCast(b);
    }
    // no io (tests): distinct per request, still not the previous request's state
    return std.hash.Wyhash.hash(@bitCast(nowMs()), std.mem.asBytes(&seed_counter.fetchAdd(1, .monotonic)));
}

pub fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub var model_lock: std.Io.Mutex = .init;

/// Requests queued for the model right now: background work (compaction) gives way to them.
pub var model_waiters: std.atomic.Value(u32) = .init(0);
/// Generation requests that ever arrived: background work stops when this moves (with a scheduler a
/// request gets a seat at once and never shows in `model_waiters`).
pub var model_arrivals: std.atomic.Value(u64) = .init(0);

fn hasModel(cfg: ServerConfig) bool {
    return cfg.slots != null or cfg.loaded_model != null;
}

/// The session for `prompt` (its images and the time caps set on it); call doneWith after.
pub fn sessionFor(cfg: ServerConfig, prompt: []const u32, images: []const Image) !*engine.Session {
    const lm = try pickSession(cfg, prompt, images);
    lm.limit = cfg.gen_limit;
    lm.cancel = request_cancel.currentFlag();
    if (active_session_depth < active_sessions.len) active_sessions[active_session_depth] = lm;
    active_session_depth += 1; // counted past the array too: doneWith pops what this pushed
    return lm;
}

fn pickSession(cfg: ServerConfig, prompt: []const u32, images: []const Image) !*engine.Session {
    if (cfg.scheduler) |s| { // the scheduler picks the slot
        front = engine.Session.front(s.gpa, s.model, s.runner(), s.slots.settings.max_context);
        front.images = images;
        return &front;
    }
    if (cfg.slots) |sl| return sl.pick(prompt, images);
    const lm = cfg.loaded_model.?;
    lm.images = images;
    return lm;
}

/// The request handle of this connection thread, with a scheduler.
threadlocal var front: engine.Session = undefined;

/// This thread's last refusal's fit count (the tool loop's session may be a slot,
/// whose count Gen.step copies here before the error reaches reportChatFailure).
pub fn frontFit() ?usize {
    return front.last_fit;
}

pub fn noteFrontFit(fit: ?usize) void {
    front.last_fit = fit;
}

threadlocal var active_sessions: [8]*engine.Session = undefined;
threadlocal var active_session_depth: usize = 0;

pub fn doneWith(cfg: ServerConfig) void {
    if (active_session_depth > 0) {
        active_session_depth -= 1;
        if (active_session_depth < active_sessions.len) active_sessions[active_session_depth].cancel = null;
    }
    doneUntracked(cfg);
}

/// Release a session slot that was NOT acquired through `sessionFor` (e.g. `agent.Gen.pickFree`)
/// without popping `active_sessions`.
pub fn doneUntracked(cfg: ServerConfig) void {
    if (cfg.scheduler != null) return;
    if (cfg.slots) |sl| sl.finish();
}

pub fn cpuPool(cfg: ServerConfig) ?*engine.Pool {
    if (cfg.slots) |sl| return sl.settings.pool;
    return if (cfg.loaded_model) |lm| lm.st.pool else null;
}

pub fn maxContext(cfg: ServerConfig) usize {
    if (cfg.slots) |sl| return sl.settings.max_context;
    return if (cfg.loaded_model) |lm| lm.max_context else 0;
}

pub fn gpuOf(cfg: ServerConfig) ?*engine.Gpu {
    if (cfg.slots) |sl| return sl.settings.gpu;
    return if (cfg.loaded_model) |lm| lm.st.gpu else null;
}

/// Streams send a keep-alive between prefill chunks: agents drop a stream that sends no
/// event for minutes (comments do not count for all of them), and a write that fails means
/// the client left, so the work stops.
/// resp_id and seq: the Responses stream's id and sequence_number counter.
pub const KeepAlive = struct { fd: libc.fd_t, api: chat.Api, resp_id: u64 = 0, seq: ?*usize = null, out_started: ?*const std.atomic.Value(bool) = null };

pub fn keepAlive(ctx: *anyopaque) anyerror!void {
    const k: *const KeepAlive = @ptrCast(@alignCast(ctx));
    if (shutdown.requested()) return error.ShuttingDown;
    try checkConnection(k.fd);
    // F5 (review-b12): once output has started, an in_progress with "output":[] would
    // reset a rebuilding client; a comment is safe on every shape then.
    if (k.out_started != null and k.out_started.?.load(.acquire)) return writeAll(k.fd, ": keep-alive\n\n");
    if (k.api == .responses and k.resp_id != 0) {
        var buf: [320]u8 = undefined;
        const n = if (k.seq) |p| p.* else 0;
        if (k.seq) |p| p.* += 1;
        return writeAll(k.fd, std.fmt.bufPrint(&buf, "event: response.in_progress\ndata: {{\"type\":\"response.in_progress\",\"sequence_number\":{d},\"response\":{{\"id\":\"resp_{x}\",\"object\":\"response\",\"created_at\":{d},\"status\":\"in_progress\",\"model\":\"" ++ model_id ++ "\",\"output\":[]}}}}\n\n", .{ n, k.resp_id, k.resp_id >> 32 }) catch unreachable);
    }
    try writeAll(k.fd, switch (k.api) {
        .anthropic => "event: ping\ndata: {\"type\":\"ping\"}\n\n",
        else => ": keep-alive\n\n",
    });
}

pub fn setHook(lm: *engine.Session, k: *const KeepAlive) void {
    armWire(k.fd);
    lm.st.chunk_hook = .{ .ctx = @ptrCast(@constCast(k)), .f = keepAlive };
}

pub const ParsedToolCall = tool_call.Parsed;

/// Tool schemas of the request being answered (per connection thread).
pub threadlocal var request_tools: ?std.json.Value = null;

pub fn parseToolCallAlloc(alloc: std.mem.Allocator, raw: []const u8) !ParsedToolCall {
    return tool_call.parse(alloc, raw, request_tools);
}

pub fn peerOf(cfg: ServerConfig, fd: ?libc.fd_t) access.Peer {
    const p = cfg.test_peer orelse if (fd) |f| access.ofFd(f) else .loopback;
    return if (p == .loopback and stranger) .neighbour else p;
}

/// This thread's connection comes from another user of this computer (set by connection()).
threadlocal var stranger = false;

fn ownerOf(cfg: ServerConfig, req: []const u8, fd: ?libc.fd_t) access.Owner {
    const addr = cfg.test_peer_addr orelse if (fd) |f| access.addrOfFd(f) else @as([16]u8, @splat(0));
    return access.owner(cfg.api_key, peerOf(cfg, fd), addr, req);
}

fn isEmbedPost(req: []const u8) bool {
    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse req.len;
    const req_line = req[0..line_end];
    return std.mem.startsWith(u8, req_line, "POST ") and std.mem.eql(u8, requestPath(req_line), "/v1/embeddings");
}

const no_key_body = "{\"error\":{\"type\":\"no_api_key\",\"message\":\"this needs an API key (MCP edits, restarts, and from a Tailscale device or another user of this computer anything but chat), and none is set: add ZINC_API_KEY=... to ~/.zinc/serve.env (zn setup makes one) and restart zn serve\"}}";

/// The status and body for a refused request (`v` is not .ok).
pub fn refusal(v: access.Verdict, req: []const u8) struct { status: []const u8, body: []const u8 } {
    return switch (v) {
        .ok, .forbidden => .{ .status = "403 Forbidden", .body = "{\"error\":{\"type\":\"forbidden\",\"message\":\"Host or Origin rejected, or a remote peer while no API key is set\"}}" },
        .no_key => .{ .status = "403 Forbidden", .body = no_key_body },
        .unauthorized => blk: {
            const f = ChatFailure.init(chatApi(req) orelse .openai, "401 Unauthorized", "authentication_error", "authentication_error", "missing or wrong API key");
            break :blk .{ .status = f.status, .body = f.body };
        },
    };
}

/// Answer a refused request and close. Its body is read and dropped for up to a second
/// (never kept or parsed): closing with it unread would reset the connection, and the
/// client would see that instead of the reply.
fn refuse(fd: libc.fd_t, v: access.Verdict, req: []const u8) void {
    const r = refusal(v, req);
    sendHttp(fd, r.status, "application/json", r.body);
    _ = libc.shutdown(fd, libc.SHUT.WR);
    var buf: [8192]u8 = undefined;
    const end = nowMs() + 1000;
    var got: usize = 0;
    while (got < 16 << 20) {
        const left = end - nowMs();
        var pfd = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (left <= 0 or libc.poll(&pfd, pfd.len, @intCast(left)) <= 0) return;
        const n = libc.read(fd, &buf, buf.len);
        if (n <= 0) return;
        got += @intCast(n);
    }
}

/// Whether the header block has a header called `name` (any case).
pub fn hasHeader(req_hdrs: []const u8, name: []const u8) bool {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next(); // request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) return true;
    }
    return false;
}

/// The trimmed value of header `name`, or null when absent.
pub fn headerValue(req_hdrs: []const u8, name: []const u8) ?[]const u8 {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// Whether header `name` carries `value` (any case, trimmed).
pub fn headerValueIs(req_hdrs: []const u8, name: []const u8, value: []const u8) bool {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[colon + 1 ..], " \t"), value)) return true;
    }
    return false;
}

/// Content-Length (0 when absent). Digits only; repeats must agree; too big for usize
/// is TooLarge.
fn parseContentLength(req_hdrs: []const u8) error{ BadLength, TooLarge }!usize {
    @setRuntimeSafety(true);
    var found: ?usize = null;
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Content-Length")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (val.len == 0) return error.BadLength;
        for (val) |ch| if (!std.ascii.isDigit(ch)) return error.BadLength;
        const n = std.fmt.parseInt(usize, val, 10) catch return error.TooLarge;
        if (found != null and found.? != n) return error.BadLength;
        found = n;
    }
    return found orelse 0;
}

pub fn ignoreSigpipe(previous: ?*libc.Sigaction) !void {
    if (@import("builtin").os.tag == .windows) return; // no SIGPIPE: send() fails instead
    const action: libc.Sigaction = .{
        .handler = .{ .handler = libc.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    if (libc.sigaction(.PIPE, &action, previous) != 0) return error.SigpipeSetupFailed;
}

pub fn writeAll(fd: libc.fd_t, data: []const u8) error{SocketWriteFailed}!void {
    var off: usize = 0;
    while (off < data.len) {
        const n = libc.write(fd, data.ptr + off, data.len - off);
        if (n < 0 and libc.errno(n) == .INTR) continue;
        if (n <= 0) return error.SocketWriteFailed;
        off += @intCast(n);
    }
    noteWire(fd);
}

pub fn sendHttp(fd: libc.fd_t, status: []const u8, content_type: []const u8, body: []const u8) void {
    sendHttpWith(fd, status, content_type, "", body);
}

/// sendHttp with `extra` header lines, each ending in \r\n.
pub fn sendHttpWith(fd: libc.fd_t, status: []const u8, content_type: []const u8, extra: []const u8, body: []const u8) void {
    // Early 200 headers already committed the status (see tickJson): only the
    // body follows, whatever it is (success JSON or an error JSON). Writing a
    // second status line would corrupt the response.
    if (keep_waiting.ka_sent and keep_waiting.ka_fd != null and keep_waiting.ka_fd.? == fd) {
        writeAll(fd, body) catch {};
        return;
    }
    var hdr_buf: [640]u8 = undefined;
    var req_id_buf: [160]u8 = undefined;
    const rid = request_cancel.currentId();
    const rid_hdr = if (rid.len > 0) (std.fmt.bufPrint(&req_id_buf, "X-Request-Id: {s}\r\n", .{rid}) catch "") else "";
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}Connection: close\r\n\r\n",
        .{ status, content_type, body.len, rid_hdr, extra },
    ) catch return;
    writeAll(fd, hdr) catch return;
    writeAll(fd, body) catch {};
}

/// The body's top-level "stream" is true (not a "stream" key inside messages or tools).
pub fn wantsStream(alloc: std.mem.Allocator, req: []const u8) bool {
    @setRuntimeSafety(true);
    const at = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, req[at + 4 ..], .{}) catch return false;
    defer parsed.deinit();
    return streamOf(parsed.value);
}

/// wantsStream of a body parsed already.
fn streamOf(root: ?std.json.Value) bool {
    const r = root orelse return false;
    if (r != .object) return false;
    const v = r.object.get("stream") orelse return false;
    return v == .bool and v.bool;
}

/// Tokens generated before `</think>`: 0 when thinking is off.
pub fn reasoningTokens(tok: *const bpe.Tokenizer, ids: []const u32, thinking: bool) usize {
    if (!thinking) return 0;
    const end = tok.special_to_id.get("</think>") orelse return 0;
    var n: usize = 0;
    for (ids) |id| {
        if (id == end) break;
        n += 1;
    }
    return n;
}

test "wantsStream reads the top-level stream field only" {
    const a = std.testing.allocator;
    const head = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try std.testing.expect(wantsStream(a, head ++ "{\"stream\" : true,\"messages\":[]}"));
    try std.testing.expect(!wantsStream(a, head ++ "{\"stream\":false,\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"x\",\"input\":{\"stream\":true}}]}]}"));
    try std.testing.expect(!wantsStream(a, head ++ "{\"messages\":[]}"));
    try std.testing.expect(!wantsStream(a, head ++ "not json \"stream\":true"));
}

test "parseContentLength: absent, empty, agreeing repeats, overflow is distinct" {
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength("GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength(""));
    try std.testing.expectEqual(@as(usize, 5), try parseContentLength("POST / HTTP/1.1\r\nContent-Length: 0005")); // leading zeros, no trailing CRLF
    try std.testing.expectEqual(@as(usize, 42), try parseContentLength("POST / HTTP/1.1\r\ncontent-length:\t 42 \t\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 5), try parseContentLength("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 05\r\n\r\n")); // repeats that numerically agree
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength("POST / HTTP/1.1\r\nX: Content-Length: 9\r\n\r\n")); // first colon ends the name
    for ([_][]const u8{ "Content-Length:\r\n", "Content-Length:  \t\r\n", "Content-Length: -1\r\n", "Content-Length: 1.0\r\n", "Content-Length: 1 0\r\n", "Content-Length: 5x\r\n" }) |h| {
        const req = try std.mem.concat(std.testing.allocator, u8, &.{ "POST / HTTP/1.1\r\n", h, "\r\n" });
        defer std.testing.allocator.free(req);
        try std.testing.expectError(error.BadLength, parseContentLength(req));
    }
    try std.testing.expectError(error.BadLength, parseContentLength("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n"));
    try std.testing.expectError(error.TooLarge, parseContentLength("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n"));
    var buf: [32]u8 = undefined;
    const max = try std.fmt.bufPrint(&buf, "{d}", .{std.math.maxInt(usize)});
    const max_req = try std.mem.concat(std.testing.allocator, u8, &.{ "POST / HTTP/1.1\r\nContent-Length: ", max, "\r\n\r\n" });
    defer std.testing.allocator.free(max_req);
    try std.testing.expectEqual(std.math.maxInt(usize), try parseContentLength(max_req));
}

const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const reqlog = @import("status/reqlog.zig");
pub const fallbacks = @import("status/fallbacks.zig");

/// What the last InvalidSampling is about (read by ChatFailure on the same request thread).
pub threadlocal var sampling_fault: []const u8 = "a sampling field is not a number";

pub const sse_headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";

/// Write SSE response headers, including `X-Request-Id` when an active request id is bound.
pub fn writeSseHeaders(fd: libc.fd_t) !void {
    const rid = request_cancel.currentId();
    if (rid.len == 0) return writeAll(fd, sse_headers);
    var buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &buf,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nX-Request-Id: {s}\r\nConnection: close\r\n\r\n",
        .{rid},
    ) catch return writeAll(fd, sse_headers);
    return writeAll(fd, hdr);
}

/// Whether an EOF from this thread's client means it left (connection() sets it once the
/// request is read). One that had already shut its write side then (a half-close) may still
/// be reading: for it only an error or a hangup counts.
pub threadlocal var eof_means_gone: bool = false;

/// Whether the client left. A proxy that gives up closes its socket: over TCP a FIN, which
/// is no hangup until a write fails, and a buffered reply writes nothing until it is done
/// (issue #71: each LiteLLM attempt that timed out ran on to the context limit). So the
/// EOF is read.
pub fn checkConnection(fd: libc.fd_t) !void {
    if (request_cancel.isCancelled()) return error.RequestCancelled;
    var fds = [_]libc.pollfd{.{ .fd = fd, .events = if (eof_means_gone) libc.POLL.IN else 0, .revents = 0 }};
    if (libc.poll(&fds, fds.len, 0) <= 0) return;
    if (fds[0].revents & ~@as(i16, libc.POLL.IN) != 0 or atEof(fd)) return error.ClientDisconnected;
}

/// After POLLIN: the client's EOF, or bytes past its request (read and dropped: one request
/// a connection).
fn atEof(fd: libc.fd_t) bool {
    var buf: [512]u8 = undefined;
    const n = libc.read(fd, &buf, buf.len);
    return n == 0 or (n < 0 and libc.errno(n) != .INTR);
}

/// The client has shut its write side already (its EOF is waiting); surplus bytes are dropped.
fn halfClosed(fd: libc.fd_t) bool {
    for (0..64) |_| {
        var fds = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&fds, fds.len, 0) <= 0 or fds[0].revents & @as(i16, libc.POLL.IN) == 0) return false;
        var buf: [512]u8 = undefined;
        if (libc.read(fd, &buf, buf.len) <= 0) return true;
    }
    return false;
}

pub fn bufferedHook(ctx: *anyopaque) anyerror!void {
    // prefill chunks of a buffered reply: early headers + whitespace keep-alives
    const f: *const libc.fd_t = @ptrCast(@alignCast(ctx));
    try tickJson(f.*);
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
    if (fd != null) lm.st.chunk_hook = .{ .ctx = @ptrCast(&hook_fd), .f = bufferedHook };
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
    reply_stop = c.hit;
    return text[0..c.end];
}

pub const Response = struct { status: []const u8, content_type: []const u8, body: []u8, extra: []const u8 = "" }; // extra: header lines, each ending in \r\n

pub fn requestTarget(req: []const u8) []const u8 {
    const line = std.mem.sliceTo(req, '\r');
    const method = std.mem.cutScalar(u8, line, ' ') orelse return "";
    return std.mem.sliceTo(method[1], ' ');
}

pub fn requestPath(req: []const u8) []const u8 {
    return std.mem.sliceTo(requestTarget(req), '?');
}

fn getRoute(req: []const u8, path: []const u8) bool {
    return std.mem.startsWith(u8, req, "GET ") and std.mem.eql(u8, requestPath(req), path);
}

fn jsonResponse(alloc: std.mem.Allocator, value: anytype) !Response {
    return .{
        .status = "200 OK",
        .content_type = "application/json",
        .body = try std.json.Stringify.valueAlloc(alloc, value, .{}),
    };
}

pub fn contextSize(cfg: ServerConfig) usize {
    if (cfg.slots) |sl| return sl.settings.max_context;
    if (cfg.loaded_model) |lm| return lm.max_context;
    return 0;
}

/// The engine's side of /zinc/stats (slot figures as of their last request).
pub const hal = @import("../../engine/hardware/hal.zig");

/// /health's and /zinc/stats' gpu state: none (no Gpu wired), ok (live), retired
/// (the device path failed and the host serves now; `gpu_error` names it).
fn gpuState(cfg: ServerConfig) hal.GpuState {
    // a retired device loses its pointers (scheduler retireDevices nulls st.gpu),
    // so the latch answers even with no live Gpu: retired, not none.
    if (hal.isRetired()) return .{ .state = "retired", .error_name = hal.retiredError() orelse "GpuDead" };
    if (gpuOf(cfg)) |x| return if (x.dead()) .{ .state = "retired", .error_name = hal.retiredError() orelse "GpuDead" } else .{ .state = "ok" };
    return .{};
}

fn engineStats(cfg: ServerConfig) zstats.Engine {
    const gs = gpuState(cfg);
    var e: zstats.Engine = .{ .model = model_id, .loaded = hasModel(cfg), .context_limit = contextSize(cfg), .experts = cfg.experts_mode, .gpu_error = gs.error_name, .gpu_state = gs.state };
    var dev: ?*engine.devstep.Dev = null;
    if (cfg.slots) |sl| {
        while (!sl.lock.tryLock()) std.atomic.spinLoopHint();
        defer sl.lock.unlock();
        e.generating = if (cfg.scheduler) |s| s.real_active.load(.monotonic) > 0 else sl.active != null;
        var newest: u64 = 0;
        for (sl.stats) |st| if (st.live and st.used >= newest) {
            newest = st.used;
            e.context_used = st.tokens;
        };
        dev = sl.settings.dev;
    } else if (cfg.loaded_model) |lm| {
        e.context_used = lm.history.items.len;
        dev = lm.st.dev;
    }
    if (dev) |d| if (d.xc) |xc| {
        e.expert_cache = .{
            .hits = @atomicLoad(u64, &xc.s.hits, .monotonic),
            .lookups = @atomicLoad(u64, &xc.s.lookups, .monotonic),
            .fills = @atomicLoad(u64, &xc.s.fills, .monotonic),
            .uses = @atomicLoad(u64, &xc.uses, .monotonic),
            .served = @atomicLoad(u64, &xc.s.hits, .monotonic) + @atomicLoad(u64, &xc.res_uses, .monotonic),
        };
    };
    if (engine.xadapt.active) |a| e.vram_plan = a.report();
    if (engine.placement.current) |p| e.planned = engine.placement.planned(p);
    if (cfg.tools) |rt| {
        if (rt.env.warm) |p| e.warm_shells = p.stats();
    }
    return e;
}

/// The vision tower, loading it now if lazy (null: none, or it failed to load).
pub fn visionOf(cfg: ServerConfig) ?*const engine.vision.Vision {
    return cfg.vision orelse if (cfg.vision_lazy) |l| l.get() else null;
}

fn hasVision(cfg: ServerConfig) bool {
    return cfg.vision != null or cfg.vision_lazy != null;
}

fn props(alloc: std.mem.Allocator, cfg: ServerConfig, full_path: bool) !Response {
    const ready = hasModel(cfg) and cfg.tokenizer != null;
    // report the sampling a request that sends none would get: default_sample over
    // the thinking-on, no-tools mode defaults (generation_config already folded in)
    const real = sampler.effective(cfg.default_sample, true, false);
    return jsonResponse(alloc, .{
        .role = "model",
        .model_path = if (full_path) cfg.model_path orelse "" else std.fs.path.basename(cfg.model_path orelse ""),
        .commit = @import("build_info").commit, // zn eval keys its history on these two
        .grammar = cfg.grammar,
        .total_slots = if (cfg.slots) |sl| sl.sessions.len else @as(usize, @intFromBool(cfg.loaded_model != null)),
        .default_generation_settings = .{
            .n_ctx = contextSize(cfg),
            .card_ctx = @import("../../engine/kv_cache/kv_room.zig").cardCtx(), // tokens at full speed (0: not known)
            .params = .{
                .n_predict = cfg.max_tokens,
                .temperature = real.temperature,
                .top_k = real.top_k,
                .top_p = real.top_p,
                .min_p = real.min_p,
                .presence_penalty = real.presence_penalty,
                .frequency_penalty = real.frequency_penalty,
                .repetition_penalty = real.repetition_penalty,
            },
        },
        // The encoder is native Zig. Expose its reasoning delimiters for the UI's template check.
        .chat_template = if (ready) "{# Zinc native chat encoder: <think>...</think> #}" else "",
        .chat_template_caps = .{ .reasoning_effort_levels = if (ready)
            @as([]const []const u8, &.{ "low", "high", "xhigh" })
        else
            @as([]const []const u8, &.{}) },
        .modalities = .{ .vision = ready and hasVision(cfg), .audio = false, .video = false },
        .cors_proxy_enabled = false,
        .ui_agent = false,
        .warming = engine.warm.status(),
    });
}

fn slotsResponse(alloc: std.mem.Allocator, cfg: ServerConfig) !Response {
    const Slot = struct { id: usize, n_ctx: usize, is_processing: bool };
    const n = if (cfg.slots) |sl| sl.sessions.len else @as(usize, @intFromBool(cfg.loaded_model != null));
    const sl = cfg.slots;
    const result = try alloc.alloc(Slot, n);
    defer alloc.free(result);
    for (result, 0..) |*slot, id| slot.* = .{ .id = id, .n_ctx = contextSize(cfg), .is_processing = if (sl) |x| x.processing(id) else false };
    return jsonResponse(alloc, result);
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

fn chatApi(req: []const u8) ?chat.Api {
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

test "routes accept a query string" {
    try std.testing.expectEqual(chat.Api.anthropic, chatApi("POST /v1/messages?beta=true HTTP/1.1").?);
    try std.testing.expectEqual(chat.Api.openai, chatApi("POST /v1/chat/completions HTTP/1.1").?);
    try std.testing.expectEqual(@as(?chat.Api, null), chatApi("POST /v1/messagesx HTTP/1.1"));
}

pub threadlocal var refusal_body_buf: [1024]u8 = undefined;

test "doneUntracked does not pop an active sessionFor cancel pointer" {
    var dummy: engine.Session = undefined;
    dummy.cancel = null;
    dummy.images = &.{};
    const cfg: ServerConfig = .{ .loaded_model = &dummy };
    const g = try request_cancel.begin(.{ .peer = .loopback }, "stack-guard-1");
    defer g.end();

    const lm = try sessionFor(cfg, &.{}, &.{});
    try std.testing.expect(lm.cancel != null);
    doneUntracked(cfg);
    // doneUntracked must leave the tracked session's cancel flag intact
    try std.testing.expect(lm.cancel != null);
    doneWith(cfg);
    try std.testing.expect(lm.cancel == null);
}

test "item 4: suggestPort is never the same port, even for odd ports" {
    try std.testing.expectEqual(@as(u16, 8081), suggestPort(8080));
    try std.testing.expectEqual(@as(u16, 8082), suggestPort(8081));
    try std.testing.expectEqual(@as(u16, 1024), suggestPort(65535));
    try std.testing.expect(suggestPort(8081) != 8081);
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

fn objectOf(root: ?std.json.Value) ?std.json.ObjectMap {
    const r = root orelse return null;
    return if (r == .object) r.object else null;
}

/// `parsed`: the chat body already parsed (null: parsed here, when the route needs it).
fn handleRequestWithSocket(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: ?libc.fd_t, parsed: ?Body) !Response {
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
    if (getRoute(req_line, "/props")) return props(alloc, cfg, who.peer == .loopback or who.keyed);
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
        var pre_buf: [512]u8 = undefined;
        const st = started_s.load(.monotonic);
        const r = last_rate.load(.monotonic);
        const mapped = std.mem.eql(u8, cfg.experts_mode, "mapped") and !@import("../../operating_systems/os.zig").darwin;
        var mode_buf: [48]u8 = undefined;
        // how the experts stay in RAM: locked, cgroup, ram or mapped
        const mode = if (cfg.experts_mode.len == 0) "" else try std.fmt.bufPrint(&mode_buf, "\"experts\":\"{s}\",", .{cfg.experts_mode});
        const pre = try std.fmt.bufPrint(&pre_buf, "\"pid\":{d},\"uptime_s\":{d},\"waiting\":{d},\"last_tok_s\":{d}.{d},{s}{s}{s}{s}", .{ libc.getpid(), if (st > 0) time(null) - st else 0, model_waiters.load(.monotonic), r / 10, r % 10, mode, if (mapped) "\"experts_warning\":\"" else "", if (mapped) engine.placement.not_resident else "", if (mapped) "\"," else "" });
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
        const item = .{ .id = model_id, .object = "model", .owned_by = "zinc", .created = started_s.load(.monotonic) };
        return jsonResponse(alloc, item);
    }
    if (std.mem.startsWith(u8, req_line, "GET /v1/models/")) {
        // any name maps to the one served model (see modelServed)
        const item = .{ .id = model_id, .object = "model", .owned_by = "zinc", .created = started_s.load(.monotonic) };
        return jsonResponse(alloc, item);
    }
    if (getRoute(req_line, "/v1/models")) {
        const loaded = hasModel(cfg);
        const item = .{
            .id = model_id,
            .object = "model",
            .owned_by = "zinc",
            .created = started_s.load(.monotonic),
            .status = .{ .value = "loaded" },
            .path = if (who.peer == .loopback or who.keyed) cfg.model_path orelse "" else std.fs.path.basename(cfg.model_path orelse ""),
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
        request_tools = toolsValue(tools_arena.allocator(), api_now, req_root);
        defer request_tools = null;
        var stop_buf: [stops.max_stops][]const u8 = undefined;
        if (req_root) |r| gp.stops = stops.parse(r, &stop_buf) catch |e| {
            const f = ChatFailure.fromError(api, e, null);
            return .{ .status = f.status, .content_type = "application/json", .body = try alloc.dupe(u8, f.body) };
        };
        reply_stop = null;
        defer reply_stop = null;
        reply_usage = .{};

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
            gp.sample = applySample(gp.sample, cfg.default_sample, prompt.thinking, request_tools != null, feats);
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
            lm.chat = gp.chat;
            defer lm.once = false;
            lm.guard_repeat = feats.repeat_guard;
            lm.guard_skip = repeat_guard.toolSpan(tok);
            defer lm.guard_repeat = false;
            const gen_ids = try generateBuffered(fd, lm, alloc, prompt.ids, gp.max_tokens, stop_id, gp.sample, tok, gp.stops);
            defer alloc.free(gen_ids);
            usage = .{ .input = prompt.ids.len, .cached = lm.reused_tokens, .output = gen_ids.len, .reasoning = reasoningTokens(tok, gen_ids, prompt.thinking), .truncated = cutShort(lm) };
            reply_usage = usage;
            cached = ChatTimings.cachedOf(lm);
            logUsage(measurements, prompt.ids.len, lm);
            reply_truncated = cutShort(lm);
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
            return .{ .status = "200 OK", .content_type = "application/json", .body = try responses.formatPol(alloc, raw_out, thinking, request_tools, ns, usage, .{ .no_tools = gp.no_tools, .single_call = gp.single_call }) };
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

/// /zinc/pause, /zinc/resume, /zinc/power (idle_api.zig).
fn idleRoute(alloc: std.mem.Allocator, cfg: ServerConfig, line: []const u8) !?Response {
    const method = std.mem.sliceTo(line, ' ');
    const target = std.mem.sliceTo(line[@min(line.len, method.len + 1)..], ' ');
    const r = try @import("settings/idle_api.zig").handle(alloc, cfg.governor, method, std.mem.sliceTo(target, '?')) orelse return null;
    return .{ .status = r.status, .content_type = "application/json", .body = r.body };
}

/// /zinc/conversations (all but generating), /zinc/settings, /zinc/admin, /zinc/mcp.
fn zincRoutes(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, who: access.Caller) !?Response {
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

/// The request's tools as one JSON array (Responses tools flattened), for typing call arguments.
/// Every entry the prompt renders (chat.encode) is here too: prompt and grammar agree.
/// (The tool-loop path strips/replaces server entries in agent_api.prepare instead.)
pub fn toolsValue(arena: std.mem.Allocator, api: chat.Api, root: ?std.json.ObjectMap) ?std.json.Value {
    const r = root orelse return null;
    const list = chat.requestTools(arena, api, r) catch return null;
    return .{ .array = std.json.Array.fromOwnedSlice(arena, arena.dupe(std.json.Value, list) catch return null) };
}

/// Until Ctrl+C / SIGTERM; then new connections stop, replies end at their next token, and
/// it returns whether every connection finished in time (false: the model is still in use).
pub fn serve(alloc: std.mem.Allocator, cfg: ServerConfig, out: *std.Io.Writer) !bool {
    // Cache the expert fallback setting before any request threads read it.
    _ = moe.bf16Down();
    access.learnName(); // the Host check's MagicDNS name, before any connection
    try ignoreSigpipe(null);
    const sock = listenOn(cfg.host, cfg.port) catch |e| {
        // Item 4: only AddressInUse says "port in use"; anything else names
        // itself. The suggested port is always a different one (never | 1).
        if (e == error.AddressInUse) {
            try out.print("zn serve: port {d} is already in use: another `zn serve` (or another program) has it; `zn stop` stops ours, or serve on --port {d}\n", .{ cfg.port, suggestPort(cfg.port) });
        } else {
            try out.print("zn serve: cannot listen on port {d} ({s})\n", .{ cfg.port, @errorName(e) });
        }
        try out.flush();
        return e;
    };
    var sock_open = true;
    defer if (sock_open) {
        _ = libc.close(sock);
    };
    // the Tailscale address too, when it is not covered already (a failure only warns)
    const extra: ?libc.fd_t = if (cfg.extra_host) |h| (if (std.mem.eql(u8, &h, &cfg.host) or cfg.host[0] == 0) null else listenOn(h, cfg.port) catch blk: {
        try out.print("zn serve: cannot listen on {d}.{d}.{d}.{d}:{d}; local only\n", .{ h[0], h[1], h[2], h[3], cfg.port });
        break :blk null;
    }) else null;
    defer if (extra) |e| {
        _ = libc.close(e);
    };

    started_s.store(time(null), .monotonic);
    if (cfg.pid_file) |p| writePid(p);
    try out.print("zn serve: listening on http://{d}.{d}.{d}.{d}:{d} (OpenAI /v1 + Anthropic /v1/messages)\n", .{
        cfg.host[0], cfg.host[1], cfg.host[2], cfg.host[3], cfg.port,
    });
    if (extra != null) try out.print("zn serve: and on http://{d}.{d}.{d}.{d}:{d} (Tailscale)\n", .{ cfg.extra_host.?[0], cfg.extra_host.?[1], cfg.extra_host.?[2], cfg.extra_host.?[3], cfg.port });
    // the memory ledger once at ready: who holds what (/zinc/stats has it live)
    zstats.readyTable(if (engine.placement.current) |p| engine.placement.planned(p) else .{}, out) catch {};
    try out.flush();

    // Ctrl+C wakes the poll through the self-pipe (operating_systems/shutdown.zig)
    var fds = [_]libc.pollfd{ .{ .fd = sock, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 }, .{ .fd = extra orelse -1, .events = libc.POLL.IN, .revents = 0 } };
    while (!shutdown.requested()) {
        if (libc.poll(&fds, fds.len, 1000) <= 0) continue;
        for ([_]usize{ 0, 2 }) |k| {
            if (fds[k].revents == 0) continue;
            // CLOEXEC: a restart (exec) must not inherit the sockets
            const cfd = acceptCloexec(fds[k].fd);
            if (cfd < 0) continue;
            if (cfg.io != null) dispatch(alloc, cfg, cfd) else connection(alloc, cfg, cfd);
        }
    }
    _ = libc.close(sock);
    sock_open = false;
    return drained(cfg.io, 1500);
}

fn writePid(path: [:0]const u8) void {
    const f = libc.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(libc.mode_t, 0o600));
    if (f < 0) return;
    defer _ = libc.close(f);
    var b: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}\n", .{libc.getpid()}) catch return;
    _ = libc.write(f, s.ptr, s.len);
}

/// After a stop: whether every connection ended within `ms` (else the model is still in use).
fn drained(io: ?std.Io, ms: i64) bool {
    const deadline = nowMs() + ms;
    while (open_connections.load(.acquire) > 0) {
        if (nowMs() >= deadline) return false;
        if (io) |i| std.Io.sleep(i, .fromMilliseconds(10), .awake) catch {};
    }
    return true;
}

/// A different port to suggest when `port` is taken: port+1, wrapping at
/// 65535 to 1024 (never the same port, even when `port` is odd).
pub fn suggestPort(port: u16) u16 {
    return if (port >= 65535) 1024 else port + 1;
}

fn listenOn(host: [4]u8, port: u16) !libc.fd_t {
    const sock = @import("../../operating_systems/os.zig").tcpSocket();
    if (sock < 0) return error.SocketFailed;
    errdefer _ = libc.close(sock);
    var one: c_int = 1;
    _ = libc.setsockopt(sock, libc.SOL.SOCKET, libc.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(host) };
    if (libc.bind(sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) < 0) {
        return if (libc._errno().* == @backingInt(libc.E.ADDRINUSE)) error.AddressInUse else error.BindFailed;
    }
    if (libc.listen(sock, 32) < 0) return error.ListenFailed;
    return sock;
}

/// Connection threads; chat requests queue on model_lock while holding one.
pub const max_connections = 64;
pub var open_connections: std.atomic.Value(usize) = .init(0);
/// Until when (nowMs) the client of a reply that ended in tool calls is expected with their results.
pub var owed_ms: std.atomic.Value(i64) = .init(0);

/// A reply ended: with `calls` its client works now, and comes back with their results.
pub fn owes(calls: bool) void {
    owed_ms.store(if (calls) nowMs() + 600_000 else 0, .monotonic);
}

/// Whether nobody needs this server now: no request, and no agent at work between two of its steps.
pub fn nobody() bool {
    return open_connections.load(.acquire) == 0 and nowMs() >= owed_ms.load(.monotonic);
}

test "a server is needed between two steps of a task: whoever got calls comes back with their results" {
    defer owes(false);
    owes(true);
    try std.testing.expect(!nobody());
    owes(false);
    try std.testing.expectEqual(open_connections.load(.acquire) == 0, nobody());
}

/// Of those, the last 16 only loopback may take: idle remote connections cannot keep this
/// machine's own clients (zn status, the UI on localhost) out.
const loopback_reserve = 16;

/// Answer `cfd` on its own thread, or 503 and close it when max_connections are open
/// (for a peer other than loopback, max_connections - loopback_reserve).
pub fn dispatch(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    const cap: usize = if (peerOf(cfg, cfd) == .loopback) max_connections else max_connections - loopback_reserve;
    if (open_connections.fetchAdd(1, .acq_rel) >= cap) {
        _ = open_connections.fetchSub(1, .acq_rel);
        sendHttp(cfd, "503 Service Unavailable", "application/json", "{\"error\":{\"type\":\"overloaded\",\"message\":\"too many connections\"}}");
        _ = libc.close(cfd);
        return;
    }
    if (std.Thread.spawn(.{}, connectionThread, .{ alloc, cfg, cfd })) |t| {
        t.detach();
    } else |err| {
        // never answered here: a chat request would wait for the model on the accept loop,
        // and nothing else, not even /v1/models, would be accepted meanwhile
        _ = open_connections.fetchSub(1, .acq_rel);
        const n = no_thread.fetchAdd(1, .monotonic) + 1;
        if (n & (n - 1) == 0) std.debug.print("zn serve: cannot start a connection thread ({s}): 503 ({d} so far)\n", .{ @errorName(err), n });
        sendHttpWith(cfd, "503 Service Unavailable", "application/json", "Retry-After: 1\r\n", "{\"error\":{\"type\":\"overloaded\",\"message\":\"no thread for this connection (out of memory or threads); retry\"}}");
        _ = libc.close(cfd);
    }
}

/// Connections refused because no thread could be started (logged at 1, 2, 4, 8, ...).
var no_thread: std.atomic.Value(u64) = .init(0);

fn connectionThread(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    defer _ = open_connections.fetchSub(1, .acq_rel);
    connection(alloc, cfg, cfd);
}

/// Read one request from `cfd`, answer it, close it.
pub fn connection(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    @setRuntimeSafety(true);
    defer _ = libc.close(cfd);
    stranger = peer_uid.of(cfd) == .stranger; // now: once the client closes, nobody can say
    const max_req_bytes: usize = 16 * 1024 * 1024;
    const max_header_bytes: usize = 64 * 1024;
    var tmp: [8192]u8 = undefined;

    // 30s socket read/write timeout to block slowloris stalls
    var tv: libc.timeval = .{ .sec = 30, .usec = 0 };
    _ = libc.setsockopt(cfd, libc.SOL.SOCKET, libc.SO.RCVTIMEO, &tv, @sizeOf(libc.timeval));
    _ = libc.setsockopt(cfd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));

    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(alloc);
    var ledgered: usize = 0; // req_buf's capacity in the ledger's `requests` (mem.zig)
    defer ledger.ram.getPtr(.requests).resize(ledgered, 0);
    var hdr_end: ?usize = null;
    var expected_total: usize = 0;
    var cl_given = false;
    var saw_eof = false;
    var cancel_guard: ?request_cancel.Guard = null;
    defer if (cancel_guard) |g| g.end();
    // a client that drips bytes passes the per-read timeout; this bounds the whole read
    const deadline = nowMs() + cfg.read_timeout_ms;

    while (req_buf.items.len < max_req_bytes) {
        if (request_cancel.isCancelled()) {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        }
        const left = deadline - nowMs();
        var pfd = [_]libc.pollfd{ .{ .fd = cfd, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 } };
        const poll_cap: i64 = if (cancel_guard != null) 50 else 30_000;
        const ready = if (left > 0) libc.poll(&pfd, pfd.len, @intCast(@min(left, poll_cap))) else 0;
        if (ready < 0 and libc.errno(ready) == .INTR) continue;
        if (shutdown.requested()) return sendShuttingDown(cfd, chatApi(req_buf.items) orelse .openai);
        if (request_cancel.isCancelled()) {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        }
        if (ready == 0) {
            if (deadline - nowMs() > 0) continue;
            // how much came, so a stalled client (or socket layer) can be told from a slow one
            var mb: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&mb, "{{\"error\":{{\"message\":\"request not received in time: {d} bytes of {d} in {d} ms\"}}}}", .{ req_buf.items.len, expected_total, cfg.read_timeout_ms }) catch "{\"error\":{\"message\":\"request not received in time\"}}";
            std.debug.print("zn serve: a request was not received in time: {d} bytes of {d} in {d} ms\n", .{ req_buf.items.len, expected_total, cfg.read_timeout_ms });
            sendHttp(cfd, "408 Request Timeout", "application/json", msg);
            return;
        }
        const n = libc.read(cfd, &tmp, tmp.len);
        saw_eof = n == 0;
        if (n <= 0) break;
        req_buf.appendSlice(alloc, tmp[0..@intCast(n)]) catch break;
        ledger.ram.getPtr(.requests).resize(ledgered, req_buf.capacity);
        ledgered = req_buf.capacity;
        if (hdr_end == null) {
            // only the new bytes (and 3 before them) can complete the blank line
            const from = req_buf.items.len - @min(req_buf.items.len, @as(usize, @intCast(n)) + 3);
            if (std.mem.indexOfPos(u8, req_buf.items, from, "\r\n\r\n")) |p| {
                hdr_end = p + 4;
                if (p > max_header_bytes) return sendHttp(cfd, "431 Request Header Fields Too Large", "application/json", "{\"error\":{\"message\":\"headers exceed 64 KiB\"}}");
                // who may ask is decided on the request line and headers alone: a refused
                // peer's body is never read, let alone parsed (JSON costs ~350x its size)
                const v = verdict(cfg, req_buf.items[0..hdr_end.?], cfd);
                if (v != .ok) return refuse(cfd, v, req_buf.items[0..hdr_end.?]);
                // bodies are read by Content-Length only: a chunked one would be cut wrong
                if (hasHeader(req_buf.items[0..p], "Transfer-Encoding")) {
                    sendHttp(cfd, "411 Length Required", "application/json", "{\"error\":{\"message\":\"Transfer-Encoding is not supported; send Content-Length\"}}");
                    return;
                }
                const cl = parseContentLength(req_buf.items[0..p]) catch |err| switch (err) {
                    error.BadLength => {
                        sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"invalid Content-Length\"}}");
                        return;
                    },
                    error.TooLarge => max_req_bytes,
                };
                cl_given = hasHeader(req_buf.items[0..p], "Content-Length");
                expected_total = std.math.add(usize, hdr_end.?, cl) catch max_req_bytes + 1;
                if (expected_total > max_req_bytes) {
                    sendHttp(cfd, "413 Payload Too Large", "application/json", "{\"error\":{\"message\":\"request exceeds 16 MiB limit\"}}");
                    return;
                }
                // register X-Request-Id right after headers pass auth so cancel works even during slow body upload
                const hdr_slice = req_buf.items[0..hdr_end.?];
                if (chatApi(hdr_slice) != null or isEmbedPost(hdr_slice)) {
                    const raw_rid = headerValue(req_buf.items[0..p], "X-Request-Id");
                    cancel_guard = request_cancel.begin(ownerOf(cfg, hdr_slice, cfd), raw_rid) catch |err| {
                        var extra_buf: [200]u8 = undefined;
                        const trimmed_rid = if (raw_rid) |r| std.mem.trim(u8, r, " \t") else "";
                        const rid_hdr = if (request_cancel.isValidId(trimmed_rid))
                            (std.fmt.bufPrint(&extra_buf, "X-Request-Id: {s}\r\n", .{trimmed_rid}) catch "")
                        else
                            "";
                        switch (err) {
                            error.DuplicateRequestId => sendHttpWith(cfd, "409 Conflict", "application/json", rid_hdr, "{\"error\":{\"type\":\"conflict\",\"message\":\"request id is already active\"}}"),
                            error.RegistryFull => {
                                var full_buf: [240]u8 = undefined;
                                const extra = std.fmt.bufPrint(&full_buf, "{s}Retry-After: 1\r\n", .{rid_hdr}) catch "Retry-After: 1\r\n";
                                sendHttpWith(cfd, "503 Service Unavailable", "application/json", extra, "{\"error\":{\"type\":\"overloaded\",\"message\":\"too many active tracked requests\"}}");
                            },
                        }
                        return;
                    };
                }
                // B10: a client waiting on Expect: 100-continue must not stall; refusals
                // above have already returned, so they never get this interim reply
                if (std.mem.endsWith(u8, std.mem.sliceTo(req_buf.items[0..p], '\r'), "HTTP/1.1") and
                    headerValueIs(req_buf.items[0..p], "Expect", "100-continue") and
                    req_buf.items.len < expected_total)
                {
                    writeAll(cfd, "HTTP/1.1 100 Continue\r\n\r\n") catch {};
                }
            } else if (req_buf.items.len > max_header_bytes) {
                return sendHttp(cfd, "431 Request Header Fields Too Large", "application/json", "{\"error\":{\"message\":\"headers exceed 64 KiB\"}}");
            }
        }
        if (hdr_end != null and req_buf.items.len >= expected_total) break;
    }
    if (req_buf.items.len == 0) return;
    // Trim to Content-Length when present. Otherwise accept a body already read with the headers.
    if (cl_given and hdr_end != null and req_buf.items.len >= expected_total) req_buf.shrinkRetainingCapacity(expected_total);
    if (hdr_end == null or req_buf.items.len < expected_total) {
        sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"the request ended before its headers or Content-Length\"}}");
        return;
    }
    if (!std.mem.startsWith(u8, requestPath(req_buf.items), "/zinc/files")) switch (jsonShape(req_buf.items[hdr_end.?..], maxValues(req_buf.items))) {
        .ok => {},
        .deep => return sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"JSON nested deeper than 256 levels\"}}"),
        .many => return sendHttp(cfd, "413 Payload Too Large", "application/json", "{\"error\":{\"message\":\"the JSON body holds too many values (262144 at most; 2097152 for an import)\"}}"),
    };
    // from here an EOF is a client that left, unless it had half-closed by now
    eof_means_gone = !(saw_eof or halfClosed(cfd));
    defer eof_means_gone = false;
    // generation is one at a time; everything else answers at once
    const api = chatApi(req_buf.items);
    const locked = cfg.io != null and (api != null or conv_turn.route(req_buf.items) != null);
    if (locked) switch (waitForModel(cfg, cfd)) {
        .locked => {},
        .gone => return,
        .cancelled => {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        },
        .shutdown => return sendShuttingDown(cfd, api orelse .openai), // a conversation turn has no api
        .timeout => {
            const route = api orelse { // a conversation turn
                sendHttpWith(cfd, "503 Service Unavailable", "application/json", "Retry-After: 10\r\n", "{\"error\":{\"type\":\"overloaded\",\"message\":\"the model is busy; retry later\"}}");
                return;
            };
            const f = if (route == .anthropic)
                ChatFailure.init(.anthropic, "529 Overloaded", "", "overloaded_error", "the model is busy; retry later")
            else
                ChatFailure.init(route, "503 Service Unavailable", "overloaded", "", "the model is busy; retry later");
            sendHttpWith(cfd, f.status, "application/json", "Retry-After: 10\r\n", f.body);
            return;
        },
    };
    defer if (locked) {
        if (cfg.scheduler) |s| s.unseat() else model_lock.unlock(cfg.io.?);
    };
    if (api != null and shutdown.requested()) return sendShuttingDown(cfd, api.?);
    serveRequest(alloc, cfg, req_buf.items, cfd);
}

fn sendShuttingDown(fd: libc.fd_t, api: chat.Api) void {
    const f = ChatFailure.shuttingDown(api);
    sendHttp(fd, f.status, "application/json", f.body);
}

pub fn serveRequest(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: libc.fd_t) void {
    resetEarlyHeaders();
    reqlog.begin(req);
    reply_truncated = false;
    defer reqlog.end(reply_truncated);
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
        request_tools = toolsValue(tools_arena.allocator(), api_now, req_root);
        defer request_tools = null;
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
        gp.sample = applySample(gp.sample, cfg.default_sample, prompt.thinking, request_tools != null, feats);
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

pub fn isServerAlive(port: u16) bool {
    const sock = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (sock < 0) return false;
    defer _ = libc.close(sock);

    var addr: libc.sockaddr.in = .{
        .family = libc.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };
    return libc.connect(sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) == 0;
}

test {
    _ = @import("http_test.zig");
    _ = @import("http_bounds_test.zig");
    _ = @import("http_sampling_test.zig");
    _ = @import("http_stream_test.zig");
    _ = @import("http_thinking_test.zig");
    _ = @import("http_wire_test.zig");
    _ = @import("json_limits.zig");
    _ = @import("keep_waiting.zig");
    _ = @import("model_queue.zig");
    _ = @import("prompt_tokens.zig");
    _ = @import("request_settings.zig");
    _ = @import("formats/reply_json.zig");
    _ = @import("formats/reply_stream.zig");
    _ = @import("formats/live_stream.zig");
    _ = @import("status/failure.zig");
    _ = @import("../web_page/serve_files.zig");
}
