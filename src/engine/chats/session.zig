//! One conversation's model state and its generation loop, speculative decoding included.
//! The second half of the file is tests and test helpers.
const debug_env = @import("debug_env");
const std = @import("std");
const model_zig = @import("../models/qwen4/model.zig");
const spec = @import("../speculative_decoding/spec.zig");
const sampler = @import("../text_generation/choosing_words/sampler.zig");
pub const Snapshot = @import("snapshot.zig").Snapshot;
pub const gdn_round = @import("../attention/linear/gdn_round.zig");
const host_keep = @import("../speculative_decoding/checking/host_keep.zig");
const ttft = @import("../prompt_processing/ttft.zig");
const disk_cache = @import("disk_cache.zig");
const disk_saver = @import("disk_saver.zig");
const prefill = @import("../prompt_processing/prefill.zig");
const verify_dev = @import("../speculative_decoding/checking/verify_dev.zig");
pub const Gpu = @import("../hardware/gpu.zig").Gpu;
const Constraint = @import("../text_generation/answer_format/grammar_constraint.zig").Constraint;
pub const Tokenizer = @import("../tokenizer/bpe.zig").Tokenizer;
const constrained = @import("../text_generation/answer_format/constrained.zig");
const prefix_cache = @import("prefix_cache.zig");
const pf_cut = @import("../prompt_processing/pf_cut.zig");
const pf_marks = @import("../prompt_processing/pf_marks.zig");
const PrefixCache = prefix_cache.Cache;
const kv_room = @import("../kv_cache/kv_room.zig");
const ConvStore = @import("conv_store.zig").Store;
pub const spec_sel = @import("../speculative_decoding/spec_sel.zig");
const round_log = @import("../speculative_decoding/checking/round_log.zig");
const think_budget = @import("../text_generation/thinking/think_budget.zig");
const predict_trace = @import("../experts/choosing/predict_trace.zig");
pub const repeat_guard = @import("../text_generation/choosing_words/repeat_guard.zig");
pub const gen_limit = @import("../text_generation/choosing_words/gen_limit.zig");
const reuse_zig = @import("session/reuse.zig");
const reading = @import("session/reading.zig");
const writing = @import("session/writing.zig");
const drafting = @import("session/drafting.zig");

/// One conversation's worth of model state, plus the generation loop.
/// An image in a prompt: its pad tokens start at `start`, h x w merged patches, the vision
/// encoder's output [h * w][hidden], a hash of the image's bytes.
pub const Image = struct { start: usize, h: usize, w: usize, emb: []const f32, hash: u64 };

pub const Session = struct {
    pub const GenerationUsage = struct {
        tokens: usize = 0,
        first_ns: u64 = 0,
        last_ns: u64 = 0,
        prompt_ns: u64 = 0,
        work_ns: u64 = 0,
        /// When the request came (the caller's clock, Session.monoNs): total time.
        begin_ns: u64 = 0,

        /// Time to the first token, or null before it (or without a begin).
        pub fn ttftNs(self: GenerationUsage) ?u64 {
            return if (self.begin_ns == 0 or self.tokens == 0) null else self.first_ns -| self.begin_ns;
        }

        pub fn record(self: *GenerationUsage, now: u64) void {
            if (self.tokens == 0) self.first_ns = now;
            self.last_ns = now;
            self.tokens += 1;
        }

        pub fn decodeNs(self: GenerationUsage) u64 {
            return self.last_ns - self.first_ns;
        }
    };

    /// Optional request-local usage. Records output IDs before text filtering and streaming.
    generation_usage: ?*GenerationUsage = null,

    model: *const model_zig.Model,
    st: model_zig.State,
    gpa: std.mem.Allocator,
    /// Every token the state has consumed, so a follow-up prompt that extends it skips them.
    history: std.ArrayList(u32) = .empty,
    /// Sampling randomness. serve reseeds it for every request (its `seed`, else fresh
    /// entropy: server/api/http.zig reseed), so one client's reply never depends on another's.
    prng: std.Random.DefaultPrng = .init(0x9042_CAFE),
    output: ?model_zig.RestrictedOutput = null,
    /// The request's grammar (JSON, schema, tool calls), set and cleared by the caller.
    constraint: ?*Constraint = null,
    /// The request's stop strings, set and cleared by the caller: the scheduler ends a
    /// stream at a match before feeding past it (on_token still cuts the text).
    stops: struct { tok: ?*const Tokenizer = null, list: []const []const u8 = &.{} } = .{},
    max_context: usize = 1 << 20,
    /// The KV codec a new conversation starts in (kv_room may switch one to NVFP4).
    kv_base: @import("../models/qwen4/state.zig").KvCodec = .bf16,
    tokens_generated: u64 = 0,
    /// Optional external cancellation flag (server request cancel-by-id).
    cancel: ?*const std.atomic.Value(bool) = null,
    /// The last reply stopped because it reached max_tokens (or the context), not on its own.
    truncated: bool = false,
    /// Optional verifier. Tracing and calibration use ordinary decoding. With a device step
    /// rounds verify on the GPU trunk (verify_dev.zig), else on the host. Sampling verifies
    /// any drafter's tokens, MTP's included, as point masses (sampler.verify); greedy output
    /// equals plain decoding.
    speculative: ?spec.Options = null,
    lookup: ?spec.Lookup = null,
    copy: ?spec.Copy = null, // long rounds over text written again (longCopy)
    spec_stats: spec.Stats = .{},
    spec_depth: spec.Depth = .{}, // the conversation's (Options.adapt)
    spec_sel: ?*spec_sel.Sel = null, // drafts chosen by expert cost (with adapt, or opt-in)
    spec_sel_tried: bool = false,
    sel_fixed: ?*spec_sel.Sel = null, // expert pricing where Depth does not govern depth
    sel_fixed_tried: bool = false,
    /// CLI-only timing, enabled after the initial sample.
    decode_profile: ?*model_zig.DecodeProfile = null,
    prefix_reuses: u64 = 0,
    reused_tokens: usize = 0,
    /// The prompt tokens that fit when the last generateStream refused for memory
    /// (kv_room.last_fit on this thread; the scheduler's lane sets it from its ticket).
    /// HTTP reads this, never the global: another thread's decide() may have reset it.
    last_fit: ?usize = null,
    /// The reply tokens the last admission granted (room: max_tokens cut to the context and
    /// to RAM), known before the first token; think_budget sizes thinking by it.
    granted: ?usize = null,
    /// The state at the end of the last prompt, and that prompt: the next request usually
    /// repeats it and adds a reply and a tool result, re-rendered a little differently.
    snap: ?Snapshot = null,
    /// Host rounds through the GDN layers (gdn_round), made on the first.
    gdn_rd: ?gdn_round.Round = null,
    /// Long prompts' end states are also kept on disk here (serve sets it), so a restart
    /// or a new agent launch with the same system prompt skips that prefill. With a saver
    /// (the scheduler's) the file is written on its thread, rate-limited; else here.
    disk: ?struct { io: std.Io, dir: []const u8, variant: u64, saver: ?*disk_saver.Saver = null } = null,
    disk_loads: u64 = 0,
    /// Saved conversations (serve and chat set it): saveConv files the end-of-prompt state,
    /// reuse restores the longest one a prompt extends when memory has less.
    conv: ?*ConvStore = null,
    conv_saved: usize = 0, // snap_tokens.len when last saved (0: not saved)
    conv_loads: u64 = 0,
    /// The last restore from `conv`: its tokens and time (0 when there was none).
    restored_tokens: usize = 0,
    restore_ns: u64 = 0,
    /// Where the last reuse came from (null: nothing reused).
    reuse_src: ?prefix_cache.Source = null,
    snap_tokens: std.ArrayList(u32) = .empty,
    /// The next prompt's images (set before generate, cleared by it): where each starts in
    /// the prompt, its merged-patch grid, its encoder output and a hash of its bytes.
    images: []const Image = &.{},
    /// Prompt tokens read so far, told by the queue (engine/text_generation/many_chats/lane.zig); 0: see `st.pos`.
    read_at: usize = 0,
    /// Prompt prefixes' states shared by every slot (engine/text_generation/many_chats/scheduler.zig).
    prefixes: ?*PrefixCache = null,
    /// <|im_start|>: chat prompts leave entries there at their system turns' ends.
    turn: ?u32 = null,
    runner: ?Runner = null,
    /// A cap on thinking tokens (think_budget.zig), set and cleared by the caller.
    think: ?*think_budget.Budget = null,
    /// The same cap on its way through the runner, which keeps it inside the reply; set by think_budget.
    cap: ?@import("../text_generation/thinking/think_cap.zig").Cap = null,
    /// Token counts of the reply being generated (sampler penalties), set by streamPlain.
    counts: ?*sampler.Counts = null,
    /// Set by the caller (zn chat, the agent loop, /v1 turns): the repeat guard ends a
    /// looping reply. Never altered: harness callers add a note, /v1 says length. A reply
    /// under `constraint` is never guarded (the grammar's output stays whole).
    guard_repeat: bool = false,
    /// With guard_repeat: the tool-call span the guard skips (repeat_guard.toolSpan); it
    /// does nothing without guard_repeat, so callers leave it set.
    guard_skip: ?repeat_guard.Skip = null,
    /// The request says that nobody goes on with its chat once it is answered ("zinc_once":
    /// a subagent, a check). The scheduler's slot sessions hold `aside` instead.
    once: bool = false,
    /// And of which chat it is (conv_store.chatKey; 0: not known). A slot has it in its State.
    chat: u32 = 0,
    /// The chat held was asked so: `going` between its tool calls, `over` once it has its
    /// answer. Then its state is in no one's way and is never filed.
    aside: enum { no, going, over } = .no,
    /// Repetition guard (engine/text_generation/choosing_words/repeat_guard.zig): a looping reply ends cleanly with
    /// `looping` set. Owned by the session while generating.
    guard: ?*repeat_guard.Guard = null,
    guard_owned: ?repeat_guard.Guard = null,
    looping: bool = false,
    /// Time caps on each generation (serve's --gen-timeout / --gen-idle), set by the caller;
    /// off by default. A cut ends the reply as at max_tokens, `limit.cut` saying why.
    limit: gen_limit.Limit = .{},
    /// The prompt continues a reply (think_budget): the end-of-prompt snapshot stays put.
    mid_reply: bool = false,
    /// Hashes of the images in the state, in order (st.spans): pad tokens are the same for
    /// every image, so reuse also needs the images to match.
    img_hashes: std.ArrayList(u64) = .empty,
    /// Streaming-prefill bookkeeping (beginStream/feedStream/endStream/rollbackStream).
    stream: StreamState = .{},

    /// A monotonic clock usable without a session (GenerationUsage.begin_ns).
    pub fn monoNs() u64 {
        return @intCast(std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).nanoseconds);
    }

    pub fn generationNow(self: *const Session) u64 {
        const io = if (self.st.pool) |pool| pool.io else std.Io.Threaded.global_single_threaded.io();
        return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    }

    pub fn init(gpa: std.mem.Allocator, model: *const model_zig.Model, pool: ?*model_zig.Pool) !Session {
        var st = try model_zig.State.init(gpa, model);
        st.pool = pool;
        st.prefetch = pool != null;
        return .{ .model = model, .st = st, .gpa = gpa, .kv_base = st.kv_codec };
    }

    pub fn deinit(self: *Session) void {
        self.unfile();
        if (self.snap) |*sn| sn.deinit();
        if (self.gdn_rd) |*r| r.deinit();
        self.snap_tokens.deinit(self.gpa);
        if (self.lookup) |*lookup| lookup.deinit();
        if (self.copy) |*c| c.deinit();
        if (self.spec_sel) |s| s.destroy();
        if (self.sel_fixed) |s| s.destroy();
        self.history.deinit(self.gpa);
        self.img_hashes.deinit(self.gpa);
        self.st.routes = null;
        self.st.deinit();
    }

    pub fn forget(self: *Session) void {
        self.st.reset(self.model);
        self.st.kv_codec = self.kv_base;
        self.history.clearRetainingCapacity();
        self.snap_tokens.clearRetainingCapacity(); // the caches it pointed into are gone
        if (self.snap) |*sn| sn.release(); // and its KV pages with them
        self.img_hashes.clearRetainingCapacity();
        self.reused_tokens = 0;
        self.unfile();
    }

    /// The cadence points of `prompt` for a prefill to save inside its chunks (pf_marks.zig).
    pub const Inside = struct {
        ss: *Session,
        prompt: []const u32,
        img: ?usize,
        fixed: [3]usize = @splat(0), // marks: those that need no cut (onTheWay) are saved here, too

        /// Null where they cannot be: the caller cuts the prompt at them (nextCut).
        pub fn want(x: *Inside) ?pf_marks.Want {
            return if (x.ss.savesInside()) .{ .ctx = x, .next = next, .put = put } else null;
        }

        fn next(p: *anyopaque, from: usize) usize {
            const x: *Inside = @ptrCast(@alignCast(p));
            var best = x.ss.prefixes.?.nextPeriodic(from, x.prompt.len, x.img);
            for (x.fixed) |m| if (m > from and onTheWay(m, x.prompt.len) and (best == 0 or m < best)) {
                best = m;
            };
            return best;
        }

        fn put(p: *anyopaque, snap: Snapshot) void {
            const x: *Inside = @ptrCast(@alignCast(p));
            const pc = x.ss.prefixes.?;
            x.ss.say(pc, x.prompt, snap.pos);
            defer pc.aside, pc.base = .{ false, false };
            pc.adopt(snap, x.prompt[0..snap.pos], if (isFixed(x.fixed, snap.pos)) .marked else .periodic) catch {};
        }
    };

    pub const long_read = 1024;

    pub const Warmed = enum { held, disk, prefilled };

    /// Streaming prefill (agent_tools/loop.zig): begin fixes `prompt`'s prefix (reuse +
    /// room, a rollback stash at the reused end, host state), feedStream prefills
    /// stable chunks of the growing prompt, endStream files the prompt as done.
    /// rollbackStream puts the state back at the stash; the next generateStream
    /// then reuses exactly what a one-shot prefill would have left.
    pub const StreamState = struct {
        active: bool = false,
        start: usize = 0, // reuse end (the stash's position)
        part: usize = 0,
        stash: ?Snapshot = null,
        img_hashes: []u64 = &.{}, // the hashes at begin (rollback restores them)
        saved_dev: @FieldType(model_zig.State, "dev") = null,
    };

    pub const Runner = struct {
        ctx: *anyopaque,
        f: *const fn (ctx: *anyopaque, s: *Session, alloc: std.mem.Allocator, prompt: []const u32, max_tokens: usize, stop_id: ?u32, params: sampler.SampleParams, cb_ctx: *anyopaque, cb: *const fn (*anyopaque, u32) anyerror!void) anyerror!usize,
    };

    pub const Round = struct { consumed: usize, accepted: usize, sample_ns: u64, verified_draft: bool, tree: bool = false, alt_won: bool = false, plain_id: ?u32 = null };

    /// A path's verification: the drafts after its root accepted while they match the
    /// samples (or up to a stop); position is the row of the next sample.
    pub const Walk = struct { position: usize, accepted: usize, next: u32, ns: u64 };

    /// Time and GPU round trips spent in the drafter (spec_stats.head_*).
    pub const HeadClock = struct {
        t: u64,
        trips: u64,
        pub fn start(self: *const Session) HeadClock {
            return .{ .t = self.st.decodeNow(), .trips = if (self.st.gpu) |g| g.trips else 0 };
        }
        pub fn stop(c: HeadClock, self: *Session) u64 {
            const ns = self.decodeElapsed(c.t);
            self.spec_stats.head_ns += ns;
            if (self.st.gpu) |g| self.spec_stats.head_trips += g.trips - c.trips;
            return ns;
        }
    };

    /// Drafting pauses while the running share of drafts accepted is under min_accept.
    pub const Gate = struct {
        rate: f32 = 1,
        paused: u32 = 0,
        pub fn score(g: *Gate, o: spec.Options, accepted: usize, proposed: usize) void {
            const r = @as(f32, @floatFromInt(accepted)) / @as(f32, @floatFromInt(proposed));
            g.rate = 0.7 * g.rate + 0.3 * r;
            if (g.rate >= o.min_accept) return;
            g.paused = o.pause;
            g.rate = o.min_accept; // a clean slate after the pause
        }
    };

    pub fn generate(self: *Session, alloc: std.mem.Allocator, prompt: []const u32, max_tokens: usize, stop_id: ?u32, params: sampler.SampleParams) ![]u32 {
        const Ctx = struct {
            alloc: std.mem.Allocator,
            list: std.ArrayList(u32) = .empty,
            fn cb(c: *@This(), id: u32) !void {
                try c.list.append(c.alloc, id);
            }
        };
        var ctx: Ctx = .{ .alloc = alloc };
        errdefer ctx.list.deinit(alloc);
        _ = try self.generateStream(alloc, prompt, max_tokens, stop_id, params, &ctx, Ctx.cb);
        return ctx.list.toOwnedSlice(alloc);
    }

    // What of a new prompt is there already: in the slot, among the saved points, on disk (session/reuse.zig)
    pub const unfile = reuse_zig.unfile;
    pub const saveConv = reuse_zig.saveConv;
    pub const convPending = reuse_zig.convPending;
    pub const convRestore = reuse_zig.convRestore;
    pub const imagesMatch = reuse_zig.imagesMatch;
    pub const lcp = reuse_zig.lcp;
    const extends = reuse_zig.extends;
    pub const reuse = reuse_zig.reuse;

    // Reading a prompt: where it is cut, where points are saved, and whether it fits (session/reading.zig)
    pub const prefillMarked = reading.prefillMarked;
    pub const savesInside = reading.savesInside;
    pub const nextCut = reading.nextCut;
    const onTheWay = reading.onTheWay;
    const isFixed = reading.isFixed;
    pub const nextMark = reading.nextMark;
    pub const near = reading.near;
    pub const marks = reading.marks;
    pub const share = reading.share;
    pub const say = reading.say;
    pub const roomForWarm = reading.roomForWarm;
    pub const warm = reading.warm;
    pub const stopped = reading.stopped;
    pub const in4 = reading.in4;
    pub const startNvfp4 = reading.startNvfp4;
    pub const room = reading.room;
    const refuseFor = reading.refuseFor;
    pub const replyCap = reading.replyCap;
    pub const toNvfp4Now = reading.toNvfp4Now;
    pub const endPrompt = reading.endPrompt;

    // Writing a reply, word by word (session/writing.zig)
    pub const dropNewImages = writing.dropNewImages;
    pub const beginStream = writing.beginStream;
    pub const feedStream = writing.feedStream;
    pub const endStream = writing.endStream;
    pub const rollbackStream = writing.rollbackStream;
    pub const clearStream = writing.clearStream;
    pub const front = writing.front;
    pub const generateStream = writing.generateStream;
    pub const streamPlain = writing.streamPlain;
    pub const streamGenerate = writing.streamGenerate;
    const dumpLogits = writing.dumpLogits;
    pub const specOptions = writing.specOptions;
    pub const longCopy = writing.longCopy;
    pub const isStop = writing.isStop;
    pub const sampleFirst = writing.sampleFirst;
    pub const usageNow = writing.usageNow;
    pub const recordWork = writing.recordWork;
    pub const decodeElapsed = writing.decodeElapsed;

    // Writing a reply with drafts that are checked several at a time (session/drafting.zig)
    pub const sampleVerified = drafting.sampleVerified;
    pub const generateSpeculative = drafting.generateSpeculative;
    pub const emitRound = drafting.emitRound;
    pub const longRound = drafting.longRound;
    pub const recycle = drafting.recycle;
    pub const specSel = drafting.specSel;
    pub const selFixed = drafting.selFixed;
    const leading = drafting.leading;
    pub const greedyRounds = drafting.greedyRounds;
    pub const greedyStep = drafting.greedyStep;
    pub const walk = drafting.walk;
    pub const walkTree = drafting.walkTree;
    pub const verifyRound = drafting.verifyRound;
    pub const verifyTree = drafting.verifyTree;
};

pub const testing = std.testing;
const testdata = @import("../../tests/testdata.zig");

fn tinySession(gpa: std.mem.Allocator, model: *const model_zig.Model) !Session {
    return Session.init(gpa, model, null);
}

test "streamed prefill matches one-shot: tokens, next logits, rollback" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var plain = try tinySession(gpa, &model);
    defer plain.deinit();
    var streamed = try tinySession(gpa, &model);
    defer streamed.deinit();

    const base = [_]u32{ 11, 22, 33, 44, 55 };
    const words = try plain.generate(gpa, &base, 8, null, .{});
    defer gpa.free(words);
    // plain's history is now base + words; give streamed the same history
    const got0 = try streamed.generate(gpa, &base, 8, null, .{});
    defer gpa.free(got0);
    try testing.expectEqualSlices(u32, words, got0);

    // stream a long extension in stable chunks, end it, and generate on
    var ext: std.ArrayList(u32) = .empty;
    defer ext.deinit(gpa);
    for (0..600) |i| try ext.append(gpa, @intCast(3 + (i * 37) % 300));
    const full = try std.mem.concat(gpa, u32, &.{ plain.history.items, ext.items });
    defer gpa.free(full);
    _ = try streamed.beginStream(full[0..plain.history.items.len]);
    var at = streamed.stream.start;
    while (at < full.len) {
        const n = @min(full.len, at + 97);
        try streamed.feedStream(full[at..n]);
        at = n;
    }
    try streamed.endStream(full);
    const a = try plain.generate(gpa, full, 12, null, .{});
    defer gpa.free(a);
    const b = try streamed.generate(gpa, full, 12, null, .{});
    defer gpa.free(b);
    try testing.expectEqualSlices(u32, a, b);
    try testing.expectEqualSlices(u32, plain.history.items, streamed.history.items);

    // next-token logits after the streamed prompt equal the one-shot ones, bit for bit
    var s1 = try tinySession(gpa, &model);
    defer s1.deinit();
    var s2 = try tinySession(gpa, &model);
    defer s2.deinit();
    _ = try s1.model.prefillFed(&s1.st, full, true, null, null);
    _ = try s2.beginStream(&.{1});
    s2.rollbackStream();
    _ = try s2.beginStream(full[0..10]);
    var j: usize = s2.stream.start;
    while (j < full.len) {
        const n = @min(full.len, j + 131);
        try s2.feedStream(full[j..n]);
        j = n;
    }
    try s2.endStream(full);
    const l1 = (try s1.model.step(&s1.st, 42, true)).?;
    const l2 = (try s2.model.step(&s2.st, 42, true)).?;
    try testing.expectEqualSlices(u32, @ptrCast(l1), @ptrCast(l2));

    // rollback mid-stream leaves the state the one-shot path left at begin
    var s3 = try tinySession(gpa, &model);
    defer s3.deinit();
    const warm3 = try s3.generate(gpa, &base, 5, null, .{});
    defer gpa.free(warm3);
    const hist = try gpa.dupe(u32, s3.history.items);
    defer gpa.free(hist);
    const grown = try std.mem.concat(gpa, u32, &.{ hist, ext.items[0..10] });
    defer gpa.free(grown);
    _ = try s3.beginStream(grown); // extends history strictly, so reuse keeps all of it
    try s3.feedStream(ext.items[0..200]);
    try testing.expect(s3.st.pos > hist.len);
    s3.rollbackStream();
    try testing.expectEqualSlices(u32, hist, s3.history.items);
    try testing.expectEqual(hist.len, s3.st.pos);
    const c = try s3.generate(gpa, hist, 6, null, .{});
    defer gpa.free(c);
    var s4 = try tinySession(gpa, &model);
    defer s4.deinit();
    const warm4 = try s4.generate(gpa, &base, 5, null, .{}); // same history as s3's hist
    defer gpa.free(warm4);
    const e = try s4.generate(gpa, hist, 6, null, .{});
    defer gpa.free(e);
    try testing.expectEqualSlices(u32, e, c);
}

test "Session: streamPlain leaves counts null and restores a previous map" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(a);
    try testing.expect(a.len > 0);
    // no dangling pointer to the freed stack local; second generation works too
    try testing.expect(s.counts == null);
    const b = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(b);
    try testing.expectEqualSlices(u32, a, b);
    try testing.expect(s.counts == null);
    // a previous counts map (think_budget's bridge) survives by pointer, untouched
    var prev: sampler.Counts = .{};
    defer prev.deinit(gpa);
    try prev.add(gpa, 7);
    s.counts = &prev;
    const c = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(c);
    try testing.expect(s.counts == &prev);
    try testing.expectEqual(@as(u32, 1), prev.map.get(7).?);
}

test "Session: a strong presence penalty changes greedy output; off matches argmax" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const off = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(off);
    var penalised = try Session.init(gpa, &model, null);
    defer penalised.deinit();
    const on = try penalised.generate(gpa, &prompt, 24, null, .{ .temperature = 0, .presence_penalty = 100 });
    defer gpa.free(on);
    try testing.expect(!std.mem.eql(u32, off, on));
    // first token identical (no counts yet); penalised tokens never repeat that one
    try testing.expectEqual(off[0], on[0]);
    try std.testing.expect(std.mem.indexOfScalar(u32, on[1..], off[0]) == null);
}

test "Session: greedy output is the argmax chain, and an extended prompt reuses state" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(a);
    try testing.expectEqual(@as(usize, 0), s.reused_tokens);

    {
        var profiled = try Session.init(gpa, &model, null);
        defer profiled.deinit();
        var profile: model_zig.DecodeProfile = .{};
        profiled.decode_profile = &profile;
        const timed = try profiled.generate(gpa, &prompt, 6, null, .{});
        defer gpa.free(timed);
        try testing.expectEqualSlices(u32, a, timed);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(s.st.logits), std.mem.sliceAsBytes(profiled.st.logits));
        try testing.expectEqual(@as(usize, 5), profile.samples);
        try testing.expect(profiled.st.decode_profile == null);
    }

    // reference: feed prompt + a[0..n] from scratch; the argmax after each must be a[n]
    var st = try model_zig.State.init(gpa, &model);
    defer st.deinit();
    var logits: []const f32 = &.{};
    for (prompt) |t| logits = (try model.step(&st, t, true)).?;
    for (a) |want| {
        try testing.expectEqual(want, sampler.argmax(logits));
        logits = (try model.step(&st, want, true)).?;
    }

    // same conversation continued: only the new tokens are fed, and the result is unchanged
    var longer: [5 + 5 + 2]u32 = undefined;
    @memcpy(longer[0..5], &prompt);
    @memcpy(longer[5..10], a[0..5]);
    longer[10] = 7;
    longer[11] = 99;
    const b = try s.generate(gpa, &longer, 4, null, .{});
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, 10), s.reused_tokens);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const c = try fresh.generate(gpa, &longer, 4, null, .{});
    defer gpa.free(c);
    try testing.expectEqualSlices(u32, c, b);

    // the next turn repeats the last prompt but renders the reply differently: the state
    // comes back from the snapshot at the end of that prompt, and the answer is unchanged
    var next: [12 + 3]u32 = undefined;
    @memcpy(next[0..12], &longer);
    next[12] = 5;
    next[13] = 6;
    next[14] = 8;
    const d = try s.generate(gpa, &next, 4, null, .{});
    defer gpa.free(d);
    try testing.expectEqual(@as(usize, 12), s.reused_tokens);
    var fresh2 = try Session.init(gpa, &model, null);
    defer fresh2.deinit();
    const e = try fresh2.generate(gpa, &next, 4, null, .{});
    defer gpa.free(e);
    try testing.expectEqualSlices(u32, e, d);

    try testing.expectError(error.ContextTooLong, blk: {
        s.max_context = 8;
        break :blk s.generate(gpa, &longer, 4, null, .{});
    });
    s.max_context = 1 << 20;
    // an exact retry of the last prompt (an agent resending after a timeout or a
    // dropped connection) reuses the snapshot whole instead of re-prefilling it;
    // the reply is the one a fresh session gives
    const r = try s.generate(gpa, &next, 4, null, .{});
    defer gpa.free(r);
    try testing.expectEqual(@as(usize, next.len), s.reused_tokens);
    try testing.expectEqualSlices(u32, e, r);
}

test "Session: an exact retry with a qch head does not apply the correction twice" {
    // headLogits applies qch in place on st.x; the snapshot saved at endPrompt holds the
    // raw x, so a retry that restores it and samples the head must give the fresh reply.
    // Without the guard the restored x is corrected again and the reply can drift.
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const r = 4;
    const ab = try gpa.alloc(f32, 2 * r * H);
    defer gpa.free(ab);
    for (ab, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i % 7)) * 0.03 - 0.09;
    model.qch = .{ .H = H, .r = r, .act = false, .a = ab[0 .. r * H], .b = ab[r * H ..] };
    defer model.qch = null;
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 7, 99, 3, 141, 59, 26, 5, 35, 89, 79, 250, 17 };
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const want = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(want);
    // exact retry: the state is restored from the snapshot (it holds the raw x)
    const got = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, prompt.len), s.reused_tokens);
    try testing.expectEqualSlices(u32, want, got);
    // and a third retry: each head call must still see the raw x
    const got2 = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got2);
    try testing.expectEqualSlices(u32, want, got2);
    // logits level: the head over the snapshot-restored x equals the fresh prefill's
    var fresh = try model_zig.State.init(gpa, &model);
    defer fresh.deinit();
    const want_logits = (try model.prefill(&fresh, &prompt, true, null)).?;
    const saved = try gpa.alloc(f32, want_logits.len);
    defer gpa.free(saved);
    @memcpy(saved, want_logits);
    var st2 = try model_zig.State.init(gpa, &model);
    defer st2.deinit();
    // as in a real turn: the head runs (correcting st.x in place), then endPrompt saves
    _ = try model.prefill(&st2, &prompt, true, null);
    var snap = try Snapshot.init(gpa, &st2);
    defer snap.deinit();
    try snap.save(&st2);
    try snap.restore(&st2);
    try testing.expectEqualSlices(f32, saved, model.headLogits(&st2, null));
    // restoring again must still give the same row (no compounding correction)
    try snap.restore(&st2);
    try testing.expectEqualSlices(f32, saved, model.headLogits(&st2, null));
}

test "Session: a released snapshot is not reused whole" {
    // toNvfp4Now/forget release the snapshot's KV pages but keep snap_tokens;
    // an exact retry must not trust that husk (its x no longer matches pos).
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 7, 99, 3 };
    const want = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(want);
    try testing.expect(s.snap != null);
    s.snap.?.release(); // as toNvfp4Now does, leaving snap_tokens behind
    const got = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
}

test "Session: forgetting a conversation frees its KV pages, the snapshot's too" {
    const gpa = testing.allocator;
    const pages = @import("../kv_cache/pages.zig");
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const base = pages.live_bytes.load(.monotonic);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(a);
    try testing.expect(pages.live_bytes.load(.monotonic) > base);
    s.forget();
    try testing.expectEqual(base, pages.live_bytes.load(.monotonic));
}

test "restricted tiny model matches full logits and masked greedy generation" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    const pool = try model_zig.Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    var session = try Session.init(gpa, &model, pool);
    defer session.deinit();
    var full = try model_zig.State.init(gpa, &model);
    defer full.deinit();

    var ids: [107]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i * 3);
    var compact: [ids.len]f32 = undefined;
    const output: model_zig.RestrictedOutput = .{ .ids = &ids, .logits = &compact };
    session.output = output;

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var logits: []const f32 = undefined;
    for (prompt) |id| {
        logits = (try model.step(&full, id, true)).?;
        _ = try model.stepWithOutput(&session.st, id, true, output);
        for (ids, compact) |row, value| {
            try testing.expectEqual(@as(u32, @bitCast(logits[row])), @as(u32, @bitCast(value)));
        }
    }

    var expected: [6]u32 = undefined;
    for (&expected) |*id| {
        var masked: [320]f32 = @splat(-std.math.inf(f32));
        for (ids) |row| masked[row] = logits[row];
        id.* = sampler.argmax(&masked);
        try testing.expect(id.* != model.cfg.eos_token_id);
        logits = (try model.step(&full, id.*, true)).?;
    }
    const generated = try session.generate(gpa, &prompt, expected.len, null, .{});
    defer gpa.free(generated);
    try testing.expectEqualSlices(u32, &expected, generated);

    const stopped = try session.generate(gpa, &prompt, expected.len, expected[0], .{});
    defer gpa.free(stopped);
    try testing.expectEqual(@as(usize, 0), stopped.len);

    const eos = [_]u32{model.cfg.eos_token_id};
    session.output = .{ .ids = &eos, .logits = compact[0..1] };
    const eos_stopped = try session.generate(gpa, &prompt, expected.len, null, .{});
    defer gpa.free(eos_stopped);
    try testing.expectEqual(@as(usize, 0), eos_stopped.len);

    // A regular step still fills the entire state.logits array.
    session.st.reset(&model);
    full.reset(&model);
    for (prompt) |id| {
        _ = try model.step(&session.st, id, true);
        _ = try model.step(&full, id, true);
    }
    try testing.expectEqualSlices(f32, full.logits, session.st.logits);
}

test "restricted output: penalties hit tokens by id (plain decode and sampleFirst)" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    // restricted to every tiny-vocab id except EOS (7), ascending
    var ids: [319]u32 = undefined;
    var n: usize = 0;
    for (0..320) |i| {
        if (i == model.cfg.eos_token_id) continue;
        ids[n] = @intCast(i);
        n += 1;
    }
    var compact: [319]f32 = undefined;
    const output: model_zig.RestrictedOutput = .{ .ids = ids[0..n], .logits = compact[0..n] };

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const gen = struct {
        fn run(g: std.mem.Allocator, m: *const model_zig.Model, out: model_zig.RestrictedOutput, params: sampler.SampleParams) ![]u32 {
            var s = try Session.init(g, m, null);
            defer s.deinit();
            s.output = out;
            return s.generate(g, &prompt, 24, null, params);
        }
    };
    const off = try gen.run(gpa, &model, output, .{ .temperature = 0 });
    defer gpa.free(off);
    try testing.expectEqual(@as(usize, 24), off.len);
    const on = try gen.run(gpa, &model, output, .{ .temperature = 0, .presence_penalty = 100 });
    defer gpa.free(on);
    try testing.expectEqual(@as(usize, 24), on.len);
    // penalties by id: the first pick is context-free, later picks never repeat a seen token
    try testing.expectEqual(off[0], on[0]);
    for (on, 0..) |tok, i| for (on[0..i]) |prev| try testing.expect(tok != prev);
    try testing.expect(!std.mem.eql(u32, off, on));

    // sampleFirst (the speculative entry) with a pre-filled counts map:
    // greedy presence 10 on {1,5,4} over ids {3,7,9} picks token 9, restored row
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    var cids = [_]u32{ 3, 7, 9 };
    var clogits = [_]f32{ 1.0, 5.0, 4.0 };
    s.output = .{ .ids = &cids, .logits = &clogits };
    var counts: sampler.Counts = .{};
    defer counts.deinit(gpa);
    try counts.add(gpa, 7);
    s.counts = &counts;
    const picked = try s.sampleFirst(gpa, &clogits, .{ .temperature = 0, .presence_penalty = 10 }, null);
    try testing.expectEqual(@as(u32, 9), picked);
    try testing.expectEqual(@as(u32, 1), counts.map.get(9).?);
    // counts now {7:1, 9:1}; presence 100 leaves only token 3 unpenalised
    var clog2 = [_]f32{ 1.0, 5.0, 4.0 };
    const picked_hot = try s.sampleFirst(gpa, &clog2, .{ .temperature = 1, .top_p = 1, .presence_penalty = 100 }, null);
    try testing.expectEqual(@as(u32, 3), picked_hot);
}

const TestDrafter = struct {
    continuation: []const u32,
    prompt: []const u32,
    vocab: u32,
    mode: enum { right, wrong, random, partial },
    rng: std.Random.DefaultPrng = .init(9431),

    pub fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *TestDrafter = @ptrCast(@alignCast(ctx));
        const offset = history.len - self.prompt.len;
        testing.expectEqualSlices(u32, self.prompt, history[0..self.prompt.len]) catch unreachable;
        testing.expectEqualSlices(u32, self.continuation[0..offset], history[self.prompt.len..]) catch unreachable;
        const n = @min(out.len, self.continuation.len - offset);
        for (out[0..n], self.continuation[offset..][0..n], 0..) |*id, want, i| {
            id.* = switch (self.mode) {
                .right => want,
                .wrong => (want + 1) % self.vocab,
                .random => self.rng.random().uintLessThan(u32, self.vocab),
                .partial => if (i < 2) want else (want + 1) % self.vocab,
            };
        }
        return n;
    }
};

test "speculative greedy matches plain output and next logits across drafter quality and stops" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const continuation = try plain.generate(gpa, &prompt, 20, null, .{});
    defer gpa.free(continuation);
    try testing.expect(continuation.len >= 9);

    defer gdn_round.snap = null;
    for ([_]bool{ false, true }) |old| for ([_]?u32{ null, continuation[3] }) |stop| {
        gdn_round.snap = old;
        const expected = try plain.generate(gpa, &prompt, 20, stop, .{});
        defer gpa.free(expected);
        try testing.expect(expected.len > 0);
        const next_input = expected[expected.len - 1];
        for ([_]@FieldType(TestDrafter, "mode"){ .right, .wrong, .random, .partial }) |mode| {
            var session = try Session.init(gpa, &model, null);
            defer session.deinit();
            session.st.prefill_chunk = 5;
            var profile: model_zig.DecodeProfile = .{};
            session.decode_profile = &profile;
            var draft: TestDrafter = .{ .continuation = continuation, .prompt = &prompt, .vocab = @intCast(model.cfg.vocab_size), .mode = mode };
            session.speculative = .{ .drafter = .{ .ctx = &draft, .propose = TestDrafter.propose } };

            var usage: Session.GenerationUsage = .{};
            session.generation_usage = &usage;
            const got = try session.generate(gpa, &prompt, 20, stop, .{});
            defer gpa.free(got);
            try testing.expectEqual(got.len, usage.tokens);
            try testing.expect(usage.decodeNs() > 0);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got));
            try testing.expectEqualSlices(u32, plain.history.items, session.history.items);
            try testing.expectEqual(plain.st.pos, session.st.pos);
            for (plain.st.layers, session.st.layers) |reference, verified| {
                if (reference.attn) |cache| {
                    const actual = verified.attn.?;
                    try testing.expectEqual(cache.k.len, actual.k.len);
                    try testing.expectEqual(cache.v.len, actual.v.len);
                    try testing.expectEqual(cache.groups.len, actual.groups.len);
                    try testing.expectEqual(cache.tail_n, actual.tail_n);
                }
            }

            const stats = session.spec_stats;
            try testing.expectEqual(expected.len - 1, stats.tokens);
            const terminal: usize = @intFromBool(stop != null);
            try testing.expectEqual(got.len - 1 + terminal, profile.samples);
            try testing.expect(stats.rounds > 0);
            try testing.expect(stats.drafted > 0);
            try testing.expectEqual(stats.rounds, stats.draft.rounds + stats.no_draft.rounds);
            try testing.expect(stats.save_bytes > 0);
            switch (mode) {
                .right => try testing.expect(stats.tokensPerRound() > 1),
                .wrong => {
                    try testing.expectEqual(@as(u64, 0), stats.accepted);
                    try testing.expect(stats.restore_bytes <= stats.save_bytes); // (host_keep; a round longer than the n-gram ring is run again)
                },
                .partial => try testing.expect(stats.accepted > 0 and stats.accepted < stats.drafted),
                .random => {},
            }

            var snapshot = try Snapshot.init(gpa, &plain.st);
            defer snapshot.deinit();
            try snapshot.save(&plain.st);
            const want = (try model.step(&plain.st, next_input, true)).?;
            const actual = (try model.step(&session.st, next_input, true)).?;
            for (want, actual) |x, y| try testing.expectApproxEqAbs(x, y, 2e-4);
            try snapshot.restore(&plain.st);
        }
    };
}

test "point-mass verification samples the filtered distribution of a tiny model step" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var session = try Session.init(gpa, &model, null);
    defer session.deinit();

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const first = sampler.argmax((try model.prefill(&session.st, &prompt, true, null)).?);
    var snap = try Snapshot.init(gpa, &session.st);
    defer snap.deinit();
    try snap.save(&session.st);
    const logits = try gpa.dupe(f32, (try model.step(&session.st, first, true)).?);
    defer gpa.free(logits);
    const best = sampler.argmax(logits);
    var second: u32 = if (best == 0) 1 else 0;
    for (logits, 0..) |value, id| {
        if (id != best and value > logits[second]) second = @intCast(id);
    }

    try snap.restore(&session.st);
    var batch_logits: [2 * 320]f32 = undefined;
    try model.decodeBatch(&session.st, &.{ first, second }, &batch_logits);

    const params: sampler.SampleParams = .{ .temperature = 1.3, .top_k = 6, .top_p = 0.85, .min_p = 0.04 };
    var baseline: [320]usize = @splat(0);
    var verified: [320]usize = @splat(0);
    const trials = 20_000;
    var rng = std.Random.DefaultPrng.init(147);
    for (0..trials) |_| {
        baseline[try sampler.sample(gpa, logits, params, rng.random())] += 1;
        verified[try session.sampleVerified(gpa, batch_logits[0..320], params, second, null)] += 1;
    }
    try testing.expect(verified[second] > trials / 20 and verified[second] < trials / 2);
    for (baseline, verified) |want, got| {
        if (want == 0) try testing.expectEqual(want, got);
        try testing.expect(@max(want, got) - @min(want, got) <= trials / 50);
    }
}

test "the prompt-lookup drafter leaves greedy output unchanged" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    // every token id once (7 is coprime with the 320-token vocabulary), so each step's
    // last token has an earlier occurrence and the drafter always proposes something
    var prompt: [320]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7) % 320);
    try testing.expectEqual(@as(usize, 320), model.cfg.vocab_size);
    const rows = prefill.Sink.rows_out;
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    plain.st.prefill_chunk = 64;
    const expected = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(expected);

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.lookup = try spec.Lookup.init(gpa, 4, .{ .min_match = 1 });
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, expected, got);
    try testing.expect(s.spec_stats.drafted > 0);
    // without an MTP drafter no prefill hands out its streams
    try testing.expectEqual(rows, prefill.Sink.rows_out);
}

test "a client stop string ends speculative generation normally, as it does plain generation" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const Stop = struct {
        seen: usize = 0,
        at: usize,
        fn on(self: *@This(), _: u32) !void {
            self.seen += 1;
            if (self.seen == self.at) return error.StopSequence;
        }
    };
    var prompt: [320]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7) % 320);
    // the 1st token goes out before any round, the 3rd from a verified round
    for ([_]usize{ 1, 3 }) |at| {
        var plain = try Session.init(gpa, &model, null);
        defer plain.deinit();
        var plain_stop: Stop = .{ .at = at };
        const want = try plain.generateStream(gpa, &prompt, 12, null, .{}, &plain_stop, Stop.on);
        try testing.expectEqual(at - 1, want);

        var s = try Session.init(gpa, &model, null);
        defer s.deinit();
        s.lookup = try spec.Lookup.init(gpa, 4, .{ .min_match = 1 });
        var stop: Stop = .{ .at = at };
        try testing.expectEqual(want, try s.generateStream(gpa, &prompt, 12, null, .{}, &stop, Stop.on));
        try testing.expectEqual(at, stop.seen);
    }
}

/// The tiny model's random MTP head; the checkpoint reads the file bytes in `arena`.
pub const TinyMtp = struct {
    arena: std.heap.ArenaAllocator,
    ckpt: model_zig.Checkpoint,
    head: model_zig.Mtp,
    drafter: spec.MtpDrafter,

    pub fn init(self: *TinyMtp, gpa: std.mem.Allocator, model: *const model_zig.Model) !void {
        self.arena = .init(gpa);
        self.ckpt = model_zig.Checkpoint.init(gpa);
        try self.ckpt.addSafetensors(try @import("../models/qwen4/mtp.zig").tinyMtpFile(self.arena.allocator(), model.cfg));
        self.head = try model_zig.Mtp.init(gpa, model, &self.ckpt);
        self.drafter = try spec.MtpDrafter.init(gpa, &self.head);
    }

    pub fn deinit(self: *TinyMtp, gpa: std.mem.Allocator) void {
        self.drafter.deinit(gpa);
        self.head.deinit();
        self.ckpt.deinit();
        self.arena.deinit();
    }
};

test "MTP sibling branch: the first draft's runner-up and its chain, once, for its history" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    gpa.free(try s.generate(gpa, &.{ 11, 22, 33, 44, 55 }, 12, null, .{}));
    const d = &mtp.drafter;
    const hist = try std.mem.concat(gpa, u32, &.{ d.seen.items, &.{7} });
    defer gpa.free(hist);
    var out: [3]u32 = undefined;
    var alt: [3]u32 = undefined;
    const main = d.drafter();
    try testing.expectEqual(@as(usize, 3), main.propose(main.ctx, hist, &out));
    const pos = mtp.head.state.pos;
    const sib = d.sibling();
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist, &alt)); // off
    d.sib_len = 3;
    try testing.expectEqual(@as(usize, 3), main.propose(main.ctx, hist, &out));
    try testing.expectEqual(pos, mtp.head.state.pos); // only the teacher-forced entry stays
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist[0 .. hist.len - 1], &alt)); // not its history
    try testing.expectEqual(@as(usize, 3), sib.propose(sib.ctx, hist, &alt));
    try testing.expect(alt[0] != out[0] and alt[0] < model.cfg.vocab_size);
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist, &alt)); // once
}

test "MTP drafts leave greedy output, stops and max_tokens unchanged at depths 1..4" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompts = [_][]const u32{ &.{ 11, 22, 33, 44, 55 }, &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, &.{200} };
    for (prompts) |prompt| {
        var plain = try Session.init(gpa, &model, null);
        defer plain.deinit();
        const free_run = try plain.generate(gpa, prompt, 20, null, .{});
        defer gpa.free(free_run);
        try testing.expect(free_run.len >= 4);
        for ([_]?u32{ null, free_run[2] }) |stop| {
            for ([_]usize{ 2, 3, 20 }) |max_tokens| {
                const expected = try plain.generate(gpa, prompt, max_tokens, stop, .{});
                defer gpa.free(expected);
                for (1..5) |depth| {
                    var s = try Session.init(gpa, &model, null);
                    defer s.deinit();
                    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = depth };
                    s.st.prefill_chunk = 5; // the 12-token prompt reaches the head in 3 chunks
                    const got = try s.generate(gpa, prompt, max_tokens, stop, .{});
                    defer gpa.free(got);
                    try testing.expectEqualSlices(u32, expected, got);
                    try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
                    try testing.expectEqual(plain.st.pos, s.st.pos);
                    try testing.expectEqual(plain.truncated, s.truncated);
                    const stats = s.spec_stats;
                    try testing.expectEqual(expected.len -| 1, stats.tokens);
                    try testing.expect(stats.accepted <= stats.drafted and stats.drafted <= stats.rounds * depth);
                    if (expected.len >= 2) try testing.expect(stats.rounds > 0);
                    // one teacher-forced MTP entry per consumed position but the last, prompt included
                    try testing.expectEqual(s.history.items.len - 1, mtp.head.state.pos);
                    if (max_tokens > 2 and expected.len > 2) try testing.expect(stats.drafted > 0);
                }
            }
        }
    }
}

test "MTP over a draft vocabulary without the likely tokens: greedy output unchanged, no draft accepted" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    const prompt = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const expected = try plain.generate(gpa, &prompt, 160, null, .{});
    defer gpa.free(expected);
    // every id but those greedy decoding emits: no draft can be accepted
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    for (0..model.cfg.vocab_size) |t| if (std.mem.indexOfScalar(u32, expected, @intCast(t)) == null) try ids.append(gpa, @intCast(t));
    try mtp.head.setVocab(ids.items);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 4, .adapt = true };
    // round times given, not measured: on a loaded machine the clock's decided how often it
    // drafted, and so whether the two bounds below held
    s.spec_depth.fixed_times = true;
    s.spec_sel_tried = true; // and no expert pricing, which drops drafts before Depth sees them
    const got = try s.generate(gpa, &prompt, 160, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, expected, got);
    try testing.expectEqual(@as(u64, 0), s.spec_stats.accepted);
    // (how often it still drafts hangs on the times of this computer: spec.zig has that with times of its own)
    try testing.expect(s.spec_stats.drafted > 0 and s.spec_depth.p[0] < 0.5);
}

/// Proposes the known greedy continuation (wrong at the end every other round) while the
/// MTP drafter runs alongside on the same hooks, so rounds accept 0..k tokens.
pub const OracleMtp = struct {
    inner: spec.Drafter,
    continuation: []const u32,
    prompt_len: usize,
    vocab: u32,
    round: usize = 0,

    pub fn drafter(self: *OracleMtp) spec.Drafter {
        return .{ .ctx = self, .propose = propose, .prompt = prompt, .accept = accept, .mark = mark };
    }
    pub fn mark(ctx: *anyopaque) void {
        const self: *OracleMtp = @ptrCast(@alignCast(ctx));
        self.inner.mark.?(self.inner.ctx);
    }
    pub fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *OracleMtp = @ptrCast(@alignCast(ctx));
        _ = self.inner.propose(self.inner.ctx, history, out);
        const offset = history.len - self.prompt_len;
        const n = @min(out.len, self.continuation.len -| offset);
        for (out[0..n], self.continuation[offset..][0..n], 0..) |*id, want, i| {
            id.* = if (self.round % 2 == 1 and i + 1 == n) (want + 1) % self.vocab else want;
        }
        self.round += 1;
        return n;
    }
    pub fn prompt(ctx: *anyopaque, prefix: []const u32, kept: bool) void {
        const self: *OracleMtp = @ptrCast(@alignCast(ctx));
        self.inner.prompt.?(self.inner.ctx, prefix, kept);
    }
    pub fn accept(ctx: *anyopaque, tokens: []const u32, streams: []const f32) void {
        const self: *OracleMtp = @ptrCast(@alignCast(ctx));
        self.inner.accept.?(self.inner.ctx, tokens, streams);
    }
};

test "after accepted and rejected rounds the MTP cache matches a fresh teacher-forced head" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const continuation = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(continuation);
    try testing.expect(continuation.len >= 12);

    var oracle: OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = continuation, .prompt_len = prompt.len, .vocab = @intCast(model.cfg.vocab_size) };
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = oracle.drafter(), .max_draft = 4 };
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, continuation, got);
    const stats = s.spec_stats;
    try testing.expect(stats.accepted > 0 and stats.accepted < stats.drafted);

    try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
}

test "the MTP head sees the prompt: its first drafts are a stepwise-fed head's" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompts = [_][]const u32{ &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, &.{ 11, 22 }, &.{200} };
    for (prompts) |prompt| {
        for ([_]usize{ 1, 3, 64 }) |chunk| {
            var s = try Session.init(gpa, &model, null);
            defer s.deinit();
            s.st.prefill_chunk = chunk;
            s.speculative = .{ .drafter = mtp.drafter.drafter() };
            const rows = prefill.Sink.rows_out;
            // one token: the reply is the first sample, nothing decoded after the prompt
            const got = try s.generate(gpa, prompt, 1, null, .{});
            defer gpa.free(got);
            try testing.expectEqual(prompt.len, prefill.Sink.rows_out - rows);
            try testing.expectEqual(@as(usize, 1), got.len);
            try expectStepwiseHead(gpa, &model, &mtp, prompt, got[0]);
        }
    }
}

test "MTP over reused prompts: the cache matches a fresh head after extends and restores" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const pool = try model_zig.Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    mtp.head.setPool(pool); // as gen and serve run it
    var s = try Session.init(gpa, &model, pool);
    defer s.deinit();
    s.st.prefill_chunk = 5; // 4 head entries a chunk: attention's batched path
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();

    var prompt: std.ArrayList(u32) = .empty;
    defer prompt.deinit(gpa);
    try prompt.appendSlice(gpa, &.{ 11, 22, 33, 44, 55, 66, 77 });
    var reuse: usize = 0;
    // 0: fresh; 1: extends the history (reply included); 2: repeats prompt 1 with another
    // rendering of the reply (snapshot restore); 3: traced, so stepped and not speculated;
    // 4: max_tokens 1; 5 extends it
    var trace: model_zig.Trace = .{};
    for (0..6) |turn| {
        const max_tokens: usize = if (turn == 4) 1 else 9;
        s.st.trace = if (turn == 3) &trace else null;
        const got = try s.generate(gpa, prompt.items, max_tokens, null, .{});
        defer gpa.free(got);
        const want = try plain.generate(gpa, prompt.items, max_tokens, null, .{});
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expect(got.len >= @min(max_tokens, 2)); // a reply consumed, so restores cut back
        try testing.expectEqual(reuse, s.reused_tokens);
        try testing.expectEqual(@as(usize, 0), mtp.drafter.base);
        try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
        if (turn == 1) {
            reuse = prompt.items.len;
            try prompt.appendSlice(gpa, &.{ 5, 6, 8 }); // not the reply: the snapshot's prefix
        } else {
            reuse = s.history.items.len;
            try prompt.resize(gpa, s.history.items.len);
            @memcpy(prompt.items, s.history.items);
            try prompt.appendSlice(gpa, &.{ got[got.len - 1], 99, 7 });
        }
    }
}

/// `mtp`'s cache and its next 4 drafts equal those of a fresh head fed `consumed` one
/// main-model step at a time; `pending` is the sample not yet consumed.
fn expectStepwiseHead(gpa: std.mem.Allocator, model: *const model_zig.Model, mtp: *TinyMtp, consumed: []const u32, pending: u32) !void {
    var fresh: TinyMtp = undefined;
    try fresh.init(gpa, model);
    defer fresh.deinit(gpa);
    var st = try model_zig.State.init(gpa, model);
    defer st.deinit();
    const ref = fresh.drafter.drafter();
    ref.prompt.?(ref.ctx, &.{}, false);
    for (consumed) |t| {
        _ = try model.step(&st, t, false);
        ref.accept.?(ref.ctx, &.{t}, st.streams);
    }
    try testing.expectEqual(consumed.len - 1, fresh.head.state.pos);
    try testing.expectEqual(fresh.head.state.pos, mtp.head.state.pos);
    var history: std.ArrayList(u32) = .empty;
    defer history.deinit(gpa);
    try history.appendSlice(gpa, consumed);
    try history.append(gpa, pending);
    var want: [4]u32 = undefined;
    var have: [4]u32 = undefined;
    const d = mtp.drafter.drafter();
    try testing.expectEqual(@as(usize, 4), ref.propose(ref.ctx, history.items, &want));
    try testing.expectEqual(@as(usize, 4), d.propose(d.ctx, history.items, &have));
    try testing.expectEqualSlices(u32, &want, &have);
    for (fresh.head.state.logits, mtp.head.state.logits) |x, y| try testing.expectApproxEqAbs(x, y, 1e-3);
}

test "a prefill cut off by a departed client resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 100 };
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 2 };
    const Gone = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.ClientDisconnected;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Gone.f };
    try testing.expectError(error.ClientDisconnected, s.generate(gpa, &prompt, 4, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len); // the first chunk stayed
    s.st.chunk_hook = null;

    const got = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
    // the head took the kept chunk before the hook failed, so the retry extended it
    try testing.expectEqual(@as(usize, 0), mtp.drafter.base);
    try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
}

test "a prefill cut off by an explicit cancel resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 100 };
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    const Cancel = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.RequestCancelled;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Cancel.f };
    try testing.expectError(error.RequestCancelled, s.generate(gpa, &prompt, 4, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len);
    s.st.chunk_hook = null;
    const got = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
}

test "a cut-off prefill with an image still ahead resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const prompt = [_]u32{ 11, 22, 33, 44, 7, 7, 55, 66 }; // the image at 4, past the first chunk
    const emb = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb);
    for (emb, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    const img = [_]Image{.{ .start = 4, .h = 1, .w = 2, .emb = emb, .hash = 1 }};

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    const Gone = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.ClientDisconnected;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Gone.f };
    s.images = &img;
    try testing.expectError(error.ClientDisconnected, s.generate(gpa, &prompt, 3, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len);
    s.st.chunk_hook = null;

    s.images = &img;
    const got = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    fresh.images = &img;
    const want = try fresh.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
}

test "a long prompt's state comes back from disk in a fresh session" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);

    var prompt: [1102]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7 + 3) % 320);
    const head = prompt[0..1100];

    var a = try Session.init(gpa, &model, null);
    defer a.deinit();
    a.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    gpa.free(try a.generate(gpa, head, 2, null, .{}));

    var b = try Session.init(gpa, &model, null);
    defer b.deinit();
    b.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    const got = try b.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(u64, 1), b.disk_loads);
    try testing.expectEqual(@as(usize, 1100), b.reused_tokens);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);

    // with MTP: the loaded prefix has no streams, so the head starts at its end
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    var m = try Session.init(gpa, &model, null);
    defer m.deinit();
    m.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    m.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    const got_mtp = try m.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got_mtp);
    try testing.expectEqualSlices(u32, want, got_mtp);
    try testing.expectEqual(@as(usize, 1100), mtp.drafter.base);
    try testing.expectEqual(m.history.items.len - 1 - 1100, mtp.head.state.pos);

    // other weights (another variant) never load it
    var c = try Session.init(gpa, &model, null);
    defer c.deinit();
    c.disk = .{ .io = testing.io, .dir = dir, .variant = 7 };
    gpa.free(try c.generate(gpa, &prompt, 1, null, .{}));
    try testing.expectEqual(@as(u64, 0), c.disk_loads);
}

test "images: the same image reuses the state, a different one with the same tokens does not" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    // a 1 x 2 image (two pad tokens at indices 2 and 3) between text tokens
    const prompt = [_]u32{ 11, 22, 7, 7, 33 };
    const emb_a = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb_a);
    const emb_b = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb_b);
    for (emb_a, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    for (emb_b, 0..) |*e, i| e.* = @cos(@as(f32, @floatFromInt(i)) * 0.91);
    const img_a = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = emb_a, .hash = 1 }};
    const img_b = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = emb_b, .hash = 2 }};

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.images = &img_a;
    const a = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(a);
    var longer: [prompt.len + 3 + 1]u32 = undefined;
    @memcpy(longer[0..prompt.len], &prompt);
    @memcpy(longer[prompt.len..][0..3], a);
    longer[longer.len - 1] = 44;
    // same image: the state carries on
    s.images = &img_a;
    const a2 = try s.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(a2);
    try testing.expect(s.reused_tokens > 0);
    // a different image with the same tokens: no reuse, and the answer of a fresh session
    s.images = &img_b;
    const b = try s.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, 0), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    fresh.images = &img_b;
    const want = try fresh.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, b);
    // and the image matters at all: without it the logits differ
    var st_img = try model_zig.State.init(gpa, &model);
    defer st_img.deinit();
    var st_txt = try model_zig.State.init(gpa, &model);
    defer st_txt.deinit();
    try st_img.addImage(2, 1, 2, emb_a);
    var la: []const f32 = &.{};
    var lt: []const f32 = &.{};
    for (prompt) |t| {
        la = (try model.step(&st_img, t, true)).?;
        lt = (try model.step(&st_txt, t, true)).?;
    }
    var differ = false;
    for (la, lt) |x, y| differ = differ or @abs(x - y) > 1e-4;
    try testing.expect(differ);
}

test "images: a prefix entry filed before the image does not lend it to the next prompt" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const emb = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb);
    for (emb, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    // mark at 4 (every 4, min_len 4); A's image at 6 sits past it
    const img = [_]Image{.{ .start = 6, .h = 1, .w = 2, .emb = emb, .hash = 1 }};
    const prompt_a = [_]u32{ 11, 22, 33, 44, 55, 66, 7, 7, 77, 88, 99 };
    // B: A's tokens up to the mark, then plain text running past the image's place
    const prompt_b = [_]u32{ 11, 22, 33, 44, 101, 102, 103, 104, 105, 106, 107 };

    var cache = PrefixCache.init(gpa, std.math.maxInt(usize));
    defer cache.deinit();
    cache.min_len = 4;
    cache.every = 4;
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.prefixes = &cache;
    s.images = &img;
    const a = try s.generate(gpa, &prompt_a, 2, null, .{});
    defer gpa.free(a);
    try testing.expect(cache.match(&prompt_b, &.{}).?.len >= 4);
    try testing.expect(cache.match(&prompt_b, &.{}).?.len < 6);

    s.images = &.{};
    const got = try s.generate(gpa, &prompt_b, 10, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 4), s.reused_tokens);
    try testing.expectEqual(@as(?prefix_cache.Source, .shared), s.reuse_src);
    const got_logits = try gpa.dupe(f32, s.st.logits);
    defer gpa.free(got_logits);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt_b, 10, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
    try testing.expectEqualSlices(f32, fresh.st.logits, got_logits);
}

test "session ngram proposals match a fresh search across history reuse and replacement" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var session = try Session.init(gpa, &model, null);
    defer session.deinit();
    session.lookup = try spec.Lookup.init(gpa, 4, .{});

    const Check = struct {
        fn proposal(ctx: *anyopaque, history: []const u32, out: []u32) usize {
            const lookup: *spec.Lookup = @ptrCast(@alignCast(ctx));
            const drafter = lookup.specOptions().drafter;
            const count = drafter.propose(drafter.ctx, history, out);
            var expected: [4]u32 = undefined;
            const limit = @min(out.len, lookup.depth.suggest());
            const expected_count = @import("../speculative_decoding/copying/spec_ngram.zig").bruteForce(history, expected[0..limit], .{});
            testing.expectEqualSlices(u32, history, lookup.index.tokens.items) catch unreachable;
            testing.expectEqualSlices(u32, expected[0..expected_count], out[0..count]) catch unreachable;
            return count;
        }

        fn run(s: *Session, prompt: []const u32, reused: usize) !void {
            const got = try s.generate(s.gpa, prompt, 12, null, .{});
            defer s.gpa.free(got);
            try testing.expectEqual(reused, s.reused_tokens);
            var out: [4]u32 = undefined;
            _ = proposal(&s.lookup.?, s.history.items, &out);
        }
    };

    var options = session.lookup.?.specOptions();
    options.drafter.propose = Check.proposal;
    session.speculative = options;

    const prompt: [60]u32 = @splat(120);
    try Check.run(&session, &prompt, 0);
    try testing.expect(session.spec_stats.drafted > session.spec_stats.accepted);
    const reused = session.history.items.len;
    const extended = try std.mem.concat(gpa, u32, &.{ session.history.items, &.{ 11, 22, 33, 11, 22 } });
    defer gpa.free(extended);
    try Check.run(&session, extended, reused);
    try testing.expect(session.history.items.len > extended.len);

    const replacement = try std.mem.concat(gpa, u32, &.{ extended, &.{ 33, 11, 22, 33, 11, 22 } });
    defer gpa.free(replacement);
    try testing.expect(!Session.extends(session.history.items, replacement));
    try Check.run(&session, replacement, extended.len);
    try Check.run(&session, &.{ 44, 55, 44, 55, 44, 55 }, 0);
}

test {
    _ = @import("../text_generation/answer_format/constrained_test.zig");
    _ = @import("../text_generation/thinking/think_budget.zig");
    _ = @import("../text_generation/thinking/think_budget_test.zig");
    _ = @import("../text_generation/thinking/think_cap.zig");
}

test "walkTree: one sample a position, from the target at temperature > 0" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const V = model.cfg.vocab_size;
    // root row: 101 and 103 likely; after either, its branch's next draft certain
    const nodes = [_]u32{ 100, 101, 102, 100, 103, 104 };
    const lg = try gpa.alloc(f32, nodes.len * V);
    defer gpa.free(lg);
    @memset(lg, 0);
    for ([_]usize{ 0, 3 }) |r| { // ~45% each: walking each branch alone gives the second ~25%
        lg[r * V + 101] = 7.3;
        lg[r * V + 103] = 7.2;
    }
    lg[1 * V + 102] = 60;
    lg[4 * V + 104] = 60;
    const p: sampler.SampleParams = .{ .temperature = 1, .top_p = 1 };
    var seen: [3]f64 = @splat(0);
    const trials = 4000;
    for (0..trials) |_| {
        const t = try s.walkTree(gpa, p, null, &nodes, 3, lg, null, null);
        const i: usize = if (t.w.accepted == 0) 2 else @intFromBool(t.b);
        if (t.w.accepted > 0) try testing.expectEqual(2, t.w.accepted); // the sure draft too
        seen[i] += 1;
    }
    const z = @exp(7.3) + @exp(7.2) + @as(f64, @floatFromInt(V - 2));
    try testing.expectApproxEqAbs(@exp(7.3) / z, seen[0] / trials, 0.03);
    try testing.expectApproxEqAbs(@exp(7.2) / z, seen[1] / trials, 0.03);
}

test "GenerationUsage: ttft null before begin/first token, decode span from record" {
    var u: Session.GenerationUsage = .{};
    try testing.expect(u.ttftNs() == null); // no begin, no tokens
    u.begin_ns = 1_000;
    try testing.expect(u.ttftNs() == null); // begun, but nothing recorded yet
    u.record(1_500);
    try testing.expectEqual(@as(?u64, 500), u.ttftNs());
    try testing.expectEqual(@as(u64, 0), u.decodeNs());
    u.record(2_500);
    try testing.expectEqual(@as(usize, 2), u.tokens);
    try testing.expectEqual(@as(u64, 1_000), u.decodeNs());
    try testing.expectEqual(@as(?u64, 500), u.ttftNs()); // first token's stamp stands
    u.begin_ns = 0;
    try testing.expect(u.ttftNs() == null);
    u.begin_ns = 9_999; // clock behind the first token: saturates, never wraps
    try testing.expectEqual(@as(?u64, 0), u.ttftNs());
}

test "Session prefix geometry: lcp, near, marks and nextMark placement" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    // lcp edges: empty, short-prefix, equal, diverged
    try testing.expectEqual(@as(usize, 0), Session.lcp(&.{}, &.{1}));
    try testing.expectEqual(@as(usize, 0), Session.lcp(&.{ 1, 2 }, &.{}));
    try testing.expectEqual(@as(usize, 2), Session.lcp(&.{ 1, 2, 3 }, &.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 3), Session.lcp(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }));
    try testing.expectEqual(@as(usize, 2), Session.lcp(&.{ 1, 2 }, &.{ 1, 2, 3 }));
    // near is the max over history and the snapshot's tokens
    try s.history.appendSlice(gpa, &.{ 1, 2, 3, 4 });
    try s.snap_tokens.appendSlice(gpa, &.{ 1, 2, 9, 9, 9 });
    try testing.expectEqual(@as(usize, 3), s.near(&.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 4), s.near(&.{ 1, 2, 3, 4, 5 }));
    try testing.expectEqual(@as(usize, 0), s.near(&.{7}));
    const prompt = [_]u32{ 9, 1, 5, 9, 1, 6, 9, 2, 7 };
    // no prefix cache: marks are all zero, nextMark is the first fixed mark past `from`
    try testing.expectEqual([3]usize{ 0, 0, 0 }, s.marks(&prompt, 0, 5));
    try testing.expectEqual(@as(usize, 5), s.nextMark(&prompt, 0, .{ 0, 5, 0 }, null));
    try testing.expectEqual(@as(usize, 3), s.nextMark(&prompt, 0, .{ 7, 3, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 5, .{ 5, 0, 0 }, null));
    // with a cache: turn marks at 3 and 6, the parting mark at 5
    var cache = PrefixCache.init(gpa, std.math.maxInt(usize));
    defer cache.deinit();
    cache.min_len = 4;
    cache.every = 4;
    s.prefixes = &cache;
    s.turn = 9;
    try testing.expectEqual([3]usize{ 0, 5, 6 }, s.marks(&prompt, 0, 5)); // 3 < min_len drops out
    try testing.expectEqual([3]usize{ 0, 0, 6 }, s.marks(&prompt, 5, 5)); // at/past `from` drops out
    try testing.expectEqual([3]usize{ 0, 0, 6 }, s.marks(&prompt, 0, 9)); // parting mark past the end drops out
    s.turn = null;
    try testing.expectEqual([3]usize{ 0, 0, 4 }, s.marks(&prompt, 0, 4));
    // a mark at or after the first image's start is not shareable
    const imgs = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = &.{}, .hash = 1 }};
    s.images = &imgs;
    try testing.expectEqual([3]usize{ 0, 0, 0 }, s.marks(&prompt, 0, 5));
    s.images = &.{};
    // a long prompt: where it parts, down to a block, and no cut for it; a turn's end is a cut still
    s.kv_base = s.st.kv_codec;
    cache.every = 1024;
    s.turn = 9;
    var long: [2273]u32 = @splat(1);
    long[0], long[70] = .{ 9, 9 };
    try testing.expectEqual([3]usize{ 70, 70, 1984 }, s.marks(&long, 0, 2000));
    try testing.expectEqual(@as(usize, 70), s.nextCut(&long, 0, s.marks(&long, 0, 2000), null));
    try testing.expectEqual(@as(usize, 0), s.nextCut(&long, 70, s.marks(&long, 0, 2000), null));
    try testing.expectEqual(@as(usize, 2240), s.marks(&long, 70, 2257)[2]);
    // fewer tokens behind it than a chunk may end in: a block before
    try testing.expectEqual(@as(usize, 2176), s.marks(long[0..2250], 70, 2245)[2]);
    // a short one is cut there, as before
    try testing.expectEqual(@as(usize, 2257), s.marks(&long, 1984, 2257)[2]);
    var in: Session.Inside = .{ .ss = &s, .prompt = &long, .img = null, .fixed = s.marks(&long, 70, 2000) };
    const w = in.want().?;
    try testing.expectEqual(@as(usize, 1024), w.next(w.ctx, 70));
    try testing.expectEqual(@as(usize, 1984), w.next(w.ctx, 1024));
    try testing.expectEqual(@as(usize, 2048), w.next(w.ctx, 1984));
    s.turn = null;
    cache.every = 4;
    // periodic marks at multiples of `every`, short of the end and the first image
    try testing.expectEqual(@as(usize, 4), s.nextMark(&prompt, 0, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 8), s.nextMark(&prompt, 4, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 8, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 0, .{ 0, 0, 0 }, 3));
    try testing.expectEqual(@as(usize, 4), s.nextMark(&prompt, 0, .{ 6, 0, 0 }, null));
}

test "Session spec scoring helpers: leading accepted prefix and the pause gate" {
    try testing.expectEqual(@as(usize, 0), Session.leading(&.{}, &.{1}));
    try testing.expectEqual(@as(usize, 0), Session.leading(&.{1}, &.{}));
    try testing.expectEqual(@as(usize, 2), Session.leading(&.{ 1, 2, 3 }, &.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 3), Session.leading(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }));
    try testing.expectEqual(@as(usize, 2), Session.leading(&.{ 1, 2 }, &.{ 1, 2, 3 }));
    const Noop = struct {
        fn propose(_: *anyopaque, _: []const u32, _: []u32) usize {
            return 0;
        }
    };
    var dummy: u32 = 0;
    const opts: spec.Options = .{ .drafter = .{ .ctx = &dummy, .propose = Noop.propose }, .min_accept = 0.5, .pause = 3 };
    var gate: Session.Gate = .{};
    try testing.expectEqual(@as(f32, 1), gate.rate);
    gate.score(opts, 0, 4); // rate 0.7: above the floor, no pause
    try testing.expectApproxEqAbs(@as(f32, 0.7), gate.rate, 1e-6);
    try testing.expectEqual(@as(u32, 0), gate.paused);
    gate.score(opts, 0, 4); // rate 0.49 < 0.5: pause, and the rate resets to the floor
    try testing.expectEqual(@as(u32, 3), gate.paused);
    try testing.expectApproxEqAbs(@as(f32, 0.5), gate.rate, 1e-6);
    gate.score(opts, 4, 4); // a full round lifts the rate again; the pause count is the caller's to drain
    try testing.expectApproxEqAbs(@as(f32, 0.65), gate.rate, 1e-6);
    try testing.expectEqual(@as(u32, 3), gate.paused);
}

test "Session.specOptions: lookup drafts become alt only when no alt is set" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expect(s.specOptions() == null);
    const Noop = struct {
        fn propose(_: *anyopaque, _: []const u32, _: []u32) usize {
            return 0;
        }
    };
    var dummy: u32 = 0;
    var dummy2: u32 = 0;
    const main: spec.Drafter = .{ .ctx = &dummy, .propose = Noop.propose };
    const alt: spec.Drafter = .{ .ctx = &dummy2, .propose = Noop.propose };
    s.speculative = .{ .drafter = main };
    try testing.expect(s.specOptions().?.alt == null);
    s.lookup = try spec.Lookup.init(gpa, 4, .{});
    // with no alt of its own, the lookup drafter is the second branch
    var got = s.specOptions().?;
    try testing.expect(got.alt != null);
    try testing.expect(got.alt.?.ctx == @as(*anyopaque, &s.lookup.?));
    // an explicit alt stands (the lookup does not replace it)
    s.speculative = .{ .drafter = main, .alt = alt };
    got = s.specOptions().?;
    try testing.expect(got.alt.?.ctx == @as(*anyopaque, &dummy2));
    // lookup alone: its options, with no alt inside them
    s.speculative = null;
    got = s.specOptions().?;
    try testing.expect(got.alt == null);
    try testing.expectEqual(@as(usize, 4), got.max_draft);
}

var room_fake: ?u64 = null;
fn roomFakeAvail() ?u64 {
    return room_fake;
}

test "Session.room: fits, context cut, saturating arithmetic, refusal below the reply floor" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const saved = .{ .avail = kv_room.avail, .margin = kv_room.margin, .after = kv_room.nvfp4_after, .horizon = kv_room.reply_horizon };
    defer {
        kv_room.avail = saved.avail;
        kv_room.margin = saved.margin;
        kv_room.nvfp4_after = saved.after;
        kv_room.reply_horizon = saved.horizon;
    }
    kv_room.avail = roomFakeAvail;
    kv_room.margin = 0;
    kv_room.nvfp4_after = std.math.maxInt(usize); // never switch: BF16 or refuse
    kv_room.reply_horizon = 32768;
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const per: u64 = kv_room.tokenBytes(&model, .bf16) + kv_room.groupBytes(&model) / model.cfg.idx_group;
    s.max_context = 60;
    room_fake = std.math.maxInt(u64) - 1;
    // ample RAM: the reply is cut to the context (60 - 50), no more
    try testing.expectEqual(@as(usize, 10), try s.room(50, 100));
    try testing.expectEqual(@as(usize, 10), s.replyCap(100));
    try testing.expectEqual(@as(usize, 3), s.replyCap(3));
    // max_tokens at the ceiling: the horizon addition saturates instead of wrapping
    try testing.expectEqual(@as(usize, 10), try s.room(50, std.math.maxInt(usize)));
    // a prompt past the context grants a zero reply (callers refuse it earlier)
    try testing.expectEqual(@as(usize, 0), try s.room(70, 100));
    // RAM for 50 tokens but a 100-token reply floor: refused, and last_fit saturates to 0
    kv_room.last_fit = null;
    room_fake = 50 * per;
    try testing.expectError(error.ContextTooLargeForMemory, s.room(10, 100));
    try testing.expectEqual(@as(?usize, 0), kv_room.last_fit);
    // RAM for 5010 tokens with a huge reply asked: admitted past the 4096 floor, cut to reach
    s.max_context = 1 << 20;
    room_fake = 5010 * per;
    try testing.expectEqual(@as(usize, 5000), try s.room(10, 100_000));
    try testing.expectEqual(@as(usize, 5000), s.replyCap(100_000));
    try testing.expectEqual(@as(?usize, 5000), s.granted);
}

test "Session.convPending/saveConv: pending until filed, gated by length and snapshot shape" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
    store.min_tokens = 8;
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expect(!s.convPending()); // no store, no snapshot
    s.conv = &store;
    try testing.expect(!s.convPending()); // no snapshot yet
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 122, 133 };
    gpa.free(try s.generate(gpa, &prompt, 1, null, .{}));
    try testing.expect(s.convPending());
    // a snapshot holding images, or f32 KV, is not filed (conv_store lengths differ)
    s.snap.?.spans_len = 1;
    try testing.expect(!s.convPending());
    s.snap.?.spans_len = 0;
    s.snap.?.kv_f32 = true;
    try testing.expect(!s.convPending());
    s.snap.?.kv_f32 = false;
    try testing.expect(s.convPending());
    store.min_tokens = 4096;
    try testing.expect(!s.convPending());
    store.min_tokens = 8;
    s.saveConv();
    try testing.expectEqual(@as(u64, 1), store.saves.load(.monotonic));
    try testing.expect(!s.convPending());
    // a longer prompt's new end-of-prompt snapshot is pending again
    var longer: [13]u32 = undefined;
    @memcpy(longer[0..prompt.len], &prompt);
    longer[prompt.len] = 44;
    gpa.free(try s.generate(gpa, &longer, 1, null, .{}));
    try testing.expect(s.convPending());
    s.saveConv();
    try testing.expectEqual(@as(u64, 2), store.saves.load(.monotonic));
    try testing.expect(!s.convPending());
}

test "Session.imagesMatch: hashes and span starts must line up before the reuse point" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const imgs = [_]Image{
        .{ .start = 2, .h = 1, .w = 2, .emb = &.{}, .hash = 1 },
        .{ .start = 10, .h = 1, .w = 1, .emb = &.{}, .hash = 3 },
    };
    s.images = &imgs;
    try testing.expect(!s.imagesMatch(5)); // the state holds no image yet
    try s.img_hashes.append(gpa, 1);
    try s.st.spans.append(gpa, .{ .start = 2, .h = 1, .w = 2 });
    try testing.expect(s.imagesMatch(5)); // the second image starts past the reuse point
    try testing.expect(s.imagesMatch(2)); // at its start: not required to match yet
    try testing.expect(!s.imagesMatch(11)); // past the second image: the state lacks it
    s.img_hashes.items[0] = 9;
    try testing.expect(!s.imagesMatch(5)); // a different image at the same tokens
    s.img_hashes.items[0] = 1;
    s.st.spans.items[0].start = 3;
    try testing.expect(!s.imagesMatch(5)); // the same image at the wrong place
    s.st.spans.items[0].start = 2;
    try testing.expect(s.imagesMatch(5));
    // a text-only prompt does not match a state that already fed an image before the point
    s.images = &.{};
    try testing.expect(!s.imagesMatch(5));
    try testing.expect(s.imagesMatch(2));
}

test "Session stream guards: empty/too-long prompts, feed/end without begin, double begin rolls back" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expectError(error.EmptyPrompt, s.beginStream(&.{}));
    try testing.expectError(error.EmptyPrompt, s.generate(gpa, &.{}, 1, null, .{}));
    s.max_context = 4;
    try testing.expectError(error.ContextTooLong, s.beginStream(&.{ 1, 2, 3, 4 }));
    s.max_context = 1 << 20;
    try testing.expectError(error.NotStreaming, s.feedStream(&.{1}));
    try testing.expectError(error.NotStreaming, s.endStream(&.{1}));
    s.rollbackStream(); // not streaming: a no-op, not a crash
    try testing.expect(!s.stream.active);
    _ = try s.beginStream(&.{ 1, 2, 3 });
    try testing.expect(s.stream.active);
    try s.feedStream(&.{ 4, 5, 6 });
    _ = try s.beginStream(&.{ 1, 2, 3 }); // an abandoned stream is rolled back, not stacked
    try testing.expect(s.stream.active);
    s.rollbackStream();
    try testing.expect(!s.stream.active);
    try testing.expectError(error.NotStreaming, s.feedStream(&.{1}));
}

test "Session.front: generateStream delegates to the runner, empty prompt included" {
    const gpa = testing.allocator;
    const Run = struct {
        calls: usize = 0,
        prompt_len: usize = 0,
        max_tokens: usize = 0,
        stop: ?u32 = null,
        hook_null: bool = false,
        fn f(ctx: *anyopaque, s: *Session, _: std.mem.Allocator, prompt: []const u32, max_tokens: usize, stop_id: ?u32, _: sampler.SampleParams, cb_ctx: *anyopaque, cb: *const fn (*anyopaque, u32) anyerror!void) anyerror!usize {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.calls += 1;
            r.prompt_len = prompt.len;
            r.max_tokens = max_tokens;
            r.stop = stop_id;
            r.hook_null = s.st.chunk_hook == null;
            for ([_]u32{ 11, 22, 33 }) |id| try cb(cb_ctx, id);
            return 3;
        }
    };
    var rec: Run = .{};
    var f = Session.front(gpa, undefined, .{ .ctx = &rec, .f = Run.f }, 4096);
    try testing.expectEqual(@as(usize, 4096), f.max_context);
    try testing.expect(f.st.chunk_hook == null);
    const got = try f.generate(gpa, &.{ 5, 6 }, 9, 77, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, &.{ 11, 22, 33 }, got);
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqual(@as(usize, 2), rec.prompt_len);
    try testing.expectEqual(@as(usize, 9), rec.max_tokens);
    try testing.expectEqual(@as(?u32, 77), rec.stop);
    try testing.expect(rec.hook_null);
    // the runner branch runs before the empty-prompt refusal: a front session delegates anyway
    const empty = try f.generate(gpa, &.{}, 9, null, .{});
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 2), rec.calls);
    try testing.expectEqual(@as(usize, 0), rec.prompt_len);
}

test "Session verifyRound (host, greedy): accepts the matching draft, cuts back at the mismatch" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const V = model.cfg.vocab_size;
    const k = 2;
    var tokens = try gpa.alloc(u32, k + 2);
    defer gpa.free(tokens);
    // the drafts are the reference session's own argmax chain, with the last one wrong:
    // row 0's argmax accepts it, row 1's argmax rejects the bogus draft
    var ref = try model_zig.State.init(gpa, &model);
    defer ref.deinit();
    _ = try model.step(&ref, 9, true);
    const first = sampler.argmax(ref.logits);
    _ = try model.step(&ref, first, true);
    const second = sampler.argmax(ref.logits);
    tokens[0] = 9;
    tokens[1] = first;
    tokens[2] = if (second == 7) 8 else 7; // a wrong draft (7 is eos, never the argmax here)
    const lg = try gpa.alloc(f32, (k + 1) * V);
    defer gpa.free(lg);
    @memset(lg, 0); // verifyRound fills the rows itself (decodeBatchStreams)
    var snapshot: ?Snapshot = null;
    defer if (snapshot) |*sn| sn.deinit();
    const pos0 = s.st.pos;
    const round = try s.verifyRound(gpa, .{ .temperature = 0 }, null, tokens, k, lg, &.{}, &snapshot, &.{}, &.{}, null);
    try testing.expectEqual(@as(usize, 2), round.consumed); // pending + accepted draft
    try testing.expectEqual(@as(usize, 1), round.accepted);
    try testing.expect(round.verified_draft);
    try testing.expectEqual(first, tokens[1]);
    try testing.expectEqual(second, tokens[2]); // the replacement sample
    try testing.expectEqual(pos0 + 2, s.st.pos); // cut back, then replayed only what was kept
}
