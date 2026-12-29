//! Root for Zinc's commands: for one of them after a yes, or with /sudo for this chat, never for longer.
//! sudo itself asks for the password on the terminal, which Zinc lends to it: no key of it comes by
//! here. What sudo then keeps, its ticket, holds for this terminal and this session. Zinc has both.
//! Its commands run in sessions of their own, without a terminal, so they have no ticket, and
//! neither has what they start. A command that says `sudo` calls back here (agent_tools/permissions/sudo_door.zig):
//! its real words are looked at (rules_sudo.zig), the user is asked where they have to be, and the
//! one program that was asked for is started with the ticket.
//! A keeper, a small sh on a pipe of ours, takes the ticket back when the pipe closes: at the end
//! of the mode, and when Zinc is killed.
const std = @import("std");
const builtin = @import("builtin");
const rules_sudo = @import("rules_sudo.zig");
const door_zig = @import("../../../agent_tools/permissions/sudo_door.zig");
const shell_zig = @import("../../../agent_tools/shell/shell.zig");
const os = @import("../../../operating_systems/os.zig");
const apart = @import("../../../agent_tools/permissions/apart.zig");
pub const Seen = rules_sudo.Seen;
pub const alone = rules_sudo.alone;
pub const later = rules_sudo.later;
const Coder = @import("../coding/coder.zig").Coder;
const plainly = @import("plainly.zig");
const Sink = @import("../turn.zig").Sink;
const Allocator = std.mem.Allocator;
const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const c = if (win) @import("../../../operating_systems/pc.zig").c else std.c;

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

/// The sudo of this computer. (A unit test never gets the real one.)
fn program(a: Allocator, io: std.Io) !?[]const u8 {
    return standIn() orelse if (builtin.is_test) null else try find(a, io, "sudo");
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

pub const Span = enum { command, turn, chat };

/// Lends the terminal and runs `f` there, on the thread that reads its keys; false: there is none.
pub const Lend = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, job: Job) bool };
pub const Job = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void };
pub const nowhere = "sudo asks for the password on the terminal, and there is none here.";

pub const Sudo = struct {
    on: ?Span = null,
    live: ?*Live = null,
    told: bool = false, // the model was last told that it is on
    lit: std.atomic.Value(bool) = .init(false), // it shows in the row under the line
    mu: std.atomic.Mutex = .unlocked, // `live` is there: /sudo off comes from another thread
    lend: ?Lend = null, // (sudo_panel.zig)

    /// Turns it on: the terminal is lent, and sudo asks on it. "": it is on. Else why not.
    pub fn begin(s: *Sudo, gpa: Allocator, io: std.Io, span: Span) ![]const u8 {
        const T = struct {
            s: *Sudo,
            gpa: Allocator,
            io: std.Io,
            span: Span,
            no: anyerror![]const u8 = nowhere,
            fn f(ctx: *anyopaque) void {
                const t: *@This() = @ptrCast(@alignCast(ctx));
                t.no = t.s.open(t.gpa, t.io, t.span);
            }
        };
        var t: T = .{ .s = s, .gpa = gpa, .io = io, .span = span };
        const x = s.lend orelse return nowhere;
        if (!x.f(x.ctx, .{ .ctx = &t, .f = T.f })) return nowhere;
        return t.no;
    }

    fn open(s: *Sudo, gpa: Allocator, io: std.Io, span: Span) ![]const u8 {
        s.end();
        const l, const why = try Live.open(gpa, io);
        if (l == null) return why;
        s.hold();
        defer s.mu.unlock();
        s.live = l;
        s.on = span;
        if (span == .command) l.?.busy.store(true, .release);
        s.lit.store(true, .release);
        // (from `make` on: what else Zinc starts leaves our session first)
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

    /// Before a program of the user's gets the terminal (their editor, with whatever plugins it has):
    /// it would have the ticket as well. It stays on; sudo asks again when it is needed.
    pub fn lay(s: *Sudo) void {
        s.hold();
        defer s.mu.unlock();
        if (s.live) |l| _ = l.quiet(&.{"-k"}, false);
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
        const T = struct {
            fn f(ctx: *anyopaque) void {
                _ = @as(*Live, @ptrCast(@alignCast(ctx))).prompt();
            }
        };
        return x.f(x.ctx, .{ .ctx = l, .f = T.f }) and l.again and l.renew();
    }

    /// What goes with a message of the user's: that it is on, or that it is over.
    pub fn news(s: *Sudo) []const u8 {
        if (s.on) |x| {
            defer s.told = true;
            return if (s.told) "" else if (x == .chat) on_chat else on_turn;
        }
        defer s.told = false;
        return if (s.told) off_note else "";
    }
};

const mark = @import("../convo.zig").sudo_mark;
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
        if (win or !apart.can()) return error.Unsupported;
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
        apart.active.store(true, .release); // before there is a ticket
        return l;
    }

    fn open(gpa: Allocator, io: std.Io) !struct { ?*Live, []const u8 } {
        if (win) return .{ null, "Windows has no sudo that Zinc could use." };
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const l = try make(gpa, io, try program(ar.allocator(), io) orelse return .{ null, "There is no sudo on this computer." });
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
        apart.active.store(false, .release);
        l.gpa.free(l.real);
        l.gpa.destroy(l);
    }

    fn touch(l: *Live) void {
        l.touched.store(shell_zig.ms(l.io), .release);
    }

    /// sudo with these words, without a sound. `by_itself`: from a session of its own.
    fn quiet(l: *const Live, words: []const []const u8, by_itself: bool) bool {
        var ar: std.heap.ArenaAllocator = .init(l.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const own = std.mem.concat(a, []const u8, &.{ &.{l.real}, words }) catch return false;
        const argv = if (by_itself) apart.always(a, own) catch return false else own;
        var child = std.process.spawn(l.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
        const t = child.wait(l.io) catch return false;
        return t == .exited and t.exited == 0;
    }

    pub fn renew(l: *const Live) bool {
        return l.quiet(&.{ "-n", "-v" }, false);
    }

    /// sudo asks for the password on the terminal, which is lent to it (Ctrl+C there is for sudo).
    pub fn prompt(l: *Live) bool {
        const said = "\r\nsudo asks for your password now. Zinc does not see it. Ctrl+C leaves it.\r\n";
        const t_ = builtin.is_test; // (there the terminal is the pipe on which the test runner speaks)
        if (!t_) _ = c.write(1, said, said.len);
        // (our own stderr goes to a log: what sudo has to say belongs on the screen)
        var child = std.process.spawn(l.io, .{ .argv = &.{ l.real, "-v" }, .stdin = if (t_) .ignore else .inherit, .stdout = if (t_) .ignore else .inherit, .stderr = if (t_) .ignore else .{ .file = .stdout() } }) catch return false;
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

/// One command of the chat while the mode is on: what it asks `sudo` for.
pub const Run = struct {
    s: *Sudo,
    c: *Coder,
    a: Allocator,
    sink: Sink,
    door: door_zig.Door,
    known: []const []const []const u8, // their words stood in the command, and have been decided on: once for each
    web: bool,
    alone: bool, // /sudo is off: the yes was for this command, not for what its programs think of
    no: bool = false, // the user said no to one of them: no more questions in this command
    roots: [max_roots]?Root = @splat(null),

    const Root = struct { req: door_zig.Request, pid: std.c.pid_t, name: []const u8, hurt: u8 = 0, since: i64 = 0 };

    pub fn open(s: *Sudo, k: *Coder, a: Allocator, sink: Sink, seen: *const rules_sudo.Seen, known: []const []const []const u8) !*Run {
        if (win) return error.Unsupported;
        const io = k.project.io;
        var r: [8]u8 = undefined;
        io.random(&r);
        const top = if (std.c.getenv("XDG_RUNTIME_DIR")) |x| std.mem.span(x) else "/tmp";
        var b: [1024]u8 = undefined;
        // (never the program of the tests: as `sudo` it would run them all)
        const self = if (builtin.is_test) standIn() orelse return error.Unsupported else os.selfExe(&b) orelse return error.FileNotFound;
        const x = try a.create(Run);
        x.* = .{ .s = s, .c = k, .a = a, .sink = sink, .known = known, .web = seen.web, .alone = !seen.on, .door = undefined };
        const name = try std.fmt.allocPrint(a, "zinc-sudo-{x}", .{r});
        x.door = door_zig.Door.open(a, io, try std.fs.path.join(a, &.{ top, name }), self) catch try door_zig.Door.open(a, io, try std.fs.path.join(a, &.{ "/tmp", name }), self);
        return x;
    }

    /// For shell.zig: what goes into the command's environment, and what is called while it runs.
    pub fn aid(r: *Run) !shell_zig.Aid {
        return .{ .ctx = r, .turn = turn, .path = r.door.dir, .name = door_zig.env_name, .value = try r.door.env(r.a), .lead = door_zig.lead };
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
        _ = l.quiet(&.{ "-n", kill, "-CONT", pid }, false); // (one that wanted a key of our terminal stands still)
    }

    pub fn decide(r: *Run, q: door_zig.Request) !void {
        if (win) return;
        const p = try rules_sudo.of(r.a, q.argv);
        switch (p.kind) {
            .nothing => return q.answer(0, ""),
            .never => |no| return q.answer(1, no),
            .free, .ask => {},
        }
        const why: ?[]const u8 = try rules_sudo.asks(r.a, p.kind, r.web or r.c.web) orelse if (r.alone and !q.own) @as([]const u8, "") else null;
        if (why != null and !r.decided(q.argv, q.own or p.kind == .free)) {
            if (r.no) return q.answer(1, "The user said no to this.");
            const cmd = try shown(r.a, q.argv);
            if (r.sink.diff) |f| try f(r.sink.ctx, try std.mem.concat(r.a, u8, &.{ "As root, asked for by this command:\n", cmd }), "");
            const at = if (p.kind == .free) "" else try r.place(q.files[3]); // (that runs in /)
            switch (try r.c.question(r.a, "", .{ .ask = "Run this as root?", .yes = "Yes", .no = "No", .cmd = cmd, .why = std.mem.trimEnd(u8, try std.mem.concat(r.a, u8, &.{ if (q.own) "" else "A program of the command asks for it. ", at, why.? }), " "), .always = "" }, r.sink)) {
                .yes, .always => {},
                .no => |w| {
                    r.no = true;
                    return q.answer(1, if (w) |x| x[0..@min(x.len, 1000)] else "The user said no to running this as root. Leave it, and ask what they want instead.");
                },
            }
        }
        if (r.s.broken()) return q.answer(1, "sudo is off again: something ended the program that watches over it.");
        if (!r.s.ready()) return q.answer(1, "sudo wants the password again, and it was not typed.");
        const free_place = for (&r.roots) |*x| {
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
        free_place.* = .{ .req = held, .pid = child.id.?, .name = name };
    }

    fn file(fd: c_int) std.Io.File {
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    /// Whether these words stood in the command, and nothing has run for them yet. `own`: they come from
    /// the command itself. A script that knows them has not been decided on.
    fn decided(r: *Run, argv: []const []const u8, own: bool) bool {
        if (!own) return false;
        next: for (r.known, 0..) |k, i| {
            if (k.len != argv.len) continue;
            for (k, argv) |x, y| if (!std.mem.eql(u8, x, y)) continue :next;
            r.known = std.mem.concat(r.a, []const []const u8, &.{ r.known[0..i], r.known[i + 1 ..] }) catch return false;
            return true;
        }
        return false;
    }

    /// Where it runs, when that is not the project's own folder.
    fn place(r: *const Run, dir: c_int) ![]const u8 {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const d: std.Io.Dir = .{ .handle = dir };
        const p = if (d.realPath(r.c.project.io, &b)) |n| b[0..n] else |_| return "Zinc cannot tell the folder it runs in. ";
        if (std.mem.eql(u8, p, r.c.stands())) return "";
        const short = if (std.mem.startsWith(u8, p, r.c.home) and p.len > r.c.home.len and p[r.c.home.len] == '/') try std.mem.concat(r.a, u8, &.{ "~", p[r.c.home.len..] }) else p;
        return std.fmt.allocPrint(r.a, "It runs in {s}. ", .{try plainly.of(r.a, short)});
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

/// `sudo` and its words, for the user's eyes: letters that do not show are written out.
fn shown(a: Allocator, argv: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "sudo");
    for (argv) |x| if (x.len > 0 and std.mem.indexOfAny(u8, x, " \t\n'\"\\$`&|;<>()*?[]{}#~!") == null) {
        try out.print(a, " {s}", .{x});
    } else try out.print(a, " '{s}'", .{try std.mem.replaceOwned(u8, a, x, "'", "'\\''")});
    return plainly.of(a, out.items);
}

/// Other programs of this terminal's session, by name: a ticket is for them as well. What we started
/// ourselves is left out by who its parents are: any program can call itself `zinc`.
pub fn neighbours(a: Allocator, io: std.Io) ![]const []const u8 {
    if (builtin.os.tag != .linux) return &.{};
    const impl = struct {
        extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;
    };
    var out: std.ArrayList([]const u8) = .empty;
    const me = std.c.getpid();
    const above = try line(a, io, me); // this one, and those above it: the shell, a multiplexer
    var d = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const pid = std.fmt.parseInt(i32, e.name, 10) catch continue;
        if (impl.getsid(pid) != impl.getsid(0) or std.mem.indexOfScalar(i32, above, pid) != null) continue;
        if (std.mem.indexOfScalar(i32, try line(a, io, pid), me) != null) continue;
        const st = try status(a, io, pid) orelse continue;
        const name = try plainly.of(a, st.name);
        for (out.items) |x| {
            if (std.mem.eql(u8, x, name)) break;
        } else try out.append(a, name);
    }
    return out.items;
}

/// A process, its parent, and so on up.
fn line(a: Allocator, io: std.Io, pid: i32) ![]const i32 {
    var out: std.ArrayList(i32) = .empty;
    var up = pid;
    while (up > 1 and out.items.len < 64) {
        try out.append(a, up);
        up = (try status(a, io, up) orelse break).parent;
    }
    return out.items;
}

fn status(a: Allocator, io: std.Io, pid: i32) !?struct { name: []const u8, parent: i32 } {
    var b: [1024]u8 = undefined;
    const s = try a.dupe(u8, std.Io.Dir.cwd().readFile(io, try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid}), &b) catch return null);
    const from = (std.mem.indexOfScalar(u8, s, '(') orelse return null) + 1;
    const to = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[to + 1 ..], ' ');
    _ = it.next();
    return .{ .name = s[from..to], .parent = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null };
}

test "sudo: which programs share the terminal goes by who started them, not by what they call themselves" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    // one of ours, and one that has lost its parent and is called like us
    for ([_][]const u8{ "zinc", "ours" }) |n| try t.dir.writeFile(io, .{ .sub_path = n, .data = "#!/bin/bash\nmkfifo \"$0.f\"\nread -t 20 -r _ <> \"$0.f\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const r = try std.process.run(a, io, .{ .argv = &.{ "/bin/bash", "-c", "./zinc < /dev/null > /dev/null 2>&1 & echo $!" }, .cwd = .{ .path = top } });
    const stray = try std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, r.stdout, "\n"), 10);
    defer _ = std.c.kill(stray, .KILL);
    var child = try std.process.spawn(io, .{ .argv = &.{try std.fs.path.join(a, &.{ top, "ours" })}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    for ([_]std.c.pid_t{ stray, child.id.? }, [_][]const u8{ "zinc", "ours" }) |pid, n| for (0..200) |_| {
        if (try status(a, io, pid)) |x| if (std.mem.eql(u8, x.name, n)) break;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    };
    var found = false;
    for (try neighbours(a, io)) |x| {
        found = found or std.mem.eql(u8, x, "zinc");
        try std.testing.expect(!std.mem.eql(u8, x, "ours"));
    }
    try std.testing.expect(found);
}

test "sudo: what the user reads of a request, and what the model hears" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("sudo rm -r '/a b' 'it'\\''s' ''", try shown(a, &.{ "rm", "-r", "/a b", "it's", "" }));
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
