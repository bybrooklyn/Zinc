//! Writing a reply with drafts that are checked several at a time.
const debug_env = @import("debug_env");
const std = @import("std");
const spec = @import("../../speculative_decoding/spec.zig");
const sampler = @import("../../text_generation/choosing_words/sampler.zig");
pub const Snapshot = @import("../snapshot.zig").Snapshot;
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const host_keep = @import("../../speculative_decoding/checking/host_keep.zig");
const ttft = @import("../../prompt_processing/ttft.zig");
const verify_dev = @import("../../speculative_decoding/checking/verify_dev.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const constrained = @import("../../text_generation/answer_format/constrained.zig");
pub const spec_sel = @import("../../speculative_decoding/spec_sel.zig");
const round_log = @import("../../speculative_decoding/checking/round_log.zig");
const predict_trace = @import("../../experts/choosing/predict_trace.zig");
const session_zig = @import("../session.zig");
const Session = session_zig.Session;
pub const Round = Session.Round;
const Walk = Session.Walk;
const HeadClock = Session.HeadClock;
pub const Gate = Session.Gate;

/// drawn: the drafter's own guess for this position and its q (spec.Dice), checked in
/// place of draft.
pub fn sampleVerified(self: *Session, alloc: std.mem.Allocator, full: []f32, params: sampler.SampleParams, draft: ?u32, drawn: ?sampler.Drawn) !u32 {
    if (self.output) |o| {
        for (o.ids, o.logits) |id, *logit| logit.* = full[id];
        const index = if (draft) |id| std.sort.binarySearch(u32, o.ids, id, struct {
            fn order(key: u32, value: u32) std.math.Order {
                return std.math.order(key, value);
            }
        }.order) else null;
        const compact_draft: ?u32 = if (index) |j| @intCast(j) else null;
        return o.ids[try sampler.verifyIds(alloc, o.logits, o.ids, params, self.counts, compact_draft, self.prng.random())];
    }
    // speculative rows live in a scratch buffer the caller owns: penalise in place
    if (drawn) |q| {
        const saved = try sampler.penaliseRow(alloc, full, params, self.counts);
        defer {
            sampler.restoreRow(full, saved);
            if (saved.len > 0) alloc.free(saved);
        }
        return sampler.verifySampled(alloc, full, params, q.x, q.ids, q.w, self.prng.random());
    }
    return sampler.verifyC(alloc, full, params, self.counts, draft, self.prng.random());
}

pub fn generateSpeculative(
    self: *Session,
    alloc: std.mem.Allocator,
    first_logits: []f32,
    budget: usize,
    stop_id: ?u32,
    params: sampler.SampleParams,
    options: spec.Options,
    ctx: anytype,
    comptime on_token: fn (@TypeOf(ctx), u32) anyerror!void,
) !usize {
    const first_start = self.usageNow();
    var last = try self.sampleFirst(alloc, first_logits, params, stop_id);
    if (self.isStop(last, stop_id)) return 0;
    self.recordWork(first_start);
    // forced runs may go deeper than the drafter's own depth
    const depth = if (self.constraint != null) @max(options.max_draft, constrained.max_run / 2) else options.max_draft;
    var cap = @min(depth, budget - 2);
    if (self.st.dev != null) cap = @min(cap, verify_dev.Verify.maxTokens(&self.st) - 1);
    const V = self.model.cfg.vocab_size;
    // a second drafter's branch (on the device trunk): room for two paths
    // a grammar constraint advances while walking, so one path only
    // (a block drafter's taps: the kept branch's rows move first, verifyTree)
    const tree = options.alt != null and self.st.dev != null and self.constraint == null;
    self.spec_depth.fixed_draft = options.drafter.taps;
    @import("../../speculative_decoding/drafters/metal_drafts.zig").price(&self.st, &self.spec_depth);
    const paths: usize = if (tree) 2 else 1;
    const tokens = try alloc.alloc(u32, cap + 2);
    defer alloc.free(tokens);
    const alt_out = try alloc.alloc(u32, if (tree) cap else 0);
    defer alloc.free(alt_out);
    const own_buf = try alloc.alloc(u32, cap);
    defer alloc.free(own_buf);
    const nodes = try alloc.alloc(u32, if (tree) 2 * (cap + 1) else 0);
    defer alloc.free(nodes);
    const chain = try alloc.alloc(u32, cap + 1); // a chain round's nodes, for recycling
    defer alloc.free(chain);
    const logits = try alloc.alloc(f32, try std.math.mul(usize, paths * (cap + 1), V));
    defer alloc.free(logits);
    // the main model's final streams of each verified position, for an MTP drafter
    const d = options.drafter;
    const rows = try alloc.alloc(f32, if (d.accept != null and !d.taps) paths * (cap + 1) * self.st.streams.len else 0);
    defer alloc.free(rows);
    var snapshot: ?Snapshot = null;
    defer if (snapshot) |*snap| snap.deinit();

    ttft.report();
    on_token(ctx, last) catch |e| {
        if (e == error.StopSequence) return 0; // the caller's stop: a normal end
        return e;
    };
    self.tokens_generated += 1;
    var produced: usize = 1;
    self.st.decode_profile = self.decode_profile;
    var gate: Gate = .{};
    const copy = if (d.long and self.st.dev != null) self.longCopy() else null;
    var run: std.ArrayList(u32) = .empty; // a long round's [pending | drafts], room for the next sample
    defer run.deinit(alloc);
    var run_rows: std.ArrayList(f32) = .empty; // its final streams, for an MTP drafter
    defer run_rows.deinit(alloc);
    while (produced < budget) {
        const work_start = self.usageNow();
        const round_start = self.st.decodeNow();
        const start_ns = Gpu.now();
        if (copy) |c| if (self.constraint == null or self.constraint.?.forced().len == 0) {
            if (try self.longRound(alloc, params, stop_id, last, @min(budget - produced - 1, self.think_room), c, &run, logits, if (rows.len > 0) &run_rows else null)) |consumed| {
                if (d.accept) |accept| accept(d.ctx, run.items[0..consumed], run_rows.items);
                if (self.st.decode_profile) |profile| {
                    profile.device_calls += 1;
                    self.spec_stats.draft.rounds += 1;
                    self.spec_stats.draft.total_ns += self.decodeElapsed(round_start);
                }
                self.spec_stats.rounds += 1;
                if (self.generation_usage) |usage| usage.work_ns += self.generationNow() - work_start;
                if (try self.emitRound(run.items[1 .. consumed + 1], stop_id, &produced, &last, ctx, on_token)) return produced;
                continue;
            }
        };
        const out = tokens[1..][0..@min(cap, budget - produced - 1, self.think_room)];
        const history_len = self.history.items.len;
        try self.history.ensureUnusedCapacity(self.gpa, out.len + 1);
        self.history.appendAssumeCapacity(last);
        var dice: ?*const spec.Dice = null; // the drafter drew this round's guesses here
        var propose_ns: u64 = 0;
        var draft_ns: u64 = 0; // (always timed: Depth reads it)
        if (options.mix) |mx| mx.skip(); // (plan sets it when the mix drafts)
        const forced = if (self.constraint) |c| c.forced() else &.{};
        // where no long round runs, copied text fills this one: not the drafter's to price or score
        const copied = d.long and (self.st.dev == null or @import("../../hardware/hal.zig").metal) and self.constraint == null and gate.paused == 0 and self.copyFill(self.history.items, out[0..Session.fillRows(@min(out.len, options.max_draft))]);
        const proposed = if (copied) Session.fillRows(@min(out.len, options.max_draft)) else if (forced.len > 0 and out.len > 0) blk: {
            const n = @min(forced.len, out.len); // the grammar's forced run: drafts that hold
            @memcpy(out[0..n], forced[0..n]);
            break :blk n;
        } else if (out.len > 0 and gate.paused == 0) blk: {
            const most = @min(out.len, options.max_draft);
            if (options.adapt) self.spec_depth.atContext(self.st.pos);
            if (options.prior) |pr| self.spec_depth.seed(pr);
            const want = if (options.mix) |mx| (if (mx.plan(&self.spec_depth, most, tree, self.history.items).a) |a| a.k else 0) else if (options.adapt) self.spec_depth.pick(most) else most;
            if (want == 0) break :blk 0;
            const clock = HeadClock.start(self);
            const t0 = Gpu.now();
            if (d.dice) |dc| { // (not under a grammar or an output set: their rows are not p)
                dc.ask = if (params.temperature > 0 and self.constraint == null and self.output == null) .{ .params = params, .rnd = self.prng.random() } else null;
                dc.made = 0;
                dice = dc;
            }
            defer if (d.dice) |dc| {
                dc.ask = null;
            };
            const count = options.drafter.propose(options.drafter.ctx, self.history.items, out[0..want]);
            draft_ns = Gpu.now() - t0;
            propose_ns = clock.stop(self);
            break :blk count;
        } else 0;
        var conf_buf: [32]f32 = undefined; // the drafts' confidences, if the drafter has them
        const conf: []const f32 = if (proposed > 0 and forced.len == 0 and !copied and d.confidence != null) conf_buf[0..d.confidence.?(d.ctx, conf_buf[0..@min(conf_buf.len, proposed)])] else &.{};
        gate.paused -|= 1;
        var alt_n: usize = 0;
        if (tree and out.len > 0 and !copied) {
            const a = options.alt.?;
            const got = @min(a.propose(a.ctx, self.history.items, alt_out[0..out.len]), out.len);
            while (alt_n < got and alt_out[alt_n] < V) alt_n += 1; // up to an invalid ID
        }
        self.history.shrinkRetainingCapacity(history_len);
        if (proposed > out.len) return error.InvalidDraftCount;

        // An invalid ID cannot go through the embedding. Verify its valid
        // prefix and sample the next token from the corresponding row.
        var k: usize = 0;
        while (k < proposed and out[k] < V) : (k += 1) {}
        var own = own_buf[0..k]; // the first drafter's drafts, for its own score
        @memcpy(own, out[0..k]);
        // a branch that is a prefix of the other adds nothing; one alone is a chain
        var alt: []const u32 = alt_out[0..alt_n];
        if (alt.len <= k and std.mem.eql(u32, alt, out[0..alt.len])) alt = &.{};
        if (alt.len > k and std.mem.eql(u32, alt[0..k], out[0..k])) {
            @memcpy(out[0..alt.len], alt);
            k = alt.len;
            alt = &.{};
        }
        // drafts priced by the experts they add (spec_pick): fewer, or the second alone.
        // Adaptive rounds already ran it; fixed-depth and mix rounds opt in through
        // ZINC_SPEC_EVICT (on by default, =0 off) on a second Sel that also learns
        // routing for Depth's calibration (its rows end below).
        var drafted = if (copied) 0 else proposed; // the first drafter's drafts verified (its score's count)
        const sel = if (forced.len == 0 and !copied and self.constraint == null) blk: {
            if (options.adapt and options.mix == null) break :blk self.specSel();
            if (spec_sel.Sel.onSetup()) break :blk self.selFixed(); // fixed-depth and mix rounds
            break :blk null;
        } else null;
        const prev = if (history_len > 0) self.history.items[history_len - 1] else last;
        if (sel) |s| {
            const was_k = k;
            const was_kb = alt.len;
            const a = s.apply(&self.spec_depth, &self.st, prev, last, out, k, alt, own, conf, if (dice) |x| x.made > 0 else false);
            const cut = a.k < was_k or a.kb < was_kb;
            if (cut) self.spec_stats.sel_trimmed += 1;
            k = a.k;
            alt = alt[0..a.kb];
            if (a.own < own.len) {
                own = own[0..a.own];
                drafted = a.own;
            }
            if (options.mix) |mx| {
                if (cut) mx.trimmed += 1;
                mx.syncPlan(a.k, a.kb, a.swapped);
            }
            s.begin(&self.st, prev, last, out[0..k], alt, a.guess);
        }
        const alt_v = spec_sel.altVerified(alt_out[0..alt_n], alt.len, out[0..k]);
        tokens[0] = last;
        @memcpy(chain[0 .. k + 1], tokens[0 .. k + 1]);
        const verify_start = Gpu.now();
        const round = self.verifyRound(alloc, params, stop_id, tokens, k, logits, rows, &snapshot, alt, nodes, dice) catch |e| {
            if (sel) |s| s.abort(&self.st);
            return e;
        };
        const verify_ns = Gpu.now() - verify_start;
        // two branches that went as one (no mirror, no room): the mix stops planning trees
        if (options.mix) |mx| if (k > 0 and alt.len > 0 and !round.tree) mx.treeFailed();
        const distinct = if (sel) |s| s.end(&self.spec_depth, &self.st) else null;
        // a round's rows as verified (drafts dropped for want of room: a plain step)
        const rows_n = if (!round.verified_draft) 1 else if (round.tree) k + alt.len + 2 else k + 1;
        self.recycle(options, params, round, if (round.tree) nodes[0..rows_n] else chain[0..rows_n], logits);
        // each drafter scored by how many of its own drafts lead what came out
        const emitted = tokens[1 .. round.consumed + 1];
        const own_accepted = leading(own, emitted);
        // a plain argmax round's streams go to the drafter as one step's would;
        // Depth times it as a plain (1-row) round in `timed` below
        if (alt_v > 0) {
            const alt_accepted = leading(alt_out[0..alt_v], emitted);
            if (options.alt.?.observe) |observe| observe(options.alt.?.ctx, alt_accepted, alt_v);
            if (options.adapt and round.verified_draft) self.spec_depth.observeAlt(alt_accepted, alt_v);
        }
        self.history.appendSliceAssumeCapacity(tokens[0..round.consumed]);
        if (self.st.ptrace and rows.len > 0) predict_trace.headRows(self.gpa, rows[0 .. round.consumed * self.st.streams.len], round.consumed);
        const feed_start = Gpu.now();
        if (d.accept) |accept| {
            const clock = HeadClock.start(self);
            accept(d.ctx, tokens[0..round.consumed], if (rows.len > 0) rows[0 .. round.consumed * self.st.streams.len] else &.{});
            _ = clock.stop(self);
        }
        // the head's feed is part of a round's time (plain rounds feed it too)
        const feed_ns = Gpu.now() - feed_start;
        if (options.adapt) self.spec_depth.timed(rows_n, verify_ns + feed_ns, draft_ns, if (copied) 0 else proposed, distinct);
        if (self.st.decode_profile) |profile| {
            const timing = if (round.verified_draft) &self.spec_stats.draft else &self.spec_stats.no_draft;
            timing.total_ns += self.decodeElapsed(round_start);
            timing.rounds += 1;
            timing.propose_ns += propose_ns;
            timing.sample_ns += round.sample_ns;
            profile.sample += round.sample_ns;
            profile.samples += round.consumed;
        }
        self.spec_stats.rounds += 1;
        self.spec_stats.drafted += proposed;
        self.spec_stats.accepted += own_accepted;
        if (drafted > 0) {
            if (d.observe) |observe| observe(d.ctx, own_accepted, drafted);
            // a grammar's forced run holds by construction: not the drafter's to score
            if (!options.adapt) gate.score(options, own_accepted, drafted) else if (round.verified_draft and forced.len == 0) {
                self.spec_depth.observe(own_accepted, drafted);
                self.spec_depth.observeConf(conf[0..@min(conf.len, drafted)], own_accepted);
            }
        }
        if (options.adapt and round_log.wanted()) {
            var one: round_log.Round = .{ .rows = rows_n, .ms = @as(f64, @floatFromInt(verify_ns + feed_ns)) / 1e6, .reads = if (distinct) |n| @intCast(n) else -1, .draft_ms = @as(f64, @floatFromInt(draft_ns)) / 1e6, .proposed = proposed, .checked = drafted, .accepted = own_accepted };
            const m = @min(one.conf.len, conf.len);
            @memcpy(one.conf[0..m], conf[0..m]);
            round_log.add(one);
        }
        if (self.generation_usage) |usage| usage.work_ns += self.generationNow() - work_start;
        if (copy) |c| c.usual(round.consumed, Gpu.now() - start_ns);
        if (try self.emitRound(tokens[1 .. round.consumed + 1], stop_id, &produced, &last, ctx, on_token)) return produced;
    }
    return produced;
}

/// A round's tokens handed over, the last one pending. True: the reply ends in them.
pub fn emitRound(self: *Session, toks: []const u32, stop_id: ?u32, produced: *usize, last: *u32, ctx: anytype, comptime on_token: fn (@TypeOf(ctx), u32) anyerror!void) !bool {
    // All output IDs from one verification round become available together.
    const generated_at = if (self.generation_usage != null) self.generationNow() else 0;
    for (toks) |token| {
        if (self.isStop(token, stop_id)) return true;
        if (self.guard) |g| {
            if (try g.feed(self.gpa, token)) {
                self.looping = true;
                return true;
            }
        }
        if (self.generation_usage) |usage| usage.record(generated_at);
        on_token(ctx, token) catch |e| {
            if (e == error.StopSequence) return true;
            return e;
        };
        produced.* += 1;
        self.tokens_generated += 1;
        self.spec_stats.tokens += 1;
        last.* = token;
    }
    return false;
}

/// Text written again (spec_copy): its next tokens, up to `most`, verified in one round on
/// the device trunk. run: [last | drafts], the next sample at the count returned, which is
/// what the state and the history took. Null: no such round pays now.
pub fn longRound(self: *Session, alloc: std.mem.Allocator, params: sampler.SampleParams, stop_id: ?u32, last: u32, most: usize, c: *spec.Copy, run: *std.ArrayList(u32), logits: []f32, streams: ?*std.ArrayList(f32)) !?usize {
    const d = self.st.dev.?;
    const t0 = Gpu.now();
    try self.history.append(self.gpa, last);
    const want = c.propose(self.history.items, most, run) catch 0;
    _ = self.history.pop();
    if (want == 0) return null;
    const had = d.vfw;
    const n = verify_dev.longRows(self.model, &self.st, d, want + 1) -| 1;
    if (n < spec.copy_least) return null;
    run.shrinkRetainingCapacity(n);
    for (run.items) |t| if (t >= self.model.cfg.vocab_size) return null;
    try run.insert(alloc, 0, last);
    const start = self.st.decodeNow();
    try verify_dev.runLong(self.model, &self.st, d, run.items);
    self.spec_stats.device_verify_ns += self.decodeElapsed(start);
    var rows: verify_dev.Rows = .{ .m = self.model, .d = d, .n = n + 1, .buf = if (self.greedyRounds(params)) &.{} else logits };
    const w = try self.walk(alloc, params, stop_id, run.items, &.{}, null, &rows, null);
    const consumed = w.position + 1;
    if (self.output == null) try verify_dev.rowTo(d, w.position, self.st.logits);
    if (streams) |x| {
        try x.resize(alloc, consumed * self.st.streams.len);
        try verify_dev.streamsTo(d, consumed, x.items);
    }
    const cut = self.st.decodeNow();
    try verify_dev.keep(self.model, &self.st, d, 0, run.items, consumed);
    self.spec_stats.device_cutback_ns += self.decodeElapsed(cut);
    try self.history.appendSlice(self.gpa, run.items[0..consumed]);
    try run.resize(alloc, consumed + 1);
    run.items[consumed] = w.next;
    c.observe(n + 1, w.accepted, Gpu.now() - t0, d.vfw != had);
    self.spec_stats.long_rounds += 1;
    self.spec_stats.long_drafted += n;
    self.spec_stats.long_accepted += w.accepted;
    self.spec_stats.drafted += n;
    self.spec_stats.accepted += w.accepted;
    return consumed;
}

/// Drafters that recycle (Drafter.rows) get each verified node and the top token after it.
pub fn recycle(self: *Session, options: spec.Options, params: sampler.SampleParams, round: Round, toks: []const u32, logits: []const f32) void {
    const a = options.drafter.rows;
    const b = if (options.alt) |x| x.rows else null;
    var top: [64]u32 = undefined;
    if (a == null and b == null or toks.len > top.len) return;
    const V = self.model.cfg.vocab_size;
    const ids = if (self.st.dev != null and round.verified_draft and self.greedyRounds(params)) verify_dev.ids(self.st.dev.?) else null;
    if (round.plain_id) |pid| { // a plain argmax round: only the last node's top is the id
        for (top[0..toks.len], 0..) |*t, r| t.* = if (r == toks.len - 1) pid else sampler.argmax(logits[r * V ..][0..V]);
    } else for (top[0..toks.len], 0..) |*t, r| t.* = if (ids) |g| g[r] else sampler.argmax(logits[r * V ..][0..V]);
    if (a) |f| f(options.drafter.ctx, toks, top[0..toks.len]);
    if (b) |f| f(options.alt.?.ctx, toks, top[0..toks.len]);
}

pub fn specSel(self: *Session) ?*spec_sel.Sel {
    if (!self.spec_sel_tried) self.spec_sel = spec_sel.Sel.create(self.gpa, self.model);
    self.spec_sel_tried = true;
    return self.spec_sel;
}

/// Expert pricing for fixed-depth and mix rounds, where Depth.pick does not govern.
pub fn selFixed(self: *Session) ?*spec_sel.Sel {
    if (!self.sel_fixed_tried) self.sel_fixed = spec_sel.Sel.create(self.gpa, self.model);
    self.sel_fixed_tried = true;
    return self.sel_fixed;
}

/// How many of drafts lead `emitted` (the round's tokens after its root).
pub fn leading(drafts: []const u32, emitted: []const u32) usize {
    var i: usize = 0;
    while (i < drafts.len and i < emitted.len and drafts[i] == emitted[i]) i += 1;
    return i;
}

/// Greedy rounds on the device can bring back each row's argmax instead of the rows
/// (nothing else reads them then); ZINC_ROUND_ROWS=1 keeps the rows (A/B).
pub fn greedyRounds(self: *const Session, params: sampler.SampleParams) bool {
    // no penalty active: argmax fast paths ignore penalties and skip counts
    return params.temperature <= 0 and !params.hasPenalties() and self.constraint == null and self.output == null and !debug_env.roundRows() and debug_env.topOut() == null;
}

/// Plain greedy decode here can likewise bring back only the argmax: at
/// temperature <= 0 sampling is exactly argmax (top_p/min_p/top_k never apply,
/// and there are no penalties or logit bias to apply), so the full row is read
/// by nobody once the conditions below hold. ZINC_HOST_ARGMAX=1, and a logit
/// dump, keep the full row. Read once per generation, as ZINC_HOST_VERIFY is.
pub fn greedyStep(self: *const Session, params: sampler.SampleParams) bool {
    return params.temperature <= 0 and !params.hasPenalties() and self.constraint == null and self.output == null and self.st.trace == null and self.st.calib == null and !debug_env.hostArgmax() and debug_env.logitsOut() == null and debug_env.topOut() == null and debug_env.topIn() == null;
}

/// walk, where ids (if set) are the rows' argmaxes (what greedy sampling picks); long: a
/// long round's rows, in place of lg and ids.
pub fn walk(self: *Session, alloc: std.mem.Allocator, params: sampler.SampleParams, stop_id: ?u32, path: []const u32, lg: []f32, ids: ?[]const u32, long: ?*verify_dev.Rows, dice: ?*const spec.Dice) !Walk {
    const V = self.model.cfg.vocab_size;
    var w: Walk = .{ .position = 0, .accepted = 0, .next = 0, .ns = 0 };
    w.next = while (true) : (w.position += 1) {
        const draft = if (w.position + 1 < path.len) path[w.position + 1] else null;
        const start = self.st.decodeNow();
        if (long) |r| try r.fetch(w.position);
        const top: ?u32 = if (ids) |g| g[w.position] else if (long) |r| (if (r.buf.len == 0) r.id(w.position) else null) else null;
        const row: []f32 = if (long) |r| (if (r.buf.len > 0) r.row(w.position) else &.{}) else lg[w.position * V ..][0..V];
        if (self.constraint) |c| if (c.apply(row, null) == 0) break stop_id orelse self.model.cfg.eos_token_id;
        const chosen = top orelse try self.sampleVerified(alloc, row, params, draft, if (dice) |x| x.at(w.position) else null);
        if (debug_env.topOut()) |f| if (row.len > 0) @import("../../text_generation/choosing_words/likely.zig").note(f, row, chosen);
        if (self.counts) |ct| try ct.add(self.gpa, chosen);
        if (self.constraint) |c| c.advance(chosen);
        w.ns += self.decodeElapsed(start);
        if (chosen != draft) break chosen;
        w.accepted += 1;
        if (self.isStop(chosen, stop_id)) break chosen;
    };
    return w;
}

/// walk over a two-branch tree (nodes[0..la], then the second branch): one sample a
/// position from a live branch's row (both share the prefix), each branch whose draft it
/// is followed on. Exact at any temperature: the drafts are point masses. b: the second
/// branch is the one kept (the first on a tie).
pub fn walkTree(self: *Session, alloc: std.mem.Allocator, params: sampler.SampleParams, stop_id: ?u32, nodes: []const u32, la: usize, lg: []f32, ids: ?[]const u32, dice: ?*const spec.Dice) !struct { w: Walk, b: bool } {
    const V = self.model.cfg.vocab_size;
    const lb = nodes.len - la;
    var w: Walk = .{ .position = 0, .accepted = 0, .next = 0, .ns = 0 };
    var on = [2]bool{ true, true };
    w.next = while (true) : (w.position += 1) {
        const p = w.position;
        const da: ?u32 = if (on[0] and p + 1 < la) nodes[p + 1] else null;
        const db: ?u32 = if (on[1] and p + 1 < lb) nodes[la + p + 1] else null;
        const r = if (on[0]) p else la + p;
        const start = self.st.decodeNow();
        const chosen = if (ids) |g| g[r] else try self.sampleVerified(alloc, lg[r * V ..][0..V], params, da orelse db, if (dice) |x| x.at(p) else null);
        if (debug_env.topOut()) |f| @import("../../text_generation/choosing_words/likely.zig").note(f, lg[r * V ..][0..V], chosen);
        if (self.counts) |ct| try ct.add(self.gpa, chosen);
        w.ns += self.decodeElapsed(start);
        const next = [2]bool{ da != null and da.? == chosen, db != null and db.? == chosen };
        if (!next[0] and !next[1]) break chosen;
        on = next;
        w.accepted += 1;
        if (self.isStop(chosen, stop_id)) break chosen;
    };
    return .{ .w = w, .b = !on[0] };
}

pub fn verifyRound(
    self: *Session,
    alloc: std.mem.Allocator,
    params: sampler.SampleParams,
    stop_id: ?u32,
    tokens: []u32,
    k_in: usize,
    logits: []f32,
    rows: []f32,
    snapshot: *?Snapshot,
    alt: []const u32,
    nodes: []u32,
    dice: ?*const spec.Dice,
) !Round {
    const V = self.model.cfg.vocab_size;
    const W = self.st.streams.len;
    const dev = self.st.dev;
    // a second drafter's branch: both verified in one round (a tree)
    if (dev != null and k_in > 0 and alt.len > 0) {
        if (try self.verifyTree(alloc, params, stop_id, tokens, k_in, logits, rows, alt, nodes, dice)) |r| return r;
    }
    // no VRAM for a round's buffers: the drafts go unverified, a plain step instead
    const k = if (dev != null and k_in > 0 and !verify_dev.ready(self.model, &self.st, dev.?, k_in + 1)) 0 else k_in;
    const streams = if (rows.len > 0) rows[0 .. (k + 1) * W] else null;
    // No draft, greedy, device trunk: plain greedy's own path (stepArgmax) -
    // the id only comes down, no logits row, no host sample; the caller keeps
    // the carried id in step with plain decode (next_id). A stream drafter
    // (MTP head) still gets the step's streams, as one plain step feeds it.
    if (dev != null and k == 0 and self.greedyStep(params) and alt.len == 0) {
        const d = dev.?;
        const start = self.st.decodeNow();
        if (d.ad) |a| if (a.pos != self.st.pos) try a.sync(&self.st); // rows from rounds
        d.want_streams = streams != null;
        defer d.want_streams = false;
        const id = try self.model.stepArgmax(&self.st, tokens[0]);
        if (id) |x| {
            if (streams) |out| @memcpy(out, self.st.streams);
            self.spec_stats.plain_ns += self.decodeElapsed(start);
            tokens[1] = x;
            return .{ .consumed = 1, .accepted = 0, .sample_ns = 0, .verified_draft = false, .plain_id = x };
        }
        // no trunk after all: fall through to the full-logits step below
    }
    if (dev) |d| { // on the GPU trunk: one device step, or a batched round
        if (k == 0) {
            const start = self.st.decodeNow();
            if (d.ad) |a| if (a.pos != self.st.pos) try a.sync(&self.st); // rows from rounds
            d.want_streams = streams != null;
            defer d.want_streams = false;
            @memcpy(logits[0..V], (try self.model.step(&self.st, tokens[0], true)).?);
            if (streams) |out| @memcpy(out, self.st.streams);
            self.spec_stats.plain_ns += self.decodeElapsed(start);
        } else {
            const start = self.st.decodeNow();
            d.greedy_rounds = self.greedyRounds(params);
            defer d.greedy_rounds = false;
            try verify_dev.run(self.model, &self.st, d, tokens[0 .. k + 1], &.{k + 1}, logits[0 .. (k + 1) * V], streams);
            const ns = self.decodeElapsed(start);
            self.spec_stats.device_verify_ns += ns;
            if (self.st.decode_profile) |profile| {
                profile.device += ns;
                profile.device_calls += 1;
            }
        }
    } else {
        // Save one copy of the recurrent buffers per batch. On rejection,
        // restore them and truncate the append-only caches, then run one
        // headless replay.
        // Without ZINC_GDN_SNAP the GDN state is not copied: the round leaves it as it
        // was (gdn_round), and keeping every row commits them; a cut back's replay
        // starts from it.
        if (k > 0) {
            if (snapshot.* == null) snapshot.* = try Snapshot.initGdn(self.gpa, &self.st, gdn_round.old());
            if (self.st.ptrace) predict_trace.checkpoint();
            const start = self.st.decodeNow();
            try snapshot.*.?.save(&self.st);
            self.spec_stats.save_ns += self.decodeElapsed(start);
            if (self.st.decode_profile != null) self.spec_stats.save_bytes += snapshot.*.?.copy_bytes;
            if (!snapshot.*.?.gdn) try gdn_round.beginChain(&self.gdn_rd, self.gpa, self.model, &self.st, k + 1);
        }
        defer self.st.gdn_round = null;
        const start = self.st.decodeNow();
        try self.model.decodeBatchStreams(&self.st, tokens[0 .. k + 1], logits[0 .. (k + 1) * V], streams);
        const ns = self.decodeElapsed(start);
        if (k > 0) self.spec_stats.verify_ns += ns else self.spec_stats.plain_ns += ns;
    }

    const gids = if (dev != null and k > 0 and self.greedyRounds(params)) verify_dev.ids(dev.?) else null;
    const w = try self.walk(alloc, params, stop_id, tokens[0 .. k + 1], logits, gids, null, dice);
    const accepted = w.accepted;
    const position = w.position;
    const sample_ns = w.ns;
    const next = w.next;

    // Keep the last sample pending, as in generateStream. Replay the old
    // pending token and the accepted non-stop prefix. The replacement or
    // bonus token enters the model at the start of the next round.
    const consumed = position + 1;
    if (dev) |d| {
        if (k > 0) { // the kept rows go into the host state (and a cut back if short)
            const start = self.st.decodeNow();
            try verify_dev.keep(self.model, &self.st, d, 0, tokens[0 .. k + 1], consumed);
            self.spec_stats.device_cutback_ns += self.decodeElapsed(start);
        }
    } else if (consumed < k + 1 and self.gdn_rd != null and !self.st.ptrace and
        host_keep.keep(self.model, &self.st, &snapshot.*.?, &self.gdn_rd.?, tokens[0 .. k + 1], consumed))
    {
        self.spec_stats.cut_back += 1;
    } else if (consumed < k + 1) {
        const restore_start = self.st.decodeNow();
        try snapshot.*.?.restore(&self.st);
        if (self.st.decode_profile != null) {
            self.spec_stats.restore_ns += self.decodeElapsed(restore_start);
            self.spec_stats.restore_bytes += snapshot.*.?.copy_bytes;
        }
        const replay_start = self.st.decodeNow();
        if (self.st.ptrace) predict_trace.rollback();
        try self.model.decodeBatch(&self.st, tokens[0..consumed], null);
        if (self.st.decode_profile != null) self.spec_stats.replay_ns += self.decodeElapsed(replay_start);
    } else if (k > 0 and !snapshot.*.?.gdn) {
        const start = self.st.decodeNow();
        gdn_round.commitChain(&self.gdn_rd.?, self.model, &self.st, consumed);
        if (self.st.decode_profile != null) self.spec_stats.replay_ns += self.decodeElapsed(start);
    }
    if (gids != null) try verify_dev.rowTo(dev.?, position, self.st.logits) else if (self.output == null) @memcpy(self.st.logits, logits[position * V ..][0..V]);
    tokens[consumed] = next;
    return .{ .consumed = consumed, .accepted = accepted, .sample_ns = sample_ns, .verified_draft = k > 0 };
}

/// Two branches from the pending token, tokens[0..k+1] and [tokens[0], alt...], in one
/// device round, walked together (walkTree); the kept one is written back into tokens
/// and rows. Null: no room for it (the caller verifies the first branch alone).
pub fn verifyTree(self: *Session, alloc: std.mem.Allocator, params: sampler.SampleParams, stop_id: ?u32, tokens: []u32, k: usize, logits: []f32, rows: []f32, alt: []const u32, nodes: []u32, dice: ?*const spec.Dice) !?Round {
    const V = self.model.cfg.vocab_size;
    const W = self.st.streams.len;
    const d = self.st.dev.?;
    const la = k + 1;
    const lb = alt.len + 1;
    const n = la + lb;
    if (nodes.len < n or logits.len < n * V or (rows.len > 0 and rows.len < n * W)) return null;
    if (!verify_dev.readyTree(self.model, &self.st, d, n, @max(la, lb))) return null;
    @memcpy(nodes[0..la], tokens[0..la]);
    nodes[la] = tokens[0];
    @memcpy(nodes[la + 1 ..][0..alt.len], alt);
    const start = self.st.decodeNow();
    const greedy = self.greedyRounds(params);
    d.greedy_rounds = greedy;
    defer d.greedy_rounds = false;
    verify_dev.run(self.model, &self.st, d, nodes[0..n], &.{ la, lb }, logits[0 .. n * V], if (rows.len > 0) rows[0 .. n * W] else null) catch |e| {
        if (e == error.TreeUnsupported) return null;
        return e;
    };
    self.spec_stats.device_verify_ns += self.decodeElapsed(start);
    const gids = if (greedy) verify_dev.ids(d) else null;
    const tw = try self.walkTree(alloc, params, stop_id, nodes[0..n], la, logits, if (gids) |g| g[0..n] else null, dice);
    const b_wins = tw.b;
    const w = tw.w;
    const consumed = w.position + 1;
    const o: usize = if (b_wins) la else 0;
    const cut = self.st.decodeNow();
    try verify_dev.keep(self.model, &self.st, d, @intFromBool(b_wins), nodes[o..][0..consumed], consumed);
    self.spec_stats.device_cutback_ns += self.decodeElapsed(cut);
    // the kept path in the places the caller reads
    @memcpy(tokens[0..consumed], nodes[o..][0..consumed]);
    if (rows.len > 0 and b_wins) std.mem.copyForwards(f32, rows[0 .. consumed * W], rows[o * W ..][0 .. consumed * W]);
    if (b_wins) if (self.st.taps) |tp| tp.keep(o, consumed);
    if (greedy) try verify_dev.rowTo(d, o + w.position, self.st.logits) else if (self.output == null) @memcpy(self.st.logits, logits[(o + w.position) * V ..][0..V]);
    tokens[consumed] = w.next;
    self.spec_stats.tree_rounds += 1;
    self.spec_stats.alt_wins += @intFromBool(b_wins);
    return .{ .consumed = consumed, .accepted = w.accepted, .sample_ns = w.ns, .verified_draft = true, .tree = true, .alt_won = b_wins };
}
