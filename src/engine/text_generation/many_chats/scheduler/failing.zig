//! What happens when the card or a request fails.
const engine = @import("../../../models/qwen4/model.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
const Scheduler = scheduler.Scheduler;
const answered = Scheduler.answered;

pub fn fail(s: *Scheduler, t: *Ticket, e: anyerror) void {
    if (t.slot_released) { // parked: as finish, never touch the released slot
        s.retireReleased(t);
        return s.done(t, e);
    }
    const ss = s.sessionOf(t.slot);
    if (s.bd) |*b| b.drop(&ss.st);
    ss.forget();
    s.retire(t);
    s.done(t, e);
}

/// The device path failed: retire it (host from now on) and rewind t to its
/// chunk start so prefillChunk re-feeds the chunk on the host. The ticket's
/// `fed` is the chunk start (it only advances on success), and `forget()`
/// clears the half-advanced state (including any reused prefix, which the
/// prompt slice re-feeds from t.start). Returns false without a device path.
pub fn gpuRecover(s: *Scheduler, t: *Ticket, st: *engine.State, e: anyerror) bool {
    _ = st;
    const bd = s.bd orelse return false;
    bd.d.gpu.fail(e); // the real error, not a sync: GpuOom must not latch ctx_dead
    var b = bd;
    b.retireAll();
    s.bd = null; // before the free: /health reads it without the lock
    b.deinit();
    s.retireDevices();
    const ss = s.sessionOf(t.slot);
    ss.forget();
    t.fed = 0;
    t.start = 0;
    return true;
}

/// Detach the retired device trunk from every slot: host steps and the host
/// prefill must not take the device path (st.dev/st.trunk) or the per-matvec
/// GPU (st.gpu) again. The slots' states go back to the host (forgetting the
/// in-flight ones is the caller's job; here just the wiring).
pub fn retireDevices(s: *Scheduler) void {
    @import("../../../hardware/hal.zig").noteRetired(error.GpuSyncFailed); // /health says retired after the pointers go
    for (s.slots.sessions) |*x| if (x.*) |*ss| {
        ss.st.dev = null;
        ss.st.trunk = null;
        ss.st.gpu = null;
    };
    // the trunk now runs from host memory: the ledger's trunk RAM row says so
    @import("../../../experts/loading/offload.zig").noteHost(@import("../../../experts/loading/offload.zig").needed(s.model));
}

/// Retire a ticket whose slot was already released (parked): free its
/// own state only, never the (possibly re-owned) old slot's session.
pub fn retireReleased(s: *Scheduler, t: *Ticket) void {
    s.ended +%= 1;
    t.counts.deinit(s.gpa);
    if (t.guard) |*g| g.deinit(s.gpa);
    t.circle.deinit(s.gpa);
    for (s.active.items, 0..) |x, i| if (x == t) {
        _ = s.active.orderedRemove(i);
        break;
    };
    _ = s.marks.remove(t);
    if (t.replay.len > 0) s.gpa.free(t.replay);
    t.replay = &.{};
    if (t.rd) |r| r.deinit(s.gpa);
    t.rd = null;
    t.watch.deinit(s.gpa);
    if (t.grow_mode) {
        if (t.stash) |sn| {
            sn.deinit();
            s.gpa.destroy(sn);
            t.stash = null;
        }
        t.grow.deinit(s.gpa);
        t.owned.deinit(s.gpa);
    }
}

pub fn retire(s: *Scheduler, t: *Ticket) void {
    if (t.slot_released) return s.retireReleased(t); // parked: the slot is not ours to touch
    s.ended +%= 1;
    const pd = @import("../../../prompt_processing/prefill_dev.zig");
    pd.dropKept(&s.sessionOf(t.slot).st); // a prompt cut short
    pd.dropSel(&s.sessionOf(t.slot).st);
    pd.dropLent(&s.sessionOf(t.slot).st);
    pd.endBufs(&s.sessionOf(t.slot).st);
    pd.releaseLong(&s.sessionOf(t.slot).st);
    t.counts.deinit(s.gpa);
    if (t.guard) |*g| g.deinit(s.gpa);
    t.circle.deinit(s.gpa);
    for (s.active.items, 0..) |x, i| if (x == t) {
        _ = s.active.orderedRemove(i);
        break;
    };
    _ = s.marks.remove(t);
    if (t.replay.len > 0) s.gpa.free(t.replay);
    t.replay = &.{};
    if (t.rd) |r| r.deinit(s.gpa);
    t.rd = null;
    t.watch.deinit(s.gpa);
    if (t.grow_mode) {
        if (t.stash) |sn| {
            sn.deinit();
            s.gpa.destroy(sn);
            t.stash = null;
        }
        t.grow.deinit(s.gpa);
        t.owned.deinit(s.gpa);
    }
    if (!t.slot_released) {
        const ss = s.sessionOf(t.slot);
        if (ss.aside == .going and answered(t, ss)) ss.aside = .over;
        s.slots.release(t.slot);
    } // (parked: already free)
    t.slot_released = false;
}
