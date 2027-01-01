//! A chat that ends before its work does, and goes on later. The connection is lost (the
//! terminal is gone), `zinc` is closed, or the same chat is opened in another terminal: the
//! step that runs is finished, its results are on disk (journal.zig), and what `zinc -c` has to
//! say about it lies beside the conversation in `<id>.left`. While a chat is open its
//! `<id>.open` is locked, so two terminals never write one conversation: the new one asks for
//! it, and the old one lets go after its step. Nothing stays behind.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const shutdown = @import("../../../operating_systems/shutdown.zig");
const private = @import("../../../operating_systems/private.zig");
const term = @import("../screen/term.zig");
const convo = @import("../convo.zig");
const saved = @import("saved.zig");
const commands = @import("../slash_commands/commands.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;
const Flag = std.atomic.Value(bool);
const win = @import("builtin").os.tag == .windows;

pub const Why = enum(u8) { stay, lost, closed, moved };

var gone: Flag = .init(false); // SIGHUP: the terminal
var asked: Flag = .init(false); // SIGUSR1: another terminal wants this chat

/// After a lost connection the chat waits this long before it ends.
pub var linger_ms: i64 = 120_000;

fn onSignal(s: if (win) c_int else std.c.SIG) callconv(.c) void {
    if (win) return;
    if (s == .HUP) gone.store(true, .release) else asked.store(true, .release);
    term.ring();
}

/// From now on neither of the two signals ends the program.
pub fn watch() void {
    if (win) return;
    term.openBell();
    const act: libc.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = libc.SA.RESTART };
    _ = libc.sigaction(.HUP, &act, null);
    _ = libc.sigaction(.USR1, &act, null);
    if (libc.getenv("ZINC_LINGER_MS")) |v| linger_ms = std.fmt.parseInt(i64, std.mem.span(v), 10) catch linger_ms; // (tests)
}

/// Whether this chat has to end, seen from its terminal; `eof`: nothing can be read from it.
pub fn seen(eof: bool) Why {
    if (gone.load(.acquire) or (eof and !shutdown.requested())) return .lost;
    return if (asked.load(.acquire)) .moved else .stay;
}

/// A chat that is at work without a terminal (mcp_server): until `close` no terminal opens it.
pub const Own = struct {
    f: ?std.Io.File = null,
    p: []const u8 = "",

    pub fn close(o: *const Own, io: std.Io) void {
        const f = o.f orelse return;
        std.Io.Dir.cwd().deleteFile(io, o.p) catch {};
        f.close(io);
    }
};

/// Null: it is open in a terminal. The file stays empty: with no pid in it nobody is sent a
/// signal, who wants the chat waits.
pub fn own(a: Allocator, io: std.Io, dir: []const u8, id: []const u8) !?Own {
    if (win) return .{};
    const p = try std.fmt.allocPrint(a, "{s}/{s}.open", .{ dir, id });
    while (true) {
        const f = try std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .read = true, .permissions = private.file_perm });
        if (!(f.tryLock(io, .exclusive) catch true)) {
            f.close(io);
            return null;
        }
        const mine = f.stat(io) catch null;
        const named = std.Io.Dir.cwd().statFile(io, p, .{}) catch null;
        if (mine != null and named != null and mine.?.inode == named.?.inode) {
            f.setLength(io, 0) catch {};
            return .{ .f = f, .p = p };
        }
        f.close(io); // (the one before took its name away as it let go)
    }
}

/// What lies in `<id>.left`.
const Note = struct {
    why: Why,
    far: bool = false,
    at: i64, // ms, the real clock
    mid: bool = false, // between two steps of a task
    ended: []const []const u8 = &.{}, // commands in the background that ended with the chat
    done: []const []const u8 = &.{}, // and those that were over, but nobody had heard of it
    tell: []const u8 = "", // both for the model
    line: []const u8 = "", // typed and not sent
    unrun: []const u8 = "", // commands that waited behind the work, or before a message
};

pub const Leave = struct {
    why: std.atomic.Value(Why) = .init(.stay),
    mid: bool = false,
    unanswered: Flag = .init(false), // a question was open when the terminal went
    on: bool = false, // a chat in a terminal: only those hold the lock
    slow: bool = false, // it was said that the drive is waited for
    has: bool = false, // this chat is `id`'s, or will be once the thread that writes gets to it (Store.pen)
    file: ?std.Io.File = null, // the lock; only that thread's while it has work
    id: [80]u8 = undefined,
    n: usize = 0,
    line: []u8 = "", // typed and not sent (owned): to be kept, or brought back
    unrun: []u8 = "", // commands that waited (owned)
    news: []u8 = "", // what the chat says as it goes on (owned)

    pub fn now(l: *const Leave) bool {
        return l.why.load(.acquire) != .stay;
    }

    pub fn set(l: *Leave, why: Why) void {
        _ = l.why.cmpxchgStrong(.stay, why, .acq_rel, .acquire);
    }

    pub fn deinit(l: *Leave, c: *Chat) void {
        l.drop(c);
        for ([_]*[]u8{ &l.line, &l.unrun, &l.news }) |x| l.keep(c.gpa, x, "");
    }

    /// `all` was finished or half typed when the chat ended. It is one line again when the chat goes
    /// on; but a command would take the rest for its words, so one among others is only named then.
    /// `stem`: attach.zig, `later`.
    pub fn typed(l: *Leave, c: *Chat, all: []const []const u8, stem: []const u8) !void {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var lines: std.ArrayList([]const u8) = .empty;
        var cmds: std.ArrayList([]const u8) = .empty;
        for (all) |s| try (if (all.len > 1 and (commands.parse(s) != null or commands.own(s) != null)) &cmds else &lines).append(a, std.mem.trim(u8, s, "\n"));
        l.keep(c.gpa, &l.unrun, try std.mem.join(a, ", ", cmds.items));
        const s = try std.mem.join(a, "\n", lines.items);
        l.keep(c.gpa, &l.line, if (stem.len > 0) try c.attached.later(a, s, stem) else s);
    }

    fn keep(_: *Leave, gpa: Allocator, at: *[]u8, s: []const u8) void {
        if (at.len > 0) gpa.free(at.*);
        at.* = if (s.len > 0) gpa.dupe(u8, s) catch "" else "";
    }

    // ---- one terminal a chat ----

    /// This conversation is open here. `wait`: when it is open in another terminal, until that
    /// one let go; error.Interrupted: the user did not want to wait.
    pub fn take(l: *Leave, c: *Chat, id: []const u8, wait: bool) error{Interrupted}!void {
        if (win or !l.on or id.len > l.id.len) return;
        if (l.has and std.mem.eql(u8, l.id[0..l.n], id)) return;
        l.drop(c);
        const st = c.store orelse return;
        st.rest();
        watch();
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.open", .{ st.dir, id }) catch return;
        var told = false;
        while (true) {
            const f = std.Io.Dir.cwd().createFile(c.io, p, .{ .truncate = false, .read = true, .permissions = private.file_perm }) catch return;
            if (f.tryLock(c.io, .exclusive) catch true) {
                // (the one before took its name away as it let go: then this file is nobody's)
                const mine = f.stat(c.io) catch null;
                const named = std.Io.Dir.cwd().statFile(c.io, p, .{}) catch null;
                if (mine == null or named == null or mine.?.inode != named.?.inode) {
                    f.close(c.io);
                    continue;
                }
                var b: [16]u8 = undefined;
                f.setLength(c.io, 0) catch {};
                f.writePositionalAll(c.io, std.fmt.bufPrint(&b, "{d}\n", .{libc.getpid()}) catch unreachable, 0) catch {};
                l.file = f;
                l.has = true;
                l.n = id.len;
                @memcpy(l.id[0..l.n], id);
                return;
            }
            if (!wait) return f.close(c.io);
            if (!told) {
                nap(100); // (it may have locked it just now, and not have written yet)
                var b: [16]u8 = undefined;
                const n = f.readPositionalAll(c.io, &b, 0) catch 0;
                const pid = std.fmt.parseInt(libc.pid_t, std.mem.trim(u8, b[0..n], " \n"), 10) catch 0;
                if (pid > 1 and pid != libc.getpid() and isZinc(c.io, pid)) _ = libc.kill(pid, .USR1);
                sayWaits(c);
                told = true;
            }
            f.close(c.io);
            if (shutdown.requested()) return error.Interrupted;
            if (c.disp.poll) |x| if (x.f(x.ctx)) return error.Interrupted; // (/history in a running chat)
            nap(50);
        }
    }

    /// Now, also before the chat has its screen: there it would come when the waiting is over.
    fn sayWaits(c: *Chat) void {
        const log = c.log;
        defer c.log = log;
        c.log = c.aloud orelse log;
        c.note("This chat is open in another terminal. It comes over here as soon as the step there is done.", .{}) catch {};
        c.log.flush() catch {};
    }

    /// It is not open here any more.
    pub fn drop(l: *Leave, c: *Chat) void {
        if (!l.has) return;
        l.has = false;
        l.ask(c, letGo, l.id[0..l.n]); // (after all that was written before: whoever takes it reads it)
    }

    /// `id` was made a moment ago: nobody else can have it, so its lock is not waited for.
    pub fn make(l: *Leave, c: *Chat, id: []const u8) void {
        if (win or !l.on or id.len > l.id.len) return;
        l.drop(c);
        watch();
        l.n = id.len;
        @memcpy(l.id[0..l.n], id);
        l.has = true;
        l.ask(c, lock, id);
    }

    fn ask(l: *Leave, c: *Chat, do: @import("../../../operating_systems/pen.zig").Do, id: []const u8) void {
        const st = c.store orelse return;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.open", .{ st.dir, id }) catch return;
        if (st.pen) |x| x.give(do, p, std.mem.asBytes(&l)) else do(c.gpa, c.io, p, std.mem.asBytes(&l)) catch {};
    }

    fn lock(_: Allocator, io: std.Io, p: []const u8, whose: []const u8) !void {
        const l = std.mem.bytesToValue(*Leave, whose[0..@sizeOf(*Leave)]);
        const f = std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .read = true, .permissions = private.file_perm }) catch return;
        if (!(f.tryLock(io, .exclusive) catch true)) return f.close(io);
        var b: [16]u8 = undefined;
        f.writePositionalAll(io, std.fmt.bufPrint(&b, "{d}\n", .{libc.getpid()}) catch unreachable, 0) catch {};
        l.file = f;
    }

    fn letGo(_: Allocator, io: std.Io, p: []const u8, whose: []const u8) !void {
        const l = std.mem.bytesToValue(*Leave, whose[0..@sizeOf(*Leave)]);
        const f = l.file orelse return;
        l.file = null;
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
        f.close(io);
    }

    /// The chat goes on in another conversation than `id`.
    pub fn left(l: *Leave, c: *Chat, id: []const u8) void {
        if (std.mem.eql(u8, l.id[0..l.n], id)) l.drop(c);
    }

    // ---- the end ----

    /// The step is done and saved. After a lost connection (`far`): a while longer, unless
    /// another terminal asks for the chat. A window closed on this computer was closed on purpose.
    pub fn linger(l: *const Leave, far: bool) void {
        if (!far or l.why.load(.acquire) != .lost) return;
        const end = term.nowMs() + linger_ms;
        while (term.nowMs() < end and !asked.load(.acquire) and !shutdown.requested()) nap(100);
    }

    /// The commands in the background end, and what the chat has to say as it goes on is kept.
    /// From here on another terminal can have it.
    pub fn finish(l: *Leave, c: *Chat) void {
        l.write(c) catch |e| {
            if (c.store) |st| {
                if (c.conv_id) |id| {
                    var pb: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.fmt.bufPrint(&pb, "{s}/{s}.left", .{ st.dir, id })) |p| {
                        c.note("What this chat leaves behind is not saved in {s}: {s}. Free space or fix that folder; its unsent line and job news may be missing when it goes on.", .{ p, @errorName(e) }) catch {};
                    } else |_| {}
                }
            }
        };
        @import("sent.zig").sync(c);
        c.sent.close(c); // (this file has a lock, too)
        if (c.coder) |k| if (k.jobs) |s| s.stop();
        if (c.coder) |k| k.undoLeave(); // (it has a lock too)
        // and so has the running exchange (journal.zig): the next chat reads it once this one let go
        if (c.live) |x| x.leave(c);
        if (c.store) |st| if (st.pen) |p| {
            l.slow = !p.within(1000);
            if (l.slow) c.note("Saving the chat. The drive is busy.", .{}) catch {};
            p.rest();
            if (p.failed()) saved.persist(c) catch {}; // once more, all of it; Chat.deinit says it if that fails, too
        };
        l.drop(c);
    }

    fn write(l: *Leave, c: *Chat) !void {
        const st = c.store orelse return;
        const id = c.conv_id orelse return;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const why = l.why.load(.acquire);
        var n: Note = .{ .why = if (why == .stay) .closed else why, .far = term.far(), .at = realMs(c.io), .mid = l.mid, .line = l.line, .unrun = l.unrun };
        if (c.coder) |k| if (k.jobs) |s| {
            var ended: std.ArrayList([]const u8) = .empty;
            var done: std.ArrayList([]const u8) = .empty;
            var tell: std.ArrayList(u8) = .empty;
            {
                s.lock();
                defer s.busy.unlock();
                for (s.list.items) |j| if (!j.done.load(.acquire)) {
                    try ended.append(a, try a.dupe(u8, j.name));
                    if (j.id > s.before.load(.acquire)) try tell.print(a, "Ended with it: {s}\n", .{j.name}); // (else this chat's model never heard of it)
                } else if (!j.told and !j.said) {
                    const how, const text = try @import("../coding/coder.zig").ended(a, j);
                    try done.append(a, try std.fmt.allocPrint(a, "{s} ({s})", .{ j.name, how }));
                    if (j.id <= s.before.load(.acquire)) continue;
                    try tell.print(a, "Over before that, {s}: {s}\nThe end of what it printed:\n{s}\n", .{ how, j.name, std.mem.trimEnd(u8, text[text.len - @min(text.len, 1500) ..], "\n") });
                };
            }
            n.ended = ended.items;
            n.done = done.items;
            n.tell = tell.items;
        };
        if (why == .stay and n.ended.len + n.done.len + n.line.len + n.unrun.len == 0) return;
        const p = try std.fmt.allocPrint(a, "{s}/{s}.left", .{ st.dir, id });
        const f = try std.Io.Dir.cwd().createFile(c.io, p, .{ .permissions = private.file_perm });
        defer f.close(c.io);
        try f.writePositionalAll(c.io, try std.json.Stringify.valueAlloc(a, n, .{}), 0);
    }

    /// The last word on the terminal the chat ran in.
    /// `kept`: there is a chat to come back to.
    pub fn bye(l: *const Leave, w: *std.Io.Writer, kept: bool) !void {
        const s = switch (l.why.load(.acquire)) {
            .moved => "This chat goes on in the other terminal.\n",
            .closed, .stay => if (l.mid) "The task is not finished: zinc -c goes on with it.\n" else if (kept) "zinc -c goes on with this chat.\n" else return,
            .lost => return, // (nobody is there to read it)
        };
        try w.writeAll(s);
        try w.flush();
    }

    // ---- and on again ----

    /// The conversation `id` was just loaded: how it ended the last time, once.
    pub fn back(l: *Leave, c: *Chat, id: []const u8) !void {
        l.keep(c.gpa, &l.news, "");
        const st = c.store orelse return;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const p = try std.fmt.allocPrint(a, "{s}/{s}.left", .{ st.dir, id });
        const s = std.Io.Dir.cwd().readFileAlloc(c.io, p, a, .limited(4 << 20)) catch return;
        std.Io.Dir.cwd().deleteFile(c.io, p) catch {};
        const n = std.json.parseFromSliceLeaky(Note, a, s, .{ .ignore_unknown_fields = true }) catch return;
        l.keep(c.gpa, &l.news, try say(a, n, realMs(c.io)));
        l.keep(c.gpa, &l.line, n.line);
        if (n.tell.len > 0) try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo.left_mark, std.mem.trimEnd(u8, n.tell, "\n"), "\nStart again what is still needed.]" }) });
    }
};

/// One line: what happened, and how it goes on.
fn say(a: Allocator, n: Note, now: i64) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var b: [40]u8 = undefined;
    const when = ago(&b, now - n.at);
    switch (n.why) {
        .lost => try o.print(a, "The {s} {s}.", .{ if (n.far) "connection was lost" else "window was closed", when }),
        .moved => try o.appendSlice(a, "This chat was open in another terminal and goes on here."),
        .closed, .stay => try o.print(a, "Zinc was closed {s}.", .{when}),
    }
    if (n.mid) try o.appendSlice(a, " The step it was on is finished and saved: say \"go on\" and it carries on with the task.");
    if (n.done.len > 0) try o.print(a, " Over in the meantime: {s}.", .{try std.mem.join(a, ", ", n.done)});
    if (n.ended.len > 0) try o.print(a, " Ended with it: {s}.", .{try std.mem.join(a, ", ", n.ended)});
    if (n.unrun.len > 0) try o.print(a, " Not run: {s}.", .{n.unrun});
    return o.items;
}

fn ago(b: []u8, ms: i64) []const u8 {
    const mins = @divTrunc(@max(0, ms), 60_000);
    if (mins == 0) return "a moment ago";
    const n, const unit = if (mins < 60) .{ mins, "minute" } else if (mins < 48 * 60) .{ @divTrunc(mins, 60), "hour" } else .{ @divTrunc(mins, 1440), "day" };
    return std.fmt.bufPrint(b, "{d} {s}{s} ago", .{ n, unit, if (n == 1) "" else "s" }) catch "";
}

/// Whether a pid still is one of ours, by its name: the signal ends any other program.
fn isZinc(io: std.Io, pid: libc.pid_t) bool {
    if (comptime @import("builtin").os.tag == .macos) {
        var n: [64]u8 = undefined;
        const k = @import("../../../agent_tools/sandbox/mac_procs.zig").nameOf(pid, &n);
        return std.mem.eql(u8, k, "zinc") or std.mem.eql(u8, k, "zn");
    }
    if (@import("builtin").os.tag != .linux) return true;
    var pb: [40]u8 = undefined;
    var b: [32]u8 = undefined;
    const s = std.Io.Dir.cwd().readFile(io, std.fmt.bufPrint(&pb, "/proc/{d}/comm", .{pid}) catch return false, &b) catch return false;
    const name = std.mem.trimEnd(u8, s, "\n");
    return std.mem.eql(u8, name, "zinc") or std.mem.eql(u8, name, "zn");
}

fn nap(ms: isize) void {
    const ts: libc.timespec = .{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) };
    _ = libc.nanosleep(&ts, null);
}

fn realMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

test "leaving: what a chat says as it goes on is one line" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { Note, []const u8 }{
        .{ .{ .why = .lost, .far = true, .at = 0, .mid = true }, "The connection was lost 5 minutes ago. The step it was on is finished and saved: say \"go on\" and it carries on with the task." },
        .{ .{ .why = .lost, .at = 0, .ended = &.{"npm run dev"} }, "The window was closed 5 minutes ago. Ended with it: npm run dev." },
        .{ .{ .why = .closed, .at = 299_000, .done = &.{"make (exit 0 after 3 s)"} }, "Zinc was closed a moment ago. Over in the meantime: make (exit 0 after 3 s)." },
        .{ .{ .why = .lost, .at = 0, .unrun = "/undo, !make" }, "The window was closed 5 minutes ago. Not run: /undo, !make." },
        .{ .{ .why = .moved, .at = 0 }, "This chat was open in another terminal and goes on here." },
    }) |x| try std.testing.expectEqualStrings(x[1], try say(a, x[0], 300_000));
    var b: [40]u8 = undefined;
    try std.testing.expectEqualStrings("1 hour ago", ago(&b, 3_600_000));
}

test {
    _ = @import("leaving_test.zig");
    _ = @import("../midway_test.zig");
}
