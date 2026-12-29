//! The next word of a reply, chosen, checked and handed over.
const std = @import("std");
const sampler = @import("../../choosing_words/sampler.zig");
const repeat_guard = @import("../../choosing_words/repeat_guard.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
const Scheduler = scheduler.Scheduler;

/// Hand tok over to t's client; false when t ended there (a stop, or its budget).
pub fn emit(s: *Scheduler, t: *Ticket, tok: u32) bool {
    if (tok == s.model.cfg.eos_token_id or tok == t.stop_id) {
        s.finish(t);
        return false;
    }
    t.take();
    const ok = t.out.append(s.gpa, tok);
    t.lock.unlock();
    ok catch |e| {
        s.fail(t, e);
        return false;
    };
    t.produced += 1;
    s.sessionOf(t.slot).tokens_generated += 1;
    s.tokens += 1;
    const more = if (t.think) |*k| k.sent(tok) else true;
    if (more and t.produced >= t.checked and t.produced < t.mem_alone) s.recheck(t);
    if (more and (t.produced < t.budget or t.mem_paused)) return true;
    t.truncated = true;
    s.finish(t);
    return false;
}

/// emit, then end t if tok's text completes a stop string: tok is never fed, so the
/// history is what the client was given and its next turn reuses it.
/// With t.guard_repeat (harness and /v1 turns) the repeat guard is installed here, since
/// the scheduler path hands off before Session installs its own (lane.zig).
pub fn emitWatched(s: *Scheduler, t: *Ticket, tok: u32) bool {
    if (tok == s.model.cfg.eos_token_id or tok == t.stop_id) return s.emit(t, tok);
    if (!s.guardFeed(t, tok)) return false;
    if (!s.emit(t, tok)) return false;
    const hit = t.watch.hit(s.gpa, tok) catch |e| {
        s.fail(t, e);
        return false;
    };
    if (hit) s.finish(t);
    return !hit;
}

/// Feed tok to t's repeat guard (when t.guard_repeat): false, and t finished
/// looping, when the guard fires; the looping token is not handed over.
pub fn guardFeed(s: *Scheduler, t: *Ticket, tok: u32) bool {
    if (!t.guard_repeat) return true;
    if (tok == s.model.cfg.eos_token_id or tok == t.stop_id) return true;
    if (t.guard == null) {
        t.guard = repeat_guard.Guard.init(s.gpa, 0) catch null;
        if (t.guard) |*g| g.skip = t.guard_skip;
    }
    if (t.guard) |*g| if (g.feed(s.gpa, tok) catch false) {
        if (t.think) |*k| if (k.saying) { // only the thinking loops: that ends, and the reply goes on
            k.enough();
            g.deinit(s.gpa);
            t.guard = null;
            return true;
        };
        t.looping = true;
        s.finish(t);
        return false; // the looping token is not handed over
    };
    return true;
}

/// sampler.verify on t's row of logits (the allowed ids only, with an output set),
/// masked and advanced by t's grammar if any (as Session.walk; the row is overwritten).
pub fn verify(s: *Scheduler, t: *Ticket, row: []f32, draft: ?u32) !u32 {
    return s.verifyDrawn(t, row, draft, null);
}

/// verify where the drafter drew its guess for this position (spec.Dice): the check is
/// against that token and its q, not draft.
pub fn verifyDrawn(s: *Scheduler, t: *Ticket, row: []f32, draft: ?u32, drawn: ?sampler.Drawn) !u32 {
    if (t.think) |*k| if (k.forcing()) return s.choose(t, 0); // nothing to sample
    if (t.constraint) |c| if (c.apply(row, null) == 0) return t.stop_id orelse s.model.cfg.eos_token_id;
    const id = try s.sample(t, row, draft, drawn);
    try s.sound(row[id]);
    return s.choose(t, id);
}

/// The sampler takes any number before a NaN: a NaN chosen means the row had none.
pub fn sound(s: *Scheduler, logit: f32) !void {
    if (!std.math.isNan(logit)) return;
    if (s.watch) |*w| w.doubt = true; // is the card's memory still what it was?
    return error.BadLogits;
}

/// `id`, or what t's thinking cap puts in its place (the bridge, or the end where no answer has
/// room any more), is t's next token.
pub fn choose(s: *Scheduler, t: *Ticket, id: u32) !u32 {
    const eos = s.model.cfg.eos_token_id;
    if (t.think) |*k| if (k.open and !k.forcing() and (t.circle.feed(s.gpa, id) catch false)) k.enough();
    const got = if (t.think) |*k| k.take(id, id == eos or id == t.stop_id, t.budget) orelse {
        t.truncated = true;
        return t.stop_id orelse eos;
    } else id;
    try t.counts.add(s.gpa, got);
    if (t.constraint) |c| c.advance(got);
    return got;
}

pub fn sample(s: *Scheduler, t: *Ticket, row: []const f32, draft: ?u32, drawn: ?sampler.Drawn) !u32 {
    if (s.slots.settings.output) |o| {
        for (o.ids, o.logits) |id, *l| l.* = row[id];
        const at = if (draft) |id| std.sort.binarySearch(u32, o.ids, id, struct {
            fn order(key: u32, v: u32) std.math.Order {
                return std.math.order(key, v);
            }
        }.order) else null;
        const compact: ?u32 = if (at) |j| @intCast(j) else null;
        return o.ids[try sampler.verifyIds(s.gpa, o.logits, o.ids, t.params, &t.counts, compact, t.prng.random())];
    }
    // penalties in place (touched ids saved/restored): no full-row copy per token
    const mut: []f32 = @constCast(row);
    const saved = try sampler.penaliseRow(s.gpa, mut, t.params, &t.counts);
    defer {
        sampler.restoreRow(mut, saved);
        if (saved.len > 0) s.gpa.free(saved);
    }
    return if (drawn) |q| try sampler.verifySampled(s.gpa, row, t.params, q.x, q.ids, q.w, t.prng.random()) else try sampler.verifyPenalised(s.gpa, row, t.params, draft, t.prng.random());
}
