//! The socket between one command and the chat while /sudo is on. The command finds this program
//! first on PATH under the name `sudo`. That has no rights: it hands its words, its folder and its
//! three files over and waits for an answer (`knock`). The chat reads them (`Door`), decides, and
//! starts the real sudo itself (app/terminal_chat/permissions/sudo.zig).
//! Who is heard: a process of the session of that command, which knows its secret, and which is
//! still the one that called. The door is made for one command and gone with it, so nothing that
//! ran before or goes on after it has one; inside the sandbox its folder is not there.
//! Whether the command itself asks, or a program that it runs, a second secret tells: only the bash
//! of the command has it, in a variable that is not passed on (`lead`).
const std = @import("std");
const builtin = @import("builtin");
const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const c = if (win) @import("../../operating_systems/pc.zig").c else std.c;
const Allocator = std.mem.Allocator;

pub const env_name = "ZINC_SUDO"; // "SECRET:PATH", for `knock`
const own_name = "ZINC_SUDO_OWN"; // with each `sudo` of the command's own shell
/// Stands before the command in its bash: takes the second secret and empties its file, before
/// anything of the command runs. (`timeout 9 sudo x` is timeout's call, not the shell's.)
pub const lead = "{ IFS= read -r zinc_own < \"${" ++ env_name ++ "#*:}-own\"; : > \"${" ++ env_name ++ "#*:}-own\"; } 2>/dev/null; " ++
    "sudo() { " ++ own_name ++ "=$zinc_own command sudo \"$@\"; }; ";
const most = 128 << 10; // of words
const secret_len = 32;
extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;
extern "c" fn sendmsg(fd: c_int, m: *const Msg, flags: c_int) isize;
extern "c" fn recvmsg(fd: c_int, m: *Msg, flags: c_int) isize;

const Iov = extern struct { base: [*]u8, len: usize };
const Msg = if (mac) extern struct {
    name: ?*anyopaque = null,
    namelen: u32 = 0,
    iov: [*]Iov,
    iovlen: c_int = 1,
    control: ?*anyopaque,
    controllen: u32,
    flags: c_int = 0,
} else extern struct {
    name: ?*anyopaque = null,
    namelen: u32 = 0,
    iov: [*]Iov,
    iovlen: usize = 1,
    control: ?*anyopaque,
    controllen: usize,
    flags: c_int = 0,
};
/// Four open files in one control message (SCM_RIGHTS).
const Files = extern struct {
    len: if (mac) u32 else usize,
    level: c_int,
    type: c_int,
    fds: [4]c_int,
};
const files_len = @offsetOf(Files, "fds") + 4 * @sizeOf(c_int);
const sol_socket: c_int = if (mac) 0xffff else 1;
const scm_rights: c_int = 1;

fn address(path: []const u8) ?std.c.sockaddr.un {
    var sa: std.c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= sa.path.len) return null;
    @memcpy(sa.path[0..path.len], path);
    return sa;
}

/// What a command's `sudo` asks for.
pub const Request = struct {
    conn: c_int, // its answer goes there, then it ends
    argv: []const []const u8,
    files: [4]c_int, // 0 to 2, and its folder
    own: bool = false, // it stands in the command itself: no script or program thought of it

    /// How its program ended, and what it has to say about it.
    pub fn answer(r: *const Request, code: u8, text: []const u8) void {
        if (comptime win) return;
        var b: [1200]u8 = undefined;
        b[0] = code;
        const n = @min(text.len, b.len - 1);
        @memcpy(b[1..][0..n], text[0..n]);
        _ = c.write(r.conn, &b, n + 1);
        r.close();
    }

    pub fn close(r: *const Request) void {
        if (comptime win) return;
        shut(&r.files);
        _ = c.close(r.conn);
    }

    /// Whether who asked is gone (it was stopped).
    pub fn gone(r: *const Request) bool {
        if (comptime win) return true;
        var p = [1]c.pollfd{.{ .fd = r.conn, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&p, 1, 0) <= 0) return false;
        var b: [1]u8 = undefined;
        return c.recv(r.conn, &b, 1, c.MSG.PEEK) <= 0;
    }
};

fn shut(fds: []const c_int) void {
    for (fds) |fd| if (fd >= 0) {
        _ = c.close(fd);
    };
}

pub const Door = struct {
    fd: c_int,
    dir: []const u8, // where the socket and the name `sudo` lie: only this user may enter it
    path: []const u8,
    secret: [secret_len]u8,
    own: [secret_len]u8,

    /// `dir` is new; `self` is this program. `a` keeps the texts.
    pub fn open(a: Allocator, io: std.Io, dir: []const u8, self: []const u8) !Door {
        if (comptime win) return error.Unsupported;
        const cwd = std.Io.Dir.cwd();
        try cwd.createDir(io, dir, .fromMode(0o700)); // (one that is there already is not ours)
        errdefer cwd.deleteTree(io, dir) catch {};
        try cwd.symLink(io, self, try std.fs.path.join(a, &.{ dir, "sudo" }), .{});
        const path = try std.fs.path.join(a, &.{ dir, "s" });
        const sa = address(path) orelse return error.NameTooLong;
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SystemResources;
        errdefer _ = c.close(fd);
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        if (c.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0 or c.listen(fd, 16) != 0) return error.SystemResources;
        var raw: [2][secret_len / 2]u8 = undefined;
        for (&raw) |*x| io.random(x);
        const own = std.fmt.bytesToHex(raw[1], .lower);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ path, "-own" }), .data = own ++ "\n" });
        return .{ .fd = fd, .dir = try a.dupe(u8, dir), .path = path, .secret = std.fmt.bytesToHex(raw[0], .lower), .own = own };
    }

    pub fn close(d: *const Door, io: std.Io) void {
        if (comptime win) return;
        _ = c.close(d.fd);
        std.Io.Dir.cwd().deleteTree(io, d.dir) catch {};
    }

    /// What stands in the command's environment for `knock`.
    pub fn env(d: *const Door, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}:{s}", .{ d.secret, d.path });
    }

    /// The next request of a process in the session `sid`; null: there is none now.
    pub fn next(d: *const Door, a: Allocator, sid: std.c.pid_t) !?Request {
        if (comptime win) return null;
        while (true) {
            var p = [1]c.pollfd{.{ .fd = d.fd, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&p, 1, 0) <= 0) return null;
            const conn = c.accept(d.fd, null, null);
            if (conn < 0) return null;
            _ = c.fcntl(conn, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            if (mine(conn, sid)) if (try d.read(a, conn)) |r| return r;
            _ = c.close(conn);
        }
    }

    /// Whether the process that called is one of the command's. A number alone is not enough: the
    /// caller could end and leave its connection to another, until a process of the command gets
    /// that number. So the kernel is asked for the process itself, which has to be there still.
    fn mine(conn: c_int, sid: std.c.pid_t) bool {
        if (sid <= 0) return false;
        if (mac) {
            var pid: std.c.pid_t = 0;
            var len: c.socklen_t = @sizeOf(std.c.pid_t);
            // SOL_LOCAL: LOCAL_PEERPID is who connected, LOCAL_PEEREPID who it acts for
            if (c.getsockopt(conn, 0, 2, &pid, &len) != 0) return false;
            return pid > 0 and getsid(pid) == sid;
        }
        var who: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
        var len: c.socklen_t = @sizeOf(@TypeOf(who));
        if (c.getsockopt(conn, 1, 17, &who, &len) != 0 or who.uid != c.getuid() or who.pid <= 0) return false; // SOL_SOCKET, SO_PEERCRED
        var fd: c_int = -1;
        len = @sizeOf(c_int);
        const has = c.getsockopt(conn, 1, 77, &fd, &len) == 0 and fd >= 0; // SO_PEERPIDFD, from Linux 6.5 on
        defer if (has) {
            _ = c.close(fd);
        };
        if (getsid(who.pid) != sid) return false;
        if (!has) return true;
        var p = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        return c.poll(&p, 1, 0) == 0; // (readable: it has ended)
    }

    fn read(d: *const Door, a: Allocator, conn: c_int) !?Request {
        const wait: c.timeval = .{ .sec = 2, .usec = 0 };
        _ = c.setsockopt(conn, sol_socket, if (mac) 0x1006 else 20, @ptrCast(&wait), @sizeOf(c.timeval)); // SO_RCVTIMEO
        var files: [4]c_int = @splat(-1);
        var head: [4]u8 = undefined;
        var iov: Iov = .{ .base = &head, .len = head.len };
        var ctl: Files align(@alignOf(usize)) = undefined;
        var m: Msg = .{ .iov = @ptrCast(&iov), .control = &ctl, .controllen = files_len };
        const got = recvmsg(conn, &m, 0);
        if (m.controllen >= files_len and ctl.level == sol_socket and ctl.type == scm_rights) {
            files = ctl.fds;
            for (files) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        }
        const n = std.mem.readInt(u32, &head, .little);
        if (got == head.len and files[3] >= 0 and n > 2 * secret_len and n <= most) {
            const text = try a.alloc(u8, n);
            var at: usize = 0;
            while (at < n) {
                const k = c.recv(conn, text.ptr + at, n - at, 0);
                if (k <= 0) break;
                at += @intCast(k);
            }
            if (at == n and text[n - 1] == 0 and std.crypto.timing_safe.eql([secret_len]u8, text[0..secret_len].*, d.secret)) {
                var argv: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, text[2 * secret_len .. n - 1], 0);
                while (it.next()) |x| try argv.append(a, x);
                const own = std.crypto.timing_safe.eql([secret_len]u8, text[secret_len..][0..secret_len].*, d.own);
                return .{ .conn = conn, .argv = argv.items[1..], .files = files, .own = own }; // (its own name comes first)
            }
        }
        shut(&files);
        return null;
    }
};

/// Whether this program was started as the `sudo` of a command.
pub fn wanted(argv0: []const u8) bool {
    if (comptime win) return false;
    return std.mem.eql(u8, std.fs.path.basename(argv0), "sudo") and std.c.getenv(env_name) != null;
}

fn say(s: []const u8) void {
    _ = c.write(2, s.ptr, s.len);
}

fn whole(fd: c_int, s: []const u8) bool {
    var at: usize = 0;
    while (at < s.len) {
        const k = c.write(fd, s.ptr + at, s.len - at);
        if (k <= 0) return false;
        at += @intCast(k);
    }
    return true;
}

/// This program as `sudo`: ask the chat, wait for how it ended.
pub fn knock(args: []const [:0]const u8) u8 {
    if (comptime win) return 1;
    var own: [secret_len]u8 = @splat('-');
    if (std.c.getenv(own_name)) |v| {
        const x = std.mem.span(v);
        if (x.len == own.len) @memcpy(&own, x);
        @memset(@constCast(x), 0); // (others of this user can read our environment)
    }
    return ask(std.mem.span(std.c.getenv(env_name) orelse return 1), &own, args);
}

fn ask(to: []const u8, own: *const [secret_len]u8, args: []const [:0]const u8) u8 {
    const gone = "sudo: Zinc does not hear this one, so nothing was run as root.\n";
    if (to.len <= secret_len + 1) return 1;
    const sa = address(to[secret_len + 1 ..]) orelse return 1;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0 or c.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0) {
        say(gone);
        return 1;
    }
    defer _ = c.close(fd);
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    var n: usize = 2 * secret_len;
    for (args) |x| n += x.len + 1;
    if (n > most) {
        say("sudo: that is too long for Zinc to look at.\n");
        return 1;
    }
    var ctl: Files align(@alignOf(usize)) = .{ .len = files_len, .level = sol_socket, .type = scm_rights, .fds = undefined };
    for (ctl.fds[0..3], 0..) |*x, i| {
        x.* = @intCast(i);
        if (c.fcntl(@intCast(i), c.F.GETFD, @as(c_int, 0)) < 0) x.* = c.open("/dev/null", .{ .ACCMODE = .RDWR });
    }
    ctl.fds[3] = c.open(".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
    if (ctl.fds[3] < 0) ctl.fds[3] = c.open("/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
    defer _ = c.close(ctl.fds[3]);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, @intCast(n), .little);
    var iov: Iov = .{ .base = &head, .len = head.len };
    const m: Msg = .{ .iov = @ptrCast(&iov), .control = &ctl, .controllen = files_len };
    var sent = sendmsg(fd, &m, 0) == head.len and whole(fd, to[0..secret_len]) and whole(fd, own);
    for (args) |x| sent = sent and whole(fd, x.ptr[0 .. x.len + 1]); // (with the 0 at its end)
    var b: [1200]u8 = undefined;
    var at: usize = 0;
    while (sent and at < b.len) {
        const k = c.read(fd, b[at..].ptr, b.len - at);
        if (k <= 0) break;
        at += @intCast(k);
    }
    if (at == 0) {
        say(gone);
        return 1;
    }
    if (at > 1) {
        say("sudo: ");
        say(b[1..at]);
        say("\n");
    }
    return b[0];
}

test "sudo door: words, files and the answer go through; another session, a wrong secret and a closed door get nothing" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // (a socket's name is short, and the test's own folder is not)
    const dir = try std.fmt.allocPrint(a, "/tmp/zinc-door-test-{d}", .{std.c.getpid()});
    var d: Door = Door.open(a, io, dir, "/bin/true") catch return error.SkipZigTest;
    var there = true;
    defer if (there) d.close(io);
    try std.testing.expectError(error.PathAlreadyExists, Door.open(a, io, dir, "/bin/true"));
    const me = getsid(0);
    const Side = struct {
        to: []const u8,
        own: [secret_len]u8 = @splat('-'),
        code: std.atomic.Value(i32) = .init(-1),
        fn run(s: *@This()) void {
            s.code.store(ask(s.to, &s.own, &.{ "sudo", "pacman", "-S", "two words", "" }), .release);
        }
        fn end(s: *@This(), io_: std.Io) i32 {
            for (0..500) |_| {
                const x = s.code.load(.acquire);
                if (x >= 0) return x;
                std.Io.sleep(io_, .fromMilliseconds(10), .awake) catch {};
            }
            return -2;
        }
    };
    var one: Side = .{ .to = try d.env(a) };
    var th = try std.Thread.spawn(.{}, Side.run, .{&one});
    const r = for (0..500) |_| {
        if (try d.next(a, me)) |x| break x;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), r.argv.len);
    try std.testing.expectEqualStrings("two words", r.argv[2]);
    try std.testing.expectEqualStrings("", r.argv[3]);
    try std.testing.expect(r.files[0] > 2 and r.files[3] > 2 and !r.gone() and !r.own);
    r.answer(7, "");
    try std.testing.expectEqual(@as(i32, 7), one.end(io));
    th.join();
    // from another session, and with a secret that is not this door's: closed without a word
    var wrong = try a.dupe(u8, one.to);
    wrong[3] = if (wrong[3] == 'a') 'b' else 'a';
    for ([_]struct { []const u8, std.c.pid_t }{ .{ one.to, me + 1 }, .{ one.to, 0 }, .{ wrong, me } }) |x| {
        var s: Side = .{ .to = x[0] };
        th = try std.Thread.spawn(.{}, Side.run, .{&s});
        for (0..30) |_| {
            try std.testing.expect(try d.next(a, x[1]) == null);
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expectEqual(@as(i32, 1), s.end(io));
        th.join();
    }
    // a door that is closed
    d.close(io);
    there = false;
    var late: Side = .{ .to = one.to };
    late.run();
    try std.testing.expectEqual(@as(i32, 1), late.code.load(.acquire));
}

test "sudo door: a sudo of the command's own shell is told from one of a script that it runs" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const exe: std.Io.Dir.CreateFileOptions = .{ .permissions = if (win) .default_file else .fromMode(0o755) };
    // (in place of this program: says whose call it is)
    try t.dir.writeFile(io, .{ .sub_path = "sudo", .data = "#!/bin/sh\nread -r _ < /dev/null\necho \"$1 ${" ++ own_name ++ ":-none}\"\n", .flags = exe });
    try t.dir.writeFile(io, .{ .sub_path = "script", .data = "#!/bin/bash\nsudo b\nenv | grep -cE '^(" ++ own_name ++ "|zinc_own)='\nexec sudo c\n", .flags = exe });
    try t.dir.writeFile(io, .{ .sub_path = "s-own", .data = "0123\n" });
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{top}));
    try env.put(env_name, try std.fmt.allocPrint(a, "secret:{s}/s", .{top}));
    const r = try std.process.run(a, io, .{ .argv = &.{ "/bin/bash", "-c", lead ++ "eval \"$1\"", "bash", "sudo a; ./script; echo x | sudo d; (sudo e); echo \"$(sudo f)\"; env sudo g; wc -c < s-own | tr -d ' '" }, .environ_map = &env, .cwd = .{ .path = top } });
    try std.testing.expectEqualStrings("a 0123\nb none\n0\nc none\nd 0123\ne 0123\nf 0123\ng none\n0\n", r.stdout);
}
