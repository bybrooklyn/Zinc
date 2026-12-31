//! The start of every chat, read before anybody asks.
const std = @import("std");
const caller = @import("../../../tenant.zig");
const kv_share = @import("../kv_share.zig");
const scheduler = @import("../scheduler.zig");
const Scheduler = scheduler.Scheduler;
pub const now = scheduler.now;
pub const Warmed = Scheduler.Warmed;

/// Have the state at the end of `prefix` in the prefix cache, pinned (Session.warm): done
/// in the scheduler's thread when it has nothing else to run. A newer prefix replaces
/// one still waiting.
pub fn warm(s: *Scheduler, prefix: []const u32) !void {
    const copy = try s.gpa.dupe(u32, prefix);
    s.lock.lockUncancelable(s.io);
    defer s.lock.unlock(s.io);
    if (s.warm_ids) |w| s.gpa.free(w);
    s.warm_ids = copy;
    s.kick();
}

/// The last warm's result (tests, /health).
pub fn lastWarm(s: *Scheduler) Warmed {
    s.lock.lockUncancelable(s.io);
    defer s.lock.unlock(s.io);
    return s.warmed;
}

/// The pending warm, on a free slot (false: none pending, or every slot busy).
pub fn runWarm(s: *Scheduler) bool {
    s.lock.lockUncancelable(s.io);
    const ids = s.warm_ids orelse {
        s.lock.unlock(s.io);
        return false;
    };
    s.warm_ids = null; // ours now; a newer one may come meanwhile
    s.lock.unlock(s.io);
    defer s.gpa.free(ids);
    var r: Warmed = .{ .tokens = ids.len };
    if (ids.len < s.cache.min_len) { // too short to keep (Session.warm): leave the slots be
        r.err = error.PrefixTooShort;
        s.setWarmed(r);
        return true;
    }
    if (s.cache.pin(ids)) { // held already: no slot needed
        r.how = .held;
        s.setWarmed(r);
        return true;
    }
    caller.current = 0; // the owner's own
    const slot = s.slots.pickIndex(ids, &.{}) catch |e| {
        if (e == error.AllBusy) return s.putBack(ids);
        r.err = e;
        s.setWarmed(r);
        return true;
    };
    const ss = s.sessionOf(slot);
    ss.st.dev = null; // as begin()
    ss.prefixes = &s.cache;
    // the pinned prefix outranks idle conversations (design 2.4): room for it first
    // (warm forgets the slot's state anyway)
    ss.forget();
    _ = kv_share.settle(s, slot, null, ids.len);
    defer ss.st.charge = 0;
    const t0 = now(s.io);
    if (s.bd) |*b| b.quiesce() catch |e| {
        r.err = e;
    };
    if (r.err == null) {
        if (ss.warm(ids)) |how| {
            r.how = how;
        } else |e| {
            r.err = e;
            ss.forget();
        }
    }
    r.ms = (now(s.io) - t0) / std.time.ns_per_ms;
    s.slots.release(slot);
    s.setWarmed(r);
    return true;
}

/// Back in the queue unless a newer one is there (a copy: the caller frees `ids`).
pub fn putBack(s: *Scheduler, ids: []const u32) bool {
    const copy = s.gpa.dupe(u32, ids) catch return false;
    s.lock.lockUncancelable(s.io);
    defer s.lock.unlock(s.io);
    if (s.warm_ids == null) s.warm_ids = copy else s.gpa.free(copy);
    return false;
}

pub fn setWarmed(s: *Scheduler, r: Warmed) void {
    s.lock.lockUncancelable(s.io);
    defer s.lock.unlock(s.io);
    s.warmed = r;
}
