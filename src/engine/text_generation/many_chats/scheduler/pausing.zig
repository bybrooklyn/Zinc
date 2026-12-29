//! Replies that pause when memory runs short, and go on.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("../../../models/qwen4/model.zig");
const kv_share = @import("../kv_share.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
const Scheduler = scheduler.Scheduler;
pub const now = scheduler.now;

/// The reply passed what was last checked: free RAM moves while it grows, so check
/// again and cut it where its KV no longer fits (finish "length"), never past RAM or
/// the --ram share. Idle conversations make room for its next stretch (Slots.makeRoom,
/// saved, as for a prompt; issue #73). At the first token, then every replyFloor()
/// tokens; budget never drops below produced. The next window is the reply's KV
/// reserved against the others (kv_share.charge); short of it, idle holders go first,
/// and a request alone is counted as today. When requests in flight hold its window,
/// the reply pauses instead of being cut (owner decision 12-12, e-pause-1): an older
/// request has priority whatever its state, and a progressing peer may free room by
/// ending. It resumes in resumePaused; the cut in setWindow's `.held` is only the
/// fallback when nothing else can progress (lane e-pause-2).
pub fn recheck(s: *Scheduler, t: *Ticket) void {
    // an older reply paused for room that can finish whole if t waits goes first: t's forward
    // window drops (charge skips paused), so the older looks again now. Else the recheck
    // order inside a step decided it, and the last resort cut t (e-pause-2 at 17 of 24).
    if (kv_share.yields(s, t)) {
        s.pauseFor(t);
        s.ended +%= 1;
        return;
    }
    s.makeRoomFor(t);
    const n = kv_share.next(s, t, s.windowEnd(t));
    if (n == .reach and rShrinks(s, t, n)) return s.pauseFor(t);
    if (n == .held and kv_share.othersActive(s, t.slot)) return s.pauseFor(t); // any peer may free room; cut only alone
    s.setWindow(t, n);
}

/// Whether a `.reach` window would shrink t's alone budget below what it already
/// produced a window for, while a peer still holds a slot (or its finished KV is
/// still live in the share): pause instead (e-pause-1). Alone with nothing left to
/// free, today's count applies.
pub fn rShrinks(s: *Scheduler, t: *const Ticket, n: kv_share.Next) bool {
    return switch (n) {
        .reach => |r| r -| t.prompt.len < t.budget and kv_share.peersLive(s, t.slot),
        .held => false,
    };
}

/// The slots' own budget: idle conversations make room for t's next stretch (#73).
pub fn makeRoomFor(s: *Scheduler, t: *const Ticket) void {
    const per = @max(1, engine.kv_room.startCost(s.model));
    _ = s.slots.makeRoom(t.slot, @min(t.mem_alone -| t.produced, @max(1, engine.kv_room.replyFloor())) * per, t.prompt.len +| t.produced); // its history now, as release() judges it
}

/// Where t's next reply window ends (prompt and reply tokens), toward its budget alone.
pub fn windowEnd(_: *Scheduler, t: *const Ticket) usize {
    return t.prompt.len +| @min(t.mem_alone, t.produced +| @max(1, engine.kv_room.replyFloor()));
}

/// After a check. `.reach`, today's count (alone): the budget follows it, and a cut
/// beside others before is undone. `.held` (requests in flight hold its window; only
/// resumePaused's fallback reaches it now): cut where it fits beside them for now, and
/// checked again at that point, so it runs on if room has come back by then
/// (review-b11 F3). Never below what it produced.
pub fn setWindow(s: *Scheduler, t: *Ticket, n: kv_share.Next) void {
    const floor = @max(1, engine.kv_room.replyFloor());
    const was = t.budget;
    t.mem_paused = false;
    t.mem_pause_since = 0;
    switch (n) {
        .reach => |r| {
            // a reply never loses its alone budget to a peer's held KV: pause (the
            // caller decides) rather than shrink; alone, today's count applies.
            t.mem_alone = @max(t.produced, @min(t.mem_alone, r -| t.prompt.len));
            t.budget = t.mem_alone;
            t.checked = t.produced +| floor;
        },
        .held => |r| {
            t.budget = @max(t.produced, @min(t.mem_alone, r -| t.prompt.len));
            t.checked = @min(t.produced +| floor, t.budget);
            if (t.budget < t.mem_alone) s.mem_cuts += 1;
        },
    }
    if (t.budget < was) s.ended +%= 1; // its reservation shrank: a waiting request looks again
}

pub fn pauseFor(s: *Scheduler, t: *Ticket) void {
    const at = now(s.io);
    if (!t.mem_paused) {
        s.mem_pauses += 1;
        t.mem_pause_since = at;
    }
    t.mem_paused = true;
    t.mem_epoch = s.ended;
    t.mem_tried = at;
    t.mem_ping = at;
}

/// Paused replies (recheck), oldest first: on again once their window is had. Looked
/// at when a request has ended (or each second); their clients get keep-alives meanwhile.
pub fn resumePaused(s: *Scheduler) void {
    var i: usize = 0;
    while (i < s.active.items.len) {
        if (!s.resumeOne(s.active.items[i])) i += 1; // else it ended: the next took its place
    }
}

/// resumePaused for t; true when it ended (cut where it stopped). A pause past
/// --queue-timeout (mem_wait_ms) ends cleanly as at max_tokens (e-pause-3): the
/// client has had keep-alives throughout, and a peer may now take the share.
pub fn resumeOne(s: *Scheduler, t: *Ticket) bool {
    if (!t.mem_paused or t.cancel.load(.acquire)) return false; // tick finishes a cancelled one
    const at = now(s.io);
    s.memPing(t, at);
    if (t.mem_pause_since != 0 and at -| t.mem_pause_since > s.opts.mem_wait_ms *| std.time.ns_per_ms) {
        s.mem_timeouts += 1;
        if (!builtin.is_test) std.debug.print("zn serve: a paused reply waited {d} s for memory: ended at {d} tokens, finish length\n", .{ (at -| t.mem_pause_since) / std.time.ns_per_s, t.produced });
        t.mem_paused = false;
        t.mem_pause_since = 0;
        t.truncated = true;
        s.finish(t);
        return true;
    }
    if (kv_share.yields(s, t)) return false; // the older resumes first (recheck)
    if (t.mem_epoch == s.ended and at -| t.mem_tried < std.time.ns_per_s) return false;
    t.mem_epoch = s.ended;
    t.mem_tried = at;
    s.makeRoomFor(t);
    const n = kv_share.next(s, t, s.windowEnd(t));
    // paused peers hold no forward window (kv_share.charge skips them), so a paused
    // reply beside only paused peers reaches as today's count; any progressing peer
    // may free room, so t waits for its end (bumping `ended`) rather than being cut.
    if (n == .held and kv_share.peerProgressing(s, t)) return false; // a peer may free room by ending
    if (n == .held and kv_share.older(s, t)) return false; // an older paused reply resumes first
    // rShrinks defers only while a peer can progress and free room; when all
    // are paused nothing frees it, so the oldest must run on (e-pause-2
    // below) instead of deferring forever (review r-pause-12).
    if (n == .reach and rShrinks(s, t, n) and !kv_share.allPaused(s)) return false;
    // e-pause-2: every running request paused and even the oldest cannot resume inside
    // the share. The oldest progresses past the share by at most one reply window in all
    // (never cut while a pause would do); the others resume as room returns when it ends.
    if ((n == .held or rShrinks(s, t, n)) and kv_share.allPaused(s) and !kv_share.older(s, t)) {
        const floor = @max(1, engine.kv_room.replyFloor());
        const want = @min(t.mem_alone, t.produced +| floor - t.mem_over);
        if (want > t.produced) {
            const over = @min(floor - t.mem_over, want - t.produced);
            s.mem_overruns += 1;
            if (!builtin.is_test) std.debug.print("zn serve: every reply paused for memory: the oldest (slot {d}, {d} tokens in) runs on {d} tokens past the KV share; the others stay paused\n", .{ t.slot, t.produced, over });
            t.mem_over += over;
            t.budget = want;
            t.checked = want;
            t.mem_paused = false;
            t.mem_pause_since = 0;
            s.ended +%= 1;
            return false;
        }
        // window overrun spent: cut the youngest paused peer (its pages free
        // room for the oldest to run on whole, as before e-pause-1/2 the
        // youngest was the one cut); with no younger paused peer, fall
        // through to the held cut (nothing can progress). Only t is cut
        // here, so a sole paused request still ends as today's alone count.
        if (kv_share.youngestPausedAfter(s, t)) |y| {
            y.mem_paused = false;
            y.budget = y.produced;
            y.checked = y.produced;
            if (y.budget < y.mem_alone) s.mem_cuts += 1;
            y.truncated = true;
            s.finish(y);
            s.ended +%= 1; // a paused peer may pass again now
            return false;
        }
    }
    s.ended +%= 1; // a waiting request may pass again
    s.setWindow(t, n);
    if (t.produced < t.budget) return false;
    t.truncated = true;
    s.finish(t);
    return true;
}
