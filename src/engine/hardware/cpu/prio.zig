//! Thread roles (docs/26 §5.3). Decode threads (step thread, pool workers) stay as they are.
//! Helpers get nice +10, background threads SCHED_IDLE. Call once at the top of a
//! dedicated thread: an unprivileged thread cannot undo it. Failures are ignored.
//! macOS has classes instead, and puts a thread without one on the slow cores when it likes: a
//! decode thread asks for the fast ones, one step below what the user touches (a pool is as slow
//! as its slowest thread, but the pointer must not wait for it). Asleep, a class costs nothing.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Role = enum(u8) { decode, helper, background };

pub const helper_nice = 10;

/// Apply `role` to the calling thread; false if it could not (no permission, not Linux).
pub fn set(role: Role) bool {
    if (@import("../../../operating_systems/host.zig").embedded) return true; // the host's priority is its own
    if (comptime builtin.os.tag.isDarwin()) return zinc_mac_role(@backingInt(role));
    if (role == .decode) return true; // nothing to change elsewhere
    if (builtin.os.tag != .linux) return false;
    return switch (role) {
        .decode => unreachable,
        .helper => niceAtLeast(helper_nice),
        .background => idle() or niceAtLeast(19),
    };
}

extern "c" fn zinc_mac_role(role: c_int) bool;
extern "c" fn zinc_mac_role_now() c_int;

/// Raise the calling thread's nice to `n` if lower; never lowers it (that needs privilege).
pub fn niceAtLeast(n: i32) bool {
    if (builtin.os.tag != .linux) return false;
    const tid: usize = @intCast(linux.gettid());
    const rc = linux.syscall2(.getpriority, 0, tid); // PRIO_PROCESS on a tid: that thread
    if (linux.errno(rc) != .SUCCESS) return false;
    const cur = 20 - @as(i32, @intCast(rc)); // the raw syscall returns 20 - nice
    if (cur >= n) return true;
    return linux.errno(linux.syscall3(.setpriority, 0, tid, @as(usize, @bitCast(@as(isize, n))))) == .SUCCESS;
}

/// SCHED_IDLE for the calling thread (allowed without privilege).
pub fn idle() bool {
    if (builtin.os.tag != .linux) return false;
    const attr: linux.sched_attr = .{ .policy = @backingInt(linux.SCHED.Mode.IDLE) };
    return linux.errno(linux.sched_setattr(0, &attr, 0)) == .SUCCESS;
}

/// The calling thread's nice, or null.
pub fn nice() ?i32 {
    if (builtin.os.tag != .linux) return null;
    const rc = linux.syscall2(.getpriority, 0, @as(usize, @intCast(linux.gettid())));
    return if (linux.errno(rc) == .SUCCESS) 20 - @as(i32, @intCast(rc)) else null;
}

test "roles apply on a scratch thread, or fail softly" {
    const T = struct {
        fn run(ok: *[3]bool, n: *?i32) void {
            ok[0] = set(.decode);
            ok[1] = set(.helper);
            n.* = nice();
            ok[2] = set(.background);
            _ = niceAtLeast(-5); // a decrease: refused or a no-op, never a crash
        }
    };
    var ok: [3]bool = undefined;
    var n: ?i32 = null;
    const th = try std.Thread.spawn(.{}, T.run, .{ &ok, &n });
    th.join();
    try std.testing.expect(ok[0]);
    if (builtin.os.tag != .linux) return;
    // under `nice -n 19` the thread is already above +10: true, nothing to raise
    if (ok[1]) try std.testing.expect(n.? >= helper_nice);
}

test "macOS: the class a role asks for is the thread's" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const T = struct {
        fn run(got: *[3]c_int) void {
            for ([_]Role{ .decode, .helper, .background }, got) |r, *g| g.* = if (set(r)) zinc_mac_role_now() else -2;
        }
    };
    var got: [3]c_int = undefined;
    const th = try std.Thread.spawn(.{}, T.run, .{&got});
    th.join();
    try std.testing.expectEqual([3]c_int{ 0, 1, 2 }, got);
}
