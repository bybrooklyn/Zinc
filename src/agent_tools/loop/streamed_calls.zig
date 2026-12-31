//! Tool calls whose results are read while they still come.
const std = @import("std");
const tool = @import("../tool.zig");
const approvals = @import("../permissions/approvals.zig");
const loop = @import("../loop.zig");
const Prefiller = loop.Prefiller;
pub const Env = loop.Env;
pub const Seg = loop.Seg;

/// One call's streaming prefill: buffers emitted bytes, tokenizes the stable
/// prefix, hands it to the driver. Begun lazily on a worker thread at the
/// first byte; the tool thread only buffers. All buffers are c_allocator
/// (the worker uses them once the tool thread returns) and freed in `deinit`.
/// `ids` is everything committed (worker only); `bytes`/`at` track emitted /
/// committed bytes. On any doubt `bad` is set and the caller rolls back.
pub const Streamer = struct {
    ca: std.mem.Allocator = std.heap.c_allocator,
    env: Env,
    pf: Prefiller,
    ids: std.ArrayList(u32) = .empty,
    history: []const u32,
    header: []const Seg,
    prev: ?*Streamer,
    lock: std.atomic.Mutex = .unlocked,
    bytes: std.ArrayList(u8) = .empty,
    at: usize = 0,
    err: ?anyerror = null,
    bad: bool = false,
    done: bool = false,
    started: bool = false,
    refused: bool = false,
    th: ?std.Thread = null,
    trailer: []const Seg = &.{.{ .text = "\n<|im_end|>\n", .special = true }},

    pub fn init(env: Env, history: []const u32, header: []const Seg, prev: ?*Streamer, scratch: std.mem.Allocator) !*Streamer {
        const s = try scratch.create(Streamer);
        s.* = .{ .env = env, .pf = env.prefill.?, .history = history, .header = header, .prev = prev };
        return s;
    }

    /// Free every c_allocator buffer (never the struct: it lives in the arena).
    pub fn deinit(s: *Streamer) void {
        s.ids.deinit(s.ca);
        s.bytes.deinit(s.ca);
    }

    fn take(s: *Streamer) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn put(ctx: *anyopaque, bytes: []const u8) void {
        const s: *Streamer = @ptrCast(@alignCast(ctx));
        s.take();
        defer s.lock.unlock();
        if (s.bad or s.done or s.refused or s.err != null) return;
        s.bytes.appendSlice(s.ca, bytes) catch {
            s.bad = true;
            return;
        };
        if (s.th == null) {
            s.th = std.Thread.spawn(.{}, work, .{s}) catch null;
            if (s.th == null) s.bad = true;
        }
    }

    fn work(s: *Streamer) void {
        while (true) {
            s.take();
            const bad = s.bad;
            const done = s.done;
            const failed = s.err != null;
            const started = s.started;
            const has = s.bytes.items.len > 0;
            s.lock.unlock();
            if (bad or failed) return;
            if (!started) {
                if (has or done) {
                    s.begin() catch |e| {
                        s.take();
                        s.refused = true;
                        s.err = e;
                        s.lock.unlock();
                        return;
                    };
                } else {
                    approvals.sleepMs(1);
                    continue;
                }
            }
            s.take();
            const at_before = s.at;
            s.lock.unlock();
            s.drain() catch |e| {
                s.take();
                if (s.err == null) s.err = e;
                s.lock.unlock();
                return;
            };
            if (done) return;
            s.take();
            const moved = s.at != at_before; // the last piece is never committed: waiting bytes alone are not progress
            const done2 = s.done;
            s.lock.unlock();
            if (!moved and !done2) approvals.sleepMs(1);
        }
    }

    pub fn begin(s: *Streamer) !void {
        const a = s.ca;
        // chaining: a finished prev already committed its tokens; begin from
        // those. A rolled-back prev is null: base is the history.
        const base: []const u32 = if (s.prev) |p| p.ids.items else s.history;
        try s.pf.beginNb(a, base, s.header);
        s.ids.clearRetainingCapacity();
        try s.ids.appendSlice(a, base);
        const h = try s.env.tok.encodeSegments(a, s.header);
        defer a.free(h);
        try s.ids.appendSlice(a, h);
        s.take();
        s.started = true;
        s.lock.unlock();
    }

    /// Stable prefix of what has arrived, capped at max_result bytes of the
    /// text committed so far (never the uncommitted tail).
    fn drain(s: *Streamer) !void {
        while (true) {
            s.take();
            if (s.bad or s.err != null) {
                s.lock.unlock();
                return;
            }
            const snap = s.ca.dupe(u8, s.bytes.items[s.at..]) catch |e| {
                s.lock.unlock(); // the caller takes it again
                return e;
            };
            const at0 = s.at;
            s.lock.unlock();
            defer s.ca.free(snap);
            const room = s.env.tenv.max_result -| at0;
            const cap = @min(tool.capBytes(snap, room), snap.len);
            if (cap == 0) return;
            const r = try s.env.tok.encodeStable(s.ca, 0, snap[0..cap]);
            defer s.ca.free(r.ids);
            if (r.ids.len == 0) return;
            try s.pf.feed(s.pf.ctx, s.ca, r.ids);
            try s.ids.appendSlice(s.ca, r.ids);
            s.take();
            s.at += r.end;
            s.lock.unlock();
        }
    }

    /// Join the worker (every path). True when a refused begin fed nothing.
    pub fn join(s: *Streamer) bool {
        s.take();
        s.done = true;
        s.lock.unlock();
        if (s.th) |t| t.join();
        s.th = null;
        s.take();
        defer s.lock.unlock();
        return s.refused and !s.started;
    }

    pub fn finish(s: *Streamer, text: []const u8, max_result: usize) void {
        if (s.join()) return;
        s.take();
        const was_begun = s.started;
        const failed = s.bad or s.err != null;
        const emitted = s.bytes.items;
        s.lock.unlock();
        if (!was_begun) return;
        if (failed) {
            s.fail();
            return;
        }
        const cap = tool.capBytes(text, max_result);
        const shown = text[0..cap];
        if (!std.mem.startsWith(u8, shown, emitted) or emitted.len > shown.len) {
            s.fail();
            return;
        }
        s.drain() catch {
            s.fail();
            return;
        };
        // one feed: the tail and the clip note tokenize as one segment, as
        // the next step encodes them, so the session state can be reused
        if (s.at < text.len) {
            s.feedTail(text[s.at..]) catch {
                s.fail();
                return;
            };
        }
        s.pf.finish(s.pf.ctx, s.ca, s.trailer) catch {
            s.fail();
            return;
        };
        const tr = s.env.tok.encodeSegments(s.ca, s.trailer) catch {
            s.fail();
            return;
        };
        defer s.ca.free(tr);
        s.ids.appendSlice(s.ca, tr) catch {
            s.fail();
            return;
        };
    }

    pub fn isBad(s: *Streamer) bool {
        s.take();
        defer s.lock.unlock();
        return s.bad or (s.err != null and s.started);
    }

    pub fn began(s: *Streamer) bool {
        s.take();
        defer s.lock.unlock();
        return s.started;
    }

    fn fail(s: *Streamer) void {
        s.take();
        s.bad = true;
        s.lock.unlock();
    }

    fn feedTail(s: *Streamer, chunk: []const u8) !void {
        const tail = try s.env.tok.encodeOrdinary(s.ca, chunk);
        defer s.ca.free(tail);
        try s.pf.feed(s.pf.ctx, s.ca, tail);
        try s.ids.appendSlice(s.ca, tail);
        s.take();
        s.at += chunk.len;
        s.lock.unlock();
    }
};

pub fn freeStreamers(pending: *?*Streamer) void {
    var cur = pending.*;
    while (cur) |s| {
        const prev = s.prev;
        _ = s.join(); // never free buffers under a running worker thread
        s.deinit();
        cur = prev;
    }
    pending.* = null;
}

pub const StreamCtx = struct { history: []const u32, pending: *?*Streamer };
