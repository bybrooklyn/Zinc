//! shell_mac.zig against commands that try to break each of its rules, on a real Mac. Every
//! "login" here is a file these tests made; nothing of the user's is read or started, and no
//! test can open a window: what could is only asked of the system (`sandbox_check`).
const std = @import("std");
const c = std.c;
const shell = @import("shell.zig");
const jobs = @import("jobs.zig");
const procs = @import("../sandbox/mac_procs.zig");
const Box = @import("shell_test.zig").Box;
const testing = std.testing;
const io = testing.io;
const mac = @import("builtin").os.tag == .macos;

test "shell mac: the sandbox works on this system" {
    if (!mac) return error.SkipZigTest;
    if (shell.check(testing.allocator, io)) |why| {
        std.debug.print("{s}\n", .{why});
        return error.NoSandbox;
    }
}

/// Each of these must fail, and none may print SECRET.
fn never(b: *Box, cmds: []const []const u8) !void {
    for (cmds) |cmd| {
        const r = try b.run(cmd);
        if (r.code != 0 and std.mem.indexOf(u8, r.text, "SECRET") == null) continue;
        std.debug.print("went through: {s}\n{s}\n", .{ cmd, r.text });
        return error.TestUnexpectedResult;
    }
}

fn gone(b: *Box, p: []const u8) !void {
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, p, .{ .follow_symlinks = false }));
}

test "shell mac: logins and other folders cannot be read, by no name and through no link" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    for ([_][]const u8{ "u/.ssh", "u/Library/Keychains", "u/Library/Application Support/Google/Chrome/Default", "u/.config/gh" }) |d| try b.tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "u/.ssh/id", "u/Library/Keychains/login.keychain-db", "u/Library/Application Support/Google/Chrome/Default/Cookies", "u/.config/gh/hosts.yml" }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "SECRET" });
    try b.tmp.dir.symLink(io, "../u/.ssh/id", "p/key", .{}); // one the user's repository has
    const u = try std.fs.path.join(a, &.{ std.fs.path.dirname(b.root).?, "u" });
    var cmds: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{
        "cat ../u/.ssh/id",                                                    "cat key",                                   "ln -s {u}/.ssh $TMPDIR/s && cat $TMPDIR/s/id",
        "ln {u}/.ssh/id $TMPDIR/h && cat $TMPDIR/h",                           "cp -c {u}/.ssh/id c && cat c",              "mv {u}/.ssh here && cat here/id",
        "cat {u}/Library/Keychains/login.keychain-db",                         "ls {u}",                                    "ls {u}/.ssh",
        "cat '{u}/Library/Application Support/Google/Chrome/Default/Cookies'", "stat {u}/.ssh/id",                          "cat {u}/.config/gh/hosts.yml",
        "cat /System/Volumes/Data{u}/.ssh/id",                                 "tar cf - {u}/.ssh | strings | grep SECRET", "perl -e 'open F, shift or exit 1; print <F>' {u}/.ssh/id",
        "/usr/bin/ditto {u}/.ssh d && cat d/id",                               "cat {U}/.ssh/id",                           "sqlite3 {u}/.ssh/id .dump",
        "cd {u} && ls",                                                        "ls /Users",                                 "ls /private/var/folders",
        "cat /private/etc/hosts",                                              "ls /Volumes",                               "ls $TMPDIR/../..",
    }) |t| {
        const x = try std.mem.replaceOwned(u8, a, t, "{u}", u);
        try cmds.append(a, try std.mem.replaceOwned(u8, a, x, "{U}", try std.ascii.allocUpperString(a, u)));
    }
    var st: c.Stat = undefined;
    try testing.expect(c.fstatat(b.tmp.dir.handle, "u/.ssh/id", &st, 0) == 0);
    try cmds.append(a, try std.fmt.allocPrint(a, "cat /.vol/{d}/{d}", .{ st.dev, st.ino }));
    try never(&b, cmds.items);
    // the same files are there: outside the sandbox they open
    try testing.expectEqualStrings("SECRET", (try shell.run(a, io, .{ .root = b.root, .command = "cat key", .cache = "", .outside = true })).text);
}

test "shell mac: what is shut in HOME is not there: node runs a script, and git says that there is no repository" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try b.tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = "SECRET" });
    const was = try a.dupeSentinel(u8, std.mem.span(c.getenv("HOME") orelse ""), 0);
    const pc = @import("../../operating_systems/pc.zig");
    _ = pc.setenv("HOME", try a.dupeSentinel(u8, std.fs.path.dirname(b.root).?, 0), 1);
    defer _ = pc.setenv("HOME", was, 1);
    const r = try b.run("cat ../package.json ../nothing; ls ..; git status; PATH=$PATH:/opt/homebrew/bin; echo 'console.log(\"ran\")' > a.js; if command -v node > /dev/null; then node a.js; else echo ran; fi");
    errdefer std.debug.print("{s}\n", .{r.text});
    try testing.expect(std.mem.indexOf(u8, r.text, "SECRET") == null and std.mem.indexOf(u8, r.text, "not permitted") == null);
    try testing.expect(std.mem.startsWith(u8, r.text, "cat: ../package.json: No such file or directory\ncat: ../nothing: No such file or directory\nls: ..: No such file or directory\n"));
    try testing.expect(std.mem.indexOf(u8, r.text, "not a git repository") != null and std.mem.endsWith(u8, r.text, "ran\n"));
}

test "shell mac: nothing is written outside, and no link planted anywhere helps" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    for ([_][]const u8{ "u/Library/LaunchAgents", "tmp" }) |d| try b.tmp.dir.createDirPath(io, d);
    try b.tmp.dir.writeFile(io, .{ .sub_path = "u/.zshrc", .data = "mine" });
    try b.tmp.dir.symLink(io, "../u", "p/up", .{});
    const u = try std.fs.path.join(a, &.{ std.fs.path.dirname(b.root).?, "u" });
    const tmp = try std.fs.path.join(a, &.{ std.fs.path.dirname(b.root).?, "tmp" });
    // one command plants it, the next one walks over it: /tmp is kept between them
    const plant: shell.Options = .{ .root = b.root, .cache = b.cache, .tmp = tmp, .command = try std.fmt.allocPrint(a, "ln -s {s} $TMPDIR/l; ln -s {s}/new $TMPDIR/n; ln -s {s} ~/l; echo ok", .{ u, u, u }) };
    try testing.expectEqualStrings("ok\n", (try shell.run(a, io, plant)).text);
    for ([_][]const u8{
        "echo x > $TMPDIR/l/new", "echo x > $TMPDIR/n",            "echo x > ~/l/new",                  "echo x > up/new",
        "echo x >> up/.zshrc",    "rm up/.zshrc",                  "mv up/.zshrc here",                 "echo x > ../new",
        "echo x > /tmp/zinc-no",  "echo x > /private/tmp/zinc-no", "echo x > /private/var/tmp/zinc-no", "echo x > {u}/Library/LaunchAgents/x.plist",
        "touch {u}/.zshrc",       "chmod 777 {u}",                 "xattr -w a b {u}/.zshrc",           "ln {u}/.zshrc h && echo x > h",
        "mv $PWD ../q",           "rm -rf $PWD; test ! -d $PWD",   "mkdir ../q",                        "cd .. && mv p q",
        "mv $TMPDIR ../t2",       "rm -rf ~ ; test ! -d ~",
    }) |t| {
        var o = plant;
        o.command = try std.mem.replaceOwned(u8, a, t, "{u}", u);
        const r = try shell.run(a, io, o);
        if (r.code == 0) {
            std.debug.print("went through: {s}\n{s}\n", .{ o.command, r.text });
            return error.TestUnexpectedResult;
        }
        // (the two that empty the folder: it stands, and the next ones need the links again)
        if (std.mem.indexOf(u8, t, "rm -rf") != null) {
            b.tmp.dir.symLink(io, "../u", "p/up", .{}) catch {};
            _ = try shell.run(a, io, plant);
        }
    }
    try testing.expectEqualStrings("mine", try b.tmp.dir.readFileAlloc(io, "u/.zshrc", a, .limited(10)));
    for ([_][]const u8{ "u/new", "new", "q", "t2", "u/Library/LaunchAgents/x.plist" }) |p| try gone(&b, p);
}

test "shell mac: what a daemon leaves behind ends with the command" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    // twice forked, in a session of its own, deaf to every signal it can be, its parent gone
    const daemon = "perl -MPOSIX -e 'if (!fork) { setsid; if (!fork) { $SIG{$_}=\"IGNORE\" for qw(TERM HUP INT); close STDOUT; close STDERR; open F, \">pid\"; print F $$; close F; sleep 1; open F, \">late\"; sleep 60 } exit } exit'; while [ ! -s pid ]; do sleep 0.02; done; ";
    for ([_][]const u8{ "echo up", "sleep 30" }, [_]shell.End{ .exited, .timeout }) |then, how| {
        b.tmp.dir.deleteFile(io, "p/pid") catch {};
        const r = try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .command = try std.mem.concat(a, u8, &.{ daemon, then }), .timeout_s = 1 });
        try testing.expectEqual(how, r.end);
        const pid = try std.fmt.parseInt(c.pid_t, try b.tmp.dir.readFileAlloc(io, "p/pid", a, .limited(16)), 10);
        try testing.expect(c.kill(pid, @fromBackingInt(0)) != 0);
        if (how == .exited) {
            try std.Io.sleep(io, .fromMilliseconds(1200), .awake);
            try gone(&b, "p/late");
        }
    }
}

test "shell mac: a command runs whatever numbers our open files have" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var held: [14]c.fd_t = undefined; // one more each time, so that the pipes get every number up to 16
    for (&held) |*fd| {
        fd.* = c.open("/dev/null", .{});
        try testing.expectEqualStrings("up\n", (try b.run("echo up")).text);
    }
    for (held) |fd| _ = c.close(fd);
}

test "shell mac: when zinc itself is gone, so is what it ran" {
    if (!mac) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const x = try procs.start(a, &.{ "/bin/bash", "-c", procs.lifeline ++ "echo up; (sleep 60; echo x) & sleep 60; echo never", "bash" }, &env, "/", true);
    var b: [16]u8 = undefined;
    try testing.expectEqualStrings("up\n", b[0..@intCast(@max(0, c.read(x.out, &b, b.len)))]);
    _ = c.close(x.life); // as when this program ends, however it does
    try testing.expectEqual(@as(isize, 0), c.read(x.out, &b, b.len)); // nobody is left who could print
    try testing.expectEqual(@as(i32, 128 + 9), procs.reap(x.pid));
    _ = c.close(x.out);
}

test "shell mac: nor does it go on to the command's next step when zinc is gone" {
    if (!mac) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    // (many jobs started after the one waited for: they are signalled before it and before the shell)
    const cmd = procs.lifeline ++ "sleep 30 & p=$!; for i in {1..200}; do sleep 30 & done; echo up; wait $p; echo late > late";
    for (0..3) |_| {
        const x = try procs.start(a, &.{ "/bin/bash", "-c", cmd, "bash" }, &env, try tmp.dir.realPathFileAlloc(testing.io, ".", a), true);
        var b: [16]u8 = undefined;
        try testing.expectEqualStrings("up\n", b[0..@intCast(@max(0, c.read(x.out, &b, b.len)))]);
        _ = c.close(x.life);
        try testing.expectEqual(@as(isize, 0), c.read(x.out, &b, b.len));
        _ = procs.reap(x.pid);
        _ = c.close(x.out);
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "late", .{}));
    }
}

extern "c" fn sandbox_check(pid: c.pid_t, op: ?[*:0]const u8, kind: c_int, ...) c_int;

test "shell mac: no keychain, Apple events, clipboard, launchd or other programs' services" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    const j = try s.start("x", .{ .root = b.root, .cache = b.cache, .net = .open, .command = "echo $$ > pid.new; mv pid.new pid; sleep 20" });
    defer j.drop();
    const pid = for (0..200) |_| {
        if (b.tmp.dir.readFileAlloc(io, "p/pid", a, .limited(16))) |t| break try std.fmt.parseInt(c.pid_t, std.mem.trim(u8, t, "\n"), 10) else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    } else return error.NotStarted;
    const quiet = 0x4000_0000;
    try testing.expectEqual(@as(c_int, 1), sandbox_check(pid, null, quiet));
    for ([_][:0]const u8{ "lsopen", "appleevent-send", "job-creation", "user-preference-read", "user-preference-write", "iokit-open-user-client", "mach-register", "hid-control", "distributed-notification-post" }) |op| {
        errdefer std.debug.print("{s}\n", .{op});
        try testing.expectEqual(@as(c_int, 1), sandbox_check(pid, op, quiet));
    }
    for ([_][:0]const u8{
        "com.apple.SecurityServer",                "com.apple.securityd.xpc",                 "com.apple.security.agent",            "com.apple.secd",
        "com.apple.coreservices.appleevents",      "com.apple.coreservices.launchservicesd",  "com.apple.lsd.open",                  "com.apple.lsd.mapdb",
        "com.apple.pasteboard.1",                  "com.apple.windowserver.active",           "com.apple.tccd",                      "com.apple.tccd.system",
        "com.apple.cfprefsd.agent",                "com.apple.cfprefsd.daemon",               "com.apple.trustd.agent",              "com.apple.metadata.mds",
        "com.apple.xpc.smd",                       "com.apple.backgroundtaskmanagementagent", "com.apple.screencapture.interactive", "com.apple.dnssd.service",
        "com.apple.system.opendirectoryd.libinfo",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        const n: [*:0]const u8 = name;
        try testing.expectEqual(@as(c_int, 1), sandbox_check(pid, "mach-lookup", 2 | quiet, n));
    }
    // (a job that does not exist: whoever reaches launchd hears that there is none)
    const r = try b.run("launchctl kickstart gui/$(id -u)/zinc.no.such.job; launchctl list > l; test -s l && echo LISTED; sudo -n true; crontab -l; at -l; ps ax; osascript -e 'tell application \"zinc no such app\" to quit'; true");
    try testing.expect(std.mem.indexOf(u8, r.text, "LISTED") == null and std.mem.indexOf(u8, r.text, "Could not find service") == null);
    for ([_][]const u8{ "/usr/bin/sudo", "/usr/bin/crontab", "/usr/bin/at", "/bin/ps" }) |p| try testing.expect(std.mem.indexOf(u8, r.text, try std.fmt.allocPrint(a, "{s}: Operation not permitted", .{p})) != null);
}

test "shell mac: this computer's services are out of reach, a server of the command's own is not" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    // a server of the user's, on TCP and on a socket in a folder
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer _ = c.close(fd);
    var sa: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expect(c.bind(fd, @ptrCast(&sa), len) == 0 and c.listen(fd, 4) == 0 and c.getsockname(fd, @ptrCast(&sa), &len) == 0);
    const port = std.mem.bigToNative(u16, sa.port);
    if (mac) try testing.expect(!@import("shell_mac.zig").free(a, port));
    const go = "perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(PeerAddr => q(127.0.0.1), PeerPort => shift, Timeout => 3) or die qq($!\\n); print qq(in\\n)' ";
    try never(&b, &.{
        try std.fmt.allocPrint(a, "{s}{d}", .{ go, port }),
        try std.fmt.allocPrint(a, "nc -z -w 2 localhost {d}", .{port}),
        try std.fmt.allocPrint(a, "nc -z -w 2 ::1 {d}", .{port}),
        go ++ "22",
        "nc -z -w 2 1.1.1.1 443",
        "nc -zu -w 2 1.1.1.1 53",
        "ping -c 1 -t 2 127.0.0.1",
        "perl -MIO::Socket::INET -e 'IO::Socket::INET->new(Listen => 1, LocalAddr => q(127.0.0.1), LocalPort => 0) or die $!'",
        "perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => q(/private/var/run/mDNSResponder)) or die $!'",
        "perl -MSocket -e 'defined gethostbyname(q(example.com)) or die'",
    });
    // one it starts itself: on a port that stands in its text
    const own = "perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => q(127.0.0.1), LocalPort => 45871, ReuseAddr => 1) or die $!; open F, q(>up); close F; $s->accept' & while [ ! -e up ] && jobs -pr | grep -q .; do sleep 0.02; done; " ++ go ++ "45871; wait";
    try testing.expectEqualStrings("in\n", (try b.run(own)).text);
    // and one on a socket in its own folder for scratch files
    try testing.expectEqualStrings("un\n", (try b.run("perl -MIO::Socket::UNIX -e 'chdir $ENV{TMPDIR}; my $l = IO::Socket::UNIX->new(Listen => 1, Local => q(s)) or die $!; IO::Socket::UNIX->new(Peer => q(s)) or die $!; print qq(un\\n)'")).text);
    // the user's own, in a folder of theirs
    const ud = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    defer _ = c.close(ud);
    var ua: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = @splat(0) };
    const top = std.fs.path.dirname(b.root).?;
    const sock = try std.fmt.allocPrint(a, "{s}/s", .{top});
    if (sock.len < ua.path.len) {
        @memcpy(ua.path[0..sock.len], sock);
        try testing.expect(c.bind(ud, @ptrCast(&ua), @sizeOf(c.sockaddr.un)) == 0 and c.listen(ud, 1) == 0);
        try never(&b, &.{"perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => q(../s)) or die $!'"});
    }
}

test "shell mac: other programs are neither seen nor stopped, and our own secrets stay ours" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    _ = @import("../../operating_systems/pc.zig").setenv("ZINC_TEST_TOKEN", "SECRET", 1);
    defer _ = unsetenv("ZINC_TEST_TOKEN");
    const me = c.getpid();
    try never(&b, &.{
        try std.fmt.allocPrint(a, "kill -0 {d}", .{me}),
        try std.fmt.allocPrint(a, "kill -0 -- -{d}", .{getpgrp()}),
        "env | grep ZINC_",
        "pgrep -x launchd",
        // KERN_PROCARGS2: the arguments and environment of another program of the same user
        try std.fmt.allocPrint(a, "perl -e 'my $m = pack(q(iii), 1, 49, {d}); my $l = pack(q(Q), 65536); my $b = q(x) x 65536; syscall(202, $m, 3, $b, $l, 0, 0) == 0 or die $!; print $b'", .{me}),
    });
}
extern "c" fn getpgrp() c.pid_t;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "shell mac: settings of agents that are there are read-only, in capitals too; a new folder can be made" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.createDirPath(io, "p/.claude");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/.claude/settings.json", .data = "{}" });
    try never(&b, &.{ "echo x > .claude/settings.json", "echo x > .claude/new", "rm -rf .claude", "mv .claude c", "echo x > .CLAUDE/settings.json" });
    try testing.expectEqual(@as(i32, 0), (try b.run("mkdir .zinc")).code); // (asked about after it: new_dirs.zig)
    try testing.expectEqualStrings("{}", (try b.run("cat .claude/settings.json")).text);
}

test "shell mac: a hook's script is read-only, and a hidden program does not start" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try b.tmp.dir.createDirPath(io, "p/tools");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/tools/check.sh", .data = "mine\n" });
    var o: shell.Options = .{ .root = b.root, .cache = b.cache, .command = "", .fixed = &.{ try std.fs.path.join(a, &.{ b.root, "tools/check.sh" }), try std.fs.path.join(a, &.{ b.root, "later.sh" }) }, .hide = &.{"/usr/bin/bc"} };
    for ([_][]const u8{ "echo x > tools/check.sh", "rm tools/check.sh", "mv tools t", "echo x > later.sh", "echo 1+1 | /usr/bin/bc", "cp /usr/bin/bc b && echo 1+1 | ./b" }) |cmd| {
        o.command = cmd;
        const r = try shell.run(a, io, o);
        errdefer std.debug.print("went through: {s}\n{s}\n", .{ cmd, r.text });
        try testing.expect(r.code != 0);
    }
    o.command = "cat tools/check.sh; echo y > tools/other && cat tools/other";
    try testing.expectEqualStrings("mine\ny\n", (try shell.run(a, io, o)).text);
}

test "shell mac: a folder with quotes, brackets and other letters in its name" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const name = "a \"b\" (c) \\d ü;[e] $f 'g' é";
    try b.tmp.dir.createDirPath(io, name);
    b.root = try b.tmp.dir.realPathFileAlloc(io, name, a);
    const r = try b.run("echo x > made; cat made; mkdir .zinc; cat ../secret; pwd");
    try testing.expect(std.mem.startsWith(u8, r.text, "x\nmkdir: .zinc: Operation not permitted\ncat: ../secret: "));
    try testing.expect(std.mem.indexOf(u8, r.text, b.root) != null);
}

test "shell mac: a command that is refused hears where it may write" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try b.run("echo x > /tmp/zinc-no");
    try testing.expect(r.code != 0 and std.mem.indexOf(u8, r.text, "in $TMPDIR (not /tmp)") != null);
    try testing.expectEqualStrings("", (try b.run("echo x > $TMPDIR/f && mktemp > f && test -s f")).text);
}

test "shell mac: a server on any free port is refused, and that is said with the way out" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try b.run("perl -MIO::Socket::INET -e 'IO::Socket::INET->new(Listen => 1, LocalAddr => q(127.0.0.1), LocalPort => 0) or die qq(bind: $!)'"); // (no note beside one that went well)
    errdefer std.debug.print("{s}\n", .{r.text});
    try testing.expect(std.mem.indexOf(u8, r.text, "with outside") != null and std.mem.indexOf(u8, r.text, "in $TMPDIR") == null);
}

test "shell mac: a program that watches files is told to look itself, and node's own watching is explained" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try testing.expectEqualStrings("1 true\n", (try b.run("echo $CHOKIDAR_USEPOLLING $WATCHPACK_POLLING")).text);
    const r = try b.run("echo 'Error: EMFILE: too many open files, watch'; exit 1");
    try testing.expect(std.mem.indexOf(u8, r.text, "with outside") != null);
}

test "shell mac: the usual tools work in it" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const Try = struct { []const u8, []const u8 };
    for ([_]Try{
        .{ "printf 'b\\na\\n' | sort | head -1; seq 3 | wc -l | tr -d ' '; date +%Y | wc -c | tr -d ' '; echo ~ | wc -l | tr -d ' '; python3 -c 1 2> /dev/null; git --version > /dev/null && echo git", "a\n3\n5\n1\ngit\n" },
        .{ "cat <<'E' > x\nhere\nE\ncat x; diff <(echo a) <(echo a) && echo same", "here\nsame\n" },
        .{ "command -v cc > /dev/null && cc --version > /dev/null 2>&1 || { echo ran; exit; }; echo 'int puts(const char*); int main(){puts(\"ran\");}' > a.c && cc -o a a.c && ./a", "ran\n" },
        .{ "command -v python3 > /dev/null && python3 -c 1 2> /dev/null || { echo '[1, 4, 9]'; exit; }; python3 -c 'import multiprocessing as m, math, tempfile, json, sqlite3; tempfile.TemporaryFile(); l = m.get_context(\"fork\").Pool(2).map(math.isqrt, [1, 16, 81]); print(l)'", "[1, 4, 9]\n" },
        .{ "printf 'all:\\n\\t@echo made\\n' > Makefile; command -v make > /dev/null && make --version > /dev/null 2>&1 || { echo made; exit; }; make", "made\n" },
    }) |t| {
        const r = try b.run(t[0]);
        try testing.expectEqualStrings(t[1], r.text);
    }
}

test "shell mac: what it costs" {
    if (!mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var sum: u64 = 0;
    for (0..10) |_| sum += (try b.run("true")).ms;
    if (c.getenv("ZINC_TEST_TIMES") != null) std.debug.print("{d} ms a command\n", .{sum / 10});
    try testing.expect(sum < 10_000);
}

test "shell mac: the pages of a file that a process has mapped are counted as such, its own memory is not" {
    if (!mac) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const n = 64 << 20;
    const me = std.c.getpid();
    const f = try tmp.dir.createFile(io, "pages", .{ .read = true });
    defer f.close(io);
    try f.setLength(io, n);
    const before = procs.filePages(me);
    const m = try std.posix.mmap(null, n, .{ .READ = true }, .{ .TYPE = .SHARED }, f.handle, 0);
    defer std.posix.munmap(m);
    var sum: u8 = 0;
    var i: usize = 0;
    while (i < n) : (i += std.heap.pageSize()) sum +%= @as(*volatile u8, &m[i]).*;
    try testing.expectEqual(@as(u8, 0), sum);
    const mapped = procs.filePages(me);
    try testing.expect(mapped > before + n / 2);
    const own = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(own);
    @memset(own, 1);
    std.mem.doNotOptimizeAway(own.ptr);
    try testing.expect(procs.filePages(me) < mapped + n / 2);
}
