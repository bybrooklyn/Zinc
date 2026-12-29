//! Who gets the model next: one request after the other, in the order they came, or a seat in a slot.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const request_cancel = @import("status/request_cancel.zig");
const http = @import("http.zig");
const ServerConfig = http.ServerConfig;
const nowMs = http.nowMs;
const checkConnection = http.checkConnection;

/// The model for a turn outside the /v1 chat routes (agent.chatTurn); unlockModel after.
pub fn lockModel(cfg: ServerConfig, fd: libc.fd_t) !void {
    if (cfg.io == null) return;
    switch (waitForModel(cfg, fd)) {
        .locked => {},
        .gone, .cancelled => return error.ClientDisconnected,
        .timeout => return error.Busy,
        .shutdown => return error.ShuttingDown,
    }
}

pub fn unlockModel(cfg: ServerConfig) void {
    if (cfg.io == null) return;
    if (cfg.scheduler) |s| s.unseat() else http.model_lock.unlock(cfg.io.?);
}

/// Take model_lock (with a scheduler: a seat, one per slot) within the queue timeout; a
/// client that leaves while queued gives up its turn, a stop 503s it.
pub fn waitForModel(cfg: ServerConfig, fd: libc.fd_t) enum { locked, timeout, gone, cancelled, shutdown } {
    const io = cfg.io.?;
    _ = http.model_arrivals.fetchAdd(1, .monotonic);
    const deadline = nowMs() + cfg.queue_timeout_ms;
    var me: Waiter = .{};
    var queued = false;
    defer if (queued) {
        _ = http.model_waiters.fetchSub(1, .monotonic);
        leaveQueue(&me); // a no-op once seated
    };
    // first come, first served: only the oldest waiter asks for the model
    while (!takeModel(cfg, &me)) {
        if (!queued) {
            queued = true;
            _ = http.model_waiters.fetchAdd(1, .monotonic);
        }
        if (shutdown.requested()) return .shutdown;
        if (request_cancel.isCancelled()) return .cancelled;
        checkConnection(fd) catch return .gone;
        if (nowMs() >= deadline) return .timeout;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (request_cancel.isCancelled()) {
        if (cfg.scheduler) |s| s.unseat() else http.model_lock.unlock(io);
        return .cancelled;
    }
    return .locked;
}

/// A request queued for the model, oldest first (an intrusive list on the waiters' stacks).
const Waiter = struct { next: ?*Waiter = null, linked: bool = false };

var queue_lock: std.atomic.Mutex = .unlocked;

var queue_head: ?*Waiter = null;

var queue_tail: ?*Waiter = null;

fn takeModel(cfg: ServerConfig, me: *Waiter) bool {
    while (!queue_lock.tryLock()) std.atomic.spinLoopHint();
    defer queue_lock.unlock();
    if (!me.linked) {
        if (queue_head != null) return enqueue(me); // others wait: line up behind them
        if (tryTake(cfg)) return true;
        return enqueue(me);
    }
    if (queue_head != me or !tryTake(cfg)) return false;
    unlink(me);
    return true;
}

fn tryTake(cfg: ServerConfig) bool {
    return if (cfg.scheduler) |s| s.seat() else http.model_lock.tryLock();
}

fn enqueue(me: *Waiter) bool {
    me.linked = true;
    if (queue_tail) |t| t.next = me else queue_head = me;
    queue_tail = me;
    return false;
}

fn leaveQueue(me: *Waiter) void {
    while (!queue_lock.tryLock()) std.atomic.spinLoopHint();
    defer queue_lock.unlock();
    if (me.linked) unlink(me);
}

fn unlink(me: *Waiter) void {
    var prev: ?*Waiter = null;
    var at = queue_head;
    while (at) |w| : (at = w.next) {
        if (w != me) {
            prev = w;
            continue;
        }
        if (prev) |p| p.next = w.next else queue_head = w.next;
        if (queue_tail == w) queue_tail = prev;
        break;
    }
    me.linked = false;
    me.next = null;
}
