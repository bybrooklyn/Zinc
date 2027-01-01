//! The agent loop (docs/29): generate; run the built-in calls; append the results in the
//! chat template's tool format; generate again, up to a step limit. Each step's prompt is
//! the last prompt + its reply + the tool turns, token for token, so the session's history
//! is a prefix and nothing is prefilled twice. Calls to the client's own tools end the
//! turn and go back to it.
const std = @import("std");
const libc = @import("../operating_systems/pc.zig").c;
const bpe = @import("../engine/tokenizer/bpe.zig");
const tool_call = @import("../server/api/formats/tool_call.zig");
const tool = @import("tool.zig");
const hosts = @import("permissions/hosts.zig");
const url_out = @import("permissions/url_out.zig");
const link_gate = @import("web/link_gate.zig");
pub const approvals = @import("permissions/approvals.zig");
const settings = @import("permissions/settings.zig");
pub const prefetch = @import("web/prefetch.zig");
const repeat_guard = @import("../engine/text_generation/choosing_words/repeat_guard.zig");
const shutdown = @import("../operating_systems/shutdown.zig");
const streamed_calls = @import("loop/streamed_calls.zig");
const check_calls = @import("loop/check_calls.zig");
const run_calls = @import("loop/run_calls.zig");
const written = @import("loop/written.zig");
const Tee = written.Tee;
pub const Streamer = streamed_calls.Streamer;
pub const freeStreamers = streamed_calls.freeStreamers;
const listed = check_calls.listed;
pub const availableNames = check_calls.availableNames;
const offered = check_calls.offered;
const runRound = run_calls.runRound;
const toolTurn = written.toolTurn;
const answerTurn = written.answerTurn;
const closeThink = written.closeThink;
const beforeCalls = written.beforeCalls;
const beforeOpenCall = written.beforeOpenCall;
pub const Cut = written.Cut;
const cancelledStep = run_calls.cancelledStep;
pub const callOne = run_calls.callOne;
const callOneFlag = run_calls.callOneFlag;
const shownId = run_calls.shownId;
const dropShown = run_calls.dropShown;
pub const doneLabel = run_calls.doneLabel;
pub const sendRound = run_calls.sendRound;
pub const Value = std.json.Value;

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

/// tool_choice of one step: the request's (first step), auto, or none (the last).
pub const Choice = enum { request, auto, none };

pub const StepOut = struct {
    ids: []const u32, // the reply's tokens (no stop token)
    /// Per call in `calls`, the id already shown for it ("": none). Empty: none shown.
    call_ids: []const []const u8 = &.{},
    reasoning: usize = 0, // reply tokens generated before </think>
    calls: []const []const u8, // raw <tool_call> bodies
    truncated: bool = false,
    /// Why a truncated reply ended, from the generation's own caps ("idle_timeout" /
    /// "time_limit"); "": at its token length. The loop's cut tag prefers it.
    why: []const u8 = "",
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

/// The client holds each hook to its own limit (600 s unless its settings say more) and runs
/// them one after the other, then may ask the user: a shorter wait here would cancel a call
/// while its hooks still run. This one is only for a client that stays connected and never
/// answers: its call is cancelled, for a hook that was not asked said no yes. One that closes or loses the connection ends the wait at the next tick
/// (checkConnection), and Esc in the chat hangs up.
pub const hook_wait_ms: u64 = 4 * 60 * 60 * 1000;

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
    /// `show`: the pictures put in front of the person (tool.Result.shown).
    shown: []const tool.Shown = &.{},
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
    /// Why the turn ended without an answer from the model, as a tag for the caller's UI
    /// ("" when it answered): context_full, step_limit, truncated, looped, doom_loop,
    /// repeated, answer_now, stopped or shutdown. The model's own text never carries it
    /// on a long (chat) turn; the stored reply's stats do, and the page shows it there.
    cut: []const u8 = "",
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

    pub fn chat(o: *Outcome, conversation: []const u8) ![]const u8 {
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
    var finish_why: []const u8 = ""; // why finishing: the cut tag if the model calls again anyway
    // stopped already (while pasted URLs were fetched): nothing is generated
    o.stopped = sink.isStopped();
    if (o.stopped) o.cut = stopCut();
    while (!o.stopped) : (n += 1) {
        try sink.send(.{ .round_start = n });
        const content_before = tee.content.items.len;
        const last = finishing or n + 1 >= env.max_steps;
        const choice: Choice = if (last) .none else if (n == 0) .request else .auto;
        const r = env.gen.step(env.gen.ctx, a, ids, choice, sink) catch |e| {
            // a later step past the context ends the turn with what it has, and says so:
            // finish "length", an event for the UI and CLI, a line in the server's log
            if (n > 0 and (e == error.ContextTooLong or e == error.ContextTooLargeForMemory or e == error.ContextTooLargeForVram)) {
                o.truncated = true;
                o.context_full = true;
                o.cut = "context_full";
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
            // ended here without running or answering anything: say why (the caller's UI)
            if (o.stopped) o.cut = stopCut()
            else if (r.looped and env.harness) o.cut = "looped"
            else if (finishing and finish_why.len > 0 and tee.content.items.len == content_before) o.cut = finish_why
            else if (r.truncated) o.cut = truncTag(r);
            break;
        }

        // a truncated generation that already completed calls still runs them (below),
        // then ends: dropping completed calls would lose their tool_start/tool_end.
        // "Answer now" while this step generated: its calls are cancelled (pairing kept
        // below), never run; the answer follows with no tools.
        const now_flag = out.answer_now != null and out.answer_now.?.load(.acquire);
        if (now_flag) {
            finishing = true;
            if (finish_why.len == 0) finish_why = "answer_now";
        }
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
                try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/api/formats/tool_fail.zig").message(a, .unparseable, p.name, chk.fault.?.detail, names) });
                try dropShown(a, sink, p.live_id, "The call could not be read.");
                continue;
            }
            if (!is_builtin and env.harness and !listed(offered_tools, p.name) and (cut == null or cut == .limit)) {
                // on a harness turn a limit-cut unknown call keeps its failure
                // text (counted once) in the closing ids instead of a NoSuchTool step
                @import("../server/api/formats/tool_fail.zig").note(.unknown_tool, p.name);
                const names = try availableNames(a, env, offered_tools);
                try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/api/formats/tool_fail.zig").message(a, .unknown_tool, p.name, "", names) });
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
            const kind: @import("../server/api/formats/tool_fail.zig").Kind = if (std.mem.eql(u8, dropped, "in_thinking")) .in_thinking else .truncated;
            const names = try availableNames(a, env, offered_tools);
            try client.append(a, .{ .name = "__tool_error__", .arguments = try @import("../server/api/formats/tool_fail.zig").message(a, kind, "", "", names) });
        }
        // A dropped call beside completed builtins: its error is appended
        // after their results (below) so the model sees every failure.
        var dropped_text: ?[]const u8 = null;
        if (dropped.len > 0 and builtin.items.len > 0) {
            const kind: @import("../server/api/formats/tool_fail.zig").Kind = if (std.mem.eql(u8, dropped, "in_thinking")) .in_thinking else .truncated;
            const names = try availableNames(a, env, offered_tools);
            dropped_text = try @import("../server/api/formats/tool_fail.zig").message(a, kind, "", "", names);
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
                    if (cut) |c| o.cut = cutTag(c, finish_why) else if (r.truncated) o.cut = truncTag(r);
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
                if (finish_why.len == 0) finish_why = "answer_now";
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
                    if (times > 3 or note.ptr != again_note.ptr) {
                        finishing = true;
                        if (finish_why.len == 0) finish_why = if (times > 3) "repeated" else if (note.ptr == last_note.ptr) "step_limit" else "context_full";
                    }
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
            o.cut = "doom_loop";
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
            if (cut == .limit) o.cut = if (finish_why.len > 0) finish_why else "step_limit"
            else if (o.stopped or cut == .stop) o.cut = stopCut()
            else if (r.truncated) o.cut = truncTag(r);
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

pub const Seg = struct { text: []const u8, special: bool };

pub fn nowMs() u64 {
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

/// What the last step says when it still called a tool (finish "length").
const limit_note = "\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]";

/// The cut tag for a stop: the user's, or the server's own shutdown.
fn stopCut() []const u8 {
    return if (shutdown.requested()) "shutdown" else "stopped";
}

/// The cut tag for a reply cut at its length: the generation's own why when it has one
/// (a time cap), else plain truncated.
fn truncTag(r: StepOut) []const u8 {
    return if (r.why.len > 0) r.why else "truncated";
}

/// The cut tag for calls a cut kept from running (`finish_why` when a finishing turn's
/// last step called again anyway, else the cut's own name).
fn cutTag(c: Cut, finish_why: []const u8) []const u8 {
    return switch (c) {
        .limit => if (finish_why.len > 0) finish_why else "step_limit",
        .answer_now => "answer_now",
        .stop => stopCut(),
        .repeat, .doom => "truncated", // never a round's cut; kept for exhaustiveness
    };
}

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

test {
    _ = link_gate;
    _ = @import("loop/run_calls.zig");
    _ = @import("loop_test.zig");
    _ = @import("loop_limit_test.zig");
}
