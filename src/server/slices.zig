//! Where a prompt's next slice ends (Scheduler.prefillChunk).
const std = @import("std");
const Scheduler = @import("scheduler.zig").Scheduler;
const Ticket = @import("lane.zig").Ticket;
const debug_env = @import("debug_env");
const pf_slice = @import("../engine/pf_slice.zig");
const pf_cut = @import("../engine/pf_cut.zig");
const prefill_dev = @import("../engine/prefill_dev.zig");

/// Tests; else ZINC_PF_EVEN.
pub var force: ?bool = null;
/// Tests: a slice's ms, for a card that is not there.
pub var cost: ?*const fn (usize) f64 = null;

/// The end of t's slice from t.fed: opts.chunk tokens beside decoding streams, else a few of
/// prefill's own chunks. whole: no more of the prompt is to come.
pub fn end(s: *Scheduler, t: *const Ticket, alone: bool, whole: bool) usize {
    const ss = s.sessionOf(t.slot);
    // alone: 4096-token chunks fit; a draft's are small, so a real request cuts in soon
    const per = if (alone and !t.spec) 8 * @max(1, ss.st.prefill_chunk) else @max(1, s.opts.chunk);
    const cuts: Cuts = .{ .s = s, .t = t, .per = per, .fixed = s.marks.get(@constCast(t)) orelse .{ 0, 0, 0 } };
    const usual = cuts.next(t.fed);
    if (!alone or !whole or t.spec or !(force orelse debug_env.pfEven()) or @import("../engine/exact.zig").on()) return usual;
    // even slices up to the next place that must end one; the cadence's are saved on the way
    if (!ss.savesInside()) return usual;
    var stop = t.prompt.len;
    for (cuts.fixed) |m| {
        if (m > t.fed) stop = @min(stop, m);
    }
    const rest = stop - t.fed;
    // the slice before this one was an even one: no longer ones now, their buffers would be made anew
    if (prefill_dev.keptCap(&ss.st)) |cap| if (cap < per and rest <= (rest + per - 1) / per * cap) return t.fed + @min(rest, cap);
    if (rest <= per or cost == null and !prefill_dev.oneChunk(s.model, &ss.st, per, rest - per)) return usual;
    const by: Cost = .{ .s = s, .t = t };
    var now: f64 = 0;
    var at = t.fed;
    while (at < stop) {
        const to = @min(stop, cuts.next(at));
        now += by.ms(to - at);
        at = to;
    }
    const n = pf_slice.even(rest, per, now, by);
    if (n == 0) return usual;
    taken += 1;
    return t.fed + n;
}

/// Slices made even so far (tests).
pub var taken: usize = 0;

const Cuts = struct {
    s: *Scheduler,
    t: *const Ticket,
    per: usize,
    fixed: [3]usize,

    fn next(c: *const Cuts, from: usize) usize {
        const t = c.t;
        const cut = c.s.sessionOf(t.slot).nextCut(t.prompt, from, c.fixed, if (t.images.len > 0) t.images[0].start else null);
        const to = from + pf_cut.next(t.prompt.len - from, c.per);
        return if (cut > from and cut < to) cut else to;
    }
};

const Cost = struct {
    s: *Scheduler,
    t: *const Ticket,

    pub fn ms(c: Cost, n: usize) f64 {
        return if (cost) |f| f(n) else prefill_dev.sliceMs(c.s.model, &c.s.sessionOf(c.t.slot).st, n);
    }
};
