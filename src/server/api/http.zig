//! The HTTP server: accepts connections, routes requests, and formats the OpenAI, Anthropic
//! and Responses replies. One thread a connection; the per-request state is threadlocal.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const stream_decoder = @import("../../engine/tokenizer/stream_decoder.zig");
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const tool_call = @import("formats/tool_call.zig");
pub const responses = @import("formats/responses.zig");
const think_req = @import("formats/think_req.zig");
pub const repeat_guard = @import("../../engine/text_generation/choosing_words/repeat_guard.zig");
pub const placement = @import("../../engine/text_generation/many_chats/placement.zig");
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
pub const Image = @import("../../engine/chats/session.zig").Image;
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const tools_mod = @import("../../agent_tools/tools.zig");
const beneath = @import("../../agent_tools/files/beneath.zig");
const agent = @import("agent/agent.zig");
const agent_api = @import("agent/agent_api.zig");
const tools_http = @import("agent/tools_http.zig");
const access = @import("../access/access.zig");
const peer_uid = @import("../access/peer_uid.zig");
pub const conv_store = @import("../chat_history/conv_store.zig");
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
const json_limits = @import("formats/json_limits.zig");
const serve_files = @import("../web_page/serve_files.zig");
pub const keep_waiting = @import("keep_waiting.zig");
const http_thinking_test = @import("http_thinking_test.zig");
const http_wire_test = @import("http_wire_test.zig");
const connection_zig = @import("connection.zig");
pub const headers = @import("headers.zig");
const server_state = @import("status/server_state.zig");
const routes_zig = @import("routes.zig");
const chat_request = @import("chat_request.zig");
pub const modelServed = server_state.modelServed;
pub const hasHeader = headers.hasHeader;
pub const headerValue = headers.headerValue;
pub const headerValueIs = headers.headerValueIs;
pub const wantsStream = headers.wantsStream;
pub const bufferedHook = chat_request.bufferedHook;
pub const cutAtStop = chat_request.cutAtStop;
pub const requestTarget = headers.requestTarget;
pub const requestPath = headers.requestPath;
pub const contextSize = server_state.contextSize;
pub const visionOf = server_state.visionOf;
pub const tokenize = routes_zig.tokenize;
pub const chatApi = routes_zig.chatApi;
pub const handleRequest = chat_request.handleRequest;
pub const refused = chat_request.refused;
pub const toolsValue = chat_request.toolsValue;
pub const dispatch = connection_zig.dispatch;
pub const connection = connection_zig.connection;
pub const serveRequest = routes_zig.serveRequest;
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
pub const paramError = request_settings.paramError;
pub const applySample = request_settings.applySample;
pub const parseGenParams = request_settings.parseGenParams;
pub const genParams = request_settings.genParams;
pub const Prompt = prompt_tokens_zig.Prompt;
pub const planImages = prompt_tokens_zig.planImages;
pub const withImages = prompt_tokens_zig.withImages;
pub const withImagesFit = prompt_tokens_zig.withImagesFit;
pub const lengthWithImages = prompt_tokens_zig.lengthWithImages;
pub const tooManyWith = prompt_tokens_zig.tooManyWith;
pub const withImagesHook = prompt_tokens_zig.withImagesHook;
pub const encodeImages = prompt_tokens_zig.encodeImages;
pub const ImageProgress = prompt_tokens_zig.ImageProgress;
pub const wantsProgress = prompt_tokens_zig.wantsProgress;
pub const promptIdsCapped = prompt_tokens_zig.promptIdsCapped;
pub const promptIds = prompt_tokens_zig.promptIds;
pub const ChatFailure = failure_zig.ChatFailure;
pub const failureText = failure_zig.failureText;
pub const statsJson = server_state.statsJson;
pub const reportChatFailure = failure_zig.reportChatFailure;
pub const reportChatFailureMode = failure_zig.reportChatFailureMode;
pub const streamLiveResponses = live_stream.streamLiveResponses;
pub const logUsage = live_stream.logUsage;
pub const ChatTimings = live_stream.ChatTimings;
pub const streamLiveOpenAi = live_stream.streamLiveOpenAi;
pub const streamLiveAnthropic = live_stream.streamLiveAnthropic;
pub const AntUsage = live_stream.AntUsage;
pub const maxValues = json_limits.maxValues;
pub const jsonShape = json_limits.jsonShape;
pub const lockModel = model_queue.lockModel;
pub const unlockModel = model_queue.unlockModel;
pub const waitForModel = model_queue.waitForModel;
pub const serveStatic = serve_files.serveStatic;
pub const serveFileDownload = serve_files.serveFileDownload;
pub const testConnection = http_thinking_test.testConnection;
pub const testDispatch = http_thinking_test.testDispatch;
const acceptCloexec = http_wire_test.acceptCloexec;

pub const model_id = "qwen4-35b-a3b";

var foreign_model_logged: std.atomic.Value(bool) = .init(false);

pub fn noteForeignModel(root: ?std.json.ObjectMap) void {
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
pub const ui_html = @embedFile("../web_page/ui.html");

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
    /// The user's own Tailscale devices get what this computer gets (config "tailscale_owner").
    tailscale_owner: bool = false,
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
    /// Ends serve() after so long without a request (unused.zig); 0: never.
    quit_after_ms: u64 = 0,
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
pub var last_rate: std.atomic.Value(u32) = .init(0);
pub extern "c" fn time(t: ?*i64) i64;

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

pub fn hasModel(cfg: ServerConfig) bool {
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

fn keepAliveStop(ctx: *anyopaque) anyerror!void {
    const k: *const KeepAlive = @ptrCast(@alignCast(ctx));
    if (shutdown.requested()) return error.ShuttingDown;
    try checkConnection(k.fd);
}

pub fn setHook(lm: *engine.Session, k: *const KeepAlive) void {
    armWire(k.fd);
    lm.st.chunk_hook = .{ .ctx = @ptrCast(@constCast(k)), .f = keepAlive, .stop = keepAliveStop };
}

pub const ParsedToolCall = tool_call.Parsed;

/// Tool schemas of the request being answered (per connection thread).
pub threadlocal var request_tools: ?std.json.Value = null;

/// The C ABI's request (capi/): its tools for this thread's reply, null when it ends.
pub fn setRequestTools(t: ?std.json.Value) void {
    request_tools = t;
}

pub fn parseToolCallAlloc(alloc: std.mem.Allocator, raw: []const u8) !ParsedToolCall {
    return tool_call.parse(alloc, raw, request_tools);
}

pub fn peerOf(cfg: ServerConfig, fd: ?libc.fd_t) access.Peer {
    const p = cfg.test_peer orelse if (fd) |f| access.ofFd(f) else .loopback;
    // a TCP loopback peer whose user nobody can name (not Linux, WSL) is a neighbour,
    // not the owner: any account on this computer could be speaking (peer_uid.zig)
    const real_tcp = cfg.test_peer == null and fd != null and !access.unixFd(fd.?);
    const judged = access.demoteLoopback(p, program, real_tcp);
    if (judged != p) return judged;
    if (p != .tailscale) return p;
    const f = fd orelse return p;
    // This computer's own Tailscale address: tailscaled would say "yours" for every user of it
    if (access.fromHere(f)) return access.hereOverTailscale(program, cfg.tailscale_owner);
    // tailscaled says whether it is the user's own device (cached 30 s by address)
    return if (cfg.tailscale_owner and @import("../tailnet.zig").owns(f)) .owner else p;
}

/// Whose program is at the other end of this thread's connection (set by connection()); it
/// says something only for a program on this computer.
pub threadlocal var program: peer_uid.Owner = .unknown;

pub fn ownerOf(cfg: ServerConfig, req: []const u8, fd: ?libc.fd_t) access.Owner {
    const addr = cfg.test_peer_addr orelse if (fd) |f| access.addrOfFd(f) else @as([16]u8, @splat(0));
    return access.owner(cfg.api_key, peerOf(cfg, fd), addr, req);
}

pub fn isEmbedPost(req: []const u8) bool {
    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse req.len;
    const req_line = req[0..line_end];
    return std.mem.startsWith(u8, req_line, "POST ") and std.mem.eql(u8, requestPath(req_line), "/v1/embeddings");
}

pub const no_key_body = "{\"error\":{\"type\":\"no_api_key\",\"message\":\"this needs an API key (MCP edits, restarts, and from a Tailscale device or another user of this computer anything but chat), and none is set: add ZINC_API_KEY=... to ~/.zinc/serve.env (zn setup makes one) and restart zn serve\"}}";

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
pub fn refuse(fd: libc.fd_t, v: access.Verdict, req: []const u8) void {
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
pub fn halfClosed(fd: libc.fd_t) bool {
    for (0..64) |_| {
        var fds = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&fds, fds.len, 0) <= 0 or fds[0].revents & @as(i16, libc.POLL.IN) == 0) return false;
        var buf: [512]u8 = undefined;
        if (libc.read(fd, &buf, buf.len) <= 0) return true;
    }
    return false;
}

pub const Response = struct { status: []const u8, content_type: []const u8, body: []u8, extra: []const u8 = "" }; // extra: header lines, each ending in \r\n

/// The engine's side of /zinc/stats (slot figures as of their last request).
pub const hal = @import("../../engine/hardware/hal.zig");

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
        out.flush() catch {};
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
    out.flush() catch {}; // (the socket and pid file stand: a log that cannot be flushed must not end serve)

    var unused: @import("../unused.zig").Unused = .start(cfg.quit_after_ms, nowMs());
    // Ctrl+C wakes the poll through the self-pipe (operating_systems/shutdown.zig)
    var fds = [_]libc.pollfd{ .{ .fd = sock, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 }, .{ .fd = extra orelse -1, .events = libc.POLL.IN, .revents = 0 } };
    while (!shutdown.requested()) {
        if (libc.poll(&fds, fds.len, 1000) <= 0) {
            if (!unused.over(nowMs(), !nobody())) continue;
            out.print("zn serve: no chat and no request for {d} min, stopping\n", .{cfg.quit_after_ms / std.time.ms_per_min}) catch {};
            out.flush() catch {};
            break;
        }
        _ = unused.over(nowMs(), true);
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
    _ = @import("formats/json_limits.zig");
    _ = @import("keep_waiting.zig");
    _ = @import("model_queue.zig");
    _ = @import("prompt_tokens.zig");
    _ = @import("request_settings.zig");
    _ = @import("formats/reply_json.zig");
    _ = @import("formats/reply_stream.zig");
    _ = @import("formats/live_stream.zig");
    _ = @import("status/failure.zig");
    _ = @import("../web_page/serve_files.zig");
    _ = @import("headers.zig");
    _ = @import("../asr.zig"); // speech to text (the microphone button)
    _ = @import("../unused.zig");
    _ = @import("../unused_test.zig");
    _ = @import("../link_judge.zig");
}
