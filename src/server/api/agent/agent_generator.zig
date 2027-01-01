//! The model's side of a turn with tools: its steps, and its prompt that grows.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../http.zig");
const grammar_req = @import("../../../engine/text_generation/answer_format/grammar_req.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
pub const tools = @import("../../../agent_tools/tools.zig");
pub const Image = @import("../../../engine/chats/session.zig").Image;
const engine = @import("../../../engine/models/qwen4/model.zig");
pub const chat = @import("../../../engine/tokenizer/chat.zig");
const turn_mode = @import("turn_mode.zig");
const think_req = @import("../formats/think_req.zig");
pub const repeat_guard = @import("../../../engine/text_generation/choosing_words/repeat_guard.zig");
const agent = @import("agent.zig");
const agent_events = @import("agent_events.zig");
pub const loop = agent.loop;
pub const Value = agent.Value;
const Reading = agent_events.Reading;
const Live = agent_events.Live;
const refreshTools = agent.refreshTools;
const live_call = @import("../../live_call.zig");

/// One generation on the server's sessions (slots, scheduler or the single session).
pub const Gen = struct {
    /// A conversation: calls are shown while they are written (live_call.zig).
    show_calls: bool = false,
    gpa: std.mem.Allocator,
    cfg: http.ServerConfig,
    tok: *const bpe.Tokenizer,
    root: std.json.ObjectMap,
    api: chat.Api = .openai,
    tools: []const Value,
    images: []const Image,
    gp: http.ReqGenParams,
    fd: ?libc.fd_t,
    reg: ?*const tools.tool.Registry = null,
    turn: turn_mode.Turn = .{},
    /// How many of `tools` are the head; the rest is the loaded tail, rebuilt
    /// (not re-appended) each step so steps never duplicate it.
    head_tools: usize = 0,
    thinking: bool,
    seed: u64,
    /// The repeat guard (turn_mode.features): a looping reply ends (an API turn: length).
    guard_repeat: bool = false,
    n: u64 = 0,
    fit: ?usize = null, // the fit count of a refused step (Session.last_fit)
    // streaming prefill (loop.Prefiller, harness turns only): serial mode
    // holds its session across the tool run; scheduler mode holds a grow
    // ticket whose slot is released while the tool runs.
    held_ss: ?*engine.Session = null,
    held_slot: ?usize = null, // slots index when held_ss came from pickFreeIndex
    stream_full: std.ArrayList(u32) = .empty,
    stream_at: usize = 0,
    stream_fixed: [3]usize = .{ 0, 0, 0 },
    stream_fed: usize = 0,
    grow_t: ?*@import("../../../engine/text_generation/many_chats/lane.zig").Ticket = null,
    grow_released: bool = false, // parked while the tool runs; pfFinish/step take it back
    grow_park_pending: bool = false, // release_for_tool fired before any ticket existed

    pub fn releaseHeld(g: *Gen) void {
        if (g.grow_t != null) {
            if (g.grow_released) g.reacquire() catch {}; // slot back, then cancel
            g.cancelGrow();
        }
        g.doneHeld();
        if (g.stream_full.capacity > 0) {
            g.stream_full.deinit(g.gpa);
            g.stream_full = .empty;
        }
    }

    fn doneHeld(g: *Gen) void {
        const ss = g.held_ss orelse return;
        ss.cancel = null;
        if (ss.stream.active) ss.rollbackStream();
        if (g.held_slot) |i| {
            if (g.cfg.slots) |sl| sl.release(i);
        } else http.doneUntracked(g.cfg);
        g.held_ss = null;
        g.held_slot = null;
    }

    fn cancelGrow(g: *Gen) void {
        const t = g.grow_t orelse return;
        g.grow_t = null;
        const ga = if (g.cfg.scheduler) |s| s.gpa else g.gpa;
        if (g.grow_released) {
            t.take();
            if (t.parked and !t.slot_released) {
                // the park never landed (parkGrows has not run): cancel it
                // here and take the normal rollback path below
                t.parked = false;
                t.want_back = false;
                t.lock.unlock();
            } else if (t.parked and t.slot_released) {
                // truly parked: retire without touching any slot, and set
                // cancel too, so a tick that re-admits it finishes it at
                // once instead of leaving it live (unparkGrows' error path
                // made the same retire; finish() on a released slot would
                // touch another request's session)
                t.want_back = true;
                t.cancel.store(true, .release);
                t.lock.unlock();
                g.waitGrow(t);
                ga.destroy(t);
                g.grow_released = false;
                return;
            } else {
                t.lock.unlock(); // already back on a slot: normal rollback
            }
        }
        t.take();
        t.rollback = true;
        t.lock.unlock();
        t.cancel.store(true, .release);
        g.waitGrow(t);
        ga.destroy(t);
        g.grow_released = false;
    }

    fn waitGrow(g: *Gen, t: *@import("../../../engine/text_generation/many_chats/lane.zig").Ticket) void {
        const io = if (g.cfg.scheduler) |s| s.io else if (g.cfg.io) |i| i else return;
        while (true) {
            t.take();
            const done = t.done;
            t.lock.unlock();
            if (done) return;
            std.Io.sleep(io, .fromMicroseconds(200), .awake) catch return;
        }
    }

    fn schedGpa(g: *Gen) std.mem.Allocator {
        return if (g.cfg.scheduler) |s| s.gpa else g.gpa;
    }

    /// loop.Prefiller.try_begin: begin without blocking the tool thread.
    pub fn pfTryBegin(ctx: *anyopaque, a: std.mem.Allocator, history: []const u32, header: []const loop.Seg) anyerror!void {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        const h = try g.tok.encodeSegments(a, header);
        defer a.free(h);
        const prompt = try std.mem.concat(a, u32, &.{ history, h });
        defer a.free(prompt);
        if (g.cfg.scheduler) |s| {
            const ga = s.gpa;
            const t = try ga.create(@import("../../../engine/text_generation/many_chats/lane.zig").Ticket);
            // One owner per allocation: errdefers own t and owned0 until a
            // path below hands them over (the scheduler's retire, or
            // cancelGrow destroying t). On the timeout path cancelGrow has
            // destroyed t, so disarm the t errdefer before returning.
            var t_owned = true;
            errdefer if (t_owned) ga.destroy(t);
            const owned0 = try ga.dupe(u32, prompt);
            var owned0_owned = true;
            errdefer if (owned0_owned) ga.free(owned0);
            t.* = .{ .prompt = owned0, .images = g.images, .max_tokens = 0, .stop_id = null, .params = .{}, .prng = .init(0), .grow_mode = true, .chat = g.gp.chat };
            g.grow_t = t;
            s.queue.submit(s.queue.ctx, t);
            var spins: u32 = 0;
            while (!t.admitted.load(.acquire)) {
                t.take();
                const done = t.done;
                const err = t.err;
                t.lock.unlock();
                if (done or err != null) break;
                if (spins >= 200) {
                    // cancelGrow owns t now (it destroys it); the scheduler
                    // owns nothing yet, so owned0 is still ours to free.
                    g.cancelGrow();
                    t_owned = false;
                    return error.StreamRefused;
                }
                spins += 1;
                std.Io.sleep(s.io, .fromMicroseconds(100), .awake) catch {};
            }
            t.take();
            const err = t.err;
            const started = t.start;
            const admitted = t.admitted.load(.acquire);
            t.lock.unlock();
            if (err) |e| {
                // Never admitted: errdefers free t and owned0; clear grow_t
                // so no later cancelGrow touches the freed ticket.
                g.grow_t = null;
                return e;
            }
            if (!admitted) {
                g.grow_t = null;
                return error.StreamRefused;
            }
            // Admitted: begin() already copied owned0 into t.owned (the
            // scheduler's retire frees t.owned, never owned0), so free
            // owned0 here; the scheduler owns t from here on.
            owned0_owned = false;
            ga.free(owned0);
            t_owned = false;
            // the tool is already running (release_for_tool fired before this
            // ticket existed): park at once, so the slot is not held for the run
            if (g.grow_park_pending) {
                g.grow_park_pending = false;
                s.releaseGrow(t);
                g.grow_released = true;
            }
            g.stream_fed += prompt.len -| started;
            return;
        }
        if (g.held_ss == null and g.cfg.slots == null and g.cfg.loaded_model == null) return error.StreamRefused;
        const picked = g.held_ss == null;
        const ss = if (picked) try g.pickFree(prompt) else g.held_ss.?;
        if (picked) g.held_ss = ss;
        ss.images = g.images;
        errdefer {
            if (ss.stream.active) ss.rollbackStream();
            if (picked) g.doneHeld(); // release on EVERY failure path
        }
        g.stream_full.clearRetainingCapacity();
        g.stream_at = 0;
        const part = try ss.beginStream(prompt);
        g.stream_fed += prompt.len - ss.stream.start;
        g.stream_fixed = ss.marks(prompt, ss.stream.start, part);
        try g.stream_full.appendSlice(g.gpa, prompt);
        g.stream_at = ss.stream.start;
    }

    fn pickFree(g: *Gen, prompt: []const u32) !*engine.Session {
        if (g.cfg.loaded_model) |lm| {
            lm.images = g.images;
            return lm;
        }
        const sl = g.cfg.slots orelse return error.StreamRefused;
        const idx = sl.pickFreeIndex(prompt, g.images) catch return error.StreamRefused;
        g.held_slot = idx;
        sl.active = idx;
        return &sl.sessions[idx].?;
    }

    pub fn pfBegin(ctx: *anyopaque, a: std.mem.Allocator, history: []const u32, header: []const loop.Seg) anyerror!void {
        return pfTryBegin(ctx, a, history, header);
    }

    pub fn pfFeed(ctx: *anyopaque, a: std.mem.Allocator, ids: []const u32) anyerror!void {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        g.stream_fed += ids.len;
        if (g.grow_t) |t| {
            // main's model: the slot comes back at the first output (and on
            // each feed), so prefilling overlaps the rest of the tool run;
            // park only while the tool is silent (release_for_tool, above)
            const ga = g.schedGpa();
            if (g.grow_released) try g.reacquire();
            t.take();
            defer t.lock.unlock();
            try t.grow.appendSlice(ga, ids);
            return;
        }
        const ss = g.held_ss orelse return error.NotStreaming;
        try g.stream_full.appendSlice(g.gpa, ids);
        _ = a;
        var at = g.stream_at;
        while (at < g.stream_full.items.len) {
            const img: ?usize = if (ss.images.len > 0) ss.images[0].start else null;
            const mk = ss.nextMark(g.stream_full.items, at, g.stream_fixed, img);
            if (mk == 0 or mk > g.stream_full.items.len) {
                try ss.feedStream(g.stream_full.items[at..]);
                at = g.stream_full.items.len;
                break;
            }
            try ss.feedStream(g.stream_full.items[at..mk]);
            ss.share(g.stream_full.items, if (std.mem.indexOfScalar(usize, &g.stream_fixed, mk) == null) .periodic else .marked);
            at = mk;
        }
        g.stream_at = at;
    }

    pub fn pfReleaseForTool(ctx: *anyopaque) void {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        const s = g.cfg.scheduler orelse return;
        // No ticket yet (the streamer begins lazily at the first emitted byte,
        // after this fires): arm the park for pfTryBegin, which creates the
        // ticket and parks it before feeding anything.
        const t = g.grow_t orelse {
            g.grow_park_pending = true;
            return;
        };
        if (g.grow_released) return;
        s.releaseGrow(t);
        g.grow_released = true;
    }

    fn reacquire(g: *Gen) !void {
        const t = g.grow_t orelse return;
        const s = g.cfg.scheduler orelse return;
        try s.reacquireGrow(t);
        g.grow_released = false;
    }

    pub fn pfFinish(ctx: *anyopaque, a: std.mem.Allocator, trailer: []const loop.Seg) anyerror!void {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        const ids = try g.tok.encodeSegments(a, trailer);
        defer a.free(ids);
        if (g.grow_t) |t| {
            g.stream_fed += ids.len;
            if (g.grow_released) try g.reacquire();
            const ga = g.schedGpa();
            t.take();
            t.grow.appendSlice(ga, ids) catch |e| {
                t.lock.unlock(); // rollback takes the ticket again on this thread
                return e;
            };
            t.grow_done = true;
            t.lock.unlock();
            g.waitGrow(t);
            t.take();
            const err = t.err;
            t.lock.unlock();
            g.grow_t = null;
            ga.destroy(t);
            g.grow_released = false;
            if (err) |e| return e;
            return;
        }
        const ss = g.held_ss orelse return error.NotStreaming;
        try pfFeed(@ptrCast(g), a, ids);
        try ss.endStream(g.stream_full.items);
    }

    pub fn pfRollback(ctx: *anyopaque) void {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        g.stream_fed = 0;
        g.grow_park_pending = false;
        if (g.grow_t != null) {
            g.cancelGrow();
            return;
        }
        g.doneHeld();
        g.stream_full.clearRetainingCapacity();
        g.stream_at = 0;
    }

    pub fn step(ctx: *anyopaque, a: std.mem.Allocator, prompt: []const u32, choice: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
        const g: *Gen = @ptrCast(@alignCast(ctx));
        // Refresh the offered tools from their registry: loading a deferred
        // tool appends its full schema after the head (the head itself is
        // unchanged), so the grammar and the parser see the real schema.
        if (g.reg) |reg| g.tools = refreshTools(a, g.tools, g.head_tools, reg);
        if (g.held_ss == null and g.grow_t != null) g.cancelGrow(); // a streamer that never started: run fresh
        const fresh = g.held_ss == null and g.grow_t == null;
        const lm = if (fresh) try http.sessionFor(g.cfg, prompt, g.images) else b: {
            if (g.grow_t) |t| {
                g.reacquire() catch {};
                _ = t;
            }
            g.held_ss.?.images = g.images;
            break :b g.held_ss.?;
        };
        defer if (fresh) http.doneWith(g.cfg) else {
            lm.cancel = null;
        };
        defer lm.images = &.{};
        lm.limit = g.cfg.gen_limit; // a held session too (sessionFor sets a fresh one's)
        lm.cancel = http.request_cancel.currentFlag();
        lm.prng = .init(g.seed +% g.n);
        g.n += 1;
        var root = try g.root.clone(a);
        switch (choice) {
            .request => {},
            .auto => try root.put(a, "tool_choice", .{ .string = "auto" }),
            .none => try root.put(a, "tool_choice", .{ .string = "none" }),
        }
        const eos = lm.model.cfg.eos_token_id;
        const im_end = g.tok.special_to_id.get("<|im_end|>");
        const active = if (g.cfg.grammar) try grammar_req.start(g.gpa, g.tok, g.cfg.grammar_vocab, lm.model.cfg.vocab_size, g.api, root, g.tools, g.thinking, .{ im_end orelse eos, eos }) else null;
        lm.constraint = if (active) |x| &x.c else null;
        defer {
            lm.constraint = null;
            if (active) |x| x.deinit(g.gpa);
        }
        // keep-alives between prefill chunks: the sink's tick (it also sees a client that left)
        var hook: Reading = .{ .sink = sink, .lm = lm, .total = prompt.len, .fd = g.fd };
        if (g.fd) |f| http.armWire(f); // not reset after: sent early headers commit the status
        if (sink.tick != null) lm.st.chunk_hook = .{ .ctx = @ptrCast(&hook), .f = Reading.chunk, .stop = Reading.look };
        defer lm.st.chunk_hook = null;
        var usage: engine.Session.GenerationUsage = .{ .begin_ns = engine.Session.monoNs() }; // (ttft: from the step's start)
        lm.generation_usage = &usage;
        defer lm.generation_usage = null;
        var think = try think_req.budgetFor(a, g.tok, root, g.thinking, g.turn, http.thinkClock());
        if (sink.answer_now != null and think != null) think.?.answer_now = sink.answer_now;
        lm.think = if (think) |*b| b else null;
        defer lm.think = null;
        var live: Live = .{ .a = a, .tok = g.tok, .dec = .initWithThinking(a, g.thinking), .sink = sink, .fd = g.fd, .filt = .{ .stops = g.gp.stops }, .end_think = if (g.thinking) g.tok.special_to_id.get("</think>") else null };
        var writing: live_call.Writing = undefined;
        if (g.show_calls) if (g.reg) |reg| {
            // one content part a step: g.n of them are written when this step's calls are
            writing = .{ .a = a, .sink = sink, .reg = reg, .after = g.n };
            live.writing = &writing;
        };
        // the repeat guard may end a looping reply (harness and API turns, turn_mode)
        lm.once = g.gp.once;
        lm.chat = g.gp.chat;
        defer lm.once = false;
        lm.guard_repeat = g.guard_repeat;
        lm.guard_skip = repeat_guard.toolSpan(g.tok); // a tool call's body is never cut
        defer lm.guard_repeat = false;
        _ = lm.generateStream(a, prompt, g.gp.max_tokens, im_end, g.gp.sample, &live, Live.onToken) catch |e| {
            g.fit = lm.last_fit;
            http.noteFrontFit(lm.last_fit);
            // (at a server stop the web UI's turn keeps what came: its sink is stopped then)
            if (e != error.StopSequence and !((e == error.ShuttingDown or e == error.ClientDisconnected) and sink.isStopped())) return e;
        };
        http.noteRate(usage);
        try live.dec.feed(live.filt.rest(), &live, Live.onEvent);
        try live.dec.flush(&live, Live.onEvent);
        if (live.writing) |w| try w.drop("The call was not finished."); // a stop, the token limit
        const asked = if (think) |b| b.asked else false;
        // a stop string ends the turn; after the bridge closed the thinking this reply is the answer
        if (live.filt.hit != null or asked) {
            for (live.call_ids.items) |id| if (id.len > 0) try live_call.sendDrop(a, sink, id, "The reply ended before the call ran.");
            live.calls.clearRetainingCapacity();
            live.call_ids.clearRetainingCapacity();
        }
        const reused_out = lm.reused_tokens -| g.stream_fed;
        g.stream_fed = 0;
        return .{ .ids = live.ids.items, .reasoning = live.reasoning, .calls = live.calls.items, .call_ids = live.call_ids.items, .truncated = lm.truncated or live.dec.cut_tool or (lm.looping and g.turn.mode == .api), .why = if (lm.limit.cut) |c| switch (c) {
            .idle => "idle_timeout",
            .wall => "time_limit",
        } else "", .dropped_call = live.dec.tool_in_think, .answered_now = asked, .looped = lm.looping, .stop = live.filt.hit, .reused = reused_out, .prompt_ns = usage.prompt_ns, .work_ns = usage.work_ns, .ttft_ns = usage.ttftNs() };
    }
};
