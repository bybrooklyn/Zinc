//! One reply from the engine: render the conversation, put back the best saved state, prefill
//! what is new, stream the reply (thinking and text apart) until done or stopped.
const std = @import("std");
const engine = @import("../../engine/models/qwen4/model.zig");
const Snapshot = @import("../../engine/chats/snapshot.zig").Snapshot;
const Image = @import("../../engine/chats/session.zig").Image;
const bpe = @import("../../engine/tokenizer/bpe.zig");
const chat = @import("../../engine/tokenizer/chat.zig");
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const sd = @import("../../engine/tokenizer/stream_decoder.zig");
const convo_zig = @import("convo.zig");
const Convo = convo_zig.Convo;
const text = @import("screen/text.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
const think_level = @import("../../engine/text_generation/thinking/think_level.zig");
const think_budget = @import("../../engine/text_generation/thinking/think_budget.zig");
const repeat_guard = @import("../../engine/text_generation/choosing_words/repeat_guard.zig");
const Picture = @import("../../agent_tools/files/picture.zig").Picture;

pub const once = "run_command outside";
/// In place of a conversation: the arguments are Zinc's own words about its question (asks.zig), and no
/// call of the model's.
pub const ours = "\x01ours";

/// Where the reply goes as it arrives.
pub const Sink = struct {
    ctx: *anyopaque,
    thinking: *const fn (*anyopaque, []const u8) anyerror!void,
    text: *const fn (*anyopaque, []const u8) anyerror!void,
    /// true: stop at this token (Ctrl+C)
    stop: *const fn (*anyopaque) bool,
    /// the reply broke off and is asked for again: what it said so far does not count. Null: one
    /// that had begun is not asked for again. With what to say of it: `broke`.
    again: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    /// true once when "answer now" is pressed (Ctrl+A, or /now typed during the reply):
    /// close the thinking at the next token (the thinking budget's bridge).
    answer_now: ?*const fn (*anyopaque) bool = null,
    /// prompt tokens read so far, of the total
    progress: ?*const fn (*anyopaque, usize, usize) void = null,
    /// a call as far as the model has written it: the tool, its file or the like, lines, tokens
    writing: ?*const fn (*anyopaque, []const u8, []const u8, usize, usize) void = null,
    /// tokens this reply has so far, as well as they are known: a provider's events are no tokens
    wrote: ?*const fn (*anyopaque, usize) void = null,
    /// nothing has come of the reply for some seconds: who is waited for (from another thread)
    waits: ?*const fn (*anyopaque, []const u8) void = null,
    /// a tool call started (remote `tool_start`): display shows it in the live line.
    tool_start: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    /// a finished remote tool call (`tool_end`): display prints the one-line summary
    /// and keeps the full text for Ctrl+O. A local reply has no tools to run, so its
    /// <tool_call> text goes through `text` only (never here, never ok/0ms).
    tool: ?*const fn (*anyopaque, []const u8, []const u8, []const u8, bool, i64) anyerror!void = null,
    /// All a terminal tool gave the model, after `tool` showed its end (Ctrl+O).
    tool_all: ?*const fn (ctx: *anyopaque, text: []const u8) anyerror!void = null,
    /// the pictures those calls read
    pictures: ?*const fn (ctx: *anyopaque, list: []const Picture) anyerror!void = null,
    /// a change to a file, before it is approved: its name and unified diff
    diff: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    /// a remote call needs approval: the answer (allow/deny/always) is POSTed back.
    /// (a call named `once` is asked about each time: "always" is no answer to it)
    /// "deny: words" is a no with what to do instead.
    approve: ?*const fn (*anyopaque, []const u8, []const u8, []const u8) anyerror![]const u8 = null,
    /// refused, since there is no `approve`: what, and why (app/mcp_server/work.zig)
    denied: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    /// a command ended: the command, how, its exit code
    ran: ?*const fn (*anyopaque, []const u8, []const u8, ?i32) anyerror!void = null,
    /// the call waits for something (true) and touches nothing here until it says false: another subagent's
    /// calls may run meanwhile (apart.zig)
    apart: ?*const fn (*anyopaque, bool) void = null,
    /// what its command prints goes here; null: into the chat's own (Coder.peek)
    peek: ?*@import("../../agent_tools/shell/shell.zig").Peek = null,
    /// the model's own questions to the user (ask.zig)
    questions: ?@import("permissions/ask.zig").Asker = null,
};

/// The same words whether Zinc's server or a provider broke off.
pub const broke = "The answer broke off here. Zinc asks again.";
/// `again` where nothing of a reply shows before its end.
pub fn unseen(_: *anyopaque, _: []const u8) anyerror!void {}

pub const Stats = struct {
    prompt: usize = 0,
    reused: usize = 0,
    /// a provider's: what its cache has taken in, and whether it keeps that for an hour
    written: usize = 0,
    hour: bool = false,
    tokens: usize = 0,
    prefill_ns: u64 = 0,
    decode_ns: u64 = 0,
    context: usize = 0,
    limit: usize = 0,
    interrupted: bool = false,
    /// the server's tool loop stopped: its next step did not fit the context
    context_full: bool = false,
    looped: bool = false, // it said the same over and over, and the server ended it there
    truncated: bool = false,
    ttft_ns: u64 = 0, // request in to first token (0: unknown)
    drafted: u64 = 0, // MTP / lookup drafts proposed and accepted this reply
    accepted: u64 = 0,
    /// thinking tokens, and whether the budget ended the thinking
    thought: usize = 0,
    think_cut: bool = false,
    /// "answer now" closed the thinking
    answered_now: bool = false,
    /// the answer budget in force (0: unknown)
    max: usize = 0,
    /// dollars, of a provider's reply (0: nothing, or it does not say)
    cost: f64 = 0,
    /// dollars of a provider's plan this reply used, where it says so itself (OpenCode Go)
    allowance: f64 = 0,
    /// what ran worse than it could (server/api/status/fallbacks.zig)
    worse: @import("../../server/api/status/fallbacks.zig").Set = .{},

    /// Something came back: the prompt was read, also when the user broke it off then.
    pub fn reached(s: Stats) bool {
        return !s.interrupted or s.decode_ns > 0;
    }

    pub fn tokPerS(s: Stats) f64 {
        if (s.tokens < 2 or s.decode_ns == 0) return 0;
        return @as(f64, @floatFromInt(s.tokens - 1)) * 1e9 / @as(f64, @floatFromInt(s.decode_ns));
    }
};

pub const Reply = struct {
    text: []u8,
    reasoning: []u8,
    stats: Stats,
    /// calls to the terminal's own tools: the exchange goes on with their results
    calls: []const convo_zig.Call = &.{},
    /// what the server gave for those of them that it ran itself (in the conversation's arena)
    done: []const convo_zig.Msg = &.{},
    /// a provider's: who it is, and what it wants back with this reply (convo.Msg)
    by: []const u8 = "",
    proof: []u8 = &.{},
    searched: []u8 = &.{},

    pub fn doneFor(r: *const Reply, id: []const u8) ?convo_zig.Msg {
        for (r.done) |m| if (std.mem.eql(u8, m.call_id, id)) return m;
        return null;
    }

    pub fn deinit(r: *Reply, gpa: std.mem.Allocator) void {
        gpa.free(r.proof);
        gpa.free(r.searched);
        for (r.calls) |c| for ([_][]const u8{ c.id, c.name, c.args }) |s| gpa.free(s);
        gpa.free(r.calls);
        gpa.free(r.text);
        gpa.free(r.reasoning);
    }
};

/// A saved state at the end of an earlier prompt: /retry and /undo come back to it.
const Mark = struct {
    snap: Snapshot,
    tokens: []u32,
    hashes: []u64,

    fn deinit(m: *Mark, gpa: std.mem.Allocator) void {
        m.snap.deinit();
        gpa.free(m.tokens);
        gpa.free(m.hashes);
    }
};

/// An encoded image, kept so later turns do not run the vision encoder again.
const Enc = struct { h: usize, w: usize, emb: []f32 };

pub const Engine = struct {
    gpa: std.mem.Allocator,
    session: *engine.Session,
    tok: *const bpe.Tokenizer,
    vision: ?*const engine.vision.Vision = null,
    pool: ?*engine.Pool = null,
    params: sampler.SampleParams = .{},
    /// the answer budget (/max); 0: answerCap's default
    max_tokens: usize = 0,
    seed: ?u64 = null,
    ascii_only: bool = false,
    /// saved states kept (default 3)
    keep: usize = 3,
    marks: std.ArrayList(Mark) = .empty,
    encoded: std.AutoHashMapUnmanaged(u64, Enc) = .empty,
    last: Stats = .{},
    /// the last reply, if cut: its prompt and tokens, for `cont`
    last_ids: std.ArrayList(u32) = .empty,
    last_images: []const Image = &.{},
    last_thinking: bool = false,
    /// the thinking cap of that reply and what it had used (0: none)
    last_cap: usize = 0,
    last_thought: usize = 0,

    pub fn deinit(e: *Engine) void {
        e.last_ids.deinit(e.gpa);
        e.gpa.free(e.last_images);
        e.dropMarks();
        e.marks.deinit(e.gpa);
        var it = e.encoded.valueIterator();
        while (it.next()) |v| e.gpa.free(v.emb);
        e.encoded.deinit(e.gpa);
    }

    pub fn dropMarks(e: *Engine) void {
        for (e.marks.items) |*m| m.deinit(e.gpa);
        e.marks.clearRetainingCapacity();
    }

    pub fn limit(e: *const Engine) usize {
        return e.session.max_context;
    }

    pub fn hasVision(e: *const Engine) bool {
        return e.vision != null;
    }

    /// Bytes the saved states copy (recurrent state; KV pages are shared).
    pub fn markBytes(e: *const Engine) usize {
        var n: usize = 0;
        for (e.marks.items) |m| n += m.snap.copy_bytes;
        return n;
    }

    pub fn reply(e: *Engine, convo: *const Convo, sink: Sink) !Reply {
        var arena_state = std.heap.ArenaAllocator.init(e.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        engine.ttft.begin();
        const t_tok = engine.ttft.now();
        const body = try convo.toJson(arena);
        const p = try chat.encode(arena, .openai, body, .{ .ascii_only = e.ascii_only, .stable_effort = true });
        var ids = try e.tok.encodeSegments(arena, p.segments);
        engine.ttft.add(.tokenize, t_tok);
        const images = try e.expandImages(arena, &ids, p.images);
        const cap = if (p.effort == .off) null else think_level.budget(convo.think);
        // Per-turn params in a local copy: mode defaults fill only fields never given
        // (given bits set by /temp etc.), so client values survive and never leak.
        const params = sampler.effectiveOver(e.params, sampler.modelDefaults(p.effort != .off, false));
        return e.run(arena, ids, images, cap, p.effort != .off, sink, params);
    }

    /// Carry on with the last reply from where it was cut (its tokens are in the state).
    pub fn cont(e: *Engine, sink: Sink) !Reply {
        if (e.last_ids.items.len == 0) return error.NothingToContinue;
        var arena_state = std.heap.ArenaAllocator.init(e.gpa);
        defer arena_state.deinit();
        const ids = try arena_state.allocator().dupe(u32, e.last_ids.items);
        const imgs = try arena_state.allocator().dupe(Image, e.last_images);
        return e.run(arena_state.allocator(), ids, imgs, contCap(e.last_thinking, e.last_cap, e.last_thought), e.last_thinking, sink, sampler.effectiveOver(e.params, sampler.modelDefaults(e.last_thinking, false)));
    }

    /// A reply cut while still thinking goes on with what is left of its thinking cap (a
    /// little at least), so 'continue' cannot think for minutes more. Null: not thinking.
    pub fn contCap(thinking: bool, cap: usize, thought: usize) ?usize {
        if (!thinking or cap == 0) return null;
        return @max(cap -| thought, 256);
    }

    /// The answer budget: /max, else 128K (Qwen advises 32K; the thinking has its own cap) within
    /// the context.
    pub fn answerCap(e: *const Engine, used: usize) usize {
        const left = e.session.max_context -| used;
        if (e.max_tokens > 0) return @min(e.max_tokens, left);
        return @min(left, 131072);
    }

    /// A thinking cap that leaves room for an answer: at most half of what is left of the
    /// context after the prompt (a long chat or small window would else think to the end).
    pub fn fitCap(e: *const Engine, used: usize, cap: ?usize) ?usize {
        return fitCapIn(e.session.max_context, used, cap);
    }

    fn run(e: *Engine, arena: std.mem.Allocator, ids: []u32, images: []const Image, cap_in: ?usize, thinking: bool, sink: Sink, params: sampler.SampleParams) !Reply {
        const s = e.session;
        if (ids.len >= s.max_context) return error.ContextTooLong;
        const cap = e.fitCap(ids.len, cap_in);
        try e.rewind(ids);
        s.images = images;
        if (e.seed) |seed| s.prng = .init(seed);

        var g: Gen = .{ .e = e, .sink = sink, .dec = sd.StreamDecoder.initWithThinking(e.gpa, thinking), .thinking = thinking };
        defer g.dec.deinit();
        defer g.buf.deinit(e.gpa);
        defer g.ids.deinit(e.gpa);
        errdefer g.out.deinit(e.gpa);
        errdefer g.think.deinit(e.gpa);
        var usage: engine.Session.GenerationUsage = .{};
        const spec0 = s.spec_stats;
        s.generation_usage = &usage;
        defer s.generation_usage = null;
        const im_end = e.tok.special_to_id.get("<|im_end|>");
        // the thinking budget: past it a bridge and </think>; the answer has its own
        const answer = e.answerCap(ids.len + (cap orelse 0));
        var budget = if (cap) |c| try think_budget.init(arena, e.tok, c, answer) else null;
        if (budget) |*b| {
            b.answer_now = &g.asked;
            s.think = b;
        }
        defer s.think = null;
        const max = if (budget) |b| b.limit + b.bridge.len + 1 + answer else answer;
        // SIGINT / SIGTERM stop the reply too (a prefill between chunks)
        const installed = if (shutdown.install()) |_| true else |_| false;
        defer if (installed) shutdown.uninstall();
        if (sink.progress) |f| f(sink.ctx, 0, ids.len);
        g.total = ids.len;
        s.st.chunk_hook = .{ .ctx = &g, .f = Gen.onChunk, .stop = Gen.lookStop };
        defer s.st.chunk_hook = null;
        // harness turn (zn chat): the repeat guard may end a looping reply
        s.guard_repeat = true;
        s.guard_skip = repeat_guard.toolSpan(e.tok); // a tool call's body is never cut
        defer s.guard_repeat = false;
        const n = s.generateStream(arena, ids, max, im_end, params, &g, Gen.onToken) catch |err|
            if (err == error.ClientDisconnected and g.stopped) 0 else return err; // Ctrl+C in the prefill
        try g.dec.flush(&g, Gen.onEvent);
        e.takeMark();
        const cut = s.truncated and !g.stopped;
        e.keepLast(if (cut) ids else &.{}, g.ids.items, images, g.thinking);
        e.last_cap = cap orelse 0;
        e.last_thought = if (budget) |b| b.thought else 0;
        e.last = .{
            .prompt = ids.len,
            .reused = s.reused_tokens,
            .tokens = n,
            .prefill_ns = usage.prompt_ns,
            .decode_ns = usage.decodeNs(),
            .context = ids.len + n,
            .limit = s.max_context,
            .interrupted = g.stopped,
            .ttft_ns = usage.ttftNs() orelse 0,
            .drafted = s.spec_stats.drafted -| spec0.drafted,
            .accepted = s.spec_stats.accepted -| spec0.accepted,
            .truncated = cut,
            .thought = if (budget) |b| b.thought else 0,
            .think_cut = if (budget) |b| b.cut else false,
            .answered_now = if (budget) |b| b.asked else false,
            .max = answer,
        };
        g.out.shrinkRetainingCapacity(text.completePrefix(g.out.items).len);
        g.think.shrinkRetainingCapacity(text.completePrefix(g.think.items).len);
        if (s.looping) try g.out.appendSlice(e.gpa, repeat_guard.loop_note);
        const owned_text = try g.out.toOwnedSlice(e.gpa);
        errdefer e.gpa.free(owned_text);
        return .{ .text = owned_text, .reasoning = try g.think.toOwnedSlice(e.gpa), .stats = e.last };
    }

    /// A cut reply's prompt and tokens, for `cont` (empty `ids`: nothing to continue).
    /// `images` may alias `last_images` (a generation step passes its own): copy first.
    pub fn keepLast(e: *Engine, ids: []const u32, out: []const u32, images: []const Image, thinking: bool) void {
        var saved: []Image = &.{};
        if (images.len > 0) saved = e.gpa.dupe(Image, images) catch {
            e.last_ids.clearRetainingCapacity();
            e.gpa.free(e.last_images);
            e.last_images = &.{};
            return;
        };
        e.last_ids.clearRetainingCapacity();
        e.gpa.free(e.last_images);
        e.last_images = &.{};
        if (ids.len == 0) {
            e.gpa.free(saved);
            return;
        }
        e.last_ids.appendSlice(e.gpa, ids) catch {
            e.gpa.free(saved);
            return;
        };
        e.last_ids.appendSlice(e.gpa, out) catch {
            e.last_ids.clearRetainingCapacity();
            e.gpa.free(saved);
            return;
        };
        e.last_images = saved;
        e.last_thinking = thinking;
    }

    const Gen = struct {
        e: *Engine,
        sink: Sink,
        dec: sd.StreamDecoder,
        out: std.ArrayList(u8) = .empty,
        think: std.ArrayList(u8) = .empty,
        buf: std.ArrayList(u8) = .empty,
        stopped: bool = false,
        /// "answer now" was pressed: the budget closes the thinking at the next token
        asked: std.atomic.Value(bool) = .init(false),
        total: usize = 0,
        ids: std.ArrayList(u32) = .empty,
        /// still inside <think>
        thinking: bool,

        /// After each prefill chunk: progress, and with more to read Ctrl+C stops (the
        /// chunks done are kept).
        fn onChunk(ctx: *anyopaque) anyerror!void {
            const g: *Gen = @ptrCast(@alignCast(ctx));
            const pos = g.e.session.st.pos;
            if (g.sink.progress) |f| f(g.sink.ctx, pos, g.total);
            if (pos < g.total and (shutdown.requested() or g.sink.stop(g.sink.ctx))) {
                g.stopped = true;
                return error.ClientDisconnected;
            }
        }

        fn lookStop(ctx: *anyopaque) anyerror!void {
            const g: *Gen = @ptrCast(@alignCast(ctx));
            if (shutdown.requested() or g.sink.stop(g.sink.ctx)) {
                g.stopped = true;
                return error.ClientDisconnected;
            }
        }

        fn onToken(g: *Gen, id: u32) !void {
            g.e.session.st.chunk_hook = null; // the prefill is over
            if (g.sink.answer_now) |f| if (f(g.sink.ctx)) g.asked.store(true, .release);
            if (shutdown.requested() or g.sink.stop(g.sink.ctx)) {
                g.stopped = true;
                return error.StopSequence; // a normal end: the reply so far stays
            }
            try g.ids.append(g.e.gpa, id);
            if (g.e.tok.special_to_id.get("</think>") == id) g.thinking = false;
            g.buf.clearRetainingCapacity();
            try g.e.tok.appendDecodedTokenMarked(g.e.gpa, &g.buf, id);
            try g.dec.feed(g.buf.items, g, onEvent);
        }

        fn onEvent(g: *Gen, ev: sd.Event) !void {
            switch (ev.kind) {
                .thinking => {
                    try g.think.appendSlice(g.e.gpa, ev.data);
                    try g.sink.thinking(g.sink.ctx, ev.data);
                },
                .tool_call => { // local chat runs no tools: text as written, no ok/0ms line
                    try g.out.appendSlice(g.e.gpa, ev.data);
                    try g.sink.text(g.sink.ctx, ev.data);
                },
                .text => {
                    try g.out.appendSlice(g.e.gpa, ev.data);
                    try g.sink.text(g.sink.ctx, ev.data);
                },
                .stop => {},
            }
        }
    };

    /// Each <|image_pad|> becomes the image's patch grid; images encode once per conversation.
    pub fn expandImages(e: *Engine, arena: std.mem.Allocator, ids: *[]u32, b64s: []const []const u8) ![]Image {
        if (b64s.len == 0) return &.{};
        const v = e.vision orelse return error.NoVision;
        const pad = e.tok.special_to_id.get("<|image_pad|>") orelse return error.NoVision;
        var out: std.ArrayList(u32) = .empty;
        var imgs: std.ArrayList(Image) = .empty;
        var k: usize = 0;
        for (ids.*) |t| {
            if (t != pad or k >= b64s.len) {
                try out.append(arena, t);
                continue;
            }
            const hash = std.hash.Wyhash.hash(0x1a6e, b64s[k]);
            const enc = e.encoded.get(hash) orelse blk: {
                const o = try engine.vision_input.prepare(e.gpa, v, e.pool, &.{pad}, pad, &.{b64s[k]});
                const got: Enc = .{ .h = o.images[0].h, .w = o.images[0].w, .emb = o.store[0] };
                e.gpa.free(o.store);
                e.gpa.free(o.images);
                e.gpa.free(o.ids);
                errdefer e.gpa.free(got.emb);
                try e.encoded.put(e.gpa, hash, got);
                break :blk got;
            };
            try imgs.append(arena, .{ .start = out.items.len, .h = enc.h, .w = enc.w, .emb = enc.emb, .hash = hash });
            try out.appendNTimes(arena, pad, enc.h * enc.w);
            k += 1;
        }
        if (k != b64s.len) return error.InvalidImage;
        ids.* = out.items;
        return imgs.items;
    }

    fn extends(prefix: []const u32, prompt: []const u32) bool {
        return prefix.len > 0 and prefix.len < prompt.len and std.mem.eql(u32, prefix, prompt[0..prefix.len]);
    }

    /// Unless the session's state already leads into `ids`, put back the longest saved
    /// state that does; the session then prefills only the rest.
    pub fn rewind(e: *Engine, ids: []const u32) !void {
        const s = e.session;
        if (extends(s.history.items, ids)) return;
        var best: ?*Mark = null;
        for (e.marks.items) |*m| {
            if (extends(m.tokens, ids) and (best == null or m.tokens.len > best.?.tokens.len)) best = m;
        }
        const m = best orelse return;
        try s.history.ensureTotalCapacity(s.gpa, m.tokens.len); // reserve before the state changes
        try s.img_hashes.ensureTotalCapacity(s.gpa, m.hashes.len);
        try m.snap.restore(&s.st);
        s.history.clearRetainingCapacity();
        s.history.appendSliceAssumeCapacity(m.tokens);
        s.img_hashes.clearRetainingCapacity();
        s.img_hashes.appendSliceAssumeCapacity(m.hashes);
    }

    /// Keep the session's end-of-prompt snapshot as a mark (the session makes a new one).
    pub fn takeMark(e: *Engine) void {
        const s = e.session;
        if (e.keep == 0) return;
        const sn = s.snap orelse return;
        const tokens = e.gpa.dupe(u32, s.snap_tokens.items) catch return;
        const hashes = e.gpa.dupe(u64, s.img_hashes.items[0..@min(sn.spans_len, s.img_hashes.items.len)]) catch {
            e.gpa.free(tokens);
            return;
        };
        var m: Mark = .{ .snap = sn, .tokens = tokens, .hashes = hashes };
        s.snap = null;
        s.snap_tokens.clearRetainingCapacity();
        for (e.marks.items, 0..) |*old, i| if (std.mem.eql(u32, old.tokens, tokens)) {
            old.deinit(e.gpa);
            _ = e.marks.orderedRemove(i);
            break;
        };
        if (e.marks.items.len >= e.keep) {
            e.marks.items[0].deinit(e.gpa);
            _ = e.marks.orderedRemove(0);
        }
        e.marks.append(e.gpa, m) catch m.deinit(e.gpa);
    }
};

fn fitCapIn(max_context: usize, used: usize, cap: ?usize) ?usize {
    const c = cap orelse return null;
    return @min(c, (max_context -| used) / 2);
}

test "a thinking cap leaves room for the answer" {
    try std.testing.expectEqual(@as(?usize, null), fitCapIn(32768, 100, null));
    try std.testing.expectEqual(@as(?usize, 8192), fitCapIn(32768, 100, 8192)); // plenty of room: untouched
    try std.testing.expectEqual(@as(?usize, 16184), fitCapIn(32768, 400, 32768)); // /think xhigh on a 32K window
    try std.testing.expectEqual(@as(?usize, 100), fitCapIn(4096, 3896, 8192)); // the prompt nearly fills it
    try std.testing.expectEqual(@as(?usize, 0), fitCapIn(4096, 5000, 8192));
}

test "per-turn params: /presence kept, mode defaults do not overwrite or leak" {
    const e: sampler.SampleParams = .{ .presence_penalty = 0.25, .given = sampler.SampleParams.given_presence };
    const off = sampler.effectiveOver(e, sampler.modelDefaults(false, false));
    try std.testing.expectEqual(@as(f32, 0.25), off.presence_penalty);
    try std.testing.expectEqual(@as(f32, 0.7), off.temperature);
    try std.testing.expectEqual(@as(f32, 0.25), e.presence_penalty);
    try std.testing.expectEqual(@as(f32, 0), e.temperature);
    const on = sampler.effectiveOver(e, sampler.modelDefaults(true, false));
    try std.testing.expectEqual(@as(f32, 1.0), on.temperature);
    try std.testing.expectEqual(@as(f32, 0.25), on.presence_penalty);
}
