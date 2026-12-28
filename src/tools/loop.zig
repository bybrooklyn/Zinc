//! The agent loop (docs/29): generate; run the built-in calls; append the results in the
//! chat template's tool format; generate again, up to a step limit. Each step's prompt is
//! the last prompt + its reply + the tool turns, token for token, so the session's history
//! is a prefix and nothing is prefilled twice. Calls to the client's own tools end the
//! turn and go back to it.
const std = @import("std");
const shutdown = @import("../sys/shutdown.zig");
const libc = @import("../sys/pc.zig").c;
const bpe = @import("../tok/bpe.zig");
const tool_call = @import("../server/tool_call.zig");
const tool = @import("tool.zig");
const hosts = @import("hosts.zig");
const url_out = @import("url_out.zig");
const link_gate = @import("link_gate.zig");
const approvals = @import("approvals.zig");
const settings = @import("settings.zig");
const prefetch = @import("prefetch.zig");
const repeat_guard = @import("../tok/repeat_guard.zig");
const Value = std.json.Value;

pub const Event = union(enum) {
    reasoning: []const u8,
    content: []const u8,
    /// A model reply of the turn starts (round k): its reasoning/content deltas follow.
    round_start: usize,
    /// Reply k ended (a tool batch may follow); the next round_start is k+1.
    round_end: usize,
    zinc: []const u8, // one `event: zinc` payload (JSON)
    /// A progress line while a call runs ("fetching example.com…"), with that call's
    /// id: the harness sink forwards it as a tool_progress record; /v1 sinks ignore it.
    zinc_progress: struct { id: []const u8, line: []const u8 },
    /// How far the prompt is read, and a call as far as it is written: `zn chat` shows both.
    reading: struct { done: usize, total: usize },
    writing: struct { tokens: usize, body: []const u8 },
    client_call: struct { name: []const u8, arguments: []const u8 },
    step: Step, // a built-in call ran (after its tool_end): for API-shaped results
    /// "Answer now": stop thinking/tool use at the next safe point and answer with what
    /// there is. The loop consumes it; sinks need not forward it.
    answer_now,
};

pub const Sink = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, ev: Event) anyerror!void,
    /// Runs while a call waits for approval: keep-alives, and an error when the client left.
    tick: ?*const fn (ctx: *anyopaque) anyerror!void = null,
    /// The server's "answer now" flag for this turn (null: no such button).
    answer_now: ?*const std.atomic.Value(bool) = null,
    /// The client sees tool_approval events (a stream): else calls that need one are denied.
    can_ask: bool = true,
    /// The user stopped the turn (on `ctx`): the generation ends at the next token, calls
    /// not run yet are cancelled, an approval wait ends, and nothing more is generated.
    stopped: ?*const fn (ctx: *anyopaque) bool = null,

    pub fn send(s: Sink, ev: Event) !void {
        return s.f(s.ctx, ev);
    }

    pub fn isStopped(s: Sink) bool {
        const f = s.stopped orelse return false;
        return f(s.ctx);
    }
};

/// Serialises a sink (and its JSON payloads) for parallel rounds: workers only emit
/// progress lines, the main thread everything else. The lock is atomic, not Io, so
/// a worker never needs an Io to hold it. One shared guard (the lock) plus a
/// per-call Prog (the call id a progress line belongs to).
const SinkGuard = struct {
    mu: std.atomic.Mutex = .unlocked,
    sink: Sink,

    fn lock(g: *SinkGuard) void {
        while (!g.mu.tryLock()) std.atomic.spinLoopHint();
    }
    fn send(g: *SinkGuard, ev: Event) anyerror!void {
        g.lock();
        defer g.mu.unlock();
        try g.sink.send(ev);
    }
};

const Prog = struct {
    g: *SinkGuard,
    id: []const u8,

    fn progress(ctx: *anyopaque, line: []const u8) void {
        const p: *Prog = @ptrCast(@alignCast(ctx));
        p.g.lock();
        defer p.g.mu.unlock();
        p.g.sink.send(.{ .zinc_progress = .{ .id = p.id, .line = line } }) catch {};
    }
};

/// tool_choice of one step: the request's (first step), auto, or none (the last).
pub const Choice = enum { request, auto, none };

pub const StepOut = struct {
    ids: []const u32, // the reply's tokens (no stop token)
    /// Per call in `calls`, the id already shown for it ("": none). Empty: none shown.
    call_ids: []const []const u8 = &.{},
    reasoning: usize = 0, // reply tokens generated before </think>
    calls: []const []const u8, // raw <tool_call> bodies
    truncated: bool = false,
    /// "Answer now" closed the thinking (the bridge went in): this reply already answers,
    /// so its calls (none can follow </think> in that reply) are not run.
    answered_now: bool = false,
    looped: bool = false, // the repeat guard ended it
    stop: ?[]const u8 = null, // the request stop string that ended the reply
    /// A call the decoder dropped this step ("truncated"/"in_thinking", stream_decoder);
    /// the harness loop feeds it back as a tool error instead of ending silently.
    dropped_call: []const u8 = "",
    reused: usize = 0, // prompt tokens the session already had
    prompt_ns: u64 = 0,
    work_ns: u64 = 0,
    ttft_ns: ?u64 = null,
};

/// One generation: stream reasoning/content to the sink, return the reply. Allocate from
/// `arena`.
pub const Generator = struct {
    ctx: *anyopaque,
    step: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, prompt: []const u32, choice: Choice, sink: Sink) anyerror!StepOut,
};

/// The model side of streaming tool-result prefill (harness turns only): the
/// loop hands the driver the reply's tokens and the tool result's header, the
/// driver prefills every stable token the tool emits (see `Streamer`), and the
/// next generation reuses all of it. `begin` runs lazily, on the streamer's
/// worker thread, at the first emitted byte; `try_begin` refuses (no free
/// slot) instead of blocking the tool. `a` is scratch: copy what you keep.
pub const Prefiller = struct {
    ctx: *anyopaque,
    /// Fix the reply: history + header are prefilled (and rolled back on error).
    begin: *const fn (ctx: *anyopaque, a: std.mem.Allocator, history: []const u32, header: []const Seg) anyerror!void,
    try_begin: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, history: []const u32, header: []const Seg) anyerror!void = null,
    /// Prefill `ids` (a stable prefix of the emitted text, in order).
    feed: *const fn (ctx: *anyopaque, a: std.mem.Allocator, ids: []const u32) anyerror!void,
    /// The tool ended: prefill `trailer` (special segments) and keep the state.
    finish: *const fn (ctx: *anyopaque, a: std.mem.Allocator, trailer: []const Seg) anyerror!void,
    /// Let the scheduler slot go while the tool runs (scheduler mode only).
    release_for_tool: ?*const fn (ctx: *anyopaque) void = null,
    /// Undo the stream, back to where `begin` found it.
    rollback: *const fn (ctx: *anyopaque) void,

    pub fn beginNb(p: Prefiller, a: std.mem.Allocator, history: []const u32, header: []const Seg) anyerror!void {
        if (p.try_begin) |t| return t(p.ctx, a, history, header);
        return p.begin(p.ctx, a, history, header);
    }
};

pub const Env = struct {
    tok: *const bpe.Tokenizer,
    gen: Generator,
    reg: *const tool.Registry,
    tenv: *const tool.Env,
    mode: settings.Mode = .auto,
    max_steps: usize = 8,
    /// A chat's turn (the web chat, zn chat): it goes on until the model is done. max_steps is
    /// only a safety net, the same call with the same result again and again ends it, and either
    /// way the model has a last step without tools to answer in (never a note in the reply).
    long: bool = false,
    /// A web chat: run_code's output is shown while it runs.
    live: bool = false,
    /// A web chat: in auto mode no address is asked about, Zinc decides (link_gate.zig).
    decides: bool = false,
    judge: ?link_gate.Judge = null,
    /// The context in tokens (0: unknown): a long turn stops calling tools before it is full.
    context: usize = 0,
    approval_timeout_ms: u64 = 10 * 60 * 1000,
    /// Zn's own chat/web-UI path: run a step's independent calls together (bounded).
    /// Off: /v1 turns keep their serial behaviour and event order untouched.
    parallel: bool = false,
    /// How many calls run at once in a parallel round; streamed prefill
    /// (serial path only) is in `prefill` below.
    parallel_max: usize = 4,
    /// Prefill tool results as they stream (null: one-shot, as before).
    prefill: ?Prefiller = null,
    /// Harness callers only (zn chat / agent loop): stop a doom-looping turn.
    /// A plain /v1 caller never gets its reply cut or altered for repetition.
    doom_guard: bool = false,
    /// Harness turn: an unknown/out-of-schema call is fed back as a tool error
    /// (counted + logged) instead of ending the turn as a client call. Set from
    /// turn_mode.features().harness; API turns keep routing to the client.
    harness: bool = false,
    /// The client keeps the conversation and wants what the tools here gave: a `round` event after
    /// each step's calls (zn chat, "zinc_rounds"). Its next request then has all this turn read.
    rounds: bool = false,
    /// The client has hooks of its own for the web's and MCP's tools ("zinc_hooks"): it is asked
    /// before such a call runs, after it, or both.
    hooks: struct { before: bool = false, after: bool = false, wait_ms: u64 = hook_wait_ms } = .{},
};

pub const Turn = struct {
    prompt: []const u32,
    /// The prompt ends inside <think> (else "<think></think>" was written for the model).
    thinking: bool,
    /// Every tool the prompt shows (client's and built-ins), OpenAI shape: types arguments.
    tools: ?Value = null,
    conversation: []const u8 = "",
    /// The user's last message (obvious look-ups fire the speculative search before
    /// generation starts); empty: only the thinking stream can fire it.
    user: []const u8 = "",
    /// AGENTS.md/CLAUDE.md project instructions rode in the prompt: untrusted
    /// (repo files), so the turn starts tainted (the injection gate).
    project_instructions: bool = false,
};

pub const Step = struct {
    id: []const u8,
    /// Content parts written before this step (docs/29): the order of text and steps.
    after: usize = 0,
    name: []const u8,
    args: Value,
    ok: bool,
    summary: []const u8,
    ms: u64,
    preview: []const u8,
    /// Why Zinc did not do it (link_gate.zig), for the page; "" for every other step.
    reason: []const u8 = "",
    /// The whole result the model saw (for storing the turn; not in tool_end).
    text: []const u8 = "",
    sources: []const tool.Source = &.{},
    files: []const tool.FileOut = &.{},
    /// run_code in a web chat: what it printed, as the live view had it (its end, 16 KB).
    output: ?[]const u8 = null,
    /// write_file, edit_file: what changed (tool.Result).
    file: ?tool.FileChange = null,
    diff: ?[]const u8 = null,
    /// The model-written `description` arg (a label for the UI; "" when none was given).
    /// Also inside `args`; repeated here so tool_end and stored steps carry it directly.
    description: []const u8 = "",
    /// The reply round that made the call (0 = first generation).
    round: usize = 0,
};

/// One round's timings (docs/29), each phase summed over the round (the first step's
/// prefill and last step's next-token are 0). Accumulates into Outcome.round.
/// decode = parsing the reply's calls; execute = the built-ins ran; prefill = the
/// ENCODING of the tool results (the session's prompt processing of them is the next
/// step's prompt_ns, NOT counted here); next-token = the next step's ttft_ns (its
/// prefill + first token), measured inside the session, not wall time in the loop.
/// The step's own prompt_ns/work_ns are carried in gens[] for the reqlog totals.
pub const Round = struct {
    decode_ms: f64 = 0,
    execute_ms: f64 = 0,
    prefill_ms: f64 = 0,
    next_token_ms: f64 = 0,
    decode_ns: u64 = 0,
    execute_ns: u64 = 0,
    prefill_ns: u64 = 0,
    next_token_ns: u64 = 0,
};

/// A generation's figures: the reuse test checks `reused` covers all of the last history.
pub const Gen = struct { prompt: usize, reused: usize, produced: usize, reasoning: usize = 0, prompt_ns: u64 = 0, work_ns: u64 = 0, ttft_ns: ?u64 = null };

pub const Call = struct { name: []const u8, arguments: []const u8 };

/// What a turn cut short by the context says (the context_full event's message).
pub const context_full_text = "stopped: the next tool step does not fit the context (compact or start a new conversation)";

pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    content: []const u8 = "",
    reasoning: []const u8 = "",
    /// Visible text per reply (index k = reply k, "" where none); the last is the final
    /// answer. `content` is their concatenation, as before.
    content_parts: []const []const u8 = &.{},
    /// Reasoning per reply, aligned with content_parts.
    reasoning_parts: []const []const u8 = &.{},
    steps: []const Step = &.{},
    gens: []const Gen = &.{},
    client_calls: []const Call = &.{},
    /// The last prompt + reply: the conversation's tokens so far.
    ids: []const u32 = &.{},
    /// The first prompt ended inside <think> (else after "<think></think>").
    thinking: bool = true,
    truncated: bool = false,
    /// The request stop string that ended the last reply.
    stop: ?[]const u8 = null,
    /// "Answer now" ended the thinking or the tool rounds: this reply is the answer.
    answered_now: bool = false,
    /// Untrusted content (web pages, files, MCP results) entered the context this turn.
    tainted: bool = false,
    /// The same, but the project's own files do not count: for which addresses are asked about
    /// (hosts.zig). `said`: the user's own messages, for the hosts they name.
    foreign: bool = false,
    /// zinc in auto mode: a page of a host nobody named is opened without a question, but for an address
    /// that looks like it carries a login.
    pages_free: bool = false,
    said: []const []const u8 = &.{},
    /// The tool round's phase timings (see Round).
    round: Round = .{},
    /// Harness turn (turn_mode .harness): the warm run_code pool may serve this
    /// turn. Set by the caller (agent.chatTurn keys it on turn_mode.features);
    /// false: API turns stay faithful (one-shot runs only).
    harness_warm: bool = false,
    /// The turn stopped because its next step did not fit the context (finish "length").
    context_full: bool = false,
    after: usize = 0, // Step.after of the step now running
    /// `ids` past the first prompt hold tool turns (a stored reply's ids_span "steps").
    ids_steps: bool = false,
    /// `ids` leave out tokens the session processed (a call the last reply left open, or one
    /// the generator dropped): its state is no prefix of the next prompt (conv_turn primes).
    kv_ahead: bool = false,
    /// The user stopped the turn (Sink.stopped): what ran is kept, the rest cancelled.
    stopped: bool = false,
    /// The next source number ([n]), counted over the turn.
    next_source: usize = 1,
    /// The turn's sources: one number per page (n, title, url, domain, date).
    cites: tool.Cites = .{},
    /// URLs fetch_url may get after untrusted content without asking: the user's message's
    /// (exact match). What a search or a page gave is in hosts.zig.
    allowed_urls: std.ArrayList([]const u8) = .empty,
    /// Addresses only the judge let through: opening one does not make its host known.
    judged: std.ArrayList([]const u8) = .empty,
    /// The name in hosts.zig of a turn that belongs to no conversation.
    alone: []const u8 = "",

    fn chat(o: *Outcome, conversation: []const u8) ![]const u8 {
        if (conversation.len > 0) return conversation;
        if (o.alone.len == 0) o.alone = try hosts.fresh(o.arena.allocator());
        return o.alone;
    }

    pub fn allowUrl(o: *Outcome, url: []const u8) !void {
        if (!o.urlAllowed(url)) try o.allowed_urls.append(o.arena.allocator(), try o.arena.allocator().dupe(u8, url));
    }

    pub fn urlAllowed(o: *const Outcome, url: []const u8) bool {
        for (o.allowed_urls.items) |u| if (std.mem.eql(u8, u, url)) return true;
        return false;
    }

    /// The turn ends on calls that nothing answers any more: its ids are the reply `r` after
    /// `before`, without a call that the cut left open, then `tail` (each call's result) and an
    /// empty answer.
    fn close(o: *Outcome, tok: *const bpe.Tokenizer, thinking: bool, before: []const u32, r: StepOut, tail: []const u32) !void {
        const keep = beforeOpenCall(tok, r);
        o.kv_ahead = keep < r.ids.len;
        o.ids_steps = true;
        const a = o.arena.allocator();
        o.ids = try closeThink(a, tok, thinking, try std.mem.concat(a, u32, &.{ before, r.ids[0..keep], tail }));
    }

    pub fn deinit(o: *Outcome) void {
        if (o.alone.len > 0) hosts.forget(o.alone);
        o.arena.deinit();
    }

    pub fn finish(o: *const Outcome) []const u8 {
        return if (o.client_calls.len > 0) "tool_calls" else if (o.truncated) "length" else "stop";
    }
};

/// Collects the text the generator streams, and passes it on. Reasoning also feeds
/// the speculative-search detector (prefetch.zig): one background search per turn.
const Tee = struct {
    a: std.mem.Allocator,
    out: Sink,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    content_parts: std.ArrayList(std.ArrayList(u8)) = .empty,
    reasoning_parts: std.ArrayList(std.ArrayList(u8)) = .empty,
    round: usize = 0,

    /// Detector state: the reasoning tail (a cue and its quote can straddle chunks)
    /// and the env it needs to fire. Null: nothing armed.
    watch: ?*Watch = null,

    fn ensure(t: *Tee) !void {
        while (t.content_parts.items.len <= t.round) {
            try t.content_parts.append(t.a, .empty);
            try t.reasoning_parts.append(t.a, .empty);
        }
    }

    fn parts(t: *Tee, lists: std.ArrayList(std.ArrayList(u8))) ![]const []const u8 {
        const out = try t.a.alloc([]const u8, lists.items.len);
        for (lists.items, out) |l, *o| o.* = l.items;
        return out;
    }

    const Watch = struct {
        p: *prefetch.Prefetch,
        io: std.Io,
        cfg: @import("engines.zig").Config = .{},
        o: @import("web.zig").Options = .{},
        recent: std.ArrayList(u8) = .empty,
        fn feed(w: *Watch, a: std.mem.Allocator, s: []const u8) void {
            w.recent.appendSlice(a, s) catch return;
            if (w.recent.items.len > 4096) w.recent.replaceRange(a, 0, w.recent.items.len - 1024, &.{}) catch {};
            var buf: [prefetch.max_query]u8 = undefined;
            if (prefetch.detect(&buf, w.recent.items)) |q| if (!url_out.wordsCarry(q, &.{})) {
                _ = w.p.fire(w.io, w.cfg, w.o, q); // (one with a key in it waits for the call, which asks)
            };
        }
    };

    fn f(ctx: *anyopaque, ev: Event) anyerror!void {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .content => |s| {
                try t.ensure();
                try t.content.appendSlice(t.a, s);
                try t.content_parts.items[t.round].appendSlice(t.a, s);
            },
            .reasoning => |s| {
                try t.ensure();
                try t.reasoning.appendSlice(t.a, s);
                try t.reasoning_parts.items[t.round].appendSlice(t.a, s);
                if (t.watch) |w| w.feed(t.a, s);
            },
            .round_start => |k| {
                t.round = k;
                try t.ensure();
            },
            .round_end => |k| {
                t.round = k;
                try t.ensure();
            },
            else => {},
        }
        try t.out.send(ev);
    }

    fn tick(ctx: *anyopaque) anyerror!void {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        if (t.out.tick) |k| try k(t.out.ctx);
    }

    fn stopped(ctx: *anyopaque) bool {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        return t.out.isStopped();
    }

    fn sink(t: *Tee) Sink {
        return .{ .ctx = t, .f = f, .tick = tick, .can_ask = t.out.can_ask, .answer_now = t.out.answer_now, .stopped = if (t.out.stopped != null) &stopped else null };
    }
};

pub fn run(gpa: std.mem.Allocator, env: Env, turn: Turn, out: Sink) !Outcome {
    var o: Outcome = .{ .arena = .init(gpa) };
    errdefer o.deinit();
    try runInto(&o, env, turn, out);
    return o;
}

/// run, into an outcome that may hold steps already (pasted URLs fetched before).
pub fn runInto(o: *Outcome, env: Env, turn: Turn, out: Sink) !void {
    const a = o.arena.allocator();
    if (turn.project_instructions) o.tainted = true; // never reset: or-ed in like req.tainted (agent.zig)
    o.thinking = turn.thinking;
    // Search while thinking: arm the one speculative search when web_search is
    // offered, search is on, and there is an io. An obvious look-up in the user's
    // message fires now; the thinking stream fires it later (Tee.watch).
    var watch: ?Tee.Watch = null;
    // Inert unless wired: Env.prefetch set by serve when the owner setting asks.
    if (env.tenv.prefetch) |p| {
        if (!env.tenv.search_off and env.tenv.io != null and env.reg.find("web_search") != null and offered(turn.tools, "web_search")) {
            p.reset();
            p.gpa = o.arena.child_allocator;
            p.enabled = true;
            p.io = env.tenv.io;
            watch = .{ .p = p, .io = env.tenv.io.?, .cfg = env.tenv.search, .o = env.tenv.web };
            if (turn.user.len > 0) {
                var buf: [prefetch.max_query]u8 = undefined;
                if (prefetch.fromUser(&buf, turn.user)) |q| _ = p.fire(env.tenv.io.?, env.tenv.search, env.tenv.web, q);
            }
        }
    }
    // an early error return must not leave the worker allocating from an arena about to be freed
    errdefer if (env.tenv.prefetch) |p| p.join();
    var tee: Tee = .{ .a = a, .out = out, .watch = if (watch) |*w| w else null };
    const sink = tee.sink();
    var steps: std.ArrayList(Step) = .empty;
    try steps.appendSlice(a, o.steps);
    // doom-loop guard: the same failing call (name + arguments) three steps in a row
    var doom_name: []const u8 = "";
    var doom_args: []const u8 = "";
    var doom_streak: usize = 0;
    var doom_warned: bool = false;
    var same: Same = .{};
    var gens: std.ArrayList(Gen) = .empty;
    var ids: []const u32 = turn.prompt;
    var n: usize = 0;
    var finishing = false; // answer now: one last `none` step, then the turn ends
    // stopped already (while pasted URLs were fetched): nothing is generated
    o.stopped = sink.isStopped();
    while (!o.stopped) : (n += 1) {
        try sink.send(.{ .round_start = n });
        const last = finishing or n + 1 >= env.max_steps;
        const choice: Choice = if (last) .none else if (n == 0) .request else .auto;
        const r = env.gen.step(env.gen.ctx, a, ids, choice, sink) catch |e| {
            // a later step past the context ends the turn with what it has, and says so:
            // finish "length", an event for the UI and CLI, a line in the server's log
            if (n > 0 and (e == error.ContextTooLong or e == error.ContextTooLargeForMemory)) {
                o.truncated = true;
                o.context_full = true;
                std.debug.print("zn: tool loop stopped at step {d}: the next step does not fit ({s}, {d} tokens)\n", .{ n, @errorName(e), ids.len });
                try sink.send(.{ .zinc = try std.fmt.allocPrint(a, "{{\"type\":\"context_full\",\"step\":{d},\"tokens\":{d},\"error\":\"{s}\",\"message\":\"{s}\"}}", .{ n, ids.len, @errorName(e), context_full_text }) });
                try sink.send(.{ .round_end = n });
                o.ids = try closeThink(a, env.tok, turn.thinking, ids); // the last results stay answered
                break;
            }
            return e;
        };
        try sink.send(.{ .round_end = n });
        if (n > 0) {
            // next-token is the next step's ttft (its prefill + first token), inside
            // the session — not loop wall time since the last tool result.
            const nt = r.ttft_ns orelse 0;
            o.round.next_token_ns += nt;
            o.round.next_token_ms += @as(f64, @floatFromInt(nt)) / std.time.ns_per_ms;
        }
        try gens.append(a, .{ .prompt = ids.len, .reused = r.reused, .produced = r.ids.len, .reasoning = r.reasoning, .prompt_ns = r.prompt_ns, .work_ns = r.work_ns, .ttft_ns = r.ttft_ns });
        const ids_before = ids;
        const history = try std.mem.concat(a, u32, &.{ ids, r.ids });
        o.ids = history;
        o.truncated = r.truncated;
        o.stop = r.stop;
        if (r.looped and env.harness) try sink.send(.{ .zinc = "{\"type\":\"looped\"}" });
        if (r.answered_now) o.answered_now = true; // its thinking was closed: an answer, not a tool round
        // a stop in the generation ended it at a token: its calls are cancelled below
        if (sink.isStopped()) o.stopped = true;
        const dropped = if (env.harness and !o.stopped) r.dropped_call else ""; // API turns: counted+logged in the decoder, reply ends as before
        if (r.calls.len == 0 and dropped.len == 0) {
            // the turn ends on this reply with no call to run: one it left open (a cut) or that
            // the generator dropped (a stop string, a server stop) is not in its ids, which end
            // before it, so no call is replayed without a result
            const keep = beforeCalls(env.tok, r);
            o.ids = try std.mem.concat(a, u32, &.{ ids, r.ids[0..keep] });
            o.kv_ahead = keep < r.ids.len;
            // cut in its thinking (a stop, a cap, max_tokens): closed, so the ids are what the
            // stored reasoning renders as
            if (r.reasoning >= r.ids.len) o.ids = try closeThink(a, env.tok, turn.thinking, o.ids);
            break;
        }

        // a truncated generation that already completed calls still runs them (below),
        // then ends: dropping completed calls would lose their tool_start/tool_end.
        // "Answer now" while this step generated: its calls are cancelled (pairing kept
        // below), never run; the answer follows with no tools.
        const now_flag = out.answer_now != null and out.answer_now.?.load(.acquire);
        if (now_flag) finishing = true;
        // one content part a step: this many are written when its calls show (docs/29)
        o.after = n + 1;
        // calls not run: a stop's (the turn ends here), the last step's (never dropped
        // silently: each says it did not run, and the turn ends with a note, finish "length"),
        // or answer now's (an answer follows)
        var cut: ?Cut = if (o.stopped) .stop else if (last) .limit else if (finishing) .answer_now else null;
        const t_decode = nowNs();
        var builtin: std.ArrayList(tool_call.Parsed) = .empty;
        // per built-in call: a repeat of an earlier one in a cut reply (run once; each
        // repeat still gets a tool turn, so the ids answer every call they hold)
        var repeat: std.ArrayList(bool) = .empty;
        var client: std.ArrayList(Call) = .empty;
        var places: std.ArrayList(usize) = .empty; // where in the reply each built-in call stood
        // Argument typing sees the registry's current tail too (a deferred tool
        // loaded by tool_search in an earlier step has its real schema there).
        var offered_tools = turn.tools;
        if (env.reg.tail(a)) |tail| {
            if (tail.len > 0) {
                var merged: std.ArrayList(Value) = .empty;
                if (turn.tools) |tt| if (tt == .array) try merged.appendSlice(a, tt.array.items);
                try merged.appendSlice(a, tail);
                offered_tools = .{ .array = std.json.Array.fromOwnedSlice(a, merged.items) };
            }
        } else |_| {}
        for (r.calls, 0..) |raw, place| {
            // (the last step was not asked for calls: one it wrote anyway may not parse;
            // check() never rejects a body, only on allocation, as parse did)
            const chk: tool_call.Check = tool_call.check(a, raw, offered_tools) catch |e| if (cut == .limit or cut == .stop) .{ .call = .{ .name = "unknown_tool", .arguments = try a.dupe(u8, "{}") } } else return e;
            var p = chk.call;
            p.live_id = if (place < r.call_ids.len) r.call_ids[place] else "";
            // truncated: a looping generation repeats one call; run each distinct (name+args) once
            if (r.truncated) {
                var dup = false;
                for (builtin.items) |q| if (std.mem.eql(u8, q.name, p.name) and std.mem.eql(u8, q.arguments, p.arguments)) {
                    dup = true;
                    break;
                };
                if (dup) {
                    try places.append(a, place);
                    try builtin.append(a, p);
                    try repeat.append(a, true);
                    try dropShown(a, sink, p.live_id, "The same call came earlier in this reply.");
                    continue;
                }
                for (client.items) |q| if (std.mem.eql(u8, q.name, p.name) and std.mem.eql(u8, q.arguments, p.arguments)) {
                    dup = true;
                    break;
                };
                if (dup) {
                    try dropShown(a, sink, p.live_id, "The same call came earlier in this reply.");
                    continue;
                }
            }
            // only built-ins this turn offered: without the grammar a page could name any
            // (an unlisted one is offered by its name, in tool_search's description)
            const is_builtin = if (env.reg.find(p.name)) |t| t.unlisted or offered(offered_tools, p.name) else false;
            if (env.harness and chk.fault != null and cut == null) {
                // An unparseable body (dropped parameter) or an unknown name is a
                // failure the model can fix in a harness turn, not a run/client
                // call: one counted line (tool_call.check) + tool error fed back.
                const names = try availableNames(a, env, offered_tools);
                try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/tool_fail.zig").message(a, .unparseable, p.name, chk.fault.?.detail, names) });
                try dropShown(a, sink, p.live_id, "The call could not be read.");
                continue;
            }
            if (!is_builtin and env.harness and !listed(offered_tools, p.name) and (cut == null or cut == .limit)) {
                // on a harness turn a limit-cut unknown call keeps its failure
                // text (counted once) in the closing ids instead of a NoSuchTool step
                @import("../server/tool_fail.zig").note(.unknown_tool, p.name);
                const names = try availableNames(a, env, offered_tools);
                try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/tool_fail.zig").message(a, .unknown_tool, p.name, "", names) });
                try dropShown(a, sink, p.live_id, "There is no such tool here.");
                continue;
            }
            // (the step limit's/stop's calls all stay here, as steps that did not run)
            if (cut == .limit or cut == .stop or is_builtin) {
                try places.append(a, place);
                try builtin.append(a, p);
                try repeat.append(a, false);
            } else {
                try client.append(a, .{ .name = p.name, .arguments = p.arguments });
                try dropShown(a, sink, p.live_id, "Not run here.");
            }
        }
        const any_repeat = std.mem.indexOfScalar(bool, repeat.items, true) != null;
        {
            const d = nowNs() - t_decode;
            o.round.decode_ns += d;
            o.round.decode_ms += @as(f64, @floatFromInt(d)) / std.time.ns_per_ms;
        }
        // A completed call beside a dropped one still runs; the error rides
        // along as a client entry and is fed back with the tool results below.
        if (dropped.len > 0 and builtin.items.len == 0 and client.items.len == 0) {
            const kind: @import("../server/tool_fail.zig").Kind = if (std.mem.eql(u8, dropped, "in_thinking")) .in_thinking else .truncated;
            const names = try availableNames(a, env, offered_tools);
            try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/tool_fail.zig").message(a, kind, "", "", names) });
        }
        // A dropped call beside completed builtins: its error is appended
        // after their results (below) so the model sees every failure.
        var dropped_text: ?[]const u8 = null;
        if (dropped.len > 0 and builtin.items.len > 0) {
            const kind: @import("../server/tool_fail.zig").Kind = if (std.mem.eql(u8, dropped, "in_thinking")) .in_thinking else .truncated;
            const names = try availableNames(a, env, offered_tools);
            dropped_text = try @import("../server/tool_fail.zig").message(a, kind, "", "", names);
        }
        if (client.items.len > 0) { // the client's tools: back to it (built-ins beside them wait)
            // Harness tool errors (__tool_error__) are fed back in this turn's history
            // as tool results and the loop continues; a real client call ends it.
            // The pseudo-call never reaches the client: beside a real call it is
            // answered (with its dropped sibling) in the stored ids instead.
            var real_client = false;
            for (client.items) |c| if (!std.mem.eql(u8, c.name, "__tool_error__")) {
                real_client = true;
            };
            if (!real_client) {
                for (builtin.items) |q| try dropShown(a, sink, q.live_id, "Not run: another call in this reply could not be read.");
                var segs0: std.ArrayList(Seg) = .empty;
                try segs0.append(a, .{ .text = "<|im_end|>\n", .special = true });
                for (client.items) |c| try toolTurn(a, &segs0, c.arguments);
                const tail0 = try answerTurn(a, env.tok, turn.thinking, &segs0);
                // Nothing can answer them after this step (the limit, a truncated
                // reply, answer-now): close the turn with the errors in the ids,
                // as the below path does for calls that ran. No client call goes out.
                if (cut != null or r.truncated) {
                    try o.close(env.tok, turn.thinking, ids_before, r, tail0);
                    if (cut == .limit) o.truncated = true;
                    break;
                }
                o.ids_steps = true;
                ids = try std.mem.concat(a, u32, &.{ history, tail0 });
                continue;
            }
            if (dropped_text == null and std.mem.indexOf(u8, dropped, "__none__") == null) {
                for (client.items) |c| if (std.mem.eql(u8, c.name, "__tool_error__")) {
                    dropped_text = c.arguments;
                };
            }
            // a client that keeps the rounds gets these done beside its own: nothing is dropped
            if (env.rounds and builtin.items.len > 0 and cut == null and !r.truncated) {
                const done = try runRound(o, env, turn.conversation, builtin.items, sink, null);
                for (done) |x| {
                    var step = x.step;
                    step.round = n;
                    try steps.append(a, step);
                    try sink.send(.{ .step = step });
                }
                try sendRound(a, sink, builtin.items, places.items, done, true);
            }
            var real: std.ArrayList(Call) = .empty;
            for (client.items) |c| if (!std.mem.eql(u8, c.name, "__tool_error__")) try real.append(a, c);
            for (real.items) |c| try out.send(.{ .client_call = .{ .name = c.name, .arguments = c.arguments } });
            o.client_calls = real.items;
            // The ids answer every call they hold plus any dropped error; a real
            // client call beside built-ins waits (as before), but its error text
            // and a dropped sibling ride the stored ids, never a pseudo-call event.
            if (dropped_text != null or builtin.items.len > 0) {
                var segs0: std.ArrayList(Seg) = .empty;
                try segs0.append(a, .{ .text = "<|im_end|>\n", .special = true });
                for (builtin.items) |_| try toolTurn(a, &segs0, "Not run: this reply also held a call the client must answer first. Call it again if you still need it.");
                if (dropped_text) |dt| try toolTurn(a, &segs0, dt);
                try o.close(env.tok, turn.thinking, ids_before, r, try answerTurn(a, env.tok, turn.thinking, &segs0));
            }
            break;
        }
        const t_execute = nowNs();
        var segs: std.ArrayList(Seg) = .empty;
        try segs.append(a, .{ .text = "<|im_end|>\n", .special = true });
        // Streaming assumes calls run one after another: a round is serial when
        // parallel is off OR it has at most one call (a single harness call
        // still streams while its tool runs). Serial rounds run through
        // callOneFlag with the stream context, and each call's .step event
        // and doom check fire right after that call (API event order).
        const serial = !env.parallel or builtin.items.len <= 1 or any_repeat;
        var pending: ?*Streamer = null;
        defer freeStreamers(&pending);
        // Once one call in a step does not stream, stop streaming for the
        // step: later calls would re-base on [] and evict the session cache.
        var streamable = env.prefill != null and serial and cut == null and !any_repeat;
        const called = if (serial) try a.alloc(Called, builtin.items.len) else try runRound(o, env, turn.conversation, builtin.items, sink, cut);
        // a stop inside a parallel round cancelled its calls there: the round ends the turn
        if (!serial and cut == null and sink.isStopped()) cut = .stop;
        var doomed = false;
        var ran: usize = if (serial) 0 else builtin.items.len; // of `called`, those that are filled in
        var read: usize = 0; // bytes of this round's results
        for (builtin.items, 0..) |p, ci| {
            if (serial and cut == null and sink.isStopped()) cut = .stop; // this call and the rest are not run
            if (serial and cut == null and sink.answer_now != null and sink.answer_now.?.load(.acquire)) {
                cut = .answer_now; // pressed while an earlier call ran: the rest are cancelled, the answer follows
                finishing = true;
            }
            if (repeat.items[ci]) {
                // a repeat of an earlier call in this cut reply: not run and no card, but a
                // tool turn, so the ids answer every call they hold
                try toolTurn(a, &segs, Cut.repeat.text());
                continue;
            }
            var s = if (serial) blk: {
                defer ran += 1;
                const c = try callOneFlag(o, env, turn.conversation, p.name, p.arguments, shownId(p), true, sink, cut, if (streamable) .{ .history = history, .pending = &pending } else null);
                if (pending) |cur| {
                    if (!cur.began()) streamable = false;
                }
                called[ci] = c;
                break :blk c;
            } else called[ci];
            // what a long turn's model is told under a result; it is part of the result, so a
            // stored conversation renders the same ids
            if (env.long and cut == null) {
                read += s.text.len;
                var note: []const u8 = "";
                const times = same.count(p.name, p.arguments, s.text);
                if (times == 3) note = again_note;
                if (times > 3) {
                    note = end_note;
                    try sink.send(.{ .zinc = try std.fmt.allocPrint(a, "{{\"type\":\"doom_loop\",\"name\":\"{s}\"}}", .{p.name}) });
                } else if (ci + 1 == builtin.items.len and !finishing) {
                    if (n + 2 >= env.max_steps) note = last_note;
                    // (a token is about 3 bytes; an eighth stays free for the answer)
                    if (env.context > 0 and history.len + read / 3 >= env.context - env.context / 8) note = full_note;
                }
                if (note.len > 0) {
                    if (times > 3 or note.ptr != again_note.ptr) finishing = true;
                    // a half-fed stream has the result without the note
                    if (pending) |_| if (env.prefill) |pf| pf.rollback(pf.ctx);
                    freeStreamers(&pending);
                    streamable = false;
                    s.text = try std.mem.concat(a, u8, &.{ s.text, note });
                    s.step.text = s.text;
                    called[ci] = s;
                }
            } else same = .{};
            var step = s.step;
            step.round = n;
            try steps.append(a, step);
            // A sink failure here must roll back the stream this step fed
            // (the worker is already joined by callOneFlag; freeStreamers
            // below joins again, harmlessly).
            sink.send(.{ .step = step }) catch |e| {
                if (pending) |_| if (env.prefill) |pf| pf.rollback(pf.ctx);
                freeStreamers(&pending);
                return e;
            };
            // answer-now cancels must not count toward the doom streak (they never ran)
            const doom = cut == null and !s.step.ok and std.mem.eql(u8, p.name, doom_name) and std.mem.eql(u8, p.arguments, doom_args);
            if (cut != null) {
                doom_name = p.name;
                doom_args = p.arguments;
                doom_streak = 0;
            } else if (doom) doom_streak += 1 else {
                doom_name = p.name;
                doom_args = p.arguments;
                doom_streak = @intFromBool(!s.step.ok);
            }
            if (env.doom_guard and !env.long and doom_streak >= 3 and !doom_warned) {
                doom_warned = true;
                // roll back any half-fed stream (sampling+stream): the turn ends here
                if (pending) |_| if (env.prefill) |pf| pf.rollback(pf.ctx);
                freeStreamers(&pending);
                try sink.send(.{ .zinc = try std.fmt.allocPrint(a, "{{\"type\":\"doom_loop\",\"name\":\"{s}\"}}", .{p.name}) });
                doomed = true;
            }
            try toolTurn(a, &segs, s.text);
            if (doomed) {
                // the rest of the round keeps its tool turns too: a parallel round's calls ran,
                // a serial round's are not run
                for (builtin.items[ci + 1 ..], repeat.items[ci + 1 ..], ci + 1..) |q, rep, cj| {
                    if (rep) {
                        try toolTurn(a, &segs, Cut.repeat.text());
                        continue;
                    }
                    const c = if (serial) try cancelledStep(o, sink, shownId(q), q.name, q.arguments, .doom) else called[cj];
                    var st = c.step;
                    st.round = n;
                    try steps.append(a, st);
                    try sink.send(.{ .step = st });
                    try toolTurn(a, &segs, c.text);
                }
                break;
            }
        }
        // (a repeat in a cut reply has no result of its own: that reply is the last one anyway)
        if (env.rounds and !any_repeat) try sendRound(a, sink, builtin.items[0..ran], places.items[0..ran], called[0..ran], false);
        if (doomed) {
            // the same clean end as a stop: every call answered, an empty answer, then the note
            try o.close(env.tok, turn.thinking, ids_before, r, try answerTurn(a, env.tok, turn.thinking, &segs));
            // through the tee: content, this round's part (what a stored conversation keeps) and out
            try sink.send(.{ .content = repeat_guard.doom_note });
            o.ids = try std.mem.concat(a, u32, &.{ o.ids, try env.tok.encode(a, repeat_guard.doom_note) });
            break;
        }
        {
            const d = nowNs() - t_execute;
            o.round.execute_ns += d;
            o.round.execute_ms += @as(f64, @floatFromInt(d)) / std.time.ns_per_ms;
        }
        if (dropped_text) |dt| try toolTurn(a, &segs, dt);
        const t_prefill = nowNs();
        const tail = try answerTurn(a, env.tok, turn.thinking, &segs);
        ids = try std.mem.concat(a, u32, &.{ history, tail });
        o.ids_steps = true;
        if (sink.isStopped()) o.stopped = true;
        if (o.stopped or r.truncated or cut == .limit) {
            // the calls ran (or did not: a stop, the step limit) and nothing answers them: the
            // ids get their tool turns and an empty answer; a call the cut left open is not in them
            try o.close(env.tok, turn.thinking, ids_before, r, tail);
            if (cut == .limit) {
                o.truncated = true;
                // through the tee: content, this round's part (what a stored conversation keeps) and out
                if (!env.long) {
                    try sink.send(.{ .content = limit_note });
                    o.ids = try std.mem.concat(a, u32, &.{ o.ids, try env.tok.encode(a, limit_note) });
                }
            }
            break;
        }
        {
            const d = nowNs() - t_prefill;
            o.round.prefill_ns += d;
            o.round.prefill_ms += @as(f64, @floatFromInt(d)) / std.time.ns_per_ms;
        }
    }
    o.content = tee.content.items;
    o.reasoning = tee.reasoning.items;
    o.content_parts = try tee.parts(tee.content_parts);
    o.reasoning_parts = try tee.parts(tee.reasoning_parts);
    o.steps = steps.items;
    o.gens = gens.items;
    if (env.tenv.prefetch) |p| p.join();
}

/// One call's streaming prefill: buffers emitted bytes, tokenizes the stable
/// prefix, hands it to the driver. Begun lazily on a worker thread at the
/// first byte; the tool thread only buffers. All buffers are c_allocator
/// (the worker uses them once the tool thread returns) and freed in `deinit`.
/// `ids` is everything committed (worker only); `bytes`/`at` track emitted /
/// committed bytes. On any doubt `bad` is set and the caller rolls back.
const Streamer = struct {
    ca: std.mem.Allocator = std.heap.c_allocator,
    env: Env,
    pf: Prefiller,
    ids: std.ArrayList(u32) = .empty,
    history: []const u32,
    header: []const Seg,
    prev: ?*Streamer,
    lock: std.atomic.Mutex = .unlocked,
    bytes: std.ArrayList(u8) = .empty,
    at: usize = 0,
    err: ?anyerror = null,
    bad: bool = false,
    done: bool = false,
    started: bool = false,
    refused: bool = false,
    th: ?std.Thread = null,
    trailer: []const Seg = &.{.{ .text = "\n<|im_end|>\n", .special = true }},

    fn init(env: Env, history: []const u32, header: []const Seg, prev: ?*Streamer, scratch: std.mem.Allocator) !*Streamer {
        const s = try scratch.create(Streamer);
        s.* = .{ .env = env, .pf = env.prefill.?, .history = history, .header = header, .prev = prev };
        return s;
    }

    /// Free every c_allocator buffer (never the struct: it lives in the arena).
    fn deinit(s: *Streamer) void {
        s.ids.deinit(s.ca);
        s.bytes.deinit(s.ca);
    }

    fn take(s: *Streamer) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn put(ctx: *anyopaque, bytes: []const u8) void {
        const s: *Streamer = @ptrCast(@alignCast(ctx));
        s.take();
        defer s.lock.unlock();
        if (s.bad or s.done or s.refused or s.err != null) return;
        s.bytes.appendSlice(s.ca, bytes) catch {
            s.bad = true;
            return;
        };
        if (s.th == null) {
            s.th = std.Thread.spawn(.{}, work, .{s}) catch null;
            if (s.th == null) s.bad = true;
        }
    }

    fn work(s: *Streamer) void {
        while (true) {
            s.take();
            const bad = s.bad;
            const done = s.done;
            const failed = s.err != null;
            const started = s.started;
            const has = s.bytes.items.len > 0;
            s.lock.unlock();
            if (bad or failed) return;
            if (!started) {
                if (has or done) {
                    s.begin() catch |e| {
                        s.take();
                        s.refused = true;
                        s.err = e;
                        s.lock.unlock();
                        return;
                    };
                } else {
                    approvals.sleepMs(1);
                    continue;
                }
            }
            s.take();
            const at_before = s.at;
            s.lock.unlock();
            s.drain() catch |e| {
                s.take();
                if (s.err == null) s.err = e;
                s.lock.unlock();
                return;
            };
            if (done) return;
            s.take();
            const moved = s.at != at_before; // the last piece is never committed: waiting bytes alone are not progress
            const done2 = s.done;
            s.lock.unlock();
            if (!moved and !done2) approvals.sleepMs(1);
        }
    }

    fn begin(s: *Streamer) !void {
        const a = s.ca;
        // chaining: a finished prev already committed its tokens; begin from
        // those. A rolled-back prev is null: base is the history.
        const base: []const u32 = if (s.prev) |p| p.ids.items else s.history;
        try s.pf.beginNb(a, base, s.header);
        s.ids.clearRetainingCapacity();
        try s.ids.appendSlice(a, base);
        const h = try s.env.tok.encodeSegments(a, s.header);
        defer a.free(h);
        try s.ids.appendSlice(a, h);
        s.take();
        s.started = true;
        s.lock.unlock();
    }

    /// Stable prefix of what has arrived, capped at max_result bytes of the
    /// text committed so far (never the uncommitted tail).
    fn drain(s: *Streamer) !void {
        while (true) {
            s.take();
            if (s.bad or s.err != null) {
                s.lock.unlock();
                return;
            }
            const snap = s.ca.dupe(u8, s.bytes.items[s.at..]) catch |e| {
                s.lock.unlock(); // the caller takes it again
                return e;
            };
            const at0 = s.at;
            s.lock.unlock();
            defer s.ca.free(snap);
            const room = s.env.tenv.max_result -| at0;
            const cap = @min(tool.capBytes(snap, room), snap.len);
            if (cap == 0) return;
            const r = try s.env.tok.encodeStable(s.ca, 0, snap[0..cap]);
            defer s.ca.free(r.ids);
            if (r.ids.len == 0) return;
            try s.pf.feed(s.pf.ctx, s.ca, r.ids);
            try s.ids.appendSlice(s.ca, r.ids);
            s.take();
            s.at += r.end;
            s.lock.unlock();
        }
    }

    /// Join the worker (every path). True when a refused begin fed nothing.
    fn join(s: *Streamer) bool {
        s.take();
        s.done = true;
        s.lock.unlock();
        if (s.th) |t| t.join();
        s.th = null;
        s.take();
        defer s.lock.unlock();
        return s.refused and !s.started;
    }

    fn finish(s: *Streamer, text: []const u8, max_result: usize) void {
        if (s.join()) return;
        s.take();
        const was_begun = s.started;
        const failed = s.bad or s.err != null;
        const emitted = s.bytes.items;
        s.lock.unlock();
        if (!was_begun) return;
        if (failed) {
            s.fail();
            return;
        }
        const cap = tool.capBytes(text, max_result);
        const shown = text[0..cap];
        if (!std.mem.startsWith(u8, shown, emitted) or emitted.len > shown.len) {
            s.fail();
            return;
        }
        s.drain() catch {
            s.fail();
            return;
        };
        // one feed: the tail and the clip note tokenize as one segment, as
        // the next step encodes them, so the session state can be reused
        if (s.at < text.len) {
            s.feedTail(text[s.at..]) catch {
                s.fail();
                return;
            };
        }
        s.pf.finish(s.pf.ctx, s.ca, s.trailer) catch {
            s.fail();
            return;
        };
        const tr = s.env.tok.encodeSegments(s.ca, s.trailer) catch {
            s.fail();
            return;
        };
        defer s.ca.free(tr);
        s.ids.appendSlice(s.ca, tr) catch {
            s.fail();
            return;
        };
    }

    fn isBad(s: *Streamer) bool {
        s.take();
        defer s.lock.unlock();
        return s.bad or (s.err != null and s.started);
    }

    fn began(s: *Streamer) bool {
        s.take();
        defer s.lock.unlock();
        return s.started;
    }

    fn fail(s: *Streamer) void {
        s.take();
        s.bad = true;
        s.lock.unlock();
    }

    fn feedTail(s: *Streamer, chunk: []const u8) !void {
        const tail = try s.env.tok.encodeOrdinary(s.ca, chunk);
        defer s.ca.free(tail);
        try s.pf.feed(s.pf.ctx, s.ca, tail);
        try s.ids.appendSlice(s.ca, tail);
        s.take();
        s.at += chunk.len;
        s.lock.unlock();
    }
};

fn freeStreamers(pending: *?*Streamer) void {
    var cur = pending.*;
    while (cur) |s| {
        const prev = s.prev;
        _ = s.join(); // never free buffers under a running worker thread
        s.deinit();
        cur = prev;
    }
    pending.* = null;
}

const StreamCtx = struct { history: []const u32, pending: *?*Streamer };

pub const Seg = struct { text: []const u8, special: bool };

/// `name` is among the turn's tools (OpenAI {function:{name}}, or Anthropic/Responses
/// with a top-level name); no list: every built-in.
/// A schema mismatch for `name`: required property missing, a declared
/// property of the wrong JSON type, or (closed schema) an undeclared key.
/// Returns an owned detail string the model can act on, or null when it fits.
/// The schema comes from the registry tool (its real schema), so deferred
/// stubs (additionalProperties) never mismatch.
fn schemaProblem(a: std.mem.Allocator, env: Env, name: []const u8, args: Value) !?[]u8 {
    const t = env.reg.find(name) orelse return null;
    if (t.deferred and !t.loaded) return null; // unloaded stubs are open schemas
    var schema = std.json.parseFromSlice(Value, a, if (t.loaded and t.full_schema.len > 0) t.full_schema else t.schema, .{}) catch return null;
    defer schema.deinit();
    const root = schema.value;
    const props = if (root == .object) root.object.get("properties") orelse return null else return null;
    if (props != .object or args != .object) return null;
    if (root.object.get("required")) |req| {
        if (req == .array) {
            for (req.array.items) |r| {
                if (r != .string) continue;
                if (!args.object.contains(r.string)) return try std.fmt.allocPrint(a, "missing required argument '{s}'", .{r.string});
            }
        }
    }
    var it = args.object.iterator();
    while (it.next()) |kv| {
        const spec = props.object.get(kv.key_ptr.*);
        if (spec == null) {
            const closed = if (root.object.get("additionalProperties")) |ap| ap == .bool and !ap.bool else false;
            if (closed) return try std.fmt.allocPrint(a, "unknown argument '{s}' for {s}", .{ kv.key_ptr.*, name });
            continue;
        }
        if (typeMismatch(spec.?, kv.value_ptr.*)) return try std.fmt.allocPrint(a, "argument '{s}' has the wrong type (expected {s})", .{ kv.key_ptr.*, typeName(spec.?) });
    }
    return null;
}

/// The declared types of a property ("null" allowed, unions split), empty
/// when it declares none (any value fits).
fn typeNames(spec: Value, out: *[2][]const u8) []const []const u8 {
    if (spec != .object) return &.{};
    const ty = spec.object.get("type") orelse return &.{};
    if (ty == .string) {
        out[0] = ty.string;
        return out[0..1];
    }
    if (ty == .array) {
        var n: usize = 0;
        for (ty.array.items) |alt| {
            if (alt != .string) continue;
            if (n < 2) {
                out[n] = alt.string;
                n += 1;
            } else return &.{}; // 3+ alternatives: any mismatched reading is ours to get wrong; let it run
        }
        return out[0..n];
    }
    return &.{};
}

fn typeMismatch(spec: Value, v: Value) bool {
    var buf: [2][]const u8 = undefined;
    const wants = typeNames(spec, &buf);
    if (wants.len == 0) return false;
    for (wants) |want| {
        const ok = switch (v) {
            .null => std.mem.eql(u8, want, "null"),
            .string => std.mem.eql(u8, want, "string"),
            .integer => std.mem.eql(u8, want, "integer") or std.mem.eql(u8, want, "number"),
            .float => std.mem.eql(u8, want, "number"),
            .bool => std.mem.eql(u8, want, "boolean"),
            .array => std.mem.eql(u8, want, "array"),
            .object => std.mem.eql(u8, want, "object"),
            else => false,
        };
        if (ok) return false;
    }
    return true;
}

fn typeName(spec: Value) []const u8 {
    var buf: [2][]const u8 = undefined;
    for (typeNames(spec, &buf)) |t| if (!std.mem.eql(u8, t, "null")) return t;
    return "string";
}

/// The error text + Step for a call that never ran (schema mismatch): the
/// model sees it as a tool result and the turn continues.
fn schemaStep(o: *Outcome, sink: Sink, id_in: ?[]const u8, name: []const u8, arguments: []const u8, problem: []const u8, available: []const []const u8) !Called {
    const a = o.arena.allocator();
    @import("../server/tool_fail.zig").note(.schema_mismatch, name);
    const text = try @import("../server/tool_fail.zig").message(a, .schema_mismatch, name, problem, available);
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "Arguments do not match the schema", .ms = 0, .preview = try tool.clip(a, text, 300), .text = text };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = text };
}

/// Strictly listed in the turn's tools (a null list lists nothing, unlike
/// `offered` where null means unrestricted).
fn listed(tools: ?Value, name: []const u8) bool {
    const t = tools orelse return false;
    if (t != .array) return false;
    return offered(tools, name);
}

fn availableNames(a: std.mem.Allocator, env: Env, tools: ?Value) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const seen = tools orelse .null;
    if (seen == .array) {
        for (seen.array.items) |x| {
            if (x != .object) continue;
            const holder = if (x.object.get("function")) |f| f else x;
            const n = if (holder == .object) holder.object.get("name") orelse continue else continue;
            if (n == .string) try names.append(a, n.string);
        }
    }
    for (env.reg.list.items) |t| {
        var dup = false;
        for (names.items) |n| if (std.mem.eql(u8, n, t.name)) {
            dup = true;
            break;
        };
        if (!dup) try names.append(a, t.name);
    }
    return names.items;
}

fn offered(tools: ?Value, name: []const u8) bool {
    const t = tools orelse return true;
    if (t != .array) return true;
    for (t.array.items) |x| {
        if (x != .object) continue;
        const holder = if (x.object.get("function")) |f| f else x;
        const n = if (holder == .object) holder.object.get("name") orelse continue else continue;
        if (n == .string and std.mem.eql(u8, n.string, name)) return true;
    }
    return false;
}

fn nowMs() u64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn nowNs() u64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Approve when asked to, run, report one built-in call; its text for the model. Manual
/// mode asks for every call except the free ones (web_search, fetch_url) and "always" ones
/// in this conversation; auto mode never asks. Every call is logged.
/// `ask` false: the user's own request in auto mode (pasted URLs). `cancelled` (answer
/// now): the call is not run and gets a short cancelled result, so call/result pairing
/// stays intact for the final answer.
pub const Called = struct { step: Step, text: []const u8 };

/// One call's execution, off the main thread: its own arena (today's calls may write
/// concurrently; the turn arena is only touched on the main thread when merging), the
/// tool pointer, and what came back.
const Exec = struct {
    arena: std.heap.ArenaAllocator,
    freed: bool = false,
    t: *const tool.Tool,
    res: tool.Result = .{ .ok = false, .text = "" },
    errname: ?[]const u8 = null,
    ms: u64 = 0,
    id: []const u8 = "",
    args: Value = .{ .object = .empty },
    obj: std.json.ObjectMap = .empty,
    /// Normalized web_search query (phase 1, turn arena); dup_of: earlier call in this round.
    search_norm: ?[]const u8 = null,
    dup_of: ?usize = null,
    output: ?[]const u8 = null,
    prog: Prog = undefined,
    // the call's own numbering snapshot: read-only turn searches, local table filled by the call
    ctx: tool.Ctx = undefined,

    /// Free the arena once (the round's exits all go through here, a failed send included).
    fn release(e: *Exec) void {
        if (e.freed) return;
        e.freed = true;
        e.arena.deinit();
    }

    fn run(e: *Exec) void {
        const t0 = nowMs();
        e.res = e.t.call(e.t, &e.ctx, e.ctxObj()) catch |err| blk: {
            e.errname = @errorName(err);
            break :blk .{ .ok = false, .text = "", .summary = e.errname.? };
        };
        e.ms = nowMs() - t0;
    }
    fn ctxObj(e: *Exec) std.json.ObjectMap {
        return e.obj;
    }
};

fn hostOf(url: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    return after[0 .. std.mem.indexOfAny(u8, after, "/:?#") orelse after.len];
}

/// Why the gate asks: `text` is what the model reads on a no, `reason` what a page shows.
/// `closed`: nobody is asked, it does not run.
const Gate = struct { text: []u8, reason: []const u8, closed: bool = false };

/// The injection gate (owner: ENFORCE): a fetch_url that hosts.zig wants asked about, a search
/// with a key in it, and once the turn read untrusted content any mcp__* call, need approval in
/// every mode (auto/manual alike). "always" never covers an MCP call, and one prompt covers one; a yes to a page holds
/// for its host in this conversation. Returns the refusal reason when gated; else `obj` has the
/// address as the page wrote it that gave it.
fn gateReason(a: std.mem.Allocator, o: *Outcome, env: Env, conversation: []const u8, name: []const u8, obj: *std.json.ObjectMap) !?Gate {
    const decides = env.decides and env.mode != .manual;
    if (std.mem.eql(u8, name, "fetch_url")) {
        const url = tool.str(obj.*, "url") orelse "";
        if (o.urlAllowed(url)) return null;
        const look: hosts.Look = .{ .chat = try o.chat(conversation), .foreign = o.foreign and !o.pages_free, .said = o.said };
        if (decides) switch (try link_gate.decide(a, url, look, conversation, env.judge)) {
            .no => |n| return .{ .text = try a.dupe(u8, n.text()), .reason = @tagName(n), .closed = true },
            .open => |u| {
                if (u.judged) try o.judged.append(a, try a.dupe(u8, u.url));
                if (std.mem.eql(u8, u.url, url)) return null;
                obj.* = try obj.clone(a); // the call itself stays as the model wrote it
                try obj.put(a, "url", .{ .string = u.url });
                return null;
            },
        };
        const why = switch (try hosts.weigh(a, url, look)) {
            .ask => |why| why,
            .open => |u| {
                if (std.mem.eql(u8, u, url)) return null;
                obj.* = try obj.clone(a); // the call itself stays as the model wrote it
                try obj.put(a, "url", .{ .string = u });
                return null;
            },
        };
        const host = hostOf(url);
        const text = try std.fmt.allocPrint(a, "blocked: {s}; fetch_url to {s} needs approval", .{ why.text(), if (host.len > 0) host else url });
        return .{ .text = text, .reason = if (why == .secret) "holds_key" else "untrusted_text" };
    }
    if (std.mem.eql(u8, name, "web_search")) {
        if (!url_out.wordsCarry(tool.str(obj.*, "query") orelse "", o.said)) return null;
        if (decides) return .{ .text = try a.dupe(u8, "not sent: the search looks like it holds a key. Search without it."), .reason = "holds_key", .closed = true };
        return .{ .text = try a.dupe(u8, "blocked: the search looks like it holds a key; web_search needs approval"), .reason = "holds_key" };
    }
    if (!o.tainted) return null;
    if (std.mem.startsWith(u8, name, "mcp__")) return .{ .text = try std.fmt.allocPrint(a, "blocked: this turn read untrusted content; {s} needs approval", .{name}), .reason = "untrusted_text" };
    return null;
}

/// What the client's hooks see: not the server's own tools for a sandbox or a look at the list.
fn hooked(name: []const u8) bool {
    return std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "fetch_url") or std.mem.startsWith(u8, name, "mcp__");
}

/// The client holds each hook to its own limit (600 s unless its settings say more) and runs
/// them one after the other, then may ask the user: a shorter wait here would cancel a call
/// while its hooks still run. This one is only for a client that stays connected and never
/// answers: its call is cancelled, for a hook that was not asked said no yes. One that closes or loses the connection ends the wait at the next tick
/// (checkConnection), and Esc in the chat hangs up.
const hook_wait_ms: u64 = 4 * 60 * 60 * 1000;

/// Ask the client's hooks (`tool_hook` out, the answer on /zinc/tools/approve). Before a call
/// (`done` null): why it must not run, or null. After one: what to put under its result. A call
/// whose hooks cannot be asked, or give no answer in time, does not run.
fn askHook(env: Env, o: *Outcome, sink: Sink, conversation: []const u8, id: []const u8, name: []const u8, args: Value, done: ?struct { ok: bool, text: []const u8 }) !?[]const u8 {
    const a = o.arena.allocator();
    const unasked = "a hook of the user's could not be asked.";
    if (!sink.can_ask) return if (done == null) "Not run: " ++ unasked else null;
    var idb: [approvals.id_len]u8 = undefined;
    const ask = try a.dupe(u8, approvals.nextId(&idb));
    const ev = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_hook", .id = ask, .call = id, .name = name, .args = args, .stage = if (done == null) "before" else "after", .ok = if (done) |d| d.ok else true, .text = if (done) |d| try @import("../cli/chat/text.zig").utf8Clean(a, d.text) else "", .conversation = conversation }, .{});
    const pend = try approvals.register(ask, conversation, name);
    sink.send(.{ .zinc = ev }) catch |e| {
        approvals.drop(ask, pend);
        return e;
    };
    var note: []const u8 = "";
    const d = try approvals.waitNote(pend, ask, env.hooks.wait_ms, .{ .ctx = sink.ctx, .tick = sink.tick, .cancel = sink.answer_now, .stop = sink.stopped }, a, &note);
    if (done != null) return if (note.len > 0) note else null;
    if (d != .deny) return null;
    if (note.len > 0) return note;
    return if (cutNow(sink) != null) null else "Not run: " ++ unasked; // (cut: the caller cancels)
}

/// The turn was stopped, or told to answer now: a wait that ended for that is no yes.
fn cutNow(sink: Sink) ?Cut {
    if (sink.isStopped()) return .stop;
    return if (sink.answer_now != null and sink.answer_now.?.load(.acquire)) .answer_now else null;
}

/// A call that a hook of the client's stopped.
fn hookStop(o: *const Outcome, sink: Sink, a: std.mem.Allocator, id: []const u8, name: []const u8, args: Value, why: []const u8) !Called {
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "Stopped by a hook", .ms = 0, .preview = try tool.clip(a, why, 300), .text = why };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = why };
}

/// What Zinc itself decided not to do: the model reads why, nobody is asked.
fn closedStep(o: *const Outcome, sink: Sink, a: std.mem.Allocator, id: []const u8, name: []const u8, args: Value, obj: std.json.ObjectMap, gate: Gate) !Called {
    const summary = if (std.mem.eql(u8, name, "fetch_url")) "Not opened" else "Not sent";
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = summary, .ms = 0, .preview = "", .reason = gate.reason, .text = gate.text, .description = tool.str(obj, "description") orelse "" };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = gate.text };
}

/// How far the widest yes to this question goes, as the code below holds it: a gated page
/// opens its site for the chat, any other gated call runs once, and in manual mode "always"
/// covers the tool for the chat (a plain "allow" is once).
fn yesCovers(gated: bool, name: []const u8) []const u8 {
    if (!gated) return "tool_in_chat";
    return if (std.mem.eql(u8, name, "fetch_url")) "site_in_chat" else "once";
}

/// The approval round trip (`tool_approval` out, wait, deny/always back), shared by
/// the manual ask and the injection gate. `gated_reason` (non-null: gate) or null
/// (manual): decides the no-ask refusal text and whether "always" is remembered.
/// Returns .allow to run, or the finished blocked/denied call (step returned).
fn askApproval(o: *Outcome, env: Env, conversation: []const u8, sink: Sink, id: []const u8, name: []const u8, args: Value, obj: std.json.ObjectMap, gate: ?Gate) !union(enum) { allow, blocked: Step } {
    const a = o.arena.allocator();
    const gated_reason: ?[]u8 = if (gate) |g| g.text else null;
    var step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "", .ms = 0, .preview = "", .description = tool.str(obj, "description") orelse "" };
    if (!sink.can_ask) {
        if (gated_reason) |r| {
            step.summary = "Blocked (tainted turn)";
            step.text = r;
        } else {
            step.summary = "Needs approval (stream the request to approve)";
            step.text = "This call needs the user's approval, which this client cannot give.";
        }
        try sendEnd(a, sink, step);
        return .{ .blocked = step };
    }
    const ev = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_approval", .id = id, .after = o.after, .name = name, .args = args, .description = step.description, .conversation = conversation, .reason = if (gate) |g| g.reason else "manual_mode", .scope = yesCovers(gate != null, name) }, .{});
    // registered before it is announced: a decision sent the instant it arrives finds it
    const pend = try approvals.register(id, conversation, name);
    sink.send(.{ .zinc = ev }) catch |e| {
        approvals.drop(id, pend);
        return e;
    };
    const d = try approvals.waitOn(pend, id, env.approval_timeout_ms, .{ .ctx = sink.ctx, .tick = sink.tick, .cancel = sink.answer_now, .stop = sink.stopped });
    if (d == .deny) {
        const why: ?Cut = if (sink.isStopped()) .stop else if (sink.answer_now != null and sink.answer_now.?.load(.acquire)) .answer_now else null;
        step.summary = if (why) |w| w.summary() else if (gated_reason != null) "Blocked (tainted turn)" else "Denied";
        try sendEnd(a, sink, step);
        step.text = if (why) |w| w.text() else if (gated_reason) |r| r else "The user denied this tool call.";
        return .{ .blocked = step };
    }
    if (d == .always and gated_reason == null) try approvals.allowAlways(conversation, name);
    if (gated_reason != null and std.mem.eql(u8, name, "fetch_url")) hosts.note(try o.chat(conversation), tool.str(obj, "url") orelse "", .allowed);
    return .allow;
}

/// Run one step's calls. Serial (today's path) unless env.parallel and more than one call:
/// approvals are still asked one by one on this thread, in call order; the approved calls
/// then run together, at most parallel_max at a time, except the serial ones (run_code,
/// MCP tools that do not say they only read) which run alone in order. Results are merged into the turn in call order, so
/// source numbers and the model-facing text are exactly as if run one by one.
fn runRound(o: *Outcome, env: Env, conversation: []const u8, calls: []const tool_call.Parsed, sink: Sink, cut_in: ?Cut) ![]Called {
    const a = o.arena.allocator();
    var cut = cut_in;
    // Fast path: serial, exactly as before (also /v1, which never sets parallel).
    if (!env.parallel or calls.len <= 1) {
        const out = try a.alloc(Called, calls.len);
        for (calls, out) |p, *c| {
            if (cut == null and sink.isStopped()) cut = .stop;
            c.* = try callOneFlag(o, env, conversation, p.name, p.arguments, shownId(p), true, sink, cut, null);
        }
        return out;
    }
    // Phase 1 (this thread): ids, args, approvals one by one, tool_start each.
    const exs = try a.alloc(Exec, calls.len);
    for (exs) |*e| e.* = .{ .arena = .init(o.arena.child_allocator), .t = undefined }; // defined before any path reads it
    defer for (exs) |*e| e.release(); // an early return (a dropped client) must not leak the arenas
    const skip = try a.alloc(?Called, calls.len);
    @memset(skip, null);
    const approved = try a.alloc(bool, calls.len);
    @memset(approved, false);
    const guard: *SinkGuard = try a.create(SinkGuard);
    guard.* = .{ .sink = sink };
    for (calls, exs, skip, approved, 0..) |p, *e, *sk, *ap, i| {
        if (cut == null and sink.isStopped()) cut = .stop;
        if (cut) |why| {
            sk.* = try cancelledStep(o, sink, shownId(p), p.name, p.arguments, why);
            continue;
        }
        const t = env.reg.find(p.name) orelse return error.NoSuchTool;
        const args0: Value = std.json.parseFromSliceLeaky(Value, a, p.arguments, .{}) catch .{ .object = .empty };
        if (env.harness) if (try schemaProblem(a, env, p.name, args0)) |problem| {
            const names = try availableNames(a, env, null);
            sk.* = try schemaStep(o, sink, shownId(p), p.name, p.arguments, problem, names);
            continue;
        };
        var idb: [approvals.id_len]u8 = undefined;
        const id = shownId(p) orelse try a.dupe(u8, approvals.nextId(&idb));
        const args: Value = args0;
        const obj = if (args == .object) args.object else std.json.ObjectMap.empty;
        e.t = t;
        e.obj = obj; // (the gate can change it)
        if (env.hooks.before and hooked(t.name)) {
            if (try askHook(env, o, sink, conversation, id, t.name, args, null)) |why| {
                sk.* = try hookStop(o, sink, a, id, t.name, args, why);
                continue;
            }
            if (cutNow(sink)) |why| {
                sk.* = try cancelledStep(o, sink, id, p.name, p.arguments, why);
                continue;
            }
        }
        // Same round, same search twice: the later call is answered from the earlier one's
        // merged results (phase 3), never run twice. Near-duplicates count (cites.normQuery).
        if (std.mem.eql(u8, t.name, "web_search")) {
            if (tool.str(obj, "query")) |q| {
                var b: [512]u8 = undefined;
                const nq = tool.normQuery(&b, q);
                e.search_norm = try a.dupe(u8, nq);
                for (exs[0..i], skip[0..i], 0..) |prev, pskip, k| if (nq.len > 0 and pskip == null and prev.dup_of == null) if (prev.search_norm) |pn| if (std.mem.eql(u8, pn, e.search_norm.?)) {
                    e.dup_of = k;
                    break;
                };
            }
        }
        const gated = try gateReason(a, o, env, conversation, t.name, &e.obj);
        if (gated) |g| if (g.closed) {
            sk.* = try closedStep(o, sink, a, id, t.name, args, obj, g);
            continue;
        };
        const manual = gated == null and env.mode == .manual and !t.free and !approvals.alwaysAllowed(conversation, t.name);
        if (gated != null or manual) {
            switch (try askApproval(o, env, conversation, sink, id, t.name, args, obj, gated)) {
                .allow => {},
                .blocked => |b| {
                    sk.* = .{ .step = b, .text = b.text };
                    continue;
                },
            }
        }
        const subject = tool.str(obj, t.subject) orelse "";
        const start = if (subject.len > 0) try std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ t.verb, subject }) else t.verb;
        try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_start", .id = id, .after = o.after, .name = t.name, .args = args, .description = tool.str(obj, "description") orelse "", .summary = start }, .{}) });
        std.debug.print("zn: tool {s} (conversation {s})\n", .{ t.name, conversation });
        e.arena = .init(o.arena.child_allocator);
        const ea = e.arena.allocator();
        e.id = id;
        e.args = args;
        e.ctx = .{ .arena = ea, .env = env.tenv, .conversation = conversation, .first_source = o.cites.next(), .turn = &o.cites, .reg = env.reg, .harness_warm = o.harness_warm, .prefetch = if (std.mem.eql(u8, t.name, "web_search")) env.tenv.prefetch else null };
        if (env.parallel) {
            e.prog = .{ .g = guard, .id = id };
            e.ctx.progress = Prog.progress;
            e.ctx.progress_ctx = &e.prog;
        }
        ap.* = true;
    }
    // Phase 2: run the approved calls, bounded; serial-flagged tools alone, in order.
    const cap = @max(1, @min(env.parallel_max, 4));
    var i: usize = 0;
    while (i < exs.len) {
        if (sink.isStopped()) {
            // a stop: what has not run yet is cancelled (its tool_start went out: same id)
            for (exs[i..], skip[i..], approved[i..], calls[i..]) |*e, *sk, ap, p| if (sk.* == null and ap) {
                sk.* = try cancelledStep(o, sink, e.id, p.name, p.arguments, .stop);
                e.release();
            };
            break;
        }
        if (skip[i] != null or exs[i].dup_of != null) {
            i += 1;
            continue;
        }
        if (exs[i].t.serial) {
            const output = try Output.listen(env, exs[i].arena.allocator(), guard.sink, exs[i].id, exs[i].t.name, &exs[i].ctx);
            exs[i].run();
            if (output) |x| {
                x.flush(true) catch {};
                exs[i].output = x.kept() catch null;
            }
            i += 1;
            continue;
        }
        // a batch of non-serial calls up to the bound (serial calls and skips break it)
        var j = i;
        while (j < exs.len and j - i < cap and skip[j] == null and exs[j].dup_of == null and !exs[j].t.serial) j += 1;
        if (j - i <= 1) {
            exs[i].run();
        } else {
            var threads: [8]?std.Thread = @splat(null);
            // only the threads we spawn; the rest run here if spawning fails
            for (exs[i..j], 0..) |*e, k| {
                e.ctx.in_order = true;
                threads[k] = std.Thread.spawn(.{}, Exec.run, .{e}) catch null;
                if (threads[k] == null) e.run();
            }
            for (threads[0 .. j - i]) |t| if (t) |th| th.join();
            for (exs[i..j]) |*e| if (e.ctx.spill) |w| if (env.tenv.store) |st| st.writeWorkspace(e.arena.allocator(), conversation, w.name, w.data) catch {};
        }
        i = j;
    }
    // Phase 3 (this thread, call order): merge into the turn, report each end, free arenas.
    const out = try a.alloc(Called, calls.len);
    for (calls, exs, skip, out, approved, 0..) |p, *e, sk, *c, _, ii| {
        _ = p;
        _ = ii;
        if (sk) |s| {
            c.* = s;
            continue;
        }
        if (e.dup_of) |d| {
            // answered from the earlier call in this round, already merged above
            var out2: std.ArrayList(u8) = .empty;
            try out2.appendSlice(a, "Already searched this turn; its results were");
            for (out[d].step.sources) |src| try out2.print(a, " [{d}]", .{src.n});
            try out2.appendSlice(a, ". Open one with fetch_url, or search with different words.");
            const step: Step = .{ .after = o.after, .id = e.id, .name = e.t.name, .args = e.args, .ok = true, .summary = "Same search again", .ms = e.ms, .preview = try tool.clip(a, out2.items, 300), .text = out2.items, .description = tool.str(e.obj, "description") orelse "" };
            try sendEnd(a, sink, step);
            c.* = .{ .step = step, .text = out2.items };
            e.release();
            continue;
        }
        var raw = e.res;
        if (e.errname) |en| {
            raw = .{ .ok = false, .text = try std.fmt.allocPrint(a, "error: {s}", .{en}), .summary = en };
        }
        const res = try tool.intoTurn(&o.cites, a, raw);
        // intoTurn may hand back slices into the worker's arena (no renumbering): copy
        // everything the turn keeps into the turn arena before freeing that arena.
        var text: []const u8 = try a.dupe(u8, try tool.clip(a, res.text, env.tenv.max_result));
        if (env.hooks.after and sink.can_ask and hooked(e.t.name)) if (try askHook(env, o, sink, conversation, e.id, e.t.name, e.args, .{ .ok = res.ok, .text = text })) |more| {
            text = try std.mem.concat(a, u8, &.{ text, more });
        };
        const srcs = try a.alloc(tool.Source, res.sources.len);
        for (res.sources, srcs) |s, *d| {
            d.* = .{ .n = s.n, .title = try a.dupe(u8, s.title), .url = try a.dupe(u8, s.url), .domain = try a.dupe(u8, s.domain), .date = try a.dupe(u8, s.date), .icon = if (s.icon) |ic| try a.dupe(u8, ic) else null };
        }
        const files = try a.alloc(tool.FileOut, res.files.len);
        for (res.files, files) |s, *d| d.* = .{ .name = try a.dupe(u8, s.name), .url = try a.dupe(u8, s.url) };
        var step: Step = .{ .after = o.after, .id = e.id, .name = e.t.name, .args = e.args, .ok = res.ok, .summary = try a.dupe(u8, res.summary), .ms = e.ms, .preview = try a.dupe(u8, try tool.clip(a, if (res.preview.len > 0) res.preview else text, 300)), .description = tool.str(e.obj, "description") orelse "" };
        step.text = text;
        if (e.output) |x| step.output = try a.dupe(u8, x);
        step.sources = srcs;
        step.files = files;
        if (res.file) |x| {
            step.file = .{ .path = try a.dupe(u8, x.path), .added = x.added, .removed = x.removed, .lines = x.lines };
            step.diff = try a.dupe(u8, res.diff);
        }
        o.next_source = o.cites.next();
        try been(o, conversation, e.t, e.obj, srcs, res.links);
        try sendPaid(a, sink, res);
        try sendEnd(a, sink, step);
        c.* = .{ .step = step, .text = text };
        e.release();
    }
    return out;
}

/// What the last step says when it still called a tool (finish "length").
const limit_note = "\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]";

/// Under a result, in a long turn: the same three times, the same again, the last step the
/// safety net allows, a context nearly full.
const again_note = "\n\nThis is the third time in a row for this same call with this same result. It will not change: do something else, or say what is in the way.";
const end_note = "\n\nThe same call gave the same result again. No more tools in this turn: say what is done and what is missing.";
const last_note = "\n\nThat was the last tool step of this turn. No more tools: say what is done and what is missing.";
const full_note = "\n\nThe context is nearly full. No more tools in this turn: say what is done and what is missing.";

/// How often in a row the same call gave the same result.
const Same = struct {
    name: []const u8 = "",
    args: []const u8 = "",
    text: []const u8 = "",
    n: usize = 0,
    fn count(s: *Same, name: []const u8, args: []const u8, text: []const u8) usize {
        const is = std.mem.eql(u8, s.name, name) and std.mem.eql(u8, s.args, args) and std.mem.eql(u8, s.text, text);
        s.* = .{ .name = name, .args = args, .text = text, .n = if (is) s.n + 1 else 1 };
        return s.n;
    }
};

fn shownId(p: tool_call.Parsed) ?[]const u8 {
    return if (p.live_id.len > 0) p.live_id else null;
}

/// A call the page saw written and that becomes no step.
fn dropShown(a: std.mem.Allocator, sink: Sink, id: []const u8, reason: []const u8) !void {
    if (id.len > 0) try @import("../server/live_call.zig").sendDrop(a, sink, id, reason);
}

test "a stored step keeps the end of a long output, marked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Output = .{ .a = arena.allocator(), .sink = undefined, .id = "t" };
    for (0..5000) |i| {
        var line: [16]u8 = undefined;
        try o.remember(try std.fmt.bufPrint(&line, "line {d}\n", .{i}));
    }
    const s = (try o.kept()).?;
    try std.testing.expect(std.mem.startsWith(u8, s, "[... earlier output cut]\nline "));
    try std.testing.expect(std.mem.endsWith(u8, s, "line 4999\n") and s.len <= Output.keep + 32);
}

/// run_code's output for the page while it runs (`tool_progress` with `output`): whole lines,
/// at most 4 KB an event.
const Output = struct {
    a: std.mem.Allocator,
    sink: Sink,
    id: []const u8,
    under: ?tool.Ctx.Emit = null, // the prefill of the result
    buf: std.ArrayList(u8) = .empty,
    last: u64 = 0,
    all: std.ArrayList(u8) = .empty,
    cut: bool = false,

    const most = 4096;
    const keep = 16 * 1024;

    fn put(ctx: *anyopaque, bytes: []const u8) void {
        const o: *Output = @ptrCast(@alignCast(ctx));
        if (o.under) |u| u.put(bytes);
        o.remember(bytes) catch {};
        o.buf.appendSlice(o.a, bytes) catch return;
        if (o.buf.items.len >= most or nowMs() -| o.last >= 100) o.flush(false) catch {};
    }

    fn remember(o: *Output, bytes: []const u8) !void {
        try o.all.appendSlice(o.a, bytes);
        if (o.all.items.len <= 2 * keep) return;
        std.mem.copyForwards(u8, o.all.items, o.all.items[o.all.items.len - keep ..]);
        o.all.items.len = keep;
        o.cut = true;
    }

    /// What the stored step keeps: the end, from a line's start, marked when cut.
    fn kept(o: *const Output) !?[]const u8 {
        const live_call = @import("../server/live_call.zig");
        var s = o.all.items;
        if (s.len == 0) return null;
        const cut = o.cut or s.len > keep;
        if (s.len > keep) s = s[s.len - keep ..];
        if (!cut) return try live_call.clean(o.a, s);
        if (std.mem.indexOfScalar(u8, s, '\n')) |at| if (at + 1 < s.len) {
            s = s[at + 1 ..];
        };
        return try std.mem.concat(o.a, u8, &.{ "[... earlier output cut]\n", try live_call.clean(o.a, s) });
    }

    /// `all`: the unended last line too.
    fn flush(o: *Output, all: bool) !void {
        const live_call = @import("../server/live_call.zig");
        var done: usize = 0;
        while (done < o.buf.items.len) {
            const left = o.buf.items[done..];
            const head = left[0..@min(left.len, most)];
            var n = if (std.mem.lastIndexOfScalar(u8, head, '\n')) |at| at + 1 else 0;
            if (n == 0) n = if (left.len >= most) live_call.wholeChars(head) else if (all) left.len else break;
            try o.sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(o.a, .{ .type = "tool_progress", .id = o.id, .output = try live_call.clean(o.a, left[0..n]) }, .{}) });
            done += n;
            o.last = nowMs();
        }
        std.mem.copyForwards(u8, o.buf.items, o.buf.items[done..]);
        o.buf.items.len -= done;
    }

    /// The call's emit with the page listening to it, for run_code in a web chat.
    fn listen(env: Env, a: std.mem.Allocator, sink: Sink, id: []const u8, name: []const u8, ctx: *tool.Ctx) !?*Output {
        if (!env.live or !std.mem.eql(u8, name, "run_code")) return null;
        const o = try a.create(Output);
        o.* = .{ .a = a, .sink = sink, .id = id, .under = ctx.emit };
        ctx.emit = .{ .ctx = o, .f = put };
        return o;
    }
};

/// One call's result, as the model reads it.
fn toolTurn(a: std.mem.Allocator, segs: *std.ArrayList(Seg), text: []const u8) !void {
    try segs.appendSlice(a, &.{ .{ .text = "<|im_start|>tool\n", .special = true }, .{ .text = text, .special = false }, .{ .text = "\n<|im_end|>\n", .special = true } });
}

/// `segs` and the opening of the answer to them, as ids.
fn answerTurn(a: std.mem.Allocator, tok: *const bpe.Tokenizer, thinking: bool, segs: *std.ArrayList(Seg)) ![]const u32 {
    try segs.append(a, .{ .text = if (thinking) "<|im_start|>assistant\n<think>" else "<|im_start|>assistant\n<think></think>", .special = true });
    return tok.encodeSegments(a, segs.items);
}

/// The ids end in an open <think> (an empty answer after the last tool turns, or a reply
/// cut in its thinking): </think> closes it, as the chat template writes a stored reply
/// (thinking off: the prompt has "<think></think>" already).
fn closeThink(a: std.mem.Allocator, tok: *const bpe.Tokenizer, thinking: bool, ids: []const u32) ![]const u32 {
    if (!thinking) return ids;
    const e = tok.special_to_id.get("</think>") orelse return ids;
    return std.mem.concat(a, u32, &.{ ids, &.{e} });
}

/// Where a reply's ids stop when none of its calls run: before its first <tool_call>
/// after the reasoning (none: all of them).
fn beforeCalls(tok: *const bpe.Tokenizer, r: StepOut) usize {
    const open = tok.special_to_id.get("<tool_call>") orelse return r.ids.len;
    return std.mem.indexOfScalarPos(u32, r.ids, @min(r.reasoning, r.ids.len), open) orelse r.ids.len;
}

/// Where they stop when its calls ran: before a <tool_call> the cut left unclosed.
fn beforeOpenCall(tok: *const bpe.Tokenizer, r: StepOut) usize {
    const open = tok.special_to_id.get("<tool_call>") orelse return r.ids.len;
    const close = tok.special_to_id.get("</tool_call>") orelse return r.ids.len;
    const from = @min(r.reasoning, r.ids.len);
    var at: ?usize = null;
    for (r.ids[from..], from..) |id, k| {
        if (id == open) at = k else if (id == close) at = null;
    }
    return at orelse r.ids.len;
}

/// Why a call is not run: answer now (an answer follows), the step limit or a stop (the
/// turn ends).
const Cut = enum {
    answer_now,
    limit,
    stop,
    repeat,
    doom,
    fn summary(c: Cut) []const u8 {
        return switch (c) {
            .answer_now => "Cancelled by the user",
            .limit => "Not run (step limit)",
            .stop => if (shutdown.requested()) "Not run: Zinc was shut down" else "Stopped by the user",
            .repeat => "Not run (repeated call)",
            .doom => "Not run (repeated failure)",
        };
    }
    fn text(c: Cut) []const u8 {
        return switch (c) {
            .answer_now => "Cancelled by the user (answer now): the call was not run. Answer with what you have.",
            .limit => "Not run: the step limit was reached before this call ran.",
            .stop => if (shutdown.requested()) "Zinc was shut down: the call was not run." else "Stopped by the user: the call was not run.",
            .repeat => "Not run: the same call came earlier in this reply; its result is above.",
            .doom => "Not run: the same call failed three times in a row, so the turn stopped.",
        };
    }
};

/// A call that is not run, as a step (its tool turn tells the model so). `id_in`: the id
/// its tool_start already carried, else a new one.
fn cancelledStep(o: *Outcome, sink: Sink, id_in: ?[]const u8, name: []const u8, arguments: []const u8, why: Cut) !Called {
    const a = o.arena.allocator();
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = why.summary(), .ms = 0, .preview = "", .text = why.text() };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = step.text };
}

pub fn callOne(o: *Outcome, env: Env, conversation: []const u8, name: []const u8, arguments: []const u8, ask: bool, sink: Sink) !Called {
    return callOneFlag(o, env, conversation, name, arguments, null, ask, sink, null, null);
}

fn callOneFlag(o: *Outcome, env: Env, conversation: []const u8, name: []const u8, arguments: []const u8, id_in: ?[]const u8, ask: bool, sink: Sink, cut: ?Cut, stream: ?StreamCtx) !Called {
    if (cut) |why| return cancelledStep(o, sink, id_in, name, arguments, why);
    const a = o.arena.allocator();
    const t = env.reg.find(name) orelse return error.NoSuchTool;
    const args0: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    if (env.harness) if (try schemaProblem(a, env, name, args0)) |problem| {
        const names = try availableNames(a, env, null);
        return schemaStep(o, sink, id_in, name, arguments, problem, names);
    };
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = args0;
    var obj = if (args == .object) args.object else std.json.ObjectMap.empty;
    var step: Step = .{ .after = o.after, .id = id, .name = t.name, .args = args, .ok = false, .summary = "", .ms = 0, .preview = "", .description = tool.str(obj, "description") orelse "" };

    if (env.hooks.before and hooked(t.name)) {
        if (try askHook(env, o, sink, conversation, id, t.name, args, null)) |why| return hookStop(o, sink, a, id, t.name, args, why);
        if (cutNow(sink)) |why| return cancelledStep(o, sink, id, name, arguments, why); // no hook said yes
    }
    const gated = try gateReason(a, o, env, conversation, t.name, &obj);
    if (gated) |g| if (g.closed) return closedStep(o, sink, a, id, t.name, args, obj, g);
    const manual = gated == null and env.mode == .manual and !t.free and !approvals.alwaysAllowed(conversation, t.name);
    if (ask and (gated != null or manual)) {
        switch (try askApproval(o, env, conversation, sink, id, t.name, args, obj, gated)) {
            .allow => {},
            .blocked => |b| return .{ .step = b, .text = b.text },
        }
    }
    const subject = tool.str(obj, t.subject) orelse "";
    const start = if (subject.len > 0) try std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ t.verb, subject }) else t.verb;
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_start", .id = id, .after = o.after, .name = t.name, .args = args, .description = step.description, .summary = start }, .{}) });
    std.debug.print("zn: tool {s} (conversation {s})\n", .{ t.name, conversation });
    const t0 = nowMs();
    var ctx: tool.Ctx = .{ .arena = a, .env = env.tenv, .conversation = conversation, .first_source = o.next_source, .turn = &o.cites, .reg = env.reg, .harness_warm = o.harness_warm, .prefetch = if (std.mem.eql(u8, t.name, "web_search")) env.tenv.prefetch else null };
    // Function scope: ctx.progress_ctx points at prog for the whole call
    // (a block-local would dangle once the tool runs).
    var g: SinkGuard = .{ .sink = sink };
    var prog: Prog = .{ .g = &g, .id = id };
    if (env.parallel) { // harness only (agent sets parallel from turn mode): progress lines + first-byte retry in the tool
        ctx.progress = Prog.progress;
        ctx.progress_ctx = &prog;
    }
    // Streaming (serial path only, caller-gated): created here, begun lazily
    // on the worker at the first emitted byte. run_code emits its result's
    // prefix live on both paths (one-shot and warm shells).
    var streamer: ?*Streamer = null;
    const after = env.hooks.after and sink.can_ask and hooked(t.name); // (it may add to the result)
    if (env.prefill != null and stream != null and !after) {
        const sc = stream.?;
        const pp: *?*Streamer = sc.pending;
        const first = pp.* == null;
        const header2 = [_]Seg{ .{ .text = "<|im_end|>\n", .special = true }, .{ .text = "<|im_start|>tool\n", .special = true } };
        const header1 = [_]Seg{.{ .text = "<|im_start|>tool\n", .special = true }};
        const header: []const Seg = if (first) &header2 else &header1;
        // after a rollback pp.* is null again: base is the step history
        const base = if (pp.*) |p| p.ids.items else sc.history;
        if (Streamer.init(env, base, header, pp.*, a) catch null) |s| {
            streamer = s;
            ctx.emit = .{ .ctx = s, .f = Streamer.put };
            pp.* = s;
        }
    }
    const output = try Output.listen(env, a, sink, id, t.name, &ctx);
    // the grow ticket's slot is free while the tool runs
    if (env.prefill) |pf| if (pf.release_for_tool) |rel| rel(pf.ctx);
    // Worker started: failure to merge/clip must join it and roll back, never
    // free its buffers under a running thread (freeStreamers also joins).
    errdefer if (streamer) |s| {
        _ = s.join();
        if (s.began()) env.prefill.?.rollback(env.prefill.?.ctx);
    };
    const raw: tool.Result = t.call(t, &ctx, obj) catch |e| .{ .ok = false, .text = try std.fmt.allocPrint(a, "error: {s}", .{@errorName(e)}), .summary = @errorName(e) };
    if (output) |x| x.flush(true) catch {};
    const res = try tool.intoTurn(&o.cites, a, raw); // one number per page across the turn
    var text = try tool.clip(a, res.text, env.tenv.max_result);
    if (after) if (try askHook(env, o, sink, conversation, id, t.name, args, .{ .ok = res.ok, .text = text })) |more| {
        text = try std.mem.concat(a, u8, &.{ text, more });
    };
    if (streamer) |s| {
        s.finish(text, env.tenv.max_result);
        if (s.isBad()) {
            env.prefill.?.rollback(env.prefill.?.ctx);
            if (stream) |sc| freeStreamers(sc.pending); // joins and frees the chain; the next call re-bases on history
        }
    }
    step.ok = res.ok;
    step.summary = res.summary;
    step.ms = nowMs() - t0;
    step.preview = try tool.clip(a, if (res.preview.len > 0) res.preview else text, 300);
    step.text = text;
    if (output) |x| step.output = try x.kept();
    step.sources = res.sources;
    step.files = res.files;
    step.file = res.file;
    if (res.file != null) step.diff = res.diff;
    o.next_source = o.cites.next();
    try been(o, conversation, t, obj, res.sources, res.links);
    try sendPaid(a, sink, res);
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = text };
}

/// What a call that ran changes for those after it: whose text is in the chat, where it has been.
fn been(o: *Outcome, conversation: []const u8, t: *const tool.Tool, obj: std.json.ObjectMap, sources: []const tool.Source, links: []const []const u8) !void {
    if (std.mem.eql(u8, t.name, "web_search")) for (sources) |src| hosts.found(try o.chat(conversation), src.url);
    if (std.mem.eql(u8, t.name, "fetch_url")) {
        const opened = tool.str(obj, "url") orelse "";
        for (o.judged.items) |u| {
            if (std.mem.eql(u8, u, opened)) break;
        } else hosts.visited(try o.chat(conversation), opened);
        hosts.offer(try o.chat(conversation), links);
    }
    if (!t.untrusted) return;
    o.tainted = true;
    o.foreign = true;
}

/// The calls of a step that ran here and all that each gave, for a client that keeps the
/// conversation itself. `beside`: the same reply also calls tools of the client's.
pub fn sendRound(a: std.mem.Allocator, sink: Sink, calls: []const tool_call.Parsed, places: []const usize, called: []const Called, beside: bool) !void {
    const One = struct { id: []const u8, name: []const u8, arguments: []const u8, at: usize, text: []const u8 };
    const list = try a.alloc(One, calls.len);
    for (calls, places, called, list) |c, at, r, *x| x.* = .{ .id = r.step.id, .name = c.name, .arguments = c.arguments, .at = at, .text = try @import("../cli/chat/text.zig").utf8Clean(a, r.text) };
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "round", .beside = beside, .calls = list }, .{}) });
}

/// What a search cost, and what is wrong with the key for it (zn chat counts and says it).
fn sendPaid(a: std.mem.Allocator, sink: Sink, r: tool.Result) !void {
    if (r.dollars <= 0 and r.trouble.len == 0) return;
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "paid", .by = r.by, .dollars = r.dollars, .trouble = r.trouble }, .{}) });
}

/// A finished step in words, for a page's list of steps: "Searched “x”", "Ran code".
/// (The model's own `description` is beside it, when it wrote one.)
pub fn doneLabel(a: std.mem.Allocator, name: []const u8, args: Value, ok: bool) ![]const u8 {
    const Words = struct { name: []const u8, did: []const u8, not: []const u8, arg: []const u8 = "" };
    const w: Words = for ([_]Words{
        .{ .name = "web_search", .did = "Searched", .not = "search", .arg = "query" },
        .{ .name = "fetch_url", .did = "Read", .not = "read", .arg = "url" },
        .{ .name = "read_file", .did = "Read", .not = "read", .arg = "name" },
        .{ .name = "search_files", .did = "Searched files for", .not = "search files for", .arg = "query" },
        .{ .name = "write_file", .did = "Wrote", .not = "write", .arg = "path" },
        .{ .name = "edit_file", .did = "Edited", .not = "edit", .arg = "path" },
        .{ .name = "run_code", .did = "Ran code", .not = "run code" },
    }) |x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else return std.fmt.allocPrint(a, "{s} {s}", .{ if (ok) "Used" else "Could not use", name });
    // (a program that ran and failed still ran; `ok` says it failed)
    const ran = ok or std.mem.eql(u8, name, "run_code");
    const head = if (ran) w.did else try std.fmt.allocPrint(a, "Could not {s}", .{w.not});
    const v: ?Value = if (args == .object) args.object.get(w.arg) else null;
    const subject = if (v) |x| if (x == .string) x.string else "" else "";
    return if (subject.len == 0) head else std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ head, subject });
}

fn sendEnd(a: std.mem.Allocator, sink: Sink, s: Step) !void {
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_end", .id = s.id, .done = try doneLabel(a, s.name, s.args, s.ok), .after = s.after, .ok = s.ok, .summary = s.summary, .ms = s.ms, .preview = s.preview, .sources = s.sources, .files = s.files, .file = s.file, .diff = s.diff, .description = s.description, .reason = if (s.reason.len > 0) s.reason else null }, .{ .emit_null_optional_fields = false }) });
}

test {
    _ = link_gate;
    _ = @import("loop_test.zig");
    _ = @import("loop_limit_test.zig");
}
