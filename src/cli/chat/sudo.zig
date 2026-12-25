//! /sudo: root for Zinc's commands, for one message or for this chat, never for longer.
//! sudo itself asks for the password on the terminal, which Zinc lends to it: no key of it comes by
//! here. What sudo then keeps, its ticket, holds for this terminal and this session. Zinc has both.
//! Its commands run in sessions of their own, without a terminal, so they have no ticket, and
//! neither has what they start. A command that says `sudo` calls back here (tools/sudo_door.zig):
//! its real words are looked at (rules_sudo.zig), the user is asked where they have to be, and the
//! one program that was asked for is started with the ticket.
//! A keeper, a small sh on a pipe of ours, takes the ticket back when the pipe closes: at the end
//! of the mode, and when Zinc is killed.
const std = @import("std");
const builtin = @import("builtin");
const rules_sudo = @import("rules_sudo.zig");
const door_zig = @import("../../tools/sudo_door.zig");
const shell_zig = @import("../../tools/shell.zig");
const sandbox = @import("../../tools/sandbox.zig");
const os = @import("../../sys/os.zig");
pub const Seen = rules_sudo.Seen;
const Coder = @import("coder.zig").Coder;
const Sink = @import("turn.zig").Sink;
const Allocator = std.mem.Allocator;
const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const c = if (win) @import("../../sys/pc.zig").c else std.c;

const renew_ms = 60 * 1000;
const rest_ms = 15 * 60 * 1000; // at rest it is renewed for so long, then sudo's own time ends it
const max_roots = 4; // programs at a time, of one command

/// A folder that only root can write to is one of these; what stands nearer comes first.
const folders = [_][]const u8{ "/usr/local/bin", "/usr/local/sbin", "/usr/bin", "/usr/sbin", "/bin", "/sbin", "/opt/local/bin", "/run/wrappers/bin", "/run/current-system/sw/bin" };
const path = "/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin:/opt/local/bin";

/// (a debug build in the box of the tests) the program in place of sudo.
fn standIn() ?[]const u8 {
    if (builtin.mode != .debug) return null;
    return std.mem.span(std.c.getenv("ZINC_TEST_SUDO") orelse return null);
}

/// Whether this user cannot have changed it: neither the file nor its folder is theirs to write.
fn safe(io: std.Io, file: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    cwd.access(io, file, .{ .execute = true }) catch return false;
    if (standIn() != null) return true;
    for ([_][]const u8{ file, std.fs.path.dirname(file) orelse return false }) |x| {
        if (cwd.access(io, x, .{ .write = true })) |_| return false else |_| {}
        const st = cwd.statFile(io, x, .{}) catch return false;
        if (st.permissions.toMode() & 0o002 != 0) return false;
    }
    return true;
}

/// A program by its name in the system's own folders.
fn find(a: Allocator, io: std.Io, name: []const u8) !?[]const u8 {
    for (folders) |d| {
        const p = try std.fs.path.join(a, &.{ d, name });
        if (safe(io, p)) return p;
    }
    return null;
}

pub const Span = enum { turn, chat };

/// While it is on: what else Zinc starts (hooks, the browser, a notice) leaves our session first.
pub var active: std.atomic.Value(bool) = .init(false);

pub const Sudo = struct {
    on: ?Span = null,
    every: bool = false, // the user wants to be asked for each one
    live: ?*Live = null,
    told: bool = false, // the model was last told that it is on
    lit: std.atomic.Value(bool) = .init(false), // it shows in the row under the line
    mu: std.atomic.Mutex = .unlocked, // `live` is there: /sudo off comes from another thread
    /// Lends the terminal to `f` and comes back when that is over (sudo_panel.zig).
    lend: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, live: *Live) void } = null,

    /// Turns it on. The terminal is lent already: sudo asks on it. "": it is on. Else why not.
    pub fn begin(s: *Sudo, gpa: Allocator, io: std.Io, span: Span, every: bool) ![]const u8 {
        s.end();
        const l, const why = try Live.open(gpa, io);
        if (l == null) return why;
        s.hold();
        defer s.mu.unlock();
        s.live = l;
        s.on = span;
        s.every = every;
        s.lit.store(true, .release);
        active.store(true, .release);
        return "";
    }

    /// The ticket goes back. Fine at any time, on the chat's own thread.
    pub fn end(s: *Sudo) void {
        s.hold();
        defer s.mu.unlock();
        if (s.live) |l| l.close();
        s.live = null;
        s.on = null;
        s.lit.store(false, .release);
        active.store(false, .release);
    }

    /// The user said /sudo off, or something ended it: from any thread, also while a command runs.
    pub fn stop(s: *Sudo) void {
        const rest = blk: {
            s.hold();
            defer s.mu.unlock();
            const l = s.live orelse return;
            l.lost.store(true, .release);
            s.lit.store(false, .release);
            _ = l.quiet(&.{"-k"}, false);
            break :blk !l.busy.load(.acquire);
        };
        if (rest) s.end();
    }

    fn hold(s: *Sudo) void {
        while (!s.mu.tryLock()) std.Thread.yield() catch {};
    }

    /// A message is being answered from here on, or no longer.
    pub fn working(s: *Sudo, yes: bool) void {
        const l = s.live orelse return;
        l.busy.store(yes, .release);
        l.touch();
    }

    /// The answer is over: what was for this message alone ends. Whether it did.
    pub fn over(s: *Sudo) bool {
        s.working(false);
        if (s.on != .turn) return false;
        s.end();
        return true;
    }

    /// The keeper was ended by somebody, or the user took the ticket back for good.
    pub fn broken(s: *Sudo) bool {
        const l = s.live orelse return false;
        return l.lost.load(.acquire);
    }

    /// Whether the ticket holds now; where it ran out at rest, sudo asks for the password again.
    fn ready(s: *Sudo) bool {
        const l = s.live orelse return false;
        l.touch();
        if (l.renew()) return true;
        const x = s.lend orelse return false;
        l.again = false;
        x.f(x.ctx, l);
        return l.again and l.renew();
    }

    /// What goes with a message of the user's: that it is on, or that it is over.
    pub fn news(s: *Sudo) []const u8 {
        if (s.on) |x| {
            defer s.told = true;
            return if (s.told) "" else if (x == .turn) on_turn else on_chat;
        }
        defer s.told = false;
        return if (s.told) off_note else "";
    }
};

const mark = @import("convo.zig").sudo_mark;
const on_what = " In run_command, sudo works without a password now, also in a script it starts. Installing and updating packages from this computer's own sources runs at once (say yes for it: pacman --noconfirm, apt-get -y). All else is asked. Use it only for what the user asked for.]";
pub const on_turn = mark ++ "n for this message." ++ on_what;
pub const on_chat = mark ++ "n for this chat." ++ on_what;
pub const off_note = mark ++ "ff again.]";

pub const Live = struct {
    gpa: Allocator,
    io: std.Io,
    real: []const u8, // the sudo of this computer
    keeper: std.process.Child,
    stop: std.atomic.Value(bool) = .init(false),
    busy: std.atomic.Value(bool) = .init(false),
    lost: std.atomic.Value(bool) = .init(false),
    touched: std.atomic.Value(i64) = .init(0),
    again: bool = false, // the last prompt was answered
    thread: ?std.Thread = null,

    /// First who takes it back, then what is taken back: the keeper is there before there is a ticket.
    pub fn make(gpa: Allocator, io: std.Io, sudo_path: []const u8) !*Live {
        if (win) return error.Unsupported;
        const real = try gpa.dupe(u8, sudo_path);
        errdefer gpa.free(real);
        const l = try gpa.create(Live);
        errdefer gpa.destroy(l);
        l.* = .{ .gpa = gpa, .io = io, .real = real, .keeper = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", "trap '' HUP INT QUIT TERM TSTP; read -r x; exec \"$0\" -k", real },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) };
        return l;
    }

    fn open(gpa: Allocator, io: std.Io) !struct { ?*Live, []const u8 } {
        if (win) return .{ null, "Windows has no sudo that Zinc could use." };
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const l = try make(gpa, io, standIn() orelse try find(ar.allocator(), io, "sudo") orelse return .{ null, "There is no sudo on this computer." });
        const no: []const u8 = blk: {
            _ = l.quiet(&.{"-k"}, false); // (an older ticket says nothing about this one)
            const free = l.quiet(&.{ "-n", "-v" }, true);
            if (!l.prompt()) break :blk "sudo did not take the password, so it stays off.";
            if (!l.renew()) break :blk "sudo keeps no ticket on this computer (timestamp_timeout is 0), so Zinc cannot use it.";
            // a ticket for every terminal would be one for every program that Zinc or anybody else starts
            if (!free and l.quiet(&.{ "-n", "-v" }, true)) break :blk "sudo shares its ticket between all terminals on this computer (timestamp_type). Every program could use it, so Zinc leaves it off.";
            break :blk "";
        };
        if (no.len == 0) l.thread = std.Thread.spawn(.{}, watch, .{l}) catch null;
        if (no.len == 0 and l.thread != null) return .{ l, "" };
        l.close();
        return .{ null, if (no.len > 0) no else "There is not enough memory to watch over it." };
    }

    fn close(l: *Live) void {
        l.stop.store(true, .release);
        if (l.thread) |t| t.join();
        if (l.keeper.stdin) |f| f.close(l.io); // from here on it does its work
        l.keeper.stdin = null;
        if (l.keeper.id != null) if (l.keeper.wait(l.io)) |_| {} else |_| {};
        _ = l.quiet(&.{"-k"}, false); // (should the keeper be gone)
        l.gpa.free(l.real);
        l.gpa.destroy(l);
    }

    fn touch(l: *Live) void {
        l.touched.store(shell_zig.ms(l.io), .release);
    }

    /// sudo with these words, without a sound. `alone`: from a session of its own.
    fn quiet(l: *const Live, words: []const []const u8, alone: bool) bool {
        var b: [8][]const u8 = undefined;
        var n: usize = 0;
        var ar: std.heap.ArenaAllocator = .init(l.gpa);
        defer ar.deinit();
        if (alone) for (leave(ar.allocator(), l.io) catch return false) |x| {
            b[n] = x;
            n += 1;
        };
        b[n] = l.real;
        for (words, n + 1..) |x, i| b[i] = x;
        const k = n + 1 + words.len;
        var child = std.process.spawn(l.io, .{ .argv = b[0..k], .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
        const t = child.wait(l.io) catch return false;
        return t == .exited and t.exited == 0;
    }

    pub fn renew(l: *const Live) bool {
        return l.quiet(&.{ "-n", "-v" }, false);
    }

    /// sudo asks for the password on the terminal, which is lent to it.
    pub fn prompt(l: *Live) bool {
        const shutdown = @import("../../sys/shutdown.zig");
        shutdown.deaf(true); // Ctrl+C there is for sudo
        defer shutdown.deaf(false);
        const said = "\r\nsudo asks for your password now. Zinc does not see it. Ctrl+C leaves it.\r\n";
        _ = c.write(1, said, said.len);
        // (our own stderr goes to a log: what sudo has to say belongs on the screen)
        var child = std.process.spawn(l.io, .{ .argv = &.{ l.real, "-v" }, .stderr = .{ .file = .stdout() } }) catch return false;
        const t = child.wait(l.io) catch return false;
        l.again = t == .exited and t.exited == 0;
        return l.again;
    }

    /// Renews the ticket, and sees that the keeper is there.
    fn watch(l: *Live) void {
        var next = shell_zig.ms(l.io) + renew_ms;
        while (!l.stop.load(.acquire)) {
            std.Io.sleep(l.io, .fromMilliseconds(200), .awake) catch {};
            if (l.keeper.id) |pid| if (gone(pid)) {
                _ = l.quiet(&.{"-k"}, false);
                l.lost.store(true, .release);
                return;
            };
            const now = shell_zig.ms(l.io);
            if (now < next) continue;
            next = now + renew_ms;
            if (l.busy.load(.acquire) or now - l.touched.load(.acquire) < rest_ms) _ = l.renew();
        }
    }
};

/// Whether this child of ours has ended; its number stays its own until somebody waits for it.
fn gone(pid: std.c.pid_t) bool {
    if (win) return true;
    var b: [128]u8 align(8) = @splat(0);
    // WEXITED, WNOHANG, WNOWAIT
    if (waitid(1, @intCast(pid), &b, if (mac) 0x04 | 0x01 | 0x20 else 0x04 | 0x01 | 0x01000000) != 0) return true;
    return std.mem.readInt(i32, b[if (mac) 12 else 16..][0..4], .native) == pid;
}
extern "c" fn waitid(kind: c_int, id: u32, info: *[128]u8, options: c_int) c_int;

/// What comes before a program so that it runs in a session of its own, without our terminal.
pub fn leave(a: Allocator, io: std.Io) ![]const []const u8 {
    if (mac) {
        var b: [1024]u8 = undefined;
        return a.dupe([]const u8, &.{ try a.dupe(u8, os.selfExe(&b) orelse return error.FileNotFound), apart_name });
    }
    return a.dupe([]const u8, &.{sandbox.which(a, io, "setsid") orelse return error.FileNotFound});
}
pub const apart_name = "__apart";

/// (main.zig) `zn __apart PROGRAM ...`
pub fn apart(args: []const [:0]const u8) u8 {
    if (win or args.len == 0) return 127;
    const impl = struct {
        extern "c" fn setsid() std.c.pid_t;
        extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    };
    _ = impl.setsid();
    const v = std.heap.page_allocator.allocSentinel(?[*:0]const u8, args.len, null) catch return 127;
    for (v, args) |*x, s| x.* = s.ptr;
    _ = impl.execvp(args[0].ptr, v.ptr);
    return 127;
}

/// One command of the chat while the mode is on: what it asks `sudo` for.
pub const Run = struct {
    s: *Sudo,
    c: *Coder,
    a: Allocator,
    sink: Sink,
    door: door_zig.Door,
    known: []const []const []const u8, // their words stood in the command, and have been decided on
    web: bool,
    no: bool = false, // the user said no to one of them: no more questions in this command
    roots: [max_roots]?Root = @splat(null),

    const Root = struct { req: door_zig.Request, pid: std.c.pid_t, name: []const u8, hurt: u8 = 0, since: i64 = 0 };

    pub fn open(s: *Sudo, k: *Coder, a: Allocator, sink: Sink, seen: *const rules_sudo.Seen) !*Run {
        if (win) return error.Unsupported;
        const io = k.project.io;
        var r: [8]u8 = undefined;
        io.random(&r);
        const top = if (std.c.getenv("XDG_RUNTIME_DIR")) |x| std.mem.span(x) else "/tmp";
        var b: [1024]u8 = undefined;
        // (never the program of the tests: as `sudo` it would run them all)
        const self = if (builtin.is_test) return error.Unsupported else os.selfExe(&b) orelse return error.FileNotFound;
        const x = try a.create(Run);
        x.* = .{ .s = s, .c = k, .a = a, .sink = sink, .known = seen.known.items, .web = seen.web, .door = undefined };
        const name = try std.fmt.allocPrint(a, "zinc-sudo-{x}", .{r});
        x.door = door_zig.Door.open(a, io, try std.fs.path.join(a, &.{ top, name }), self) catch try door_zig.Door.open(a, io, try std.fs.path.join(a, &.{ "/tmp", name }), self);
        return x;
    }

    /// For shell.zig: what goes into the command's environment, and what is called while it runs.
    pub fn aid(r: *Run) !shell_zig.Aid {
        return .{ .ctx = r, .turn = turn, .path = r.door.dir, .name = door_zig.env_name, .value = try r.door.env(r.a) };
    }

    fn turn(ctx: *anyopaque, sid: std.c.pid_t) void {
        if (win) return;
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.look();
        while (r.door.next(r.a, sid) catch null) |q| r.decide(q) catch q.answer(1, "Zinc could not look at this one.");
    }

    /// The programs that run: one that ended is answered, one that nobody waits for any more ends.
    pub fn look(r: *Run) void {
        if (win) return;
        for (&r.roots) |*x| if (x.*) |*p| {
            if (gone(p.pid)) {
                var st: c_int = 0;
                _ = std.c.waitpid(p.pid, &st, 0);
                const u: u32 = @bitCast(st);
                p.req.answer(if (u & 0x7f == 0) @truncate(u >> 8) else @truncate(128 + (u & 0x7f)), "");
                x.* = null;
            } else if (p.req.gone()) r.interrupt(p);
        };
    }

    /// As Ctrl+C would, and after a while a firmer word. Never a kill that leaves things half done.
    /// (It runs as root, so only root may tell it.)
    fn interrupt(r: *Run, p: *Root) void {
        const l = r.s.live orelse return;
        const now = shell_zig.ms(l.io);
        if (p.hurt == 2 or (p.hurt == 1 and now - p.since < 8000)) return;
        p.hurt += 1;
        p.since = now;
        const kill = find(r.a, l.io, "kill") catch null orelse return;
        const pid = std.fmt.allocPrint(r.a, "{d}", .{p.pid}) catch return;
        _ = l.quiet(&.{ "-n", kill, if (p.hurt == 1) "-INT" else "-TERM", pid }, false);
    }

    pub fn decide(r: *Run, q: door_zig.Request) !void {
        if (win) return;
        const p = try rules_sudo.of(r.a, q.argv);
        switch (p.kind) {
            .nothing => return q.answer(0, ""),
            .never => |why| return q.answer(1, why),
            .free, .ask => {},
        }
        if (!r.isKnown(q.argv)) if (try rules_sudo.asks(r.a, p.kind, r.s.every, r.web or r.c.web)) |why| {
            if (r.no) return q.answer(1, "The user said no to this.");
            const cmd = try shown(r.a, q.argv);
            if (r.sink.diff) |f| try f(r.sink.ctx, try std.mem.concat(r.a, u8, &.{ "As root, asked for by this command:\n", cmd }), "");
            switch (try r.c.question(r.a, "", .{ .ask = "Run this as root?", .cmd = cmd, .why = why, .always = "" }, r.sink)) {
                .yes, .always => {},
                .no => |w| {
                    r.no = true;
                    return q.answer(1, if (w) |x| x[0..@min(x.len, 1000)] else "The user said no to running this as root. Leave it, and ask what they want instead.");
                },
            }
        };
        if (r.s.broken()) return q.answer(1, "sudo is off again: something ended the program that watches over it.");
        if (!r.s.ready()) return q.answer(1, "sudo wants the password again, and it was not typed.");
        const place = for (&r.roots) |*x| {
            if (x.* == null) break x;
        } else return q.answer(1, "Too many programs run as root for this command already.");
        const l = r.s.live.?;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(r.a, &.{ l.real, "-n" });
        try argv.appendSlice(r.a, p.opts);
        try argv.appendSlice(r.a, p.vars);
        const free = p.kind == .free;
        const name = std.fs.path.basename(if (p.prog.len > 0) p.prog[0] else "a shell");
        if (free) {
            // the one of the system, whatever stands first on somebody's PATH
            try argv.append(r.a, try find(r.a, l.io, name) orelse return q.answer(1, "There is no such program in the system's own folders."));
            // with -y it would agree to that, too
            if (rules_sudo.in("apt apt-get", name)) for (p.prog[1..]) |x| if (rules_sudo.in("install upgrade", x)) {
                try argv.append(r.a, "--no-remove");
                break;
            };
            try argv.appendSlice(r.a, p.prog[1..]);
        } else try argv.appendSlice(r.a, p.prog);
        var env: std.process.Environ.Map = .init(r.a);
        const root_home = if (mac) "/var/root" else "/root";
        for ([_][2][]const u8{ .{ "PATH", path }, .{ "HOME", if (free) root_home else r.c.home }, .{ "TERM", "dumb" }, .{ "LANG", "C.UTF-8" } }) |x| try env.put(x[0], x[1]);
        for ([_][*:0]const u8{ "USER", "LOGNAME" }) |n| if (std.c.getenv(n)) |v| try env.put(std.mem.span(n), std.mem.span(v));
        if (standIn() != null) for ([_][*:0]const u8{"ZINC_TEST_SUDO_DIR"}) |n| if (std.c.getenv(n)) |v| try env.put(std.mem.span(n), std.mem.span(v));
        shell_zig.keepOwn();
        const child = std.process.spawn(l.io, .{
            .argv = argv.items,
            .environ_map = &env,
            .cwd = if (free) .{ .path = "/" } else .{ .dir = .{ .handle = q.files[3] } },
            // (what runs unasked takes no yes from a pipe: `yes | sudo pacman -S x`)
            .stdin = if (free) .ignore else .{ .file = file(q.files[0]) },
            .stdout = .{ .file = file(q.files[1]) },
            .stderr = .{ .file = file(q.files[2]) },
            .pgid = 0, // not in front: it has our terminal, and may not take its keys
        }) catch return q.answer(1, "sudo did not start.");
        var held = q;
        for (&held.files) |*fd| {
            _ = std.c.close(fd.*);
            fd.* = -1;
        }
        place.* = .{ .req = held, .pid = child.id.?, .name = name };
    }

    fn file(fd: c_int) std.Io.File {
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    fn isKnown(r: *const Run, argv: []const []const u8) bool {
        next: for (r.known) |k| {
            if (k.len != argv.len) continue;
            for (k, argv) |x, y| if (!std.mem.eql(u8, x, y)) continue :next;
            return true;
        }
        return false;
    }

    /// The command is over: nobody is heard any more, and what still runs as root is told to end.
    /// What has to be said about it, under the result.
    pub fn close(r: *Run) ![]const u8 {
        if (win) return "";
        const io = r.c.project.io;
        const end_ = shell_zig.ms(io) + 20_000;
        while (shell_zig.ms(io) < end_) {
            var any = false;
            for (&r.roots) |*x| if (x.*) |*p| {
                any = true;
                if (!gone(p.pid)) r.interrupt(p);
            };
            if (!any) break;
            r.look();
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        }
        r.door.close(io);
        var out: std.ArrayList(u8) = .empty;
        for (&r.roots) |*x| if (x.*) |*p| {
            try out.print(r.a, "\n[{s} still runs as root (process {d}). Zinc told it to end and does not kill it. Tell the user.]", .{ p.name, p.pid });
            p.req.close();
            x.* = null;
        };
        return out.items;
    }
};

/// `sudo` and its words, for the user's eyes.
fn shown(a: Allocator, argv: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "sudo");
    for (argv) |x| if (x.len > 0 and std.mem.indexOfAny(u8, x, " \t\n'\"\\$`&|;<>()*?[]{}#~!") == null) {
        try out.print(a, " {s}", .{x});
    } else try out.print(a, " '{s}'", .{try std.mem.replaceOwned(u8, a, x, "'", "'\\''")});
    return out.items;
}

/// Other programs of this terminal's session, by name: a ticket is for them as well.
pub fn neighbours(a: Allocator, io: std.Io) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (builtin.os.tag != .linux) return &.{};
    const impl = struct {
        extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;
    };
    const sid = impl.getsid(0);
    var mine: std.ArrayList(i32) = .empty; // this one, and those above it: the shell, a multiplexer
    var up: i32 = std.c.getpid();
    while (up > 1 and mine.items.len < 64) {
        try mine.append(a, up);
        up = (try status(a, io, up) orelse break).parent;
    }
    var d = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const pid = std.fmt.parseInt(i32, e.name, 10) catch continue;
        if (impl.getsid(pid) != sid or std.mem.indexOfScalar(i32, mine.items, pid) != null) continue;
        const st = try status(a, io, pid) orelse continue;
        if (rules_sudo.in("bwrap systemd-run zinc zn", st.name)) continue; // ours
        for (out.items) |x| {
            if (std.mem.eql(u8, x, st.name)) break;
        } else try out.append(a, st.name);
    }
    return out.items;
}

fn status(a: Allocator, io: std.Io, pid: i32) !?struct { name: []const u8, parent: i32 } {
    const s = std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid}), a, .limited(4096)) catch return null;
    const from = (std.mem.indexOfScalar(u8, s, '(') orelse return null) + 1;
    const to = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[to + 1 ..], ' ');
    _ = it.next();
    return .{ .name = s[from..to], .parent = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null };
}

test "sudo: what the user reads of a request, and which programs share the terminal" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("sudo rm -r '/a b' 'it'\\''s' ''", try shown(a, &.{ "rm", "-r", "/a b", "it's", "" }));
    for (try neighbours(a, std.testing.io)) |x| try std.testing.expect(x.len > 0);
    var s: Sudo = .{};
    try std.testing.expectEqualStrings("", s.news());
    s.on = .chat;
    try std.testing.expectEqualStrings(on_chat, s.news());
    try std.testing.expectEqualStrings("", s.news());
    s.on = null;
    try std.testing.expectEqualStrings(off_note, s.news());
    try std.testing.expectEqualStrings("", s.news());
}

test {
    _ = rules_sudo;
    _ = @import("sudo_test.zig");
    _ = door_zig;
}
