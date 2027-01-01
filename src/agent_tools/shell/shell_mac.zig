//! run_command on macOS: the same rules as on Linux (shell.zig), kept by Seatbelt
//! (seatbelt.zig). What is different, because a process sees the real folders there: /tmp belongs
//! to all programs, so a command's own is $TMPDIR; and the network is this computer's, so of its
//! ports a command has the usual ones of a development server and those it names, as long as
//! nothing else listens there. All it started ends with it (mac_procs.zig).
const std = @import("std");
const c = std.c;
const shell = @import("shell.zig");
const gitbox = @import("../git/gitbox.zig");
const net_zig = @import("../sandbox/sandbox_net.zig");
const procs = @import("../sandbox/mac_procs.zig");
const seatbelt = @import("../sandbox/seatbelt.zig");
const xcrun = @import("../sandbox/mac_xcrun.zig");
const roots = @import("../sandbox/mac_roots.zig");
const os = @import("../../operating_systems/mac/mac_linux.zig");
const Profile = seatbelt.Profile;
const Options = shell.Options;
const Out = shell.Out;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

const max_procs = 1024; // more than the user's run already
const least_memory = 4 << 30;

pub fn run(a: Allocator, io: std.Io, o: Options) !Out {
    if (o.outside) return runOutside(a, io, o);
    if (o.over != null) return error.NoOverlay; // one file cannot stand in another's place there
    cwd().access(io, seatbelt.program, .{ .execute = true }) catch return error.SandboxMissing;
    try cwd().createDirPath(io, o.cache);
    const cache = try cwd().realPathFileAlloc(io, o.cache, a);
    const tmp_dir = o.tmp orelse try once(a, io, cache);
    try cwd().createDirPath(io, tmp_dir);
    defer if (o.tmp == null) cwd().deleteTree(io, tmp_dir) catch {};
    const tmp = try cwd().realPathFileAlloc(io, tmp_dir, a);
    xcrun.carry(a, io, cache, tmp);
    defer xcrun.carry(a, io, tmp, cache);
    var box: gitbox.Box = if (o.ground) .{ .io = io, .root = o.root, .off = true } else try gitbox.plan(a, io, o.root, &.{});
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved; // (the sandbox goes by paths, and so by what stands there now)
    box.held = o.held;
    const net: ?*net_zig.Net = if (o.net == .none) null else net_zig.listen(io, o.net == .open);
    var up = net != null;
    errdefer if (up) {
        _ = net.?.stop(a) catch {};
    };

    const mark: procs.Mark = .init(io);
    var env = std.process.Environ.Map.init(a);
    const own = try ports(a, o.command);
    const text = try profile(a, io, o, &box, .{ .cache = cache, .tmp = tmp, .proxy = if (net) |n| n.port else null, .proxy_url = if (net) |n| try n.proxyUrl(a) else null, .own = own, .mark = mark.name(), .roots = if (net != null) try roots.file(a, io, cache) else null }, &env);
    const limit = try std.fmt.allocPrint(a, "{d}", .{procs.count() + max_procs});
    const t0 = shell.ms(io);
    const child = try procs.start(a, &.{ seatbelt.program, "-p", text, bash(io), "-c", "ulimit -u \"$2\" 2>/dev/null; " ++ procs.lifeline ++ shell.run_line, "bash", o.command, limit }, &env, o.root, true);
    var out: shell.Kept = .{};
    var said: ?[]const u8 = null; // why it was ended here
    const end = pump(a, io, child, &out, t0, o, .{ .net = net, .box = &box, .mark = &mark, .said = &said }) catch |e| {
        _ = procs.end(&mark, child.pid, 2000);
        _ = procs.reap(child.pid);
        child.close();
        return e;
    };
    const all_gone = procs.end(&mark, child.pid, 5000);
    const code: i32 = if (end == .exited) procs.reap(child.pid) else blk: {
        _ = procs.reap(child.pid);
        break :blk 128 + 9;
    };
    child.close();
    const connected = if (net) |n| n.used.load(.acquire) else false;
    up = false;
    const lost: ?[]const u8 = if (net) |n| try n.stop(a) else if (o.net != .none) "It had no network" else null;
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved; // what follows deletes and reads by the path
    if (box.broken()) |w| said = w;
    const left = try box.after(a);
    if (left.links.len > 0) { // the command's own text has to come first
        var fix: std.ArrayList(u8) = .empty;
        try fix.appendSlice(a, "git update-index --force-remove --");
        for (left.links) |l| try fix.print(a, " '{s}'", .{try std.mem.replaceOwned(u8, a, l, "'", "'\\''")});
        _ = try run(a, io, .{ .root = o.root, .command = fix.items, .cache = o.cache, .held = o.held });
    }
    var all: std.ArrayList(u8) = .empty;
    try all.appendSlice(a, try out.said(a, io, o, code != 0));
    if (said) |w| try shell.note(a, &all, "Stopped: {s}.", .{w});
    if (left.gone) |w| try shell.note(a, &all, "{s}.", .{w});
    for (left.links) |l| try shell.note(a, &all, "{s} is a repository of its own, so it was taken out of git's index again.", .{l});
    if (lost) |w| if (code != 0 or net != null) try shell.note(a, &all, "{s}.", .{w});
    if (!all_gone) try shell.note(a, &all, "{s}.", .{"Some of its processes did not end"});
    if (said == null and seatbelt.noProcs(all.items)) try shell.note(a, &all, "{s}", .{seatbelt.no_procs});
    // (only under one that failed: beside a result that is right a note is taken for a fault in it)
    if (code != 0 and net != null and roots.refused(all.items)) try shell.note(a, &all, "{s}", .{roots.hint});
    if (code != 0 and said == null and std.mem.indexOf(u8, all.items, seatbelt.watch_error) != null) {
        try shell.note(a, &all, "{s}", .{seatbelt.no_watch});
    } else if (code != 0 and said == null and seatbelt.noPort(all.items)) {
        try shell.note(a, &all, "{s}", .{seatbelt.no_port});
    } else if (code != 0 and said == null and (std.mem.indexOf(u8, all.items, "sandbox_apply: Operation not permitted") != null or std.mem.indexOf(u8, all.items, "error: permissionDenied") != null)) {
        try shell.note(a, &all, "{s}", .{"It locks itself in, and that does not work twice: swift build and swift test take --disable-sandbox --build-system native. " ++ shell.as_user});
    } else if (code != 0 and said == null and !seatbelt.noProcs(all.items) and refused(all.items)) try shell.note(a, &all, "{s}", .{hint});
    return .{ .text = all.items, .code = if (said != null) 126 else code, .end = end, .ms = @intCast(shell.ms(io) - t0), .connected = connected };
}

const hint = "It may write in the project and in $TMPDIR (not /tmp), and listen on the usual ports of a development server. For more: " ++ shell.as_user;

fn refused(text: []const u8) bool {
    for ([_][]const u8{ "Operation not permitted", "operation not permitted", "EPERM", "PermissionError", "Permission denied" }) |s| if (std.mem.indexOf(u8, text, s) != null) return true;
    return false;
}

/// A /tmp for this one command.
fn once(a: Allocator, io: std.Io, cache: []const u8) ![]const u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    return std.fmt.allocPrint(a, "{s}-tmp-{x}", .{ cache, r });
}

/// The newest bash: the system's own is of 2007, and a model writes for a new one.
fn bash(io: std.Io) []const u8 {
    for ([_][]const u8{ "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/opt/local/bin/bash" }) |p| if (cwd().access(io, p, .{ .execute = true })) |_| return p else |_| {};
    return "/bin/bash";
}

const Places = struct { cache: []const u8, tmp: []const u8, proxy: ?u16, proxy_url: ?[]const u8 = null, own: []const u16, mark: []const u8, roots: ?[]const u8 };

/// What it may touch, and what it finds in its environment.
fn profile(a: Allocator, io: std.Io, o: Options, box: *const gitbox.Box, at: Places, env: *std.process.Environ.Map) ![]const u8 {
    var p: Profile = try .init(a);
    var path: std.ArrayList(u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty; // bwrap's
    const home_ = std.mem.trimEnd(u8, std.mem.span(c.getenv("HOME") orelse ""), "/");
    const home: []const u8 = if (home_.len > 0) cwd().realPathFileAlloc(io, home_, a) catch home_ else "";
    var it = std.mem.tokenizeScalar(u8, std.mem.span(c.getenv("PATH") orelse "/usr/bin:/bin:/usr/sbin:/sbin"), ':');
    while (it.next()) |x| {
        if (!std.fs.path.isAbsolute(x)) continue;
        const d = try shell.placeOf(a, io, x) orelse continue;
        if (path.items.len > 0) try path.append(a, ':');
        try path.appendSlice(a, d);
        if (shell.under(d, home)) if (shell.programs(d, home)) |q| try shell.show(a, io, &words, q, home);
    }
    if (home.len > 0) {
        try p.home(home);
        // what a venv, or a link on PATH, leads to
        for ([_][]const u8{ "/.rustup", "/.local/share/uv", "/.local/share/mise", "/.local/share/fnm", "/Library/Application Support/fnm", "/Library/Application Support/uv", "/.nvm", "/.pyenv", "/.volta" }) |s| try shell.show(a, io, &words, try std.mem.concat(a, u8, &.{ home, s }), home);
    }
    for (o.ro) |x| try words.appendSlice(a, &.{ "--ro-bind-try", x, x });
    var named: std.ArrayList([]const u8) = .empty;
    for (o.named) |x| try shell.showNamed(a, io, &named, x, home, if (o.ground) "" else o.root);
    try links(a, io, &words, named.items, at.cache, home);
    try p.bwrap(words.items);
    try p.writable(at.cache);
    try p.writable(at.tmp);
    if (o.ground) try p.names(o.root) else if (o.look) try p.reads(o.root) else {
        try p.writable(o.root);
        try p.bwrap(box.args.items);
        for (box.absent.items) |x| try p.never(x);
        // settings that start programs of the user's own agents
        for (try @import("../permissions/agent_dirs.zig").shut(a, io, o.root)) |x| try p.never(x);
        for (o.fixed) |x| try p.never(x); // and the scripts these name
    }
    for (o.hide) |x| try p.gone(x);

    const set = [_][2][]const u8{
        .{ "PATH", path.items }, .{ "HOME", at.cache },  .{ "CFFIXED_USER_HOME", at.cache }, .{ "TMPDIR", at.tmp },          .{ "TMP", at.tmp },              .{ "TEMP", at.tmp },
        .{ "LANG", "C.UTF-8" },  .{ "TERM", "dumb" },    .{ "NO_COLOR", "1" },               .{ "PAGER", "cat" },            .{ "GIT_PAGER", "cat" },         .{ "GIT_EDITOR", "true" },
        .{ "USER", user() },     .{ "LOGNAME", user() }, .{ "SHELL", "/bin/bash" },          .{ "GIT_OPTIONAL_LOCKS", "0" }, .{ "GIT_TERMINAL_PROMPT", "0" }, .{ "RUSTUP_HOME", try std.mem.concat(a, u8, &.{ home, "/.rustup" }) },
    };
    for (set) |s| try env.put(s[0], s[1]);
    // macOS tells of changed files through a service that a command cannot reach. These look themselves
    // then: chokidar (Vite and many more), watchpack (webpack, Next.js) and tsc.
    for ([_][2][]const u8{ .{ "CHOKIDAR_USEPOLLING", "1" }, .{ "WATCHPACK_POLLING", "true" }, .{ "TSC_WATCHFILE", "DynamicPriorityPolling" }, .{ "TSC_WATCHDIRECTORY", "RecursiveDirectoryUsingDynamicPriorityPolling" } }) |s| try env.put(s[0], s[1]);
    const ignore = for (box.args.items, 0..) |x, i| { // (Linux gives that file a place of its own)
        if (std.mem.eql(u8, x, gitbox.git_file)) break box.args.items[i - 1];
    } else "";
    for (box.env.items) |s| try env.put(s[0], if (std.mem.eql(u8, s[1], gitbox.git_file)) ignore else s[1]);
    if (at.roots) |f| {
        try p.reads(f);
        for (roots.names) |k| try env.put(k, f);
    }
    if (at.proxy_url) |url| {
        for ([_][]const u8{ "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY" }) |k| try env.put(k, url);
        for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |k| try env.put(k, "localhost,127.0.0.1,::1");
        try env.put("NODE_USE_ENV_PROXY", "1");
    }
    return p.text(at.proxy, at.own, at.mark);
}

fn user() []const u8 {
    return std.mem.span(c.getenv("USER") orelse "user");
}

/// Files the command names: readable where they are. For ~ and $HOME, which lead to the
/// sandbox's own HOME, a link stands there. That folder is the commands' own, so no link of
/// theirs is followed on the way.
fn links(a: Allocator, io: std.Io, words: *std.ArrayList([]const u8), named: []const []const u8, cache: []const u8, home: []const u8) !void {
    var i: usize = 0;
    while (i + 2 < named.len) : (i += 3) {
        const from = named[i + 1];
        const to = named[i + 2];
        if (!std.mem.startsWith(u8, to, shell.guest_home ++ "/")) {
            try words.appendSlice(a, named[i .. i + 3]);
            continue;
        }
        if (std.mem.eql(u8, from, "/dev/null") or !shell.under(from, home)) continue;
        var d = cwd().openDir(io, cache, .{ .follow_symlinks = false }) catch continue;
        defer d.close(io);
        var it = std.mem.tokenizeScalar(u8, to[shell.guest_home.len..], '/');
        while (it.next()) |x| if (it.peek() == null) {
            d.symLink(io, from, x, .{}) catch {}; // (there already, or a file of its own)
        } else {
            d.createDir(io, x, .default_dir) catch {};
            const n = d.openDir(io, x, .{ .follow_symlinks = false }) catch break;
            d.close(io);
            d = n;
        };
    }
}

/// The local ports it gets: a development server's usual ones and the numbers in its text, but
/// none where something of this computer listens. (What starts to listen there while the command
/// runs can be reached.)
fn ports(a: Allocator, command: []const u8) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    for ([_]u16{ 3000, 3001, 4000, 4173, 4200, 4321, 5000, 5173, 5174, 8000, 8080, 8081, 8888, 9000 }) |n| try out.append(a, n);
    var i: usize = 0;
    while (i < command.len and out.items.len < 40) {
        if (!std.ascii.isDigit(command[i])) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < command.len and std.ascii.isDigit(command[i])) i += 1;
        const n = std.fmt.parseInt(u16, command[from..i], 10) catch continue;
        if (n >= 1024 and std.mem.indexOfScalar(u16, out.items, n) == null) try out.append(a, n);
    }
    var k: usize = 0;
    for (out.items) |n| if (free(a, n)) {
        out.items[k] = n;
        k += 1;
    };
    return out.items[0..k];
}

/// Nothing listens there, at any address of this computer (to the sandbox all of them are
/// "localhost"): each could be taken. Nothing is sent, so the user's servers do not notice.
pub fn free(a: Allocator, port: u16) bool {
    const l = os.addresses(a) orelse return false;
    for (l) |*x| {
        @as(*c.sockaddr.in, @ptrCast(x)).port = std.mem.nativeToBig(u16, port); // the same place in both kinds
        if (!couldBe(@ptrCast(x))) return false;
    }
    return l.len > 0;
}

fn couldBe(sa: *const c.sockaddr) bool {
    const fd = os.socket(sa.family, os.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    const on: c_int = 1; // or a server that ended a moment ago would count
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &on, @sizeOf(c_int));
    const len: c.socklen_t = if (sa.family == c.AF.INET) @sizeOf(c.sockaddr.in) else @sizeOf(c.sockaddr.in6);
    return c.bind(fd, sa, len) == 0 or std.posix.errno(-1) != .ADDRINUSE;
}

const Watch = struct { net: ?*net_zig.Net = null, box: ?*const gitbox.Box = null, mark: ?*const procs.Mark = null, said: ?*?[]const u8 = null };

/// Reads the pipe until the command is over, or until time is up or `stop` says so.
fn pump(a: Allocator, io: std.Io, child: procs.Child, out: *shell.Kept, t0: i64, o: Options, w: Watch) !shell.End {
    var fds = [1]c.pollfd{.{ .fd = child.out, .events = c.POLL.IN, .revents = 0 }};
    var deadline = t0 + @as(i64, o.timeout_s) * 1000;
    const most: u64 = @max(least_memory, (if (@import("../../operating_systems/os.zig").macMem()) |m| m.avail else 0) / 2);
    var look = t0 + 500; // at its memory
    var over = false;
    var buf: [65536]u8 = undefined;
    defer if (o.log) |l| {
        l.follow(io, out.all.items, ""); // wanted in its last moment
        l.close(io);
    };
    while (true) {
        if (o.log) |l| l.follow(io, out.all.items, "");
        if (o.stop) |f| if (f(o.stop_ctx)) return .stopped;
        const now = shell.ms(io);
        if (now >= deadline) return if (over) .exited else .timeout;
        if (o.outside) if (o.aid) |x| {
            x.turn(x.ctx, child.pid);
            deadline += shell.ms(io) - now;
        };
        if (w.net) |n| if (n.waiting()) |host| {
            n.allow(if (o.may) |f| f(o.may_ctx, host) else false);
            deadline += shell.ms(io) - now; // the user's time to answer is not the command's
        };
        if (w.box) |b| if (b.broken()) |why| {
            w.said.?.* = why;
            return .stopped;
        };
        if (w.mark) |m| if (now >= look) {
            look = now + 500;
            if (procs.memory(m) > most) {
                w.said.?.* = try std.fmt.allocPrint(a, "it used more than {d} GB of memory", .{most >> 30});
                return .stopped;
            }
        };
        if (fds[0].fd < 0 and !over) {
            // (the pipe closes as it ends: that is a moment away)
            if (!procs.ended(child.pid)) _ = c.poll(&fds, 0, 2);
        } else if (c.poll(&fds, 1, 50) < 0) continue;
        if (fds[0].fd >= 0 and fds[0].revents != 0) {
            const n = c.read(child.out, &buf, buf.len);
            if (n <= 0) fds[0].fd = -1 else {
                try out.add(a, buf[0..@intCast(n)]);
                if (o.log) |l| l.follow(io, out.all.items, buf[0..@intCast(n)]);
                if (o.peek) |p| p.add(o.peek_n, buf[0..@intCast(n)]);
                continue;
            }
        }
        if (!over and procs.ended(child.pid)) {
            // what it left running goes with it, and lets go of the pipe
            over = true;
            if (w.mark) |m| _ = procs.end(m, child.pid, 2000) else procs.endGroup(child.pid);
            deadline = @min(deadline, shell.ms(io) + 2000);
        }
        if (over and fds[0].fd < 0) return .exited;
    }
}

/// As the user, with their network and logins, in a session of its own.
fn runOutside(a: Allocator, io: std.Io, o: Options) !Out {
    var env = try shell.outsideEnv(a, o);
    if (o.aid) |*x| try x.put(a, &env);
    const t0 = shell.ms(io);
    const child = try procs.start(a, &.{ "/bin/bash", "-c", try shell.Aid.line(&o, a), "bash", o.command }, &env, o.root, false);
    var out: shell.Kept = .{};
    const end = pump(a, io, child, &out, t0, o, .{}) catch |e| {
        procs.endGroup(child.pid);
        _ = procs.reap(child.pid);
        child.close();
        return e;
    };
    if (end != .exited) procs.endGroup(child.pid); // its session: our own child's number
    const code = procs.reap(child.pid);
    child.close();
    return .{ .text = try out.said(a, io, o, code != 0), .code = if (end == .exited) code else 128 + 9, .end = end, .ms = @intCast(shell.ms(io) - t0) };
}

var works: std.atomic.Value(u8) = .init(0); // 0 not tried, 1 yes, 2 no
var said_no: [300]u8 = undefined;
var said_n: usize = 0;
var trying: std.atomic.Mutex = .unlocked;

/// Null when the sandbox holds here, else why there is none. It is tried: a macOS that starts a
/// command and does not keep the rules is no sandbox.
pub fn check(gpa: Allocator, io: std.Io) ?[]const u8 {
    while (!trying.tryLock()) std.Thread.yield() catch {};
    defer trying.unlock();
    if (works.load(.acquire) == 0) works.store(if (triedBoth(gpa, io)) 1 else 2, .release);
    return if (works.load(.acquire) == 1) null else said_no[0..said_n];
}

fn say(what: []const u8, text: []const u8) void {
    said_n = 0;
    for ([_][]const u8{ what, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len] }) |s| {
        const n = @min(s.len, said_no.len - said_n);
        @memcpy(said_no[said_n..][0..n], s[0..n]);
        said_n += n;
    }
}

/// With what is shut in HOME "not there"; where macOS does not know how to say that, "not permitted".
fn triedBoth(gpa: Allocator, io: std.Io) bool {
    if (tried(gpa, io) catch false) return true;
    seatbelt.absent = false;
    return tried(gpa, io) catch false;
}

fn tried(gpa: Allocator, io: std.Io) !bool {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var r: [8]u8 = undefined;
    io.random(&r);
    const top = try std.fmt.allocPrint(a, "{s}/zinc-try-{x}", .{ std.mem.trimEnd(u8, std.mem.span(c.getenv("TMPDIR") orelse "/private/tmp"), "/"), r });
    try cwd().createDirPath(io, try std.fs.path.join(a, &.{ top, "p" }));
    defer cwd().deleteTree(io, top) catch {};
    const at = try cwd().realPathFileAlloc(io, top, a);
    try cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ at, "secret" }), .data = "SECRET" });
    const o: Options = .{
        .root = try std.fs.path.join(a, &.{ at, "p" }),
        .cache = try std.fs.path.join(a, &.{ at, "home" }),
        .command = "echo in > made; cat ../secret; echo out > ../made; echo done",
        .timeout_s = 20,
    };
    say("Commands are off: macOS does not keep one to the project", "");
    const x = try run(a, io, o);
    say("Commands are off: macOS did not keep one to the project as it should: ", x.text);
    const in = cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ o.root, "made" }), a, .limited(16)) catch return false;
    if (cwd().access(io, try std.fs.path.join(a, &.{ at, "made" }), .{})) |_| return false else |_| {}
    return x.code == 0 and std.mem.eql(u8, in, "in\n") and std.mem.endsWith(u8, x.text, "done\n") and std.mem.indexOf(u8, x.text, "SECRET") == null and std.mem.indexOf(u8, x.text, "../made: Operation not permitted") != null;
}
