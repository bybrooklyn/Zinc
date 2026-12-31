//! Speculative decoding: drafts from a drafter, verification in batched rounds, rollback of
//! rejected tokens, and the adaptive draft depth.
/// Own dice: a drafter that draws its guesses (DSpine2, for a request that samples). The
/// caller sets `ask` before propose (null: the likeliest token, as ever); propose leaves in
/// `drawn` what it drew at each position. The verifier checks position i against drawn i
/// (sampler.verifySampled) whatever the round ran there: a draft cut or swapped for another
/// after its draw must still meet its check, or the choice of drafts (by their tokens) would
/// bend the reply's chances.
pub const Dice = struct {
    ask: ?struct { params: sampler.SampleParams, rnd: std.Random } = null,
    made: usize = 0, // positions of the last proposal in drawn
    drawn: [8]?sampler.Drawn = undefined,

    pub fn at(d: *const Dice, i: usize) ?sampler.Drawn {
        return if (i < d.made) d.drawn[i] else null;
    }
};

const HostDepth = @import("checking/host_depth.zig").HostDepth;
pub const Drafter = struct {
    ctx: *anyopaque,
    /// History includes the pending last sample. Return the number of tokens
    /// written to out. The returned count must be at most out.len.
    propose: *const fn (ctx: *anyopaque, history: []const u32, out: []u32) usize,
    /// Called before prefill with the prefix already in the model state. If `kept` is true,
    /// the state came from the previous request or its prompt snapshot.
    prompt: ?*const fn (ctx: *anyopaque, prefix: []const u32, kept: bool) void = null,
    /// For stream-fed drafters. The state consumed `tokens` (a prefill chunk or a round
    /// starting with the old pending sample). Each token has one row in `streams`.
    accept: ?*const fn (ctx: *anyopaque, tokens: []const u32, streams: []const f32) void = null,
    /// accept reads at most the last `tail` rows of a call (0: all of them): a long chunk's
    /// other rows need not leave the GPU, and may hold anything.
    tail: usize = 0,
    /// Called when Session snapshots the state at the end of the prompt.
    mark: ?*const fn (ctx: *anyopaque) void = null,
    /// Feedback from a verifier round that received a proposal.
    observe: ?*const fn (ctx: *anyopaque, accepted: usize, drafted: usize) void = null,
    /// A block drafter (DFlash2): accept reads the target's taps of the tokens (State.taps,
    /// taps.zig, its own), not the final streams, and a proposal costs the same at any depth.
    taps: bool = false,
    /// The last proposal's confidences (each draft's probability under the drafter), one
    /// a draft; the count written (spec_pick cuts low ones).
    confidence: ?*const fn (ctx: *anyopaque, out: []f32) usize = null,
    /// It can draw its guesses (null: it does not).
    dice: ?*Dice = null,
    /// Long rounds (spec_copy) may stand in for this drafter's: accept takes any number of tokens.
    long: bool = false,
    /// After a round: each verified node and the model's top token after it (recycling).
    rows: ?*const fn (ctx: *anyopaque, nodes: []const u32, top: []const u32) void = null,
};

/// Each batch with drafts copies the recurrent state once. Rejection
/// restores the snapshot and adds one batched replay of the retained inputs.
pub const Options = struct {
    drafter: Drafter,
    max_draft: usize = 4,
    /// Rounds without drafts (plain steps) for `pause` rounds whenever the running share
    /// of drafts accepted falls under this (0: never).
    min_accept: f32 = 0,
    pause: u32 = 16,
    /// A second drafter (prompt lookup next to MTP): on the device trunk, its
    /// draft is verified as a second branch of the same round (a two-branch tree).
    alt: ?Drafter = null,
    /// Depth from measured acceptance and round times (Depth), instead of max_draft always.
    adapt: bool = false,
    /// Several sources (spec_mix.zig): it plans each round; drafter and alt are its two.
    mix: ?*@import("spec_mix.zig").Mix = null,
    /// Depth's acceptance by position before its first round (null: 0.5 each).
    prior: ?[]const f64 = null,
};

/// The untuned Qwen4 MTP head's chained acceptance on a chat reply (zn mtp-accept, 400
/// positions): ZINC_SPEC_PRIOR=1 starts Depth there (code accepts ~0.8).
pub const mtp_prior = [_]f64{ 0.69, 0.65, 0.63, 0.58 };

/// MTP drafts start from mtp_prior unless ZINC_SPEC_PRIOR=0.
pub fn priorDefault() bool {
    return if (std.c.getenv("ZINC_SPEC_PRIOR")) |v| !std.mem.eql(u8, std.mem.span(v), "0") else true;
}

/// gen and serve adapt the depth unless ZINC_SPEC_FIXED is set and not 0 (always max_draft, and the gate).
pub fn adaptDefault() bool {
    const v = libc.getenv("ZINC_SPEC_FIXED") orelse return true;
    return std.mem.eql(u8, std.mem.span(v), "0") or v[0] == 0; // 0 or empty: not set
}

/// Online draft depth (Options.adapt): each draft position's acceptance (given the ones
/// before it held) and the ms of a round of n rows, running averages (a size's first time
/// dropped: graphs record then); picks the depth with the most tokens a second (spec_cost),
/// 0 when plain steps win. Plain steps come first, until one is timed, and every 64th round
/// after; every 8th goes one deeper than the best, so the next position's acceptance stays
/// known (probe). Sizes not timed yet take the cost model's shape through the closest timed
/// one. For spec_pick: the second branch's acceptance, each size's distinct CPU experts,
/// the ms of one (fit to rounds' deviations from their size's mean), guess calibration.
pub const Depth = struct {
    pub const max = 8;
    pub const sizes = 2 * max + 3; // rows of a two-branch round, + 1
    pub const bins = 10;
    p: [max]f64 = @splat(0.5),
    pb: [max]f64 = @splat(0.5),
    pn: [max]f64 = @splat(prior_weight), // observations behind p (the prior counts prior_weight)
    pbn: [max]f64 = @splat(prior_weight),
    file: ?HostDepth = null, // rounds on the processor, experts as pages of the model's file: it decides
    ran: [sizes]u32 = @splat(0), // [rows] rounds of the run
    from_table: bool = false, // costs from table_ms before any is timed (seed: the MTP head); else the shape's
    cur: usize = 2, // the last pick, kept unless another beats it by switch_gain
    ms: [sizes]f64 = @splat(0), // [rows], 0: not timed yet
    dist: [sizes]f64 = @splat(-1), // [rows] distinct CPU experts, -1: not known
    seen: [sizes]u8 = @splat(0),
    draft_ms: f64 = 0,
    rounds: u64 = 0,
    fixed_times: bool = false, // tests: rounds take given times, not the clock's
    /// A proposal's time does not grow with its depth (a block drafter): draft_ms is a
    /// proposal's, not a draft's.
    fixed_draft: bool = false,
    probe: bool = false, // the last pick went one deeper
    cal: [bins]f64 = @splat(0.5), // acceptance by draft confidence (tenths), and its weight
    cal_n: [bins]f64 = @splat(0),
    fit_rd: f64 = 0, // decayed sums: ms deviation x distinct deviation, distinct deviation^2
    fit_dd: f64 = 0,
    guessed: f64 = 0, // decayed sums of spec_pick's guesses and the distinct that came
    got: f64 = 0,
    /// Round costs by context (below 4K, 16K, 64K tokens, past): ms, dist and seen are the
    /// bucket's in use; atContext swaps them (a bucket new to it starts from the last one's).
    tab: [ctx_edges.len + 1]Costs = @splat(.{}),
    bucket: usize = 0,

    pub const ctx_edges = [_]usize{ 4096, 16384, 65536 };
    const Costs = struct { ms: [sizes]f64 = @splat(0), dist: [sizes]f64 = @splat(-1), seen: [sizes]u8 = @splat(0), used: bool = false };

    pub const prior_weight = 3.0;
    pub const min_gain = 0.06; // the slowest an acceptance estimate moves
    pub const switch_gain = 1.03;
    /// Measured verify rounds of 1, 2, 3, 5 rows on the real model (bf16 trunk;
    /// 4 interpolated), ms: the cost before any round of the run is timed.
    pub const table_ms = [_]f64{ 20.2, 31.5, 37.1, 44.1, 51.1 };

    /// Rounds run on the processor with experts as pages of the model's file.
    pub fn onFilePages(d: *Depth) void {
        if (d.file == null) d.file = .{};
    }

    fn priorMs(d: *const Depth, n: usize) f64 {
        return if (d.from_table) tableMs(n) else shape.roundMs(n);
    }

    pub fn tableMs(n: usize) f64 {
        if (n <= table_ms.len) return table_ms[n - 1];
        return table_ms[table_ms.len - 1] + 7 * @as(f64, @floatFromInt(n - table_ms.len));
    }

    // zn bench round's rig at 40 layers, 20% of expert uses from VRAM
    const shape: cost.Costs = .{ .trunk_ms = 11.7, .row_ms = 1.5, .expert_ms = 0.028, .vram = 0.2 };

    pub fn observe(d: *Depth, accepted: usize, drafted: usize) void {
        if (d.file) |*f| f.took(accepted);
        update(&d.p, &d.pn, accepted, drafted);
    }

    /// The drafts' confidences of a round that accepted `accepted` of them.
    pub fn observeConf(d: *Depth, conf: []const f32, accepted: usize) void {
        if (d.fitted()) |f| f.observeConf(conf, accepted);
        for (conf[0..@min(conf.len, accepted + 1)], 0..) |c, i| {
            const b = bin(c);
            d.cal_n[b] = @min(d.cal_n[b] + 1, 50);
            d.cal[b] += (@as(f64, @floatFromInt(@intFromBool(i < accepted))) - d.cal[b]) / d.cal_n[b];
        }
    }

    /// Acceptance of draft position i at confidence c: its bin's, toward position i's (a block
    /// drafter's trimmed positions are never seen: toward the confidence itself).
    pub fn confAccept(d: *const Depth, i: usize, c: f32) f64 {
        const b = bin(c);
        const to = if (d.fitted()) |f| f.accept(c) else if (d.fixed_draft or d.file != null) c else d.p[@min(i, max - 1)];
        return (d.cal_n[b] * d.cal[b] + 4 * to) / (d.cal_n[b] + 4);
    }

    /// What all chats' rounds with a block drafter taught (on unless ZINC_SPEC_FIT=0).
    pub fn fitted(d: *const Depth) ?*@import("../spec_fit.zig").Fit {
        return if (d.fixed_draft) @import("../spec_fit.zig").get() else null;
    }

    fn bin(c: f32) usize {
        return @min(bins - 1, @as(usize, @intFromFloat(@max(0, c) * bins)));
    }

    /// A two-branch round's second branch, `drafted` of its drafts verified.
    pub fn observeAlt(d: *Depth, accepted: usize, drafted: usize) void {
        update(&d.pb, &d.pbn, accepted, drafted);
    }

    /// A mean of the prior and what came, then a running average once min_gain is the larger.
    fn update(p: *[max]f64, n: *[max]f64, accepted: usize, drafted: usize) void {
        for (0..@min(drafted, max, accepted + 1)) |i| {
            const hit: f64 = @floatFromInt(@intFromBool(i < accepted));
            n[i] += 1;
            p[i] += @max(min_gain, 1 / n[i]) * (hit - p[i]);
        }
    }

    /// A round of `rows` took ns, its drafts draft_ns; distinct: CPU experts read, if known.
    pub fn timed(d: *Depth, rows: usize, took_ns: u64, took_draft_ns: u64, drafted: usize, distinct: ?usize) void {
        if (rows == 0 or rows >= d.ms.len) return;
        // (tests: 20 ms a plain round, 2 ms a further row, drafts free)
        const ns = if (d.fixed_times) (18 + 2 * rows) * 1_000_000 else took_ns;
        const draft_ns = if (d.fixed_times) 0 else took_draft_ns;
        if (drafted > 0) ema(&d.draft_ms, @as(f64, @floatFromInt(draft_ns)) / 1e6 / @as(f64, @floatFromInt(if (d.fixed_draft) 1 else drafted)));
        d.ran[rows] += 1;
        if (d.file) |*f| f.timed(rows, @as(f64, @floatFromInt(ns)) / 1e6, @as(f64, @floatFromInt(draft_ns)) / 1e6, @floatFromInt(distinct orelse 0));
        if (d.fitted()) |f| if (distinct) |x| f.timed(rows, @as(f64, @floatFromInt(ns)) / 1e6, x);
        d.seen[rows] +|= 1;
        if (d.seen[rows] <= 1) return;
        const ms = @as(f64, @floatFromInt(ns)) / 1e6;
        if (distinct) |n| {
            const x: f64 = @floatFromInt(n);
            if (d.seen[rows] > 2 and d.dist[rows] >= 0) {
                const dx = x - d.dist[rows];
                d.fit_rd = 0.98 * d.fit_rd + (ms - d.ms[rows]) * dx;
                d.fit_dd = 0.98 * d.fit_dd + dx * dx;
            }
            d.dist[rows] = if (d.dist[rows] < 0) x else d.dist[rows] + 0.2 * (x - d.dist[rows]);
        }
        ema(&d.ms[rows], ms);
    }

    /// spec_pick guessed `guess` distinct experts for a round that read `got`.
    pub fn calibrate(d: *Depth, guess: f64, got: usize) void {
        d.guessed = 0.9 * d.guessed + guess;
        d.got = 0.9 * d.got + @as(f64, @floatFromInt(got));
    }

    pub fn ratio(d: *const Depth) f64 {
        if (d.guessed < 1) return 1;
        return std.math.clamp(d.got / d.guessed, 0.25, 4);
    }

    /// ms of one CPU expert: the fit, pulled toward the shape's (2000 expert^2 of weight).
    pub fn expertMs(d: *const Depth) f64 {
        if (d.file != null) return HostDepth.read_ms;
        const w0 = 2000;
        const e0 = shape.expert_ms;
        return std.math.clamp((d.fit_rd + w0 * e0) / (d.fit_dd + w0), e0 / 4, e0 * 4);
    }

    fn distAt(d: *const Depth, n: usize) f64 {
        var near: usize = 0;
        for (1..d.dist.len) |i| if (d.dist[i] >= 0 and (near == 0 or absDiff(i, n) < absDiff(near, n))) {
            near = i;
        };
        const f: f64 = @floatFromInt(n);
        if (near == 0) return shape.layers * (1 - shape.vram) * shape.distinct(f);
        return d.dist[near] * shape.distinct(f) / shape.distinct(@floatFromInt(near));
    }

    /// ms of a round of n rows less its routed experts (at least a quarter of it).
    pub fn baseMs(d: *const Depth, n: usize) f64 {
        // (the drafts are made by then, and their time is the round's whatever is kept of them)
        if (d.file) |*f| return f.base(n) + (if (f.on_gpu) HostDepth.drafts * @min(d.draft_ms, 5) else 0);
        const all = d.roundMs(n);
        return @max(all / 4, all - d.expertMs() * d.distAt(n));
    }

    fn ema(x: *f64, v: f64) void {
        x.* = if (x.* == 0) v else x.* + 0.2 * (v - x.*);
    }

    pub fn roundMs(d: *const Depth, n: usize) f64 {
        if (d.ms[n] > 0) return d.ms[n];
        var near: usize = 0; // the closest timed size
        for (1..d.ms.len) |i| if (d.ms[i] > 0 and (near == 0 or absDiff(i, n) < absDiff(near, n))) {
            near = i;
        };
        if (near == 0) return d.priorMs(n);
        return d.ms[near] * d.priorMs(n) / d.priorMs(near);
    }

    fn absDiff(a: usize, b: usize) usize {
        return if (a > b) a - b else b - a;
    }

    pub fn pick(d: *Depth, most: usize) usize {
        const top = @min(most, max);
        d.rounds += 1;
        d.probe = false;
        if (fixedDepth()) |k| {
            d.probe = true; // (no draft trimmed)
            return @min(k, top);
        }
        if (d.file) |*f| {
            const n = f.pick(top);
            return if (n > 0 and d.fixed_draft) top else n;
        }
        if ((d.ms[1] == 0 and !d.from_table) or d.rounds % 64 == 0) return 0; // a plain step's time first, then fresh
        var k: usize = 0;
        var best: f64 = 1 / d.roundMs(1);
        var at_cur: f64 = 0;
        for (1..top + 1) |i| {
            const draft = if (d.fixed_draft) d.draft_ms else @as(f64, @floatFromInt(i)) * d.draft_ms;
            const v = cost.chainTokens(&d.p, i) / (d.roundMs(i + 1) + draft);
            if (i == d.cur) at_cur = v;
            if (v > best) {
                best = v;
                k = i;
            }
        }
        if (d.cur == 0) at_cur = 1 / d.roundMs(1);
        if (d.cur <= top and best < at_cur * switch_gain) k = d.cur; // no flapping on noise
        d.cur = k;
        if (d.fixed_draft and k > 0) return top; // all of them cost the same: spec_pick cuts
        if (d.rounds % d.probeEvery(k) == 0 and k < top) {
            d.probe = true;
            return if (d.fixed_draft) top else k + 1;
        }
        return k;
    }

    /// ZINC_DRAFT_DEPTH=N: N drafts every round, to measure a depth against the choice.
    fn fixedDepth() ?usize {
        return std.fmt.parseInt(usize, std.mem.span(std.c.getenv("ZINC_DRAFT_DEPTH") orelse return null), 10) catch null;
    }

    /// Rounds between probes: 16 when drafting; when plain, from 4 (drafts nearly pay) to 64.
    fn probeEvery(d: *const Depth, k: usize) u64 {
        if (k > 0) return 16;
        return 4 + @as(u64, @intFromFloat(60 * (1 - @min(1, d.p[0] / 0.6))));
    }

    /// Acceptance by position before the first round (the last repeats).
    pub fn seed(d: *Depth, prior: []const f64) void {
        if (d.rounds > 0 or prior.len == 0) return;
        if (!d.fixed_draft) { // (the table and 0.6 ms are the MTP head's)
            d.from_table = true;
            if (d.draft_ms == 0) d.draft_ms = 0.6; // bench mtp's, until timed
        }
        for (&d.p, 0..) |*x, i| x.* = prior[@min(i, prior.len - 1)];
    }

    /// Round costs for a context of pos tokens from here on.
    pub fn atContext(d: *Depth, pos: usize) void {
        var b: usize = 0;
        while (b < ctx_edges.len and pos >= ctx_edges[b]) b += 1;
        if (b == d.bucket) return;
        d.tab[d.bucket] = .{ .ms = d.ms, .dist = d.dist, .seen = d.seen, .used = true };
        if (d.tab[b].used) {
            d.ms = d.tab[b].ms;
            d.dist = d.tab[b].dist;
            d.seen = d.tab[b].seen;
        }
        d.bucket = b;
    }

    /// The measured round costs by context and rows (ms, distinct CPU experts) beside the
    /// model's (spec_cost at the bench rig's shape), one line a context seen.
    pub fn table(d: *const Depth, out: *std.Io.Writer) !void {
        var t = d.tab;
        t[d.bucket] = .{ .ms = d.ms, .dist = d.dist, .seen = d.seen, .used = true };
        for (t, 0..) |c, b| {
            if (!c.used) continue;
            if (b < ctx_edges.len) try out.print("  verify cost, context < {d}K:", .{ctx_edges[b] / 1024}) else try out.print("  verify cost, context >= {d}K:", .{ctx_edges[b - 1] / 1024});
            for (1..9) |n| if (c.seen[n] > 1) {
                try out.print(" {d} rows {d:.1} ms", .{ n, c.ms[n] });
                if (c.dist[n] >= 0) try out.print(" ({d:.0} experts)", .{c.dist[n]});
                try out.print(" [modelled {d:.1}]", .{shape.roundMs(n)});
            };
            try out.print("; {d:.3} ms a CPU expert (fit)\n", .{d.expertMs()});
        }
        if (d.file) |f| try out.print("  rounds, experts as file pages: {d:.1} ms a row, plain {d:.1} ms, drafting stopped {d} times\n", .{ f.row_ms, f.plain_ms, f.stops });
        try out.writeAll("  rounds by rows:");
        for (d.ran, 0..) |c, n| if (c > 0) try out.print(" {d}: {d}", .{ n, c });
        try out.writeAll("\n");
    }

    /// The most common pick of n (tests).
    pub fn usual(d: *Depth, n: usize) usize {
        var c: [max + 1]usize = @splat(0);
        for (0..n) |_| c[d.pick(max)] += 1;
        return std.mem.indexOfMax(usize, &c);
    }
};

const cost = @import("spec_cost.zig");

pub const RoundTiming = struct {
    rounds: u64 = 0,
    total_ns: u64 = 0,
    propose_ns: u64 = 0,
    sample_ns: u64 = 0,
};

pub const Stats = struct {
    rounds: u64 = 0,
    drafted: u64 = 0,
    accepted: u64 = 0,
    /// Emitted tokens from verifier rounds, excluding the initial sample and stops.
    tokens: u64 = 0,
    /// Classify by the number of valid draft tokens passed to verification.
    draft: RoundTiming = .{},
    no_draft: RoundTiming = .{},
    save_ns: u64 = 0,
    verify_ns: u64 = 0,
    restore_ns: u64 = 0,
    replay_ns: u64 = 0,
    cut_back: u64 = 0, // host rounds cut back without running their kept rows again (host_keep.zig)
    plain_ns: u64 = 0,
    device_verify_ns: u64 = 0,
    device_cutback_ns: u64 = 0,
    save_bytes: u64 = 0,
    restore_bytes: u64 = 0,
    /// Spent in the drafter (proposing and taking each round's streams): time, GPU trips.
    head_ns: u64 = 0,
    /// Rounds that verified two branches, and those the second drafter's branch won.
    tree_rounds: u64 = 0,
    alt_wins: u64 = 0,
    head_trips: u64 = 0,
    /// Rounds where spec_sel (fixed-depth/mix opt-in) verified fewer drafts than proposed.
    sel_trimmed: u64 = 0,
    /// Rounds of a long copied run (spec_copy), their drafts, those accepted (in the sums too).
    long_rounds: u64 = 0,
    long_drafted: u64 = 0,
    long_accepted: u64 = 0,

    pub fn tokensPerRound(self: Stats) f64 {
        if (self.rounds == 0) return 0;
        return @as(f64, @floatFromInt(self.tokens)) / @as(f64, @floatFromInt(self.rounds));
    }
};

pub const default_lookup_depth: usize = 8;

/// Lookup's depth with no --spec. 0 on Vulkan: its rounds do not give plain steps' text with
/// the real model, so drafting there is asked for.
pub fn lookupDefault(vulkan: bool) usize {
    return if (vulkan) 0 else default_lookup_depth;
}

pub const Lookup = @import("copying/spec_ngram.zig").Lookup;
pub const Copy = @import("copying/spec_copy.zig").Copy;
pub const copy_least = @import("copying/spec_copy.zig").least;

/// Greedy MTP drafts, chained: the head reads the main model's streams for the last
/// consumed position and the pending sample, then its own streams for each further draft.
/// The MTP cache holds a teacher-forced entry per consumed position, the prompt's included
/// (fed a chunk at a time during prefill); chained entries are dropped after each proposal.
/// Sampling verifies the drafts as point masses (sampler.verify), as for any drafter.
pub const MtpDrafter = struct {
    mtp: *Mtp,
    alloc: std.mem.Allocator,
    hidden: []f32, // the main model's final streams at the last consumed position
    /// The main state's tokens the drafter has seen; the cache covers base..len-1 (entry j
    /// pairs position base+j's streams with token base+j+1), `hidden` is position len-1's.
    seen: std.ArrayList(u32) = .empty,
    base: usize = 0, // where the cache starts: past a prefix whose streams it never saw
    ready: bool = false, // false until prompt, and after a failed feed
    fed: bool = false, // the cache already holds the entry for `hidden`
    mark_len: usize = 0, // seen.len at the last mark (0: none), and `hidden` then
    mark_hidden: []f32,
    drafted: bool = false, // since the last accept (the head's experts follow it: Mtp.roundDone)
    /// ZINC_SPEC_MIN_P (0: off): the chain ends before the draft where the product of the
    /// head's top-1 probabilities falls under this (EVICT's confidence, as a threshold).
    min_p: f32 = 0,
    conf: [32]f32 = undefined, // the last proposal's top probabilities
    n_conf: usize = 0,
    /// The sibling branch (sibling()): how many drafts it proposes. 0: off.
    sib_len: usize = 0,
    sib_ready: bool = false, // the last main proposal's sibling not yet taken
    sib_pending: u32 = 0, // its pending token (its history's last)
    sib_hist_len: usize = 0, // and its history's length: seen grown since is another round
    /// A prompt's entries wait here for the first draft (flush), only the newest `window`:
    /// the head reads them on the CPU at ~0.4 ms each (12 s of a 29K prompt's 26).
    late_h: std.ArrayList(f32) = .empty,
    late_t: std.ArrayList(u32) = .empty,
    window: usize = default_window, // 0: every entry, as it comes
    late_min: usize = 256, // fewer accepted tokens (a round's, a short turn's) go straight in
    join: ?bool = null, // tests: accepted tokens wait (join_most) whatever holds the experts, or never
    /// Where rounds run on the processor with experts as pages of the model's file (a Mac), a round's accepted
    /// tokens wait too, and go through the head with the next draft's entry: two rows read its weights once. This
    /// many at most; more go in by themselves. Elsewhere each goes in as it comes: not measured there.
    pub const join_most = 32;

    /// 256 to 2,048 keep drafts about alike (zn serve), but the entries cost ~0.3 ms each
    /// before the first draft: at 1,024 a 140-token agent turn took ~11% longer than with the head off.
    pub const default_window = 256;

    pub fn init(alloc: std.mem.Allocator, mtp: *Mtp) !MtpDrafter {
        const w = mtp.state.streams.len;
        const hidden = try alloc.alloc(f32, 2 * w);
        const min_p: f32 = if (std.c.getenv("ZINC_SPEC_MIN_P")) |v| std.fmt.parseFloat(f32, std.mem.span(v)) catch 0 else 0;
        return .{ .mtp = mtp, .alloc = alloc, .hidden = hidden[0..w], .mark_hidden = hidden[w..], .min_p = min_p, .window = default_window };
    }

    pub fn deinit(self: *MtpDrafter, alloc: std.mem.Allocator) void {
        alloc.free(self.hidden.ptr[0 .. 2 * self.hidden.len]);
        self.seen.deinit(self.alloc);
        self.late_h.deinit(self.alloc);
        self.late_t.deinit(self.alloc);
    }

    pub fn drafter(self: *MtpDrafter) Drafter {
        return .{ .ctx = self, .propose = propose, .prompt = prompt, .accept = accept, .mark = mark, .confidence = confidence, .tail = if (self.window > 0) @max(self.window + 1, self.late_min) else 0, .long = true };
    }

    /// The sibling branch, for use as a round's second drafter (Options.alt): off until
    /// sib_len is set, then once per main proposal and for its history only.
    pub fn sibling(self: *MtpDrafter) Drafter {
        return .{ .ctx = self, .propose = sibPropose };
    }

    fn confidence(ctx: *anyopaque, out: []f32) usize {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        const n = @min(out.len, self.n_conf);
        @memcpy(out[0..n], self.conf[0..n]);
        return n;
    }

    /// Mtp.draftNext, the draft's top probability kept as conf[i]. hidden null: the
    /// chained path, the previous draft's streams in VRAM.
    fn next(self: *MtpDrafter, hidden: ?[]const f32, token: u32, pos: usize, i: usize) !u32 {
        const m = self.mtp;
        const want_conf = i < self.conf.len;
        if (want_conf and m.topOn() and (hidden != null or m.chainOn())) {
            const r = try m.draftTop(hidden, token, pos);
            self.conf[i] = r.conf;
            self.n_conf = i + 1;
            return r.id;
        }
        if (hidden == null and m.chainOn()) {
            const r = try m.draftChain(token, pos, want_conf);
            if (want_conf) {
                self.conf[i] = topProb(r.logits.?, r.index);
                self.n_conf = i + 1;
            }
            return r.id;
        }
        const h = hidden.?;
        if (!want_conf) return m.draftNext(h, token, pos);
        return self.pickOf(try m.draftLogits(h, token, pos), i);
    }

    /// Bring the cache to `prefix`: keep it, cut it back to the last mark, or start empty
    /// at prefix.len (positions whose streams are gone: a disk-cache hit, a rebuilt state).
    fn prompt(ctx: *anyopaque, prefix: []const u32, kept: bool) void {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        const m = self.mtp;
        const n = prefix.len;
        if (self.ready and self.fed) m.truncate(m.state.pos - 1) catch @panic("mtp truncate: invalid position");
        self.fed = false;
        self.sib_ready = false;
        const same = kept and self.ready and n <= self.seen.items.len and std.mem.eql(u32, prefix, self.seen.items[0..n]);
        if (same and n == self.seen.items.len) return;
        if (same and n == self.mark_len and n > self.base and self.flush()) {
            m.truncate(n - 1 - self.base) catch @panic("mtp truncate: invalid position");
            self.seen.shrinkRetainingCapacity(n);
            @memcpy(self.hidden, self.mark_hidden);
            return;
        }
        m.reset();
        self.late_h.clearRetainingCapacity();
        self.late_t.clearRetainingCapacity();
        self.seen.clearRetainingCapacity();
        self.base = n;
        self.mark_len = 0;
        self.ready = true;
        self.seen.appendSlice(self.alloc, prefix) catch self.stop();
    }

    fn mark(ctx: *anyopaque) void {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        self.mark_len = 0;
        if (!self.ready or self.seen.items.len <= self.base) return;
        self.mark_len = self.seen.items.len;
        @memcpy(self.mark_hidden, self.hidden);
    }

    fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        const m = self.mtp;
        self.sib_ready = false; // re-armed below, on a proposal
        // history ends with the pending sample; anything else means the cache fell behind
        if (!self.ready or out.len == 0 or self.seen.items.len <= self.base or history.len != self.seen.items.len + 1) return 0;
        const joined = self.joins() and self.late_t.items.len > 0 and self.late_t.items.len <= join_most;
        if (!joined and !self.flush()) return 0;
        if (self.fed) {
            m.truncate(m.state.pos - 1) catch @panic("mtp truncate: invalid position"); // a proposal without accept
            self.fed = false;
        }
        const pos = m.state.pos + if (joined) self.late_t.items.len else 0;
        var path: f32 = 1;
        self.n_conf = 0;
        var n: usize = 0;
        while (n < out.len) : (n += 1) {
            const chained = n > 0 and m.chainOn();
            const h: ?[]const f32 = if (n == 0) self.hidden else if (chained) null else m.hidden() catch break;
            const tok = (if (n == 0 and joined) self.joinedDraft(history[history.len - 1]) else self.next(h, if (n == 0) history[history.len - 1] else out[n - 1], pos + n, n)) catch break;
            self.fed = true;
            if (self.min_p > 0 and n < self.n_conf) {
                path *= self.conf[n];
                if (path < self.min_p) break;
            }
            out[n] = tok;
        }
        if (!self.fed) return 0;
        m.truncate(pos + 1) catch @panic("mtp truncate: invalid position"); // keep only the teacher-forced entry
        self.drafted = true;
        self.sib_pending = history[history.len - 1];
        self.sib_hist_len = history.len;
        self.sib_ready = true;
        return n;
    }

    /// sibling().propose: the first draft's runner-up, then its own chain on, sib_len
    /// drafts at most, once for the last main proposal's history (a wrong history, or
    /// sib_len 0, leaves it standing). The first entry is re-made (the main proposal's
    /// chained entries are gone, and with them the streams to chain the runner-up from);
    /// the main proposal's confidences stay (next past conf records none).
    fn sibPropose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        const m = self.mtp;
        if (!self.ready or self.sib_len == 0 or !self.sib_ready or out.len == 0 or history.len != self.seen.items.len + 1 or history.len != self.sib_hist_len) return 0;
        if (history[history.len - 1] != self.sib_pending) return 0;
        self.sib_ready = false; // once, win or lose from here
        if (!self.flush()) return 0;
        if (self.fed) {
            m.truncate(m.state.pos - 1) catch @panic("mtp truncate: invalid position"); // the main proposal's teacher entry, re-made below
            self.fed = false;
        }
        const pos = m.state.pos;
        const pending = history[history.len - 1];
        var n: usize = 0;
        while (n < @min(out.len, self.sib_len)) : (n += 1) {
            var tok: u32 = undefined;
            if (n == 0) {
                tok = self.runnerUp(pending, pos) catch break;
            } else {
                const h: ?[]const f32 = if (m.chainOn()) null else m.hidden() catch break;
                tok = self.next(h, out[n - 1], pos + n, self.conf.len) catch break;
            }
            self.fed = true;
            out[n] = tok;
        }
        if (!self.fed) return 0;
        m.truncate(pos + 1) catch @panic("mtp truncate: invalid position"); // keep only the teacher-forced entry
        self.drafted = true;
        return n;
    }

    /// The runner-up of the first entry's logits (pending at pos, as propose made it),
    /// over the draft vocabulary when there is one. NaN never wins, as in sampler.argmax.
    fn runnerUp(self: *MtpDrafter, pending: u32, pos: usize) !u32 {
        const lg = try self.mtp.draftLogits(self.hidden, pending, pos);
        const top: usize = sampler.argmax(lg);
        var second: ?usize = null;
        var val: f32 = -std.math.inf(f32);
        for (lg, 0..) |v, i| {
            if (i == top or std.math.isNan(v)) continue;
            if (second == null or v > val) {
                second = i;
                val = v;
            }
        }
        const j = second orelse return error.NoRunnerUp;
        return if (self.mtp.vocab) |v| v[j] else @intCast(j);
    }

    /// The head's entries, those that wait included.
    pub fn entries(self: *const MtpDrafter) usize {
        return self.mtp.state.pos + self.late_t.items.len;
    }

    /// Whether accepted tokens wait for the next draft (the window must hold them beside a prompt's).
    fn joins(self: *const MtpDrafter) bool {
        if (self.mtp.dev != null or self.window < 2 * join_most) return false;
        return self.join orelse (@import("../experts/loading/small_ram/xtier.zig").filePages() != null);
    }

    /// The first draft after pending `token`, the waiting entries put in by the same pass. (Failed: no
    /// drafts until the next prompt, as flush.)
    fn joinedDraft(self: *MtpDrafter, token: u32) !u32 {
        errdefer self.stop();
        defer {
            self.late_h.clearRetainingCapacity();
            self.late_t.clearRetainingCapacity();
        }
        try self.late_h.appendSlice(self.alloc, self.hidden);
        try self.late_t.append(self.alloc, token);
        return self.pickOf(try self.mtp.draftBatch(self.late_h.items, self.late_t.items), 0);
    }

    /// The token of a draft's logits, its probability kept as conf[i].
    fn pickOf(self: *MtpDrafter, lg: []const f32, i: usize) u32 {
        const j = sampler.argmax(lg);
        if (i < self.conf.len) {
            self.conf[i] = topProb(lg, j);
            self.n_conf = i + 1;
        }
        return if (self.mtp.vocab) |v| v[j] else @intCast(j);
    }

    fn accept(ctx: *anyopaque, tokens: []const u32, streams: []const f32) void {
        const self: *MtpDrafter = @ptrCast(@alignCast(ctx));
        const m = self.mtp;
        const w = self.hidden.len;
        if (!self.ready or tokens.len == 0) return;
        self.seen.ensureUnusedCapacity(self.alloc, tokens.len) catch return self.stop();
        const join = self.joins() and tokens.len <= join_most;
        if (join and self.late_t.items.len + tokens.len > join_most and !self.flush()) return;
        if (join or (self.window > 0 and tokens.len >= self.late_min)) {
            self.wait(tokens, streams) catch return self.stop();
            @memcpy(self.hidden, streams[(tokens.len - 1) * w ..][0..w]);
            self.fed = false;
            m.roundDone(self.drafted);
            self.drafted = false;
            return;
        }
        if (!self.flush()) return;
        // the first token pairs with `hidden`, unless the cache starts here
        if (self.seen.items.len > self.base and !self.fed) m.feed(self.hidden, tokens[0], m.state.pos) catch return self.stop();
        m.feedBatch(streams[0 .. (tokens.len - 1) * w], tokens[1..]) catch return self.stop();
        @memcpy(self.hidden, streams[(tokens.len - 1) * w ..][0..w]);
        self.seen.appendSliceAssumeCapacity(tokens);
        self.fed = false;
        m.roundDone(self.drafted);
        self.drafted = false;
    }

    /// accept for a prompt's chunk: its entries wait, the newest `window` of them. Older ones
    /// are dropped with the cache before them, which then starts at a later base.
    fn wait(self: *MtpDrafter, tokens: []const u32, streams: []const f32) !void {
        const w = self.hidden.len;
        const old = self.seen.items.len;
        const first = old > self.base and !self.fed; // tokens[0] pairs with `hidden`
        const n = tokens.len - 1;
        if (n >= self.window) {
            self.late_h.clearRetainingCapacity();
            self.late_t.clearRetainingCapacity();
            try self.late_h.appendSlice(self.alloc, streams[(n - self.window) * w ..][0 .. self.window * w]);
            try self.late_t.appendSlice(self.alloc, tokens[tokens.len - self.window ..]);
        } else {
            const cut = (self.late_t.items.len + n + @intFromBool(first)) -| self.window;
            if (cut > 0) { // (never past what waits: n and the pair fit the window)
                const c = @min(cut, self.late_t.items.len);
                self.late_h.replaceRangeAssumeCapacity(0, c * w, &.{});
                self.late_t.replaceRangeAssumeCapacity(0, c, &.{});
            }
            if (first) {
                try self.late_h.appendSlice(self.alloc, self.hidden);
                try self.late_t.append(self.alloc, tokens[0]);
            }
            try self.late_h.appendSlice(self.alloc, streams[0 .. n * w]);
            try self.late_t.appendSlice(self.alloc, tokens[1..]);
            if (cut == 0) return self.seen.appendSliceAssumeCapacity(tokens);
        }
        self.mtp.reset();
        self.seen.appendSliceAssumeCapacity(tokens);
        self.base = self.seen.items.len - 1 - self.late_t.items.len;
    }

    /// The waiting entries into the cache. False: no drafts (stop).
    fn flush(self: *MtpDrafter) bool {
        const n = self.late_t.items.len;
        if (n == 0) return self.ready;
        self.mtp.feedBatch(self.late_h.items, self.late_t.items) catch self.stop();
        self.late_h.clearAndFree(self.alloc); // (8 MB at 256 entries)
        self.late_t.clearRetainingCapacity();
        return self.ready;
    }

    fn stop(self: *MtpDrafter) void {
        self.ready = false; // out of memory: no drafts until the next prompt rebuilds
        self.sib_ready = false;
    }
};

const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const Mtp = @import("../models/qwen4/mtp.zig").Mtp;
const sampler = @import("../text_generation/choosing_words/sampler.zig");

/// softmax(lg)[j] for j the argmax: 1 / sum of exp(l - lg[j]).
pub fn topProb(lg: []const f32, j: usize) f32 {
    const V = @Vector(16, f32);
    const top = lg[j];
    var acc: V = @splat(0);
    var i: usize = 0;
    while (i + 16 <= lg.len) : (i += 16) acc += @exp(@as(V, lg[i..][0..16].*) - @as(V, @splat(top)));
    var s = @reduce(.Add, acc);
    while (i < lg.len) : (i += 1) s += @exp(lg[i] - top);
    return if (s > 0 and std.math.isFinite(s)) 1 / s else 0;
}

test {
    _ = @import("spec_test.zig");
}
