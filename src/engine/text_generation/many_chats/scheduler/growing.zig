//! Prompts that still grow while a tool runs, and their slots.
const std = @import("std");
const caller = @import("../../../tenant.zig");
pub const Snapshot = @import("../../../chats/snapshot.zig").Snapshot;
pub const decode = @import("../decode.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
const Scheduler = scheduler.Scheduler;

// park a grow ticket while its tool runs. The scheduler thread
// keeps fed prompt state consistent (history to t.fed) before releasing
// the slot; the streamer keeps appending to t.grow meanwhile.
// Non-blocking: callers include the streamer worker (mid-tool) and the
// prefiller's begin, neither of which may stall the tool; the flag is
// picked up on the scheduler's next tick (and prefillChunk skips a
// parked ticket as soon as the flag is set).
pub fn releaseGrow(s: *Scheduler, t: *Ticket) void {
    _ = s;
    t.take();
    defer t.lock.unlock();
    t.parked = true;
}

/// Re-admit a parked grow ticket (its fed prefix is preserved); blocks
/// until a slot is free, as admission normally would. Under one lock:
/// never parked -> already back; parked but the slot was never released
/// (parkGrows has not run) -> cancel the park, already back; released ->
/// want_back and wait for unparkGrows/beginParked to clear both flags.
pub fn reacquireGrow(s: *Scheduler, t: *Ticket) !void {
    t.take();
    if (!t.parked) {
        t.lock.unlock();
        return; // never parked, or beginParked already brought it back
    }
    if (!t.slot_released) {
        // the park never landed: cancel it here, so parkGrows (which
        // skips want_back) cannot strand the ticket mid-wait below
        t.parked = false;
        t.want_back = false;
        t.lock.unlock();
        return;
    }
    t.want_back = true;
    t.lock.unlock();
    const io = s.io;
    while (true) {
        t.take();
        const is_done = t.done;
        const back = !t.parked and !t.slot_released;
        const err = t.err;
        t.lock.unlock();
        if (is_done) return err orelse error.StreamRefused;
        if (back) return;
        std.Io.sleep(io, .fromMicroseconds(500), .awake) catch return error.StreamRefused;
    }
}

/// Scheduler thread: park every grow ticket the tool is about to run
/// (want_back false, parked true) and release its slot.
pub fn parkGrows(s: *Scheduler) void {
    for (s.active.items) |t| {
        if (!t.grow_mode) continue;
        t.take();
        const want = t.parked and !t.want_back and !t.slot_released;
        // claim the release here, under the lock: reacquireGrow/cancelGrow
        // in the gap below must see a truly parked ticket, not cancel a
        // park parkGrows is already carrying out (it would strand t with
        // rd == null on a freed slot)
        if (want) t.slot_released = true;
        t.lock.unlock();
        if (!want) continue;
        if (s.park_hook) |h| h.f(h.ctx);
        const ss = s.sessionOf(t.slot);
        if (!t.ended and t.fed > t.start) {
            // keep the fed prefix: history to t.fed, spans trimmed (as finish)
            var n: usize = 0;
            while (n < ss.st.spans.items.len and ss.st.spans.items[n].start < ss.st.pos) n += 1;
            ss.st.truncateSpans(n);
            ss.img_hashes.shrinkRetainingCapacity(@min(n, ss.img_hashes.items.len));
            ss.history.appendSlice(s.gpa, t.prompt[t.start..t.fed]) catch ss.forget();
        }
        const pd = @import("../../../prompt_processing/prefill_dev.zig");
        pd.dropKept(&ss.st); // as finish's retire: the slot's next owner must not inherit these
        pd.dropSel(&ss.st);
        pd.dropLent(&ss.st);
        pd.endBufs(&ss.st);
        pd.releaseLong(&ss.st);
        if (t.rd) |r| r.deinit(s.gpa);
        t.rd = null;
        if (s.marks.fetchRemove(t) != null) {}
        const slot = t.slot;
        s.slots.release(slot);
    }
}

/// Scheduler thread: re-admit parked grow tickets that want back, on a
/// slot holding their fed prefix if one is free (else any free slot:
/// the fed prefix travels in `owned`, so begin redoes reuse + redrives
/// `fed` from t.start over the new slot's state via the stash).
pub fn unparkGrows(s: *Scheduler) void {
    var i: usize = 0;
    while (i < s.active.items.len) {
        const t = s.active.items[i];
        t.take();
        const want = t.parked and t.want_back and t.slot_released;
        t.lock.unlock();
        if (!want) {
            i += 1;
            continue;
        }
        // cancelled (cancelGrow, a stop): retire it here, never re-admit it
        // onto a free slot (reuse would evict that slot's conversation) just
        // to finish it on the next line of tick
        if (t.cancel.load(.acquire)) {
            s.retireReleased(t); // its slot is free: finish() would touch another request's session
            s.done(t, error.ClientDisconnected);
            continue; // active shrank
        }
        caller.current = t.tenant;
        const slot = s.slots.pickIndex(t.prompt, t.images) catch |e| {
            if (e != error.AllBusy) { // only AllBusy retries: any other error ends it
                s.retireReleased(t); // its slot is free: finish() would touch another request's session
                s.done(t, e);
                continue; // active shrank
            }
            i += 1;
            continue;
        };
        _ = s.active.orderedRemove(i);
        s.beginParked(t, slot) catch |e| {
            s.sessionOf(slot).forget();
            s.slots.release(slot); // pickIndex marked it busy: retireReleased never frees it
            s.retireReleased(t);
            s.done(t, e);
        };
    }
}

pub fn beginParked(s: *Scheduler, t: *Ticket, slot: usize) !void {
    const ss = s.sessionOf(slot);
    if (ss.disk) |*d| d.saver = &s.saver;
    ss.st.dev = null;
    ss.prefixes = &s.cache;
    ss.images = t.images;
    defer ss.images = &.{};
    caller.current = t.tenant;
    defer caller.current = 0;
    const part = s.near(t.prompt);
    const r = try ss.reuse(t.prompt);
    s.claim(t);
    s.cache.trim(); // as at begin
    // the parked prefix was fed on the old slot: this slot's state is what reuse left
    // (below the reused end it is refed from there, past it nothing is fed twice)
    t.fed = r.start;
    _ = try ss.room(t.prompt.len, t.max_tokens);
    // the stash belongs to the old slot: a rollback must restore THIS
    // slot's reused end, not the old slot's state (finish() restores it)
    if (t.stash) |sn| {
        sn.deinit();
        s.gpa.destroy(sn);
        t.stash = null;
    }
    if (t.grow_mode) {
        const sn = try s.gpa.create(Snapshot);
        var inited = false;
        errdefer {
            if (inited) sn.deinit();
            s.gpa.destroy(sn);
        }
        sn.* = try Snapshot.init(s.gpa, &ss.st);
        inited = true;
        try sn.save(&ss.st);
        t.stash = sn;
        t.stash_img_n = @min(ss.img_hashes.items.len, sn.spans_len);
    }
    const opts = s.drafts.options(slot, ss);
    const stream_fed = if (opts) |o| o.drafter.accept != null and !o.drafter.taps else false;
    t.rd = try decode.Round.init(s.gpa, s.model, opts, stream_fed);
    if (opts) |o| { // as begin: the drafters see the reused prefix (the slot's may hold another conversation)
        const saved = s.drafts.enter(slot);
        defer s.drafts.leave(slot, saved);
        if (o.drafter.prompt) |p| p(o.drafter.ctx, t.prompt[0..r.start], r.kept);
        if (o.alt) |a| if (a.prompt) |p| p(a.ctx, t.prompt[0..r.start], r.kept);
    }
    t.slot = slot;
    t.start = r.start;
    t.exact = r.hit;
    t.reused = r.start;
    t.take();
    t.parked = false;
    t.want_back = false;
    t.slot_released = false;
    t.lock.unlock();
    try s.active.append(s.gpa, t);
    const mk = ss.marks(t.prompt, t.fed, part);
    if (mk[2] > 0) s.marks.put(s.gpa, t, mk) catch {};
}
