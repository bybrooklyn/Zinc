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
pub const PrefixCache = prefix_cache.Cache;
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
    /// Tokens of thinking still to come before the cap: no round feeds more (think_budget).
    think_room: usize = std.math.maxInt(usize),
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
    background: bool = false, // "zinc_background": lane.Ticket.background
    /// And of which chat it is (conv_store.chatKey; 0: not known). A slot has it in its State.
    chat: u32 = 0,
    /// Whose tokens this state holds (tenant.zig), since its last reuse.
    tenant: u64 = 0,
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
            defer pc.aside, pc.base, pc.tenant = .{ false, false, 0 };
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
    pub const extends = reuse_zig.extends;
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
    /// Tests: ZINC_COPY_SHORT, whatever the environment says.
    pub var copy_short_test: ?bool = null;
    pub const copyShortOn = writing.copyShortOn;
    pub const copyFill = writing.copyFill;
    pub const fillRows = writing.fillRows;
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
    pub const leading = drafting.leading;
    pub const greedyRounds = drafting.greedyRounds;
    pub const greedyStep = drafting.greedyStep;
    pub const walk = drafting.walk;
    pub const walkTree = drafting.walkTree;
    pub const verifyRound = drafting.verifyRound;
    pub const verifyTree = drafting.verifyTree;
};

pub const testing = std.testing;
const testdata = @import("../../tests/testdata.zig");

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

test {
    _ = @import("session_test.zig");
}
