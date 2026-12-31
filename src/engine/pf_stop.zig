//! A piece of a prompt read on the processor can be given up between layers (Esc, a client that
//! left, shutdown): the recurrent state is copied before the piece and put back (snapshot.zig), so
//! the state is the last piece's end, as if this one had never begun.
const std = @import("std");
const debug_env = @import("debug_env");
const State = @import("models/qwen4/state.zig").State;
const Snapshot = @import("chats/snapshot.zig").Snapshot;

/// Shorter pieces are done before anyone waits for them (tests: 0).
pub var above: usize = 64;

pub const Undo = struct {
    snap: ?Snapshot = null,
    on: bool = false, // the piece at hand can be given up

    pub fn deinit(u: *Undo) void {
        if (u.snap) |*s| s.deinit();
    }

    /// Before a piece of n tokens. Without the memory for the copy it runs to its end.
    pub fn keep(u: *Undo, st: *State, n: usize) void {
        u.on = false;
        const h = st.chunk_hook orelse return;
        if (h.stop == null or n <= above or st.gdn_round != null or st.calib != null) return;
        if (u.snap == null) u.snap = Snapshot.init(st.allocator, st) catch return;
        u.snap.?.save(st) catch return;
        u.on = true;
    }

    /// Between layers: the request's word. To stop: the state goes back, and its error.
    pub fn look(u: *const Undo, st: *State, li: usize) !void {
        if (!u.on) return;
        const h = st.chunk_hook.?;
        h.stop.?(h.ctx) catch |e| {
            try u.snap.?.restore(st);
            if (debug_env.pfProf()) said(li);
            return e;
        };
    }
};

fn said(li: usize) void {
    var ts: std.c.timespec = undefined;
    if (@import("builtin").os.tag == .windows or std.c.clock_gettime(.REALTIME, &ts) != 0) return;
    std.debug.print("zn: a piece was given up at {d} ms, before layer {d}\n", .{ @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000), li });
}

test {
    _ = @import("pf_stop_test.zig");
}
