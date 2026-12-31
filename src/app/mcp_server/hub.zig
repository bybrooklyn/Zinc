//! The calls that run now, whatever way they came in: their progress for a client that asked for
//! it, their end when it no longer wants them, and what a cancelled one leaves behind. A
//! cancelled request gets no answer (the protocol says so), so the next one in that folder tells.
const std = @import("std");
const wire = @import("wire.zig");
const work = @import("work.zig");
const report = @import("report.zig");
const Ask = @import("tools.zig").Ask;
const Allocator = std.mem.Allocator;
const Flag = std.atomic.Value(bool);

/// Where a call's messages go. One at a time: `send` may be called from several threads.
pub const Out = struct {
    ctx: *anyopaque,
    send: *const fn (*anyopaque, []const u8) void,
    gone: ?*const fn (*anyopaque) bool = null, // the other side hung up
    beat: ?*const fn (*anyopaque) void = null, // nothing to say, but still there
};

const quick = 1 * std.time.ns_per_s; // something new, at most this often
const slow = 15 * std.time.ns_per_s; // the same again: a client may give up on a silent call

pub const Call = struct {
    ar: std.heap.ArenaAllocator, // the request lives in it
    hub: *Hub,
    req: wire.Request,
    ask: Ask,
    out: Out,
    env: work.Env,
    who: []const u8 = "",
    thread: ?std.Thread = null,
    stop: Flag = .init(false),
    done: Flag = .init(false),
    mu: std.Io.Mutex = .init, // for what follows
    over: bool = false, // the answer is out: nothing may follow it
    doing: [200]u8 = undefined,
    doing_n: usize = 0,
    fresh: bool = false,
    sent: i64 = 0,
    sent_n: u64 = 0,
    from: i64,

    fn of(ctx: *anyopaque) *Call {
        return @ptrCast(@alignCast(ctx));
    }

    fn gone(ctx: *anyopaque) bool {
        const c = of(ctx);
        if (c.stop.load(.acquire)) return true;
        const f = c.out.gone orelse return false;
        if (f(c.out.ctx)) c.stop.store(true, .release);
        return c.stop.load(.acquire);
    }

    fn says(ctx: *anyopaque, line: []const u8) void {
        const c = of(ctx);
        c.mu.lockUncancelable(c.hub.io);
        defer c.mu.unlock(c.hub.io);
        if (line.len > 0 and !std.mem.eql(u8, line, c.doing[0..c.doing_n])) {
            const n = @import("../../server/chat_history/conv_store.zig").utf8Cut(line, c.doing.len);
            @memcpy(c.doing[0..n], line[0..n]);
            c.doing_n = n;
            c.fresh = true;
        }
        const now = c.hub.now();
        if (c.over or c.stop.load(.acquire) or now - c.sent < @as(i64, if (c.fresh) quick else slow)) return;
        c.sent = now;
        c.fresh = false;
        const token = c.req.progress orelse return if (c.out.beat) |f| f(c.out.ctx);
        c.sent_n += 1;
        var ar: std.heap.ArenaAllocator = .init(c.hub.gpa);
        defer ar.deinit();
        const what = if (c.doing_n > 0) c.doing[0..c.doing_n] else "Thinking";
        const s = std.fmt.allocPrint(ar.allocator(), "{s} ({d} s)", .{ report.short(ar.allocator(), what, 200) catch return, @divTrunc(now - c.from, std.time.ns_per_s) }) catch return;
        c.out.send(c.out.ctx, wire.note(ar.allocator(), token, c.sent_n, s) catch return);
    }
};

pub const Hub = struct {
    gpa: Allocator,
    io: std.Io,
    max: usize = 8,
    mu: std.Io.Mutex = .init,
    calls: std.ArrayList(*Call) = .empty,
    left: std.ArrayList(Left) = .empty,

    const Left = struct { folder: []u8, text: []u8 };

    fn now(h: *const Hub) i64 {
        return @intCast(std.Io.Clock.awake.now(h.io).nanoseconds);
    }

    /// The call as one of those that run; it has the arena from here on. Null: there are too many.
    pub fn add(h: *Hub, ar: std.heap.ArenaAllocator, req: wire.Request, ask: Ask, out: Out, env: work.Env) Allocator.Error!?*Call {
        const c = try h.gpa.create(Call);
        errdefer h.gpa.destroy(c);
        c.* = .{ .ar = ar, .hub = h, .req = req, .ask = ask, .out = out, .env = env, .who = if (env.net) |n| n.who else "", .from = h.now() };
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        if (h.calls.items.len >= h.max) {
            h.gpa.destroy(c);
            return null;
        }
        try h.calls.append(h.gpa, c);
        return c;
    }

    /// Whether a request of this id runs for this side already.
    pub fn runs(h: *Hub, ctx: *anyopaque, id: std.json.Value) bool {
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        for (h.calls.items) |c| if (c.out.ctx == ctx and !c.done.load(.acquire) and wire.same(c.req.id, id)) return true;
        return false;
    }

    /// The client wants no answer any more. `ctx`: its connection; null: any of `who`'s, when only one fits.
    pub fn cancel(h: *Hub, ctx: ?*anyopaque, who: []const u8, id: std.json.Value) void {
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        var hit: ?*Call = null;
        for (h.calls.items) |c| if (!c.done.load(.acquire) and wire.same(c.req.id, id) and std.mem.eql(u8, c.who, who) and (ctx == null or c.out.ctx == ctx.?)) {
            if (hit != null) return;
            hit = c;
        };
        if (hit) |c| c.stop.store(true, .release);
    }

    /// Run it, on this thread, up to its answer.
    pub fn perform(h: *Hub, c: *Call) void {
        const a = c.ar.allocator();
        const s: ?[]const u8 = if (h.answer(a, c)) |x| x else |e| if (wire.fault(a, .{ .id = c.req.id, .code = .internal, .text = @errorName(e) })) |x| x else |_| null;
        h.ends(c, s);
    }

    /// Its answer goes out. Before that it counts as done: who has the answer may use its id again.
    fn ends(h: *Hub, c: *Call, s: ?[]const u8) void {
        c.mu.lockUncancelable(h.io);
        defer c.mu.unlock(h.io);
        c.over = true;
        c.done.store(true, .release);
        if (s) |x| if (!c.stop.load(.acquire)) c.out.send(c.out.ctx, x);
    }

    fn answer(h: *Hub, a: Allocator, c: *Call) !?[]const u8 {
        const got = try work.run(a, &c.env, c.ask, .{ .ctx = c, .gone = Call.gone, .says = Call.says });
        var r = switch (got) {
            .no => |why| return try wire.answer(a, &c.req, try report.refusal(a, why), false),
            .report => |r| r,
        };
        if (r.status == .cancelled) {
            try h.keep(a, &r);
            return null;
        }
        r.earlier = try h.tell(a, r.folder);
        return try wire.answer(a, &c.req, try report.fields(a, &r), false);
    }

    /// What a cancelled task had changed, named here and with the next answer from its folder.
    fn keep(h: *Hub, a: Allocator, r: *const report.Report) !void {
        if (r.files.len == 0 and r.also.len == 0) return;
        var s: std.ArrayList(u8) = .empty;
        try s.appendSlice(a, "An earlier task here was cancelled in the middle. Its files are as it left them: ");
        for (r.files, 0..) |f, i| try s.print(a, "{s}{s}", .{ if (i > 0) ", " else "", f.path });
        if (r.more_files > 0) try s.print(a, " and {d} more", .{r.more_files});
        for (r.also) |x| try s.print(a, "; {s}", .{x});
        try s.print(a, ". Its session: {s}.", .{r.session});
        if (!@import("builtin").is_test) std.debug.print("zinc: {s} Folder: {s}\n", .{ s.items, r.folder });
        const x: Left = .{ .folder = try h.gpa.dupe(u8, r.folder), .text = h.gpa.dupe(u8, s.items) catch |e| return e };
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        if (h.left.items.len == 64) h.free(h.left.orderedRemove(0));
        h.left.append(h.gpa, x) catch h.free(x);
    }

    fn tell(h: *Hub, a: Allocator, folder: []const u8) ![]const u8 {
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        var s: []const u8 = "";
        var i: usize = 0;
        while (i < h.left.items.len) if (std.mem.eql(u8, h.left.items[i].folder, folder)) {
            const x = h.left.orderedRemove(i);
            defer h.free(x);
            s = try std.mem.concat(a, u8, &.{ s, if (s.len > 0) "\n" else "", x.text });
        } else {
            i += 1;
        };
        return s;
    }

    fn free(h: *Hub, x: Left) void {
        h.gpa.free(x.folder);
        h.gpa.free(x.text);
    }

    pub fn remove(h: *Hub, c: *Call) void {
        h.mu.lockUncancelable(h.io);
        for (h.calls.items, 0..) |x, i| if (x == c) {
            _ = h.calls.swapRemove(i);
            break;
        };
        h.mu.unlock(h.io);
        c.ar.deinit();
        h.gpa.destroy(c);
    }

    /// Those with a thread of their own that ended: their memory back. How many still run.
    pub fn reap(h: *Hub) usize {
        while (true) {
            h.mu.lockUncancelable(h.io);
            const c = for (h.calls.items) |x| {
                if (x.thread != null and x.done.load(.acquire)) break x;
            } else null;
            const n = h.calls.items.len;
            h.mu.unlock(h.io);
            const x = c orelse return n;
            x.thread.?.join();
            h.remove(x);
        }
    }

    /// Everything ends: the steps that run are stopped, the files stay as they are. False: some
    /// did not end in time, and only the end of the process can end them.
    pub fn close(h: *Hub, ms: u64) bool {
        h.mu.lockUncancelable(h.io);
        for (h.calls.items) |c| c.stop.store(true, .release);
        h.mu.unlock(h.io);
        const end = h.now() + @as(i64, @intCast(ms)) * std.time.ns_per_ms;
        while (h.reap() > 0) {
            if (h.now() > end) return false;
            std.Io.sleep(h.io, .fromMilliseconds(10), .awake) catch {};
        }
        for (h.left.items) |x| h.free(x);
        h.left.deinit(h.gpa);
        h.calls.deinit(h.gpa);
        return true;
    }
};

test "mcp server: with its answer a request's id is free, and a cancel means the one that runs now" {
    const t = std.testing;
    var h: Hub = .{ .gpa = t.allocator, .io = t.io };
    defer h.calls.deinit(t.allocator);
    const Side = struct {
        h: *Hub,
        free: bool = false,
        fn send(ctx: *anyopaque, _: []const u8) void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.free = !x.h.runs(ctx, .{ .integer = 1 });
        }
    };
    var side: Side = .{ .h = &h };
    const out: Out = .{ .ctx = &side, .send = Side.send };
    const req: wire.Request = .{ .id = .{ .integer = 1 }, .method = "tools/call", .era = .modern };
    const one = (try h.add(.init(t.allocator), req, undefined, out, .{ .gpa = t.allocator, .io = t.io, .home = "" })).?;
    try t.expect(h.runs(&side, .{ .integer = 1 }));
    h.ends(one, "the answer");
    try t.expect(side.free);
    const two = (try h.add(.init(t.allocator), req, undefined, out, .{ .gpa = t.allocator, .io = t.io, .home = "" })).?; // the first is not cleared away yet
    h.cancel(&side, "", .{ .integer = 1 });
    try t.expect(two.stop.load(.acquire) and !one.stop.load(.acquire));
    h.remove(one);
    h.remove(two);
}
