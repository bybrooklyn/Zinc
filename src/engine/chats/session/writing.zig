//! Writing a reply, word by word.
const debug_env = @import("debug_env");
const std = @import("std");
const model_zig = @import("../../models/qwen4/model.zig");
const spec = @import("../../speculative_decoding/spec.zig");
const sampler = @import("../../text_generation/choosing_words/sampler.zig");
pub const Snapshot = @import("../snapshot.zig").Snapshot;
const ttft = @import("../../prompt_processing/ttft.zig");
pub const prefill = @import("../../prompt_processing/prefill.zig");
const constrained = @import("../../text_generation/answer_format/constrained.zig");
const kv_room = @import("../../kv_cache/kv_room.zig");
const think_budget = @import("../../text_generation/thinking/think_budget.zig");
const verify_dev = @import("../../speculative_decoding/checking/verify_dev.zig");
const predict_trace = @import("../../experts/choosing/predict_trace.zig");
const repeat_guard = @import("../../text_generation/choosing_words/repeat_guard.zig");
const session_zig = @import("../session.zig");
const Session = session_zig.Session;
const Runner = Session.Runner;

/// Forget the images that start at or after `start` (the ones reuse() added).
pub fn dropNewImages(self: *Session, start: usize) void {
    var n: usize = 0;
    for (self.st.spans.items) |sp| n += @intFromBool(sp.start < start);
    self.st.truncateSpans(n);
    self.img_hashes.shrinkRetainingCapacity(@min(n, self.img_hashes.items.len));
}

/// Fix `prompt` (history + header): reuse it, room for it, stash its end state.
/// Returns `part` (where it parts from another conversation, for marks).
pub fn beginStream(self: *Session, prompt: []const u32) !usize {
    if (prompt.len == 0) return error.EmptyPrompt;
    if (prompt.len >= self.max_context) return error.ContextTooLong;
    if (self.stream.active) self.rollbackStream(); // a refused begin left one open unfed
    const saved_dev = self.st.dev;
    self.st.dev = null; // streamed prefill runs on the host state, as in streamPlain
    errdefer self.st.dev = saved_dev;
    const part = if (self.prefixes != null) self.near(prompt) else 0;
    const r = self.reuse(prompt) catch |e| {
        self.forget();
        return e;
    };
    // a refusal keeps the reused conversation (a shorter retry reuses it) but not the
    // image spans reuse() just added for this prompt
    errdefer self.dropNewImages(r.start);
    _ = try self.room(prompt.len, 0);
    var stash = try Snapshot.init(self.gpa, &self.st);
    errdefer stash.deinit();
    try stash.save(&self.st);
    const hashes = try self.gpa.dupe(u64, self.img_hashes.items);
    errdefer self.gpa.free(hashes);
    self.stream = .{ .active = true, .start = r.start, .part = part, .stash = stash, .img_hashes = hashes, .saved_dev = saved_dev };
    return part;
}

/// Prefill the next stable chunk (`ids` extends the prompt fed so far).
pub fn feedStream(self: *Session, ids: []const u32) !void {
    if (!self.stream.active) return error.NotStreaming;
    _ = try self.model.prefillFed(&self.st, ids, false, self.output, null);
}

/// The streamed prompt is complete: file it like a finished prefill.
pub fn endStream(self: *Session, prompt: []const u32) !void {
    if (!self.stream.active) return error.NotStreaming;
    try self.endPrompt(prompt, self.stream.start);
    self.clearStream();
}

/// Undo a stream: the state goes back to the stash, history and image hashes to
/// what beginStream found, as if nothing was fed.
pub fn rollbackStream(self: *Session) void {
    if (!self.stream.active) return;
    if (self.stream.stash) |*sn| {
        sn.restore(&self.st) catch self.forget();
    } else self.forget();
    self.history.shrinkRetainingCapacity(@min(self.stream.start, self.history.items.len));
    self.img_hashes.clearRetainingCapacity();
    self.img_hashes.appendSlice(self.gpa, self.stream.img_hashes) catch self.forget();
    self.clearStream();
}

pub fn clearStream(self: *Session) void {
    if (self.stream.stash) |*sn| sn.deinit();
    self.gpa.free(self.stream.img_hashes);
    self.st.dev = self.stream.saved_dev;
    self.stream = .{};
}

/// A Session whose generateStream runs elsewhere (engine/text_generation/many_chats/scheduler.zig): it carries a
/// request's settings and results; its state is never made (only st.chunk_hook is set).
pub fn front(gpa: std.mem.Allocator, model: *const model_zig.Model, runner: Runner, max_context: usize) Session {
    var s: Session = .{ .model = model, .st = undefined, .gpa = gpa, .runner = runner, .max_context = max_context };
    s.st.chunk_hook = null;
    return s;
}

/// Feed `prompt`, then sample up to `max_tokens`, calling `on_token` for each.
/// Stops at `stop_id` or the model's EOS; neither is reported.
pub fn generateStream(
    self: *Session,
    alloc: std.mem.Allocator,
    prompt: []const u32,
    max_tokens: usize,
    stop_id: ?u32,
    params: sampler.SampleParams,
    ctx: anytype,
    comptime on_token: fn (@TypeOf(ctx), u32) anyerror!void,
) !usize {
    self.limit.begin(); // one clock for both of think_budget's legs
    if (self.think) |b| return think_budget.run(self, b, alloc, prompt, max_tokens, stop_id, params, ctx, on_token);
    return self.streamPlain(alloc, prompt, max_tokens, stop_id, params, ctx, on_token);
}

/// generateStream without the thinking budget (what think_budget.run calls: a call back
/// into generateStream would instantiate run again with each wrapper, without end).
pub fn streamPlain(
    self: *Session,
    alloc: std.mem.Allocator,
    prompt: []const u32,
    max_tokens: usize,
    stop_id: ?u32,
    params: sampler.SampleParams,
    ctx: anytype,
    comptime on_token: fn (@TypeOf(ctx), u32) anyerror!void,
) !usize {
    self.granted = null;
    self.looping = false; // the runner sets it only on a clean end: never a stale one
    if (self.runner) |r| {
        const Erased = struct {
            fn cb(p: *anyopaque, id: u32) anyerror!void {
                return on_token(@ptrCast(@alignCast(p)), id);
            }
        };
        return r.f(r.ctx, self, alloc, prompt, max_tokens, stop_id, params, @ptrCast(@constCast(ctx)), Erased.cb);
    }
    self.last_fit = null;
    if (prompt.len == 0) return error.EmptyPrompt;
    if (prompt.len >= self.max_context) return error.ContextTooLong;
    if (self.guard_repeat and self.guard == null and self.constraint == null) {
        self.guard_owned = repeat_guard.Guard.init(self.gpa, 0) catch null;
        if (self.guard_owned) |*gg| {
            gg.skip = self.guard_skip;
            self.guard = gg;
            const n = self.streamPlain(alloc, prompt, max_tokens, stop_id, params, ctx, on_token) catch |e| {
                self.guard = null;
                gg.deinit(self.gpa);
                self.guard_owned = null;
                return e;
            };
            self.guard = null;
            gg.deinit(self.gpa);
            self.guard_owned = null;
            return n;
        }
    }
    // Outer call: counts carry across think_budget's two legs by pointer: if a
    // previous map is held (the first leg), keep using it; else install a fresh
    // one for this reply and restore the previous value (null) on the way out.
    // The guard-owned nested call re-enters with self.counts still null.
    var fresh: sampler.Counts = .{};
    const install = self.counts == null;
    if (install) self.counts = &fresh;
    defer if (install) {
        self.counts = null;
        fresh.deinit(self.gpa);
    };
    // the time caps, checked before each token (one instantiation: always wrapped)
    const W = struct {
        s: *Session,
        inner: @TypeOf(ctx),
        fn on(w: *@This(), id: u32) anyerror!void {
            if (w.s.cancel) |c| if (c.load(.acquire)) return error.RequestCancelled;
            if (w.s.limit.over()) return error.StopSequence; // a clean end, marked below
            try on_token(w.inner, id);
            w.s.limit.token();
        }
    };
    var w: W = .{ .s = self, .inner = ctx };
    const n = try self.streamGenerate(alloc, prompt, max_tokens, stop_id, params, &w, W.on);
    if (self.limit.cut != null) {
        self.truncated = true;
        self.limit.note(n);
    }
    return n;
}

pub fn streamGenerate(
    self: *Session,
    alloc: std.mem.Allocator,
    prompt: []const u32,
    max_tokens: usize,
    stop_id: ?u32,
    params: sampler.SampleParams,
    ctx: anytype,
    comptime on_token: fn (@TypeOf(ctx), u32) anyerror!void,
) !usize {
    const ptrace = predict_trace.enabled() and self.st.ptrace;
    // Function scope, NOT inside this block: a defer inside the if runs at
    // the block's end, closing the file before any decode lands in it.
    defer if (ptrace) predict_trace.endGen(self.gpa);
    if (ptrace) {
        var routers: [256]@import("../../hardware/cpu/mat.zig").Mat = undefined;
        const L = @min(self.model.layers.len, routers.len);
        for (self.model.layers[0..L], 0..) |*layer, i| routers[i] = layer.moe.router;
        const c = &self.model.cfg;
        // beginGen claims the single global sink for this thread; if
        // another generation (a second serve session) holds it, this one
        // traces nothing rather than interleaving records into its file.
        try predict_trace.beginGen(self.gpa, routers[0..L], c.top_k, c.hc_count, c.vocab_size, c.moe_inter, c.shared_inter, self.speculative != null);
    }
    const lookup_start = ttft.lookupStart();
    // prefill runs on the CPU state; the device step is for decode only (set below)
    const saved_dev = self.st.dev;
    self.st.dev = null;
    defer self.st.dev = saved_dev;
    var keep = false; // a client that left mid-prefill keeps the chunks already done
    errdefer if (!keep) self.forget();

    defer self.images = &.{};
    const part = if (self.prefixes != null) self.near(prompt) else 0;
    const r = try self.reuse(prompt);
    const start = r.start;
    const kept = r.kept;
    const granted = self.room(prompt.len, max_tokens) catch |e| {
        self.last_fit = kv_room.last_fit;
        return e;
    };

    const options = self.specOptions();
    const drafter = if (options) |o| o.drafter else null;
    // Stream-fed drafters see each finished prefill chunk.
    var sink: ?prefill.Sink = null;
    if (drafter) |d| {
        if (d.prompt) |begin| begin(d.ctx, prompt[0..start], kept);
        if (d.accept) |accept| sink = .{ .ctx = d.ctx, .f = accept, .tail = d.tail };
    }
    if (options) |o| if (o.alt) |a| if (a.prompt) |begin| begin(a.ctx, prompt[0..start], kept);
    const pos0 = self.st.pos;
    ttft.add(.lookup, lookup_start);
    ttft.note(prompt.len - start, start, 0, "");
    const prompt_start = self.usageNow();
    // exact retry: nothing to feed, the head over the restored state samples
    var logits: []const f32 = if (r.hit) self.model.headLogits(&self.st, self.output) else (self.prefillMarked(prompt, start, part, sink) catch |e| {
        if (e == error.ClientDisconnected or e == error.SocketWriteFailed or e == error.RequestCancelled) {
            // every finished chunk left a consistent state: keep it, so the client's retry
            // (agents retry long requests) resumes instead of starting over
            if (self.history.appendSlice(self.gpa, prompt[start..][0 .. self.st.pos - pos0])) {
                keep = true;
                // images not reached yet go in again with the retry
                var n: usize = 0;
                while (n < self.st.spans.items.len and self.st.spans.items[n].start < self.st.pos) n += 1;
                self.st.truncateSpans(n);
                self.img_hashes.shrinkRetainingCapacity(@min(n, self.img_hashes.items.len));
            } else |_| {}
        }
        return e;
    }).?;
    if (self.generation_usage) |usage| usage.prompt_ns = self.generationNow() - prompt_start;
    self.limit.touch(); // a long prefill is progress: the idle cap counts from its end
    if (debug_env.logitsOut()) |p| dumpLogits(p.ptr, logits);
    const snap_start = ttft.now();
    try self.endPrompt(prompt, start);
    if (drafter) |d| if (d.mark) |m| m(d.ctx);

    ttft.add(.snapshot, snap_start);
    // decode on the GPU-resident trunk: its GDN state goes over now and comes back after.
    // Speculation verifies there too (verify_dev.zig), unless traced, calibrating or
    // ZINC_HOST_VERIFY=1 (the host batch, for A/B).
    // Traced generations therefore record host (not device-trunk) routing:
    // the device step never calls the host MoE hooks the trace listens to.
    // The file's flag_host marks this; do not read a trace as device data.
    const host_verify = self.st.trace != null or self.st.calib != null or ptrace or debug_env.hostVerify();
    const dev = if (options == null or !host_verify) saved_dev else null;
    self.st.dev = dev;
    const push_start = ttft.now();
    if (dev) |d| try d.push(&self.st);
    ttft.add(.push, push_start);
    defer if (dev) |d| d.pull(&self.st) catch {};
    defer self.st.decode_profile = null;
    const budget = granted;
    if (self.constraint) |c| if (options == null or self.st.trace != null or self.st.calib != null or budget <= 1) {
        return constrained.run(self, alloc, logits, budget, stop_id, params, c, ctx, on_token);
    };
    if (options) |o| {
        if (self.st.trace == null and self.st.calib == null and budget > 1) {
            const n = try self.generateSpeculative(alloc, @constCast(logits), budget, stop_id, params, o, ctx, on_token);
            self.truncated = n >= budget and !self.looping;
            return n;
        }
    }
    var produced: usize = 0;
    self.truncated = false;
    defer self.truncated = budget != 0 and produced >= budget;
    var work_start = self.usageNow();
    // Greedy on the device trunk: each step's token arrives as an id (stepArgmax)
    // instead of a row to argmax here (greedyStep: nothing else reads the row).
    var argmax_step = dev != null and self.greedyStep(params);
    var next_id: ?u32 = null; // already chosen by the previous stepArgmax
    while (produced < budget) {
        const sample_start = self.st.decodeNow();
        const index = if (next_id) |id| id else blk: {
            // compact (restricted-output) row: penalties by token id, in place;
            // head() refills o.logits next step, so no restore (as verifyIds)
            if (self.output) |o| {
                if (self.counts) |c| sampler.applyPenaltyIds(@constCast(logits), o.ids, params, c);
                break :blk if (params.temperature <= 0) sampler.argmax(logits) else try sampler.samplePenalised(alloc, logits, params, self.prng.random());
            }
            // greedy with penalties: argmaxPenalised over the row (never the
            // raw argmax, and never a device argmax that ignores penalties)
            if (params.temperature <= 0 and params.hasPenalties()) break :blk sampler.argmaxPenalised(logits, params, self.counts);
            // save only the touched ids: no full-row copy per token
            const mut: []f32 = @constCast(logits);
            const saved = try sampler.penaliseRow(alloc, mut, params, self.counts);
            defer {
                sampler.restoreRow(mut, saved);
                if (saved.len > 0) alloc.free(saved);
            }
            break :blk try sampler.samplePenalised(alloc, logits, params, self.prng.random());
        };
        self.st.timeDecode(.sample, sample_start);
        if (self.st.decode_profile) |profile| profile.samples += 1;
        var next = if (self.output) |o| o.ids[index] else index;
        if (debug_env.topIn()) |p| next = @import("../../text_generation/choosing_words/likely.zig").next(p) orelse break;
        if (debug_env.topOut()) |p| @import("../../text_generation/choosing_words/likely.zig").note(p, logits, next);
        if (next == self.model.cfg.eos_token_id) break;
        if (stop_id) |s| {
            if (next == s) break;
        }
        if (self.counts) |c| try c.add(self.gpa, next);
        if (self.guard) |g| {
            if (try g.feed(self.gpa, next)) {
                self.looping = true;
                break; // the looping token is not handed over
            }
        }
        self.recordWork(work_start);
        ttft.report();
        on_token(ctx, next) catch |e| {
            if (e == error.StopSequence) break; // the client's stop string: a normal end
            return e;
        };
        produced += 1;
        self.tokens_generated += 1;
        if (produced == budget) break;
        work_start = self.usageNow();
        self.st.decode_profile = self.decode_profile;
        if (argmax_step) {
            if (try self.model.stepArgmax(&self.st, next)) |id| {
                next_id = id;
            } else {
                argmax_step = false; // no trunk after all: full rows from here
                next_id = null; // the fresh row decides the next token, not the stale id
                logits = (try self.model.stepWithOutput(&self.st, next, true, self.output)).?;
            }
        } else {
            logits = (try self.model.stepWithOutput(&self.st, next, true, self.output)).?;
        }
        if (ptrace and !argmax_step) predict_trace.headRows(self.gpa, self.st.streams, 1); // (an argmax step has no row)
        try self.history.append(self.gpa, next);
        if (drafter) |d| if (d.accept) |accept| accept(d.ctx, &.{next}, self.st.streams);
    }
    return produced;
}

/// ZINC_LOGITS_OUT=FILE: the logits after each prompt, raw F32 (two prefill paths' A/B).
pub fn dumpLogits(path: [*:0]const u8, lg: []const f32) void {
    const f = std.c.fopen(path, "wb") orelse return;
    defer _ = std.c.fclose(f);
    _ = std.c.fwrite(std.mem.sliceAsBytes(lg).ptr, 1, 4 * lg.len, f);
}

pub fn specOptions(self: *Session) ?spec.Options {
    if (self.speculative) |o| { // with a lookup drafter too, it is the second branch
        var x = o;
        if (x.alt == null) if (self.lookup) |*lookup| {
            x.alt = lookup.specOptions().drafter;
        };
        return x;
    }
    return if (self.lookup) |*lookup| lookup.specOptions() else null;
}

/// The drafter of long copied runs, made on use (null: switched off).
pub fn longCopy(self: *Session) ?*spec.Copy {
    if (@import("../../text_generation/many_chats/exact.zig").on()) return null; // (its length is picked by time)
    if (self.copy == null) self.copy = spec.Copy.init(self.gpa);
    const c = if (self.copy) |*x| x else return null;
    if (self.stops.tok) |t| c.tok = t; // (the request's: numbered listings need it)
    return c;
}

/// Whether copied text fills usual rounds: as asked, else where a Mac's GPU checks drafts (measured there).
pub fn copyShortOn(asked: ?bool, mac_gpu: bool) bool {
    return asked orelse mac_gpu;
}

/// Copied text as the drafts of a usual round (ZINC_COPY_SHORT): out filled, or false.
pub fn copyFill(self: *Session, history: []const u32, out: []u32) bool {
    const mac_gpu = @import("../../hardware/hal.zig").metal and verify_dev.metal_rounds;
    if (!copyShortOn(Session.copy_short_test orelse debug_env.copyShort(), mac_gpu) or out.len == 0) return false;
    const c = self.longCopy() orelse return false;
    return c.fill(history, out) catch false;
}

/// How many rows of out copyFill takes: a Mac's GPU computes no more than these at once.
pub fn fillRows(n: usize) usize {
    const drafts = @import("../../speculative_decoding/drafters/metal_drafts.zig");
    return if (@import("../../hardware/hal.zig").metal) @min(n, drafts.most) else n;
}

pub fn isStop(self: *const Session, token: u32, stop_id: ?u32) bool {
    return token == self.model.cfg.eos_token_id or token == stop_id;
}

/// The first sample after the prompt, masked by the constraint if any. Takes a
/// mutable row: penalties apply in place and are restored by sampleC; without
/// penalties nothing is written (sampleC is a pass-through).
pub fn sampleFirst(self: *Session, alloc: std.mem.Allocator, logits: []f32, params: sampler.SampleParams, stop_id: ?u32) !u32 {
    const c = self.constraint orelse {
        // compact row: penalise by id in place (head() refills it; no restore)
        const index = if (self.output) |o| blk: {
            if (self.counts) |cnt| sampler.applyPenaltyIds(logits, o.ids, params, cnt);
            break :blk if (params.temperature <= 0) sampler.argmax(logits) else try sampler.samplePenalised(alloc, logits, params, self.prng.random());
        } else try sampler.sampleC(alloc, logits, params, self.counts, self.prng.random());
        const id = if (self.output) |o| o.ids[index] else index;
        if (self.counts) |ct| try ct.add(self.gpa, id);
        if (debug_env.topOut()) |f| if (self.output == null) @import("../../text_generation/choosing_words/likely.zig").note(f, logits, id);
        return id;
    };
    const row = try alloc.dupe(f32, logits);
    defer alloc.free(row);
    const ids = if (self.output) |o| o.ids else null;
    if (c.apply(row, ids) == 0) return stop_id orelse self.model.cfg.eos_token_id;
    // compact row: penalise by id (row is a scratch copy, no restore needed)
    const index = if (ids) |l| blk: {
        if (self.counts) |cnt| sampler.applyPenaltyIds(row, l, params, cnt);
        break :blk try sampler.samplePenalised(alloc, row, params, self.prng.random());
    } else try sampler.sampleC(alloc, row, params, self.counts, self.prng.random());
    const id = if (ids) |l| l[index] else index;
    if (self.counts) |ct| try ct.add(self.gpa, id);
    c.advance(id);
    return id;
}

pub fn usageNow(self: *const Session) u64 {
    return if (self.generation_usage != null) self.generationNow() else 0;
}

pub fn recordWork(self: *Session, start: u64) void {
    if (self.generation_usage) |usage| {
        const now = self.generationNow();
        usage.work_ns += now - start;
        usage.record(now);
    }
}

pub fn decodeElapsed(self: *const Session, start: u64) u64 {
    return self.st.decodeNow() - start;
}
