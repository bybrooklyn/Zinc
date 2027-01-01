//! ACP over stdin and stdout, one JSON-RPC message a line: the editor starts
//! this and talks to it. Nothing but protocol reaches the out file (run.zig sees
//! to that), and every log line goes to the log writer, which is stderr.
//!
//! The main thread reads; a prompt runs on its own thread, so while it runs the
//! client can still answer a permission question or cancel. One prompt at a
//! time: a second is refused plainly rather than queued behind a sink that can
//! ask only one question at a time.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const shutdown = @import("../../operating_systems/shutdown.zig");
const build_info = @import("build_info");
const wire = @import("wire.zig");
const work = @import("work.zig");
const turn = @import("../terminal_chat/turn.zig");
const asks = @import("../terminal_chat/permissions/asks.zig");
const panel = @import("../terminal_chat/screen/panel.zig");
const places = @import("../terminal_chat/permissions/places.zig");
const text = @import("../terminal_chat/screen/text.zig");
const picture = @import("../../agent_tools/files/picture.zig");
const cs = @import("../../server/chat_history/conv_store.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;
const eql = std.mem.eql;

const Side = struct {
    io: std.Io,
    fd: libc.fd_t,
    mu: std.Io.Mutex = .init,
    broken: std.atomic.Value(bool) = .init(false),

    fn send(ctx: *anyopaque, line: []const u8) void {
        const s: *Side = @ptrCast(@alignCast(ctx));
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        for ([_][]const u8{ line, "\n" }) |x| {
            var off: usize = 0;
            while (off < x.len and !s.broken.load(.acquire)) {
                const n = libc.write(s.fd, x[off..].ptr, x.len - off);
                if (n > 0) off += @intCast(n) else if (libc.errno(n) != .INTR) s.broken.store(true, .release);
            }
        }
    }
};

/// Stderr with a lock: the prompt thread writes the chat's notes there while
/// this thread may log a line of its own.
const LogWrap = struct {
    io: std.Io,
    base: *std.Io.Writer,
    mu: std.Io.Mutex = .init,
    w: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(x: *std.Io.Writer, d: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const t: *LogWrap = @fieldParentPtr("w", x);
        t.mu.lockUncancelable(t.io);
        defer t.mu.unlock(t.io);
        var n: usize = 0;
        for (d[0 .. d.len - 1]) |s| {
            try t.base.writeAll(s);
            n += s.len;
        }
        for (0..splat) |_| try t.base.writeAll(d[d.len - 1]);
        return n + d[d.len - 1].len * splat;
    }
};

const Session = struct {
    id: []const u8, // pool; the saved chat's id, so session/load finds it after a restart
    root: []const u8, // pool; the checked folder
    stored_id: []const u8, // pool, or the prompt thread's copy once a chat was shortened
    owned_stored: bool = false, // stored_id is the gpa's, to free (else it is the pool's)
    used: bool = false, // a prompt went into it (an unused one is taken off the drive at the end)
    active: ?*Active = null, // this thread only
};

const Active = struct {
    session: *Session,
    req_id: Value, // strings are this arena's
    text: []u8,
    ar: std.heap.ArenaAllocator,
    turn: *Turn,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
};

const Announced = struct {
    id: []const u8,
    title: []const u8,
    kind: []const u8,
    path: ?[]const u8 = null,
    old_text: ?[]const u8 = null,
    new_text: ?[]const u8 = null,
    unified: ?[]const u8 = null,
    started: bool = false,
};

const Turn = struct {
    serve: *Serve,
    session: *Session,
    active: *Active,
    mu: std.Io.Mutex = .init, // the announced calls and what a diff left behind
    last_what: []u8 = &.{},
    last_diff: []u8 = &.{},
    pend_path: ?[]u8 = null,
    pend_old: ?[]u8 = null,
    pend_new: ?[]u8 = null,
    announced: std.ArrayList(Announced) = .empty,
    seq: u64 = 0,

    fn deinit(t: *Turn) void {
        const a = t.serve.gpa;
        a.free(t.last_what);
        a.free(t.last_diff);
        freeOpt(a, t.pend_path);
        freeOpt(a, t.pend_old);
        freeOpt(a, t.pend_new);
        for (t.announced.items) |*x| freeAnn(a, x);
        t.announced.deinit(a);
    }
};

fn freeOpt(a: Allocator, s: ?[]const u8) void {
    if (s) |x| a.free(x);
}

fn freeAnn(a: Allocator, x: *Announced) void {
    a.free(x.id);
    a.free(x.title);
    a.free(x.kind);
    freeOpt(a, x.path);
    freeOpt(a, x.old_text);
    freeOpt(a, x.new_text);
    freeOpt(a, x.unified);
}

const Pending = struct {
    id: Value, // the name is the pool's
    session_id: []const u8,
    option_id: ?[]const u8 = null, // the pool's, once the client answered
    failed: bool = false, // an error, a cancellation, or an outcome that is no selection
};

const Serve = struct {
    gpa: Allocator,
    io: std.Io,
    env: work.Env,
    side: Side,
    pool: std.heap.ArenaAllocator,
    sessions: std.ArrayList(*Session) = .empty,
    initialized: bool = false,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    pending: ?Pending = null,
    next_req: u64 = 1,
    closed: std.atomic.Value(bool) = .init(false),
    active: ?*Active = null, // this thread only
};

const TextBody = struct { type: []const u8 = "text", text: []const u8 };
const Content = struct {
    type: []const u8, // "content" (with content), or "diff" (with path, oldText, newText)
    content: ?TextBody = null,
    path: ?[]const u8 = null,
    oldText: ?[]const u8 = null,
    newText: ?[]const u8 = null,

    // a diff's oldText is a string or null and is always there: null for a new file
    pub fn jsonStringify(c: Content, j: anytype) !void {
        try j.beginObject();
        try j.objectField("type");
        try j.write(c.type);
        if (eql(u8, c.type, "diff")) {
            try j.objectField("path");
            try j.write(c.path orelse "");
            try j.objectField("oldText");
            try j.write(c.oldText);
            try j.objectField("newText");
            try j.write(c.newText orelse "");
        } else if (c.content) |b| {
            try j.objectField("content");
            try j.write(b);
        }
        try j.endObject();
    }
};
const Location = struct { path: []const u8, line: ?u64 = null };
const CallBody = struct {
    toolCallId: []const u8,
    title: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    status: ?[]const u8 = null,
    content: ?[]const Content = null,
    locations: ?[]const Location = null,
    rawInput: ?Value = null,
};
const Update = struct {
    sessionUpdate: []const u8,
    toolCallId: ?[]const u8 = null,
    title: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    status: ?[]const u8 = null,
    content: ?[]const Content = null, // a tool call's content items
    chunk: ?TextBody = null, // a message chunk's one content block, written as "content"
    locations: ?[]const Location = null,
    rawInput: ?Value = null,

    pub fn jsonStringify(u: Update, j: anytype) !void {
        try j.beginObject();
        try j.objectField("sessionUpdate");
        try j.write(u.sessionUpdate);
        if (u.toolCallId) |v| {
            try j.objectField("toolCallId");
            try j.write(v);
        }
        if (u.title) |v| {
            try j.objectField("title");
            try j.write(v);
        }
        if (u.kind) |v| {
            try j.objectField("kind");
            try j.write(v);
        }
        if (u.status) |v| {
            try j.objectField("status");
            try j.write(v);
        }
        if (u.chunk) |b| {
            try j.objectField("content");
            try j.write(b);
        } else if (u.content) |items| {
            try j.objectField("content");
            try j.write(items);
        }
        if (u.locations) |v| {
            try j.objectField("locations");
            try j.write(v);
        }
        if (u.rawInput) |v| {
            try j.objectField("rawInput");
            try j.write(v);
        }
        try j.endObject();
    }
};
const Option = struct { optionId: []const u8, name: []const u8, kind: []const u8 };

fn clean(a: Allocator, s: []const u8) ![]u8 {
    const c = try text.utf8Clean(a, s);
    if (c.ptr == s.ptr) return try a.dupe(u8, c);
    return @constCast(c);
}

fn capClean(a: Allocator, s: []const u8, max: usize) ![]u8 {
    const c = try clean(a, s);
    if (c.len <= max) return c;
    defer a.free(c);
    return a.dupe(u8, c[0..cs.utf8Cut(c, max)]);
}

/// `s` as valid UTF-8, owned by `a` either way: a cleaned copy replaces `s` when one
/// had to be made (and `s` is freed then); a clean `s` is kept, as mutable.
fn cleanedOwned(a: Allocator, s: []const u8) ![]u8 {
    const c = try text.utf8Clean(a, s);
    if (c.ptr == s.ptr) return @constCast(c);
    a.free(s);
    return try a.dupe(u8, c);
}

fn sendJson(s: *Serve, v: anytype) void {
    const line = std.json.Stringify.valueAlloc(s.gpa, v, .{ .emit_null_optional_fields = false }) catch return;
    defer s.gpa.free(line);
    Side.send(&s.side, line);
}

fn notifyUpdate(s: *Serve, session_id: []const u8, update: Update) void {
    sendJson(s, .{
        .jsonrpc = "2.0",
        .method = "session/update",
        .params = .{ .sessionId = session_id, .update = update },
    });
}

fn sendFault(s: *Serve, a: Allocator, id: ?Value, code: wire.Code, msg: []const u8) void {
    const frame = wire.fault(a, .{ .id = id, .code = code, .text = msg }) catch return;
    Side.send(&s.side, frame);
}

fn sendResult(s: *Serve, a: Allocator, id: Value, result_: anytype) void {
    const raw = std.json.Stringify.valueAlloc(a, result_, .{}) catch return;
    const frame = wire.result(a, id, raw) catch return;
    Side.send(&s.side, frame);
}

fn findSession(s: *Serve, id: []const u8) ?*Session {
    for (s.sessions.items) |x| if (eql(u8, x.id, id)) return x;
    return null;
}

fn stopped(t: *Turn) bool {
    return t.active.cancelled.load(.acquire) or t.serve.closed.load(.acquire) or shutdown.requested();
}

/// Until `in` ends. False: a prompt did not stop in time.
pub fn serve(gpa: Allocator, env_in: work.Env, in: libc.fd_t, out: libc.fd_t) !bool {
    var wrap: LogWrap = .{ .io = env_in.io, .base = env_in.log };
    var env = env_in;
    env.log = &wrap.w;
    var s: Serve = .{
        .gpa = gpa,
        .io = env.io,
        .env = env,
        .side = .{ .io = env.io, .fd = out },
        .pool = .init(gpa),
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var skip = false;
    var buf: [64 << 10]u8 = undefined;
    while (!s.side.broken.load(.acquire) and !shutdown.requested()) {
        reapDone(&s);
        var p = [2]libc.pollfd{ .{ .fd = in, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 } };
        if (libc.poll(&p, 2, 200) <= 0 or p[0].revents == 0) continue;
        const n = libc.read(in, &buf, buf.len);
        if (n < 0 and libc.errno(n) == .INTR) continue;
        if (n <= 0) break;
        try got.appendSlice(gpa, buf[0..@intCast(n)]);
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, got.items, from, '\n')) |at| : (from = at + 1) {
            if (!skip) try take(&s, std.mem.trim(u8, got.items[from..at], " \t\r"));
            skip = false;
        }
        got.replaceRangeAssumeCapacity(0, from, &.{});
        if (got.items.len > wire.max_message) { // told once, at its start; the rest is not kept
            if (!skip) try take(&s, got.items);
            skip = true;
            got.clearRetainingCapacity();
        }
    }
    // the client is gone, or asked us to stop: no question waits any more
    s.closed.store(true, .release);
    s.mu.lockUncancelable(s.io);
    if (s.pending) |*p| p.failed = true;
    s.cond.broadcast(s.io);
    s.mu.unlock(s.io);
    if (s.active) |ac| ac.cancelled.store(true, .release);
    var all = true;
    if (s.active) |ac| {
        const end = nowNs(s.io) + 10 * std.time.ns_per_s;
        while (!ac.done.load(.acquire) and nowNs(s.io) < end) std.Io.sleep(s.io, .fromMilliseconds(10), .awake) catch break;
        if (ac.done.load(.acquire)) reapDone(&s) else all = false;
    }
    if (all) {
        const dir = cs.Store.defaultDir(gpa, s.io, env.home) catch "";
        defer if (dir.len > 0) gpa.free(dir);
        for (s.sessions.items) |x| if (!x.used and dir.len > 0) { // made and never spoken into: not a saved chat to show the user
            var store: cs.Store = .{ .io = s.io, .dir = dir };
            store.delete(gpa, x.stored_id) catch {};
        };
    }
    for (s.sessions.items) |x| {
        if (x.owned_stored) gpa.free(x.stored_id);
        gpa.destroy(x);
    }
    s.sessions.deinit(gpa);
    s.pool.deinit();
    return all;
}

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn reapDone(s: *Serve) void {
    const ac = s.active orelse return;
    if (!ac.done.load(.acquire)) return;
    if (ac.thread) |t| t.join();
    ac.thread = null;
    ac.session.active = null;
    s.active = null;
    ac.ar.deinit();
    s.gpa.destroy(ac.turn);
    s.gpa.destroy(ac);
}

fn take(s: *Serve, line: []const u8) !void {
    if (line.len == 0) return;
    var ar: std.heap.ArenaAllocator = .init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    switch (try wire.read(a, line)) {
        .fault => |f| sendFault(s, a, f.id, f.code, f.text),
        .notify => |n| handleNotify(s, a, n.method, n.params),
        .response => |r| deliver(s, r),
        .request => |r| handleRequest(s, a, &r),
    }
}

fn deliver(s: *Serve, r: anytype) void {
    s.mu.lockUncancelable(s.io);
    defer s.mu.unlock(s.io);
    const mine = s.pending orelse return;
    if (!wire.same(mine.id, r.id)) return;
    const p = &s.pending.?;
    if (r.faulted or r.result == null) {
        p.failed = true;
    } else {
        const res = r.result.?;
        const outcome = if (res == .object) res.object.get("outcome") else null;
        const kind = if (outcome) |o| if (o == .object) wire.str(o.object, "outcome") else null else null;
        const opt = if (outcome) |o| if (o == .object) wire.str(o.object, "optionId") else null else null;
        if (eql(u8, kind orelse "", "selected") and opt != null and !p.failed) {
            p.option_id = s.pool.allocator().dupe(u8, opt.?) catch null;
            if (p.option_id == null) p.failed = true;
        } else {
            p.failed = true; // "cancelled", or an outcome this sink does not take
        }
    }
    s.cond.broadcast(s.io);
}

fn handleNotify(s: *Serve, a: Allocator, method: []const u8, params: Obj) void {
    _ = a;
    if (eql(u8, method, "session/cancel")) {
        if (wire.str(params, "sessionId")) |id| if (findSession(s, id)) |x| cancelSession(s, x);
        return;
    }
    if (eql(u8, method, "notifications/cancelled")) {
        const rid = params.get("requestId") orelse return;
        if (rid != .integer and rid != .string and rid != .number_string) return;
        if (s.active) |ac| if (wire.same(ac.req_id, rid)) cancelSession(s, ac.session);
        return;
    }
    // another notification: nothing is due
}

fn cancelSession(s: *Serve, x: *Session) void {
    const ac = x.active orelse return;
    ac.cancelled.store(true, .release);
    s.mu.lockUncancelable(s.io);
    defer s.mu.unlock(s.io);
    if (s.pending) |*p| {
        if (eql(u8, p.session_id, x.id)) p.failed = true;
    }
    s.cond.broadcast(s.io);
}

fn refusedMcp(a: Allocator, params: Obj) ?[]const u8 {
    _ = a;
    const m = params.get("mcpServers") orelse return null; // absent: none were given
    if (m != .array) return "mcpServers has to be a list of MCP servers.";
    for (m.array.items) |sv| {
        if (sv != .object) return "an MCP server in mcpServers has to be an object.";
        const o = sv.object;
        if (wire.str(o, "url") != null) return "http and sse MCP servers are not supported by zinc acp yet (its mcpCapabilities say so): start the session without them";
        if (wire.str(o, "name") == null or wire.str(o, "command") == null) return "a stdio MCP server needs a name and a command.";
        if (o.get("args")) |av| if (av != .array) return "a stdio MCP server's args have to be a list.";
        if (o.get("env")) |ev| if (ev != .array) return "a stdio MCP server's env has to be a list of name and value objects.";
        return "mcpServers are not supported by zinc acp yet: start the session without them";
    }
    return null;
}

fn handleRequest(s: *Serve, a: Allocator, r: *const wire.Request) void {
    const m = r.method;
    if (eql(u8, m, "initialize")) {
        if (s.initialized) return sendFault(s, a, r.id, .request, "Already initialized: initialize is sent once.");
        const v = r.params.get("protocolVersion") orelse return sendFault(s, a, r.id, .params, "protocolVersion is missing: zinc acp speaks version 1.");
        if (v == .null) return sendFault(s, a, r.id, .params, "protocolVersion is missing: zinc acp speaks version 1.");
        // any other version, of any JSON kind, is unsupported: answer with our latest (1)
        // and let the client decide whether to go on, as the protocol's negotiation says
        s.initialized = true;
        return sendResult(s, a, r.id, .{
            .protocolVersion = 1,
            .agentCapabilities = .{
                .loadSession = true,
                .promptCapabilities = .{ .image = false, .audio = false, .embeddedContext = true },
                .mcpCapabilities = .{ .http = false, .sse = false },
            },
            .agentInfo = .{ .name = "zinc", .title = "Zinc", .version = build_info.version },
            .authMethods = @as([]const Value, &.{}),
        });
    }
    if (!s.initialized) return sendFault(s, a, r.id, .request, "Send initialize first.");
    if (eql(u8, m, "session/new")) return newSession(s, a, r);
    if (eql(u8, m, "session/load")) return loadSession(s, a, r);
    if (eql(u8, m, "session/prompt")) return prompt(s, a, r);
    if (eql(u8, m, "session/cancel")) {
        if (wire.str(r.params, "sessionId")) |id| if (findSession(s, id)) |x| cancelSession(s, x);
        return sendResult(s, a, r.id, .{});
    }
    sendFault(s, a, r.id, .method, "Method not found");
}

fn newSession(s: *Serve, a: Allocator, r: *const wire.Request) void {
    if (refusedMcp(a, r.params)) |why| return sendFault(s, a, r.id, .params, why);
    const cwd = wire.str(r.params, "cwd") orelse return sendFault(s, a, r.id, .params, "cwd is missing: give the session's folder as a full path.");
    var why: []const u8 = "";
    const root = (work.checkRoot(a, &s.env, cwd, &why) catch return sendFault(s, a, r.id, .internal, "Out of memory")) orelse return sendFault(s, a, r.id, .params, why);
    reapDone(s);
    var store: cs.Store = .{ .io = s.io, .dir = cs.Store.defaultDir(a, s.io, s.env.home) catch return sendFault(s, a, r.id, .internal, "No place to keep this session.") };
    const id = store.create(s.pool.allocator(), "") catch return sendFault(s, a, r.id, .internal, "This session could not be made.");
    const x = s.gpa.create(Session) catch {
        store.delete(s.gpa, id) catch {};
        return sendFault(s, a, r.id, .internal, "Out of memory");
    };
    x.* = .{ .id = id, .root = s.pool.allocator().dupe(u8, root) catch id, .stored_id = id };
    s.sessions.append(s.gpa, x) catch {
        store.delete(s.gpa, id) catch {};
        s.gpa.destroy(x);
        return sendFault(s, a, r.id, .internal, "Out of memory");
    };
    sendResult(s, a, r.id, .{ .sessionId = x.id });
}

fn loadSession(s: *Serve, a: Allocator, r: *const wire.Request) void {
    if (refusedMcp(a, r.params)) |why| return sendFault(s, a, r.id, .params, why);
    const id = wire.str(r.params, "sessionId") orelse return sendFault(s, a, r.id, .params, "sessionId is missing.");
    const cwd = wire.str(r.params, "cwd") orelse return sendFault(s, a, r.id, .params, "cwd is missing: give the session's folder as a full path.");
    var why: []const u8 = "";
    const root = (work.checkRoot(a, &s.env, cwd, &why) catch return sendFault(s, a, r.id, .internal, "Out of memory")) orelse return sendFault(s, a, r.id, .params, why);
    reapDone(s);
    var store: cs.Store = .{ .io = s.io, .dir = cs.Store.defaultDir(a, s.io, s.env.home) catch return sendFault(s, a, r.id, .internal, "No place to keep this session.") };
    var conv = store.load(s.gpa, id) catch return sendFault(s, a, r.id, .params, "There is no such session.");
    defer conv.deinit();
    const x = findSession(s, id) orelse blk: {
        const made = s.gpa.create(Session) catch return sendFault(s, a, r.id, .internal, "Out of memory");
        made.* = .{
            .id = s.pool.allocator().dupe(u8, id) catch return sendFault(s, a, r.id, .internal, "Out of memory"),
            .root = s.pool.allocator().dupe(u8, root) catch return sendFault(s, a, r.id, .internal, "Out of memory"),
            .stored_id = made.id,
            .used = true, // it is in the store: not this run's to take away
        };
        s.sessions.append(s.gpa, made) catch return sendFault(s, a, r.id, .internal, "Out of memory");
        break :blk made;
    };
    if (!eql(u8, x.root, root)) return sendFault(s, a, r.id, .params, "This session belongs to another folder.");
    if (x.active != null) return sendFault(s, a, r.id, .busy, "This session is working: it cannot be loaded now.");
    if (x.owned_stored) s.gpa.free(x.stored_id);
    x.owned_stored = false;
    x.stored_id = x.id;
    replay(s, a, x, &conv);
    sendResult(s, a, r.id, .{});
}

/// The saved chat as notifications, before the load's answer.
fn replay(s: *Serve, a: Allocator, x: *Session, conv: *cs.Conv) void {
    var n: usize = 0;
    for (conv.msgs.items) |mv| {
        if (mv != .object) continue;
        const o = mv.object;
        const role = wire.str(o, "role") orelse continue;
        const content = wire.str(o, "content") orelse "";
        if (eql(u8, role, "system")) continue;
        if (eql(u8, role, "user")) {
            if (o.get("aside") != null) continue;
            const body = std.mem.trimEnd(u8, content, " \t\r\n");
            if (body.len == 0) continue;
            chunk(s, a, x.id, "user_message_chunk", body);
        } else if (eql(u8, role, "assistant")) {
            if (wire.str(o, "reasoning")) |thought| if (thought.len > 0) chunk(s, a, x.id, "agent_thought_chunk", thought);
            if (content.len > 0) chunk(s, a, x.id, "agent_message_chunk", content);
            const tools = o.get("tools") orelse continue;
            if (tools != .array) continue;
            for (tools.array.items) |tv| {
                if (tv != .object) continue;
                const to = tv.object;
                const name = wire.str(to, "name") orelse "";
                var id_buf: [48]u8 = undefined;
                const call_id: []const u8 = blk: {
                    const got = wire.str(to, "id") orelse "";
                    if (got.len > 0) break :blk got;
                    n += 1;
                    break :blk std.fmt.bufPrint(&id_buf, "loaded-{d}", .{n}) catch "loaded";
                };
                const title = wire.str(to, "summary") orelse name;
                const shown = wire.str(to, "preview") orelse wire.str(to, "show") orelse title;
                const ok = if (to.get("ok")) |b| b != .bool or b.bool else true;
                const body = capClean(a, if (shown.len > 0) shown else title, 64 << 10) catch continue;
                defer a.free(body);
                const items = [_]Content{.{ .type = "content", .content = .{ .text = body } }};
                var path: ?[]const u8 = null;
                if (to.get("args")) |av| if (av == .object) if (wire.str(av.object, "path")) |p| {
                    path = absWithin(s, a, x, p);
                };
                const locs: []const Location = if (path) |p| &[_]Location{.{ .path = p }} else &.{};
                notifyUpdate(s, x.id, .{
                    .sessionUpdate = "tool_call",
                    .toolCallId = call_id,
                    .title = capClean(a, title, 300) catch title,
                    .kind = kindOf(name),
                    .status = if (ok) "completed" else "failed",
                    .content = &items,
                    .locations = if (locs.len > 0) locs else null,
                });
            }
        }
    }
}

fn chunk(s: *Serve, a: Allocator, session_id: []const u8, kind: []const u8, body: []const u8) void {
    const c = capClean(a, body, 1 << 20) catch return;
    defer a.free(c);
    notifyUpdate(s, session_id, .{ .sessionUpdate = kind, .chunk = .{ .text = c } });
}

fn prompt(s: *Serve, a: Allocator, r: *const wire.Request) void {
    const id = wire.str(r.params, "sessionId") orelse return sendFault(s, a, r.id, .params, "sessionId is missing.");
    const x = findSession(s, id) orelse return sendFault(s, a, r.id, .params, "There is no such session.");
    reapDone(s);
    if (x.active != null) return sendFault(s, a, r.id, .busy, "This session is working already.");
    if (s.active != null) return sendFault(s, a, r.id, .busy, "Another session is working: one prompt at a time.");
    var why: []const u8 = "";
    const body = (promptText(a, s, x, r.params, &why) catch return sendFault(s, a, r.id, .internal, "Out of memory")) orelse return sendFault(s, a, r.id, .params, why);
    const ac = s.gpa.create(Active) catch return sendFault(s, a, r.id, .internal, "Out of memory");
    errdefer s.gpa.destroy(ac);
    ac.* = .{
        .session = x,
        .req_id = r.id,
        .text = "",
        .ar = .init(s.gpa),
        .turn = undefined,
    };
    const aa = ac.ar.allocator();
    ac.text = aa.dupe(u8, body) catch return sendFault(s, a, r.id, .internal, "Out of memory");
    // the id's strings were the line's: keep our own copies in the prompt's arena
    ac.req_id = switch (r.id) {
        .string => |v| .{ .string = aa.dupe(u8, v) catch return sendFault(s, a, r.id, .internal, "Out of memory") },
        .number_string => |v| .{ .number_string = aa.dupe(u8, v) catch return sendFault(s, a, r.id, .internal, "Out of memory") },
        else => r.id,
    };
    const t = s.gpa.create(Turn) catch return sendFault(s, a, r.id, .internal, "Out of memory");
    errdefer s.gpa.destroy(t);
    t.* = .{ .serve = s, .session = x, .active = ac };
    ac.turn = t;
    x.active = ac;
    s.active = ac;
    ac.thread = std.Thread.spawn(.{}, perform, .{ac}) catch {
        x.active = null;
        s.active = null;
        t.deinit();
        s.gpa.destroy(t);
        ac.ar.deinit();
        s.gpa.destroy(ac);
        return sendFault(s, a, r.id, .internal, "No thread for this prompt.");
    };
}

fn perform(ac: *Active) void {
    const s = ac.turn.serve;
    const session = ac.session;
    chunk(s, ac.ar.allocator(), session.id, "user_message_chunk", ac.text);
    const outcome = work.run(ac.ar.allocator(), &s.env, session.root, session.stored_id, ac.text, turnSink(ac.turn)) catch |e| work.Outcome{ .stop = .failed, .why = @errorName(e) };
    if (outcome.stop != .failed or outcome.stored_id != null) session.used = true;
    if (outcome.stored_id) |id| {
        if (s.gpa.dupe(u8, id)) |own| {
            if (session.owned_stored) s.gpa.free(session.stored_id);
            session.stored_id = own; // read by this thread only until done; the next prompt waits for it
            session.owned_stored = true;
        } else |_| {}
    }
    if (outcome.plan.len > 0) {
        const PlanEntry = struct { content: []const u8, status: []const u8 = "pending", priority: []const u8 = "medium" };
        const entries = ac.ar.allocator().alloc(PlanEntry, outcome.plan.len) catch null;
        if (entries) |es| for (outcome.plan, es) |text_, *e| {
            e.* = .{ .content = text_ };
        };
        if (entries) |es| if (es.len > 0) sendJson(s, .{
            .jsonrpc = "2.0",
            .method = "session/update",
            .params = .{ .sessionId = session.id, .update = .{ .sessionUpdate = "plan", .entries = es } },
        });
    }
    if (outcome.stop == .failed) {
        const a = ac.ar.allocator();
        var msg_buf: [600]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "zinc: {s}", .{outcome.why}) catch "zinc: the reply failed";
        sendFault(s, a, ac.req_id, .internal, msg);
    } else {
        const a = ac.ar.allocator();
        sendResult(s, a, ac.req_id, .{ .stopReason = @tagName(outcome.stop) });
    }
    ac.turn.deinit();
    ac.done.store(true, .release);
}

/// The prompt's blocks as one message: its text, and the files it links, in order.
fn promptText(a: Allocator, s: *Serve, x: *Session, params: Obj, why: *[]const u8) !?[]const u8 {
    const blocks = params.get("prompt") orelse {
        why.* = "prompt is missing: a list of content blocks";
        return null;
    };
    if (blocks != .array) {
        why.* = "prompt has to be a list of content blocks";
        return null;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (blocks.array.items) |b| {
        if (b != .object) {
            why.* = "a prompt block is no object";
            return null;
        }
        const kind = wire.str(b.object, "type") orelse {
            why.* = "a prompt block has no type";
            return null;
        };
        var seg: []const u8 = "";
        if (eql(u8, kind, "text")) {
            seg = wire.str(b.object, "text") orelse {
                why.* = "a text block has no text";
                return null;
            };
        } else if (eql(u8, kind, "resource_link")) {
            const uri = wire.str(b.object, "uri") orelse {
                why.* = "a resource_link has no uri";
                return null;
            };
            seg = (try resourceLink(a, s, x, uri, why)) orelse return null;
        } else if (eql(u8, kind, "resource")) {
            const res = b.object.get("resource") orelse {
                why.* = "a resource block has no resource";
                return null;
            };
            if (res != .object) {
                why.* = "a resource has to be an object";
                return null;
            }
            if (wire.str(res.object, "blob")) |_| {
                why.* = "zinc acp takes no blob resources: give the file as a resource_link";
                return null;
            }
            const body = wire.str(res.object, "text") orelse {
                why.* = "a resource has no text";
                return null;
            };
            seg = if (wire.str(res.object, "uri")) |u| try std.fmt.allocPrint(a, "[{s}]\n{s}", .{ u[0..@min(u.len, 300)], body }) else body;
        } else {
            why.* = try std.fmt.allocPrint(a, "unsupported prompt block type '{s}': zinc acp takes text, resource and file resource_link blocks (image and audio are off in its capabilities)", .{kind[0..@min(kind.len, 60)]});
            return null;
        }
        if (seg.len == 0) continue;
        if (out.items.len > 0 and !std.mem.endsWith(u8, out.items, "\n")) try out.append(a, '\n');
        try out.appendSlice(a, seg);
    }
    if (std.mem.trim(u8, out.items, " \t\r\n").len == 0) {
        why.* = "the prompt is empty";
        return null;
    }
    return try out.toOwnedSlice(a);
}

fn fileUriPath(a: Allocator, uri: []const u8) ?[]u8 {
    var path: []const u8 = "";
    if (std.mem.startsWith(u8, uri, "file://")) {
        const rest = uri["file://".len..];
        if (std.mem.startsWith(u8, rest, "/")) {
            path = rest;
        } else {
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
            const host = rest[0..slash];
            if (host.len > 0 and !eql(u8, host, "localhost")) return null;
            path = rest[slash..];
        }
    } else if (std.mem.startsWith(u8, uri, "/")) {
        path = uri;
    } else return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < path.len) {
        if (path[i] == '%') {
            if (i + 2 >= path.len) return null;
            const hi = std.fmt.parseInt(u8, path[i + 1 .. i + 3], 16) catch return null;
            if (hi == 0) return null;
            out.append(a, hi) catch return null;
            i += 3;
        } else {
            out.append(a, path[i]) catch return null;
            i += 1;
        }
    }
    return out.items;
}

fn absWithin(s: *Serve, a: Allocator, x: *Session, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    const at: places.Places = .{ .io = s.io, .root = x.root, .home = "" };
    const real = at.real(a, x.root, path) catch return null;
    const r = real orelse return null;
    return if (places.within(r, x.root)) r else null;
}

fn resourceLink(a: Allocator, s: *Serve, x: *Session, uri: []const u8, why: *[]const u8) !?[]const u8 {
    const path = fileUriPath(a, uri) orelse {
        why.* = try std.fmt.allocPrint(a, "resource_link is not a file: {s}", .{uri[0..@min(uri.len, 200)]});
        return null;
    };
    const real = absWithin(s, a, x, path) orelse {
        why.* = try std.fmt.allocPrint(a, "resource_link {s} is not in this session's folder", .{uri[0..@min(uri.len, 200)]});
        return null;
    };
    const rel = std.mem.trimStart(u8, real[x.root.len..], "/");
    if (picture.named(rel)) {
        if (std.mem.indexOfAny(u8, rel, " \t\r\n") == null) return try std.fmt.allocPrint(a, "@{s}", .{rel});
        return try std.fmt.allocPrint(a, "[Picture file: {s} (a picture with a space in its name is not attached)]", .{rel});
    }
    const st = std.Io.Dir.cwd().statFile(s.io, real, .{}) catch {
        why.* = try std.fmt.allocPrint(a, "resource_link {s} cannot be read", .{rel});
        return null;
    };
    if (st.kind != .file) return try std.fmt.allocPrint(a, "[Resource link: {s} (not a file)]", .{rel});
    if (st.size > 512 << 10) return try std.fmt.allocPrint(a, "[File: {s} (too large to include: {d} bytes)]", .{ rel, st.size });
    const data = std.Io.Dir.cwd().readFileAlloc(s.io, real, a, .limited(512 << 10)) catch {
        why.* = try std.fmt.allocPrint(a, "resource_link {s} cannot be read", .{rel});
        return null;
    };
    if (!std.unicode.utf8ValidateSlice(data)) return try std.fmt.allocPrint(a, "[File: {s} (not text)]", .{rel});
    const body = try text.utf8Clean(a, data);
    return try std.fmt.allocPrint(a, "[File: {s}]\n{s}", .{ rel, body });
}

fn kindOf(name: []const u8) []const u8 {
    const n = if (eql(u8, name, turn.once)) "run_command" else name;
    if (eql(u8, n, "write_file") or eql(u8, n, "edit_file")) return "edit";
    if (eql(u8, n, "read_file")) return "read";
    if (eql(u8, n, "search")) return "search";
    if (eql(u8, n, "run_command") or eql(u8, n, "background")) return "execute";
    if (eql(u8, n, "fetch_url") or eql(u8, n, "web_search")) return "fetch";
    return "other";
}

fn turnSink(t: *Turn) turn.Sink {
    return .{
        .ctx = t,
        .thinking = onThinking,
        .text = onText,
        .stop = onStop,
        .again = onAgain,
        .tool_start = onToolStart,
        .tool = onTool,
        .diff = onDiff,
        .approve = onApprove,
        .denied = onDenied,
        .questions = onQuestions,
    };
}

fn cast(ctx: *anyopaque) *Turn {
    return @ptrCast(@alignCast(ctx));
}

fn onStop(ctx: *anyopaque) bool {
    return stopped(cast(ctx));
}

fn onAgain(_: *anyopaque, _: []const u8) anyerror!void {}

fn onThinking(ctx: *anyopaque, s_: []const u8) anyerror!void {
    chunkOf(cast(ctx), "agent_thought_chunk", s_);
}

fn onText(ctx: *anyopaque, s_: []const u8) anyerror!void {
    chunkOf(cast(ctx), "agent_message_chunk", s_);
}

fn chunkOf(t: *Turn, kind: []const u8, s_: []const u8) void {
    if (s_.len == 0) return;
    const c = capClean(t.serve.gpa, s_, 1 << 20) catch return;
    defer t.serve.gpa.free(c);
    notifyUpdate(t.serve, t.session.id, .{ .sessionUpdate = kind, .chunk = .{ .text = c } });
}

fn onToolStart(ctx: *anyopaque, line: []const u8) anyerror!void {
    const t = cast(ctx);
    t.mu.lockUncancelable(t.serve.io);
    defer t.mu.unlock(t.serve.io);
    for (t.announced.items) |*x| if (!x.started) {
        x.started = true;
        const title = capClean(t.serve.gpa, line, 200) catch return;
        defer t.serve.gpa.free(title);
        notifyUpdate(t.serve, t.session.id, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = x.id,
            .title = title,
            .status = "in_progress",
        });
        return;
    };
}

fn onDenied(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
    const t = cast(ctx);
    const w = t.serve.env.log;
    w.print("zinc acp: refused {f}: {f}\n", .{ text.safe(what[0..@min(what.len, 300)]), text.safe(why[0..@min(why.len, 500)]) }) catch {};
    w.flush() catch {};
}

fn onDiff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
    const t = cast(ctx);
    const a = t.serve.gpa;
    t.mu.lockUncancelable(t.serve.io);
    defer t.mu.unlock(t.serve.io);
    a.free(t.last_what);
    a.free(t.last_diff);
    t.last_what = a.dupe(u8, what) catch &.{};
    t.last_diff = a.dupe(u8, d) catch &.{};
    freeOpt(a, t.pend_path);
    freeOpt(a, t.pend_old);
    freeOpt(a, t.pend_new);
    t.pend_path = null;
    t.pend_old = null;
    t.pend_new = null;
    const rel = diffPath(what) orelse return;
    var scratch: std.heap.ArenaAllocator = .init(a); // what is read and made here is copied below
    defer scratch.deinit();
    const abs = absWithin(t.serve, scratch.allocator(), t.session, rel) orelse return;
    t.pend_path = a.dupe(u8, abs) catch return;
    // no file there yet: its old text is null in the diff, not ""; a file that cannot be
    // read at all leaves old and new unset, and the unified text stands as the content
    const found = std.Io.Dir.cwd().readFileAlloc(t.serve.io, abs, scratch.allocator(), .limited(4 << 20)) catch |e| blk: {
        if (e == error.FileNotFound) break :blk null;
        return;
    };
    const base: []const u8 = if (found) |b| b else "";
    const made = if (d.len > 0) applyUnified(scratch.allocator(), base, d) catch null else null;
    if (found) |b| t.pend_old = cleanedOwned(a, a.dupe(u8, b) catch return) catch return; // (it takes what it is given)
    if (made) |m| t.pend_new = cleanedOwned(a, a.dupe(u8, m) catch return) catch null;
}

fn diffPath(what: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Create ", "Change " }) |p| {
        if (std.mem.startsWith(u8, what, p)) {
            const rest = std.mem.trimEnd(u8, what[p.len..], " \t\r");
            const one = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
            return if (one.len > 0) one else null;
        }
    }
    return null;
}

/// The new text a unified diff (edit.zig's hunks) makes of the old one.
fn applyUnified(a: Allocator, before: []const u8, hunks: []const u8) error{ OutOfMemory, BadDiff }![]u8 {
    var lines: std.heap.ArenaAllocator = .init(a);
    defer lines.deinit();
    const old_lines = try @import("../../agent_tools/files/edit.zig").split(lines.allocator(), before);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var at: usize = 0; // in old_lines
    var it = std.mem.splitScalar(u8, hunks, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@ -")) {
            // "@@ -start[,count] +..."; a hunk that takes no old line goes in after `start`
            const end = std.mem.indexOfAnyPos(u8, line, 4, ", ") orelse return error.BadDiff;
            const start = std.fmt.parseInt(usize, line[4..end], 10) catch return error.BadDiff;
            const adds_only = std.mem.startsWith(u8, line[end..], ",0 ");
            const keep = if (adds_only) start else start -| 1;
            while (at < keep and at < old_lines.len) : (at += 1) {
                try out.appendSlice(a, old_lines[at]);
                try out.append(a, '\n');
            }
            continue;
        }
        switch (line[0]) {
            ' ' => {
                if (at >= old_lines.len or !std.mem.eql(u8, old_lines[at], line[1..])) return error.BadDiff;
                try out.appendSlice(a, old_lines[at]);
                try out.append(a, '\n');
                at += 1;
            },
            '-' => {
                if (at >= old_lines.len or !std.mem.eql(u8, old_lines[at], line[1..])) return error.BadDiff;
                at += 1;
            },
            '+' => {
                try out.appendSlice(a, line[1..]);
                try out.append(a, '\n');
            },
            '\\' => {},
            else => return error.BadDiff,
        }
    }
    while (at < old_lines.len) : (at += 1) {
        try out.appendSlice(a, old_lines[at]);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

fn dupOpt(a: Allocator, s: ?[]const u8) Allocator.Error!?[]u8 {
    if (s) |x| return try a.dupe(u8, x);
    return null;
}

/// Send the tool call, then the question, and wait for the client's answer.
/// The option id, in the pool's memory; null: cancelled, refused, or nobody there.
fn askClient(t: *Turn, params: anytype) Allocator.Error!?[]const u8 {
    const s = t.serve;
    const io = s.io;
    s.mu.lockUncancelable(io);
    while (s.pending != null and !stopped(t)) s.cond.waitUncancelable(io, &s.mu);
    if (stopped(t)) {
        s.mu.unlock(io);
        return null;
    }
    const num = s.next_req;
    s.next_req += 1;
    s.mu.unlock(io);
    // the gpa's, not the pool's: this thread and the reading thread both write
    const id_name = try std.fmt.allocPrint(s.gpa, "zinc-req-{d}", .{num});
    defer s.gpa.free(id_name);
    s.mu.lockUncancelable(io);
    if (stopped(t)) {
        s.mu.unlock(io);
        return null;
    }
    s.pending = .{ .id = .{ .string = id_name }, .session_id = t.session.id };
    s.mu.unlock(io);
    const id_json = try std.fmt.allocPrint(s.gpa, "\"{s}\"", .{id_name});
    defer s.gpa.free(id_json);
    const params_json = std.json.Stringify.valueAlloc(s.gpa, params, .{ .emit_null_optional_fields = false }) catch |e| {
        clearPending(s, id_name);
        return e;
    };
    defer s.gpa.free(params_json);
    const frame = wire.request(s.gpa, id_json, "session/request_permission", params_json) catch |e| {
        clearPending(s, id_name);
        return e;
    };
    defer s.gpa.free(frame);
    Side.send(&s.side, frame);
    s.mu.lockUncancelable(io);
    defer s.mu.unlock(io);
    while (true) {
        const p = s.pending orelse break;
        if (p.option_id != null or p.failed or s.closed.load(.acquire) or t.active.cancelled.load(.acquire)) break;
        s.cond.waitUncancelable(io, &s.mu);
    }
    // a failed or cancelled question (session/cancel, or the client answering cancelled)
    // wins over an answer that crossed it: nothing is allowed after a cancel
    const got = if (s.pending) |p| if (p.failed or stopped(t)) null else p.option_id else null;
    s.pending = null;
    s.cond.broadcast(io);
    return got;
}

fn clearPending(s: *Serve, id_name: []const u8) void {
    s.mu.lockUncancelable(s.io);
    defer s.mu.unlock(s.io);
    if (s.pending) |p| {
        if (p.id == .string and eql(u8, p.id.string, id_name)) {
            s.pending = null;
            s.cond.broadcast(s.io);
        }
    }
}

fn contentOf(a: Allocator, ann: *const Announced, fallback: ?[]const u8) Allocator.Error!?[]const Content {
    if (ann.path != null and ann.new_text != null) {
        const items = try a.alloc(Content, 1);
        items[0] = .{ .type = "diff", .path = ann.path.?, .oldText = ann.old_text, .newText = ann.new_text.? };
        return items;
    }
    const body = if (ann.unified) |u| if (u.len > 0) u else fallback else fallback;
    const text_ = body orelse return null;
    if (text_.len == 0) return null;
    const items = try a.alloc(Content, 1);
    items[0] = .{ .type = "content", .content = .{ .text = text_ } };
    return items;
}

fn onApprove(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
    const t = cast(ctx);
    const s = t.serve;
    const a = s.gpa;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const ours_ = eql(u8, conv, turn.ours);
    var own_path: []const u8 = "";
    var raw: ?Value = null;
    if (ours_) {
        const say = std.json.parseFromSliceLeaky(asks.Say, aa, args, .{ .ignore_unknown_fields = true }) catch asks.Say{};
        own_path = say.path;
    } else {
        raw = std.json.parseFromSliceLeaky(Value, aa, args, .{}) catch null;
    }
    var asked: asks.Asked = undefined;
    var ann: Announced = undefined;
    var content: ?[]const Content = null;
    var locs: ?[]const Location = null;
    defer if (content) |c| a.free(c);
    defer if (locs) |c| a.free(c);
    {
        t.mu.lockUncancelable(s.io);
        defer t.mu.unlock(s.io);
        const about: []const u8 = if (t.last_diff.len == 0) t.last_what else "";
        asked = asks.of(aa, name, args, ours_, about, 80) catch return "deny";
        // the call as the editor will show it, before the question is sent
        const path = blk: {
            if (t.pend_path) |p| break :blk p;
            if (own_path.len > 0) {
                if (absWithin(s, aa, t.session, own_path)) |p| break :blk p;
            }
            if (argsPath(aa, args)) |p| {
                if (absWithin(s, aa, t.session, p)) |x| break :blk x;
            }
            break :blk null;
        };
        ann = .{
            .id = try std.fmt.allocPrint(a, "tool-{d}", .{t.seq}),
            .title = try a.dupe(u8, asked.q.text),
            .kind = try a.dupe(u8, kindOf(name)),
            .path = try dupOpt(a, path),
            .old_text = try dupOpt(a, t.pend_old),
            .new_text = try dupOpt(a, t.pend_new),
            .unified = try dupOpt(a, if (t.last_diff.len > 0) t.last_diff else null),
        };
        t.seq += 1;
        try t.announced.append(a, ann);
        const stored = &t.announced.items[t.announced.items.len - 1];
        content = try contentOf(a, stored, null);
        locs = if (stored.path) |p| blk2: {
            const one = try a.alloc(Location, 1);
            one[0] = .{ .path = p };
            break :blk2 one;
        } else null;
        notifyUpdate(s, t.session.id, .{
            .sessionUpdate = "tool_call",
            .toolCallId = stored.id,
            .title = stored.title,
            .kind = stored.kind,
            .status = "pending",
            .content = content,
            .locations = locs,
            .rawInput = raw,
        });
    }
    // the same answers the panel offers (asks.zig), in the protocol's kinds
    var opts: std.ArrayList(Option) = .empty;
    try opts.append(aa, .{ .optionId = "allow_once", .name = asked.q.choices[0].label, .kind = "allow_once" });
    if (asked.always) |i| try opts.append(aa, .{ .optionId = "allow_always", .name = asked.q.choices[i].label, .kind = "allow_always" });
    try opts.append(aa, .{ .optionId = "reject_once", .name = asked.q.choices[asked.no].label, .kind = "reject_once" });
    const got = (try askClient(t, .{
        .sessionId = t.session.id,
        .toolCall = CallBody{ .toolCallId = ann.id, .title = ann.title, .kind = ann.kind, .status = "pending", .content = content, .locations = locs, .rawInput = raw },
        .options = opts.items,
    })) orelse return "deny";
    if (stopped(t)) return "deny";
    for (opts.items) |o| if (eql(u8, o.optionId, got)) {
        if (eql(u8, got, "allow_once")) return "allow";
        if (eql(u8, got, "allow_always")) return "always";
        return "deny";
    };
    return "deny"; // an answer that was not one of those offered
}

fn onQuestions(ctx: *anyopaque, a: Allocator, qs: []const panel.Question) anyerror!?[]const []const u8 {
    const t = cast(ctx);
    const s = t.serve;
    // a secret answer, several at once, or one that needs typing cannot be carried by a
    // permission choice: then nobody answered, as a closed panel in the terminal
    for (qs) |q| if (q.secret or q.many or q.choices.len == 0) return null;
    const out = try a.alloc([]const u8, qs.len);
    for (qs, 0..) |q, qi| {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const aa = ar.allocator();
        const body = try capClean(aa, try std.fmt.allocPrint(aa, "{s}\n{s}", .{ q.note, q.block }), 8192);
        var ann: Announced = undefined;
        var content: ?[]const Content = null;
        defer if (content) |c| s.gpa.free(c);
        {
            t.mu.lockUncancelable(s.io);
            defer t.mu.unlock(s.io);
            ann = .{
                .id = try std.fmt.allocPrint(s.gpa, "tool-{d}", .{t.seq}),
                .title = try s.gpa.dupe(u8, q.text),
                .kind = try s.gpa.dupe(u8, "other"),
                .unified = try dupOpt(s.gpa, if (body.len > 0) body else null),
            };
            t.seq += 1;
            try t.announced.append(s.gpa, ann);
            const stored = &t.announced.items[t.announced.items.len - 1];
            content = try contentOf(s.gpa, stored, null);
            notifyUpdate(s, t.session.id, .{
                .sessionUpdate = "tool_call",
                .toolCallId = stored.id,
                .title = stored.title,
                .kind = stored.kind,
                .status = "pending",
                .content = content,
            });
        }
        var opts: std.ArrayList(Option) = .empty;
        for (q.choices, 0..) |c, j| try opts.append(aa, .{
            .optionId = try std.fmt.allocPrint(aa, "choice-{d}-{d}", .{ qi, j }),
            .name = try capClean(aa, c.label, 200),
            .kind = "allow_once",
        });
        const got = (try askClient(t, .{
            .sessionId = t.session.id,
            .toolCall = CallBody{ .toolCallId = ann.id, .title = ann.title, .kind = "other", .status = "pending", .content = content },
            .options = opts.items,
        })) orelse return null;
        if (stopped(t)) return null;
        var label: ?[]const u8 = null;
        for (opts.items) |o| if (eql(u8, o.optionId, got)) {
            label = o.name;
        };
        out[qi] = try a.dupe(u8, label orelse return null);
    }
    return out;
}

fn argsPath(a: Allocator, args: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(Value, a, args, .{}) catch return null;
    if (v != .object) return null;
    return wire.str(v.object, "path");
}

fn onTool(ctx: *anyopaque, call: []const u8, sum: []const u8, show: []const u8, ok: bool, ms: i64) anyerror!void {
    _ = ms;
    const t = cast(ctx);
    const s = t.serve;
    const a = s.gpa;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const v = std.json.parseFromSliceLeaky(Value, aa, call, .{ .ignore_unknown_fields = true }) catch .null;
    var name: []const u8 = "";
    var sid: []const u8 = "";
    var path_raw: []const u8 = "";
    if (v == .object) {
        name = wire.str(v.object, "name") orelse "";
        sid = wire.str(v.object, "id") orelse "";
        if (v.object.get("arguments")) |av| {
            if (av == .string) path_raw = argsPath(aa, av.string) orelse "";
            if (av == .object) path_raw = wire.str(av.object, "path") orelse "";
        }
        if (path_raw.len == 0) if (v.object.get("args")) |av| {
            if (av == .object) path_raw = wire.str(av.object, "path") orelse "";
            if (av == .string) path_raw = argsPath(aa, av.string) orelse "";
        };
    }
    t.mu.lockUncancelable(s.io);
    defer t.mu.unlock(s.io);
    var at: ?usize = null;
    if (sid.len > 0) for (t.announced.items, 0..) |x, i| if (eql(u8, x.id, sid)) {
        at = i;
    };
    if (at == null and t.announced.items.len > 0) at = 0;
    const status = if (ok) "completed" else "failed";
    if (at) |i| {
        var ann = t.announced.orderedRemove(i);
        defer freeAnn(a, &ann);
        const fallback = try capClean(aa, if (show.len > 0) show else sum, 64 << 10);
        const content = try contentOf(a, &ann, fallback);
        defer if (content) |c| a.free(c);
        const locs = if (ann.path) |p| blk: {
            const one = try a.alloc(Location, 1);
            one[0] = .{ .path = p };
            break :blk one;
        } else null;
        defer if (locs) |c| a.free(c);
        notifyUpdate(s, t.session.id, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = ann.id,
            .title = ann.title,
            .kind = ann.kind,
            .status = status,
            .content = content,
            .locations = locs,
        });
        return;
    }
    const id = if (sid.len > 0) try a.dupe(u8, sid) else try std.fmt.allocPrint(a, "tool-{d}", .{t.seq});
    defer a.free(id);
    if (sid.len == 0) t.seq += 1;
    const title = try capClean(aa, if (sum.len > 0) sum else name, 300);
    const fallback = try capClean(aa, if (show.len > 0) show else sum, 64 << 10);
    const path = if (path_raw.len > 0) absWithin(s, aa, t.session, path_raw) else null;
    const items = if (fallback.len > 0) blk: {
        const one = try a.alloc(Content, 1);
        one[0] = .{ .type = "content", .content = .{ .text = fallback } };
        break :blk one;
    } else null;
    defer if (items) |c| a.free(c);
    const locs = if (path) |p| blk2: {
        const one = try a.alloc(Location, 1);
        one[0] = .{ .path = p };
        break :blk2 one;
    } else null;
    defer if (locs) |c| a.free(c);
    notifyUpdate(s, t.session.id, .{
        .sessionUpdate = "tool_call",
        .toolCallId = id,
        .title = title,
        .kind = kindOf(name),
        .status = status,
        .content = items,
        .locations = locs,
    });
}

test "acp serve: a chunk's content is one text block, a tool call's is items, a diff's oldText is null for a new file" {
    const a = std.testing.allocator;
    const chunk_json = try std.json.Stringify.valueAlloc(a, Update{ .sessionUpdate = "agent_message_chunk", .chunk = .{ .text = "hi" } }, .{ .emit_null_optional_fields = false });
    defer a.free(chunk_json);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}", chunk_json);
    const diff_items = [_]Content{.{ .type = "diff", .path = "/p/a.txt", .newText = "one\n" }};
    const upd = try std.json.Stringify.valueAlloc(a, Update{ .sessionUpdate = "tool_call_update", .toolCallId = "tool-0", .status = "failed", .content = &diff_items }, .{ .emit_null_optional_fields = false });
    defer a.free(upd);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tool-0\",\"status\":\"failed\",\"content\":[{\"type\":\"diff\",\"path\":\"/p/a.txt\",\"oldText\":null,\"newText\":\"one\\n\"}]}", upd);
    const text_items = [_]Content{.{ .type = "content", .content = .{ .text = "x" } }};
    const call = try std.json.Stringify.valueAlloc(a, Update{ .sessionUpdate = "tool_call", .toolCallId = "tool-1", .title = "Read a.txt", .kind = "read", .status = "completed", .content = &text_items }, .{ .emit_null_optional_fields = false });
    defer a.free(call);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tool-1\",\"title\":\"Read a.txt\",\"kind\":\"read\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"x\"}}]}", call);
}

test "acp serve: capClean cleans invalid bytes and cuts on a character boundary" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try capClean(a, "\xff\xfeabc", 64);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    try std.testing.expect(std.mem.endsWith(u8, got, "abc"));
    var buf: [80]u8 = undefined;
    for (0..40) |i| @memcpy(buf[i * 2 ..][0..2], "\xc3\xa9");
    const cut = try capClean(a, &buf, 10);
    try std.testing.expectEqual(@as(usize, 10), cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "acp serve: a unified diff makes the new text of the old one" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("a\nB\nc\nd\ne\nf\ng\nx\nh\n", try applyUnified(a, "a\nb\nc\nd\ne\nf\ng\nh\n", "@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n@@ -7,2 +7,3 @@\n g\n+x\n h\n"));
    try std.testing.expectEqualStrings("one\n", try applyUnified(a, "", "@@ -1,0 +1,1 @@\n+one\n"));
    try std.testing.expectError(error.BadDiff, applyUnified(a, "a\n", "@@ -1,1 +1,1 @@\n b\n"));
}

test {
    _ = @import("test.zig");
}
