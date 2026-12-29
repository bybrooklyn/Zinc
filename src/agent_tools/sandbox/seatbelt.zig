//! run_command's sandbox on macOS, as a profile for /usr/bin/sandbox-exec (Seatbelt). All is
//! refused but what stands here, and of two rules that fit the later one counts: first what may
//! be read, then what may be written, last what stays shut in all of it. The folders come from
//! the same code as on Linux (shell.zig, gitbox.zig), which names them in bwrap's words. The
//! kernel looks at the real path of what is opened, so no link leads around a rule.
//! Only text is made here: shell_mac.zig runs it, and the tests of the text run everywhere.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const program = "/usr/bin/sandbox-exec";
const longest = 1000; // bytes of a string in a profile: from 1,025 on all of it is refused

/// Everything a program needs to start, and nothing that leads to another program: no lookups of
/// the keychain (SecurityServer), Apple events, Launch Services, the clipboard or the settings of
/// other programs, no jobs for launchd. `deny default` leaves some things open: without the second
/// deny a command reads the arguments and environment of every program of the user. And launchd
/// would still start a service for it (`launchctl kickstart`), so a command gets no way to launchd
/// at all (mac_procs.zig). It is like a container then: its user has a number and no name.
const head =
    \\(version 1)
    \\(deny default)
    \\(deny process-info* nvram* mach-bootstrap mach-cross-domain-lookup darwin-notification-post)
    \\(deny iokit-get-properties (iokit-property "IOPlatformSerialNumber" "IOPlatformUUID" "IOMACAddress"))
    \\(allow process-exec* process-fork)
    \\(allow signal process-info* (target same-sandbox))
    \\(allow sysctl-read (sysctl-name-prefix "hw.")
    \\  (sysctl-name "kern.argmax" "kern.bootargs" "kern.boottime" "kern.clockrate" "kern.hostname" "kern.iossupportversion" "kern.maxfiles" "kern.maxfilesperproc" "kern.maxproc" "kern.maxprocperuid" "kern.ngroups" "kern.osproductversion" "kern.osproductversioncompat" "kern.osrelease" "kern.osrevision" "kern.ostype" "kern.osvariant_status" "kern.osversion" "kern.secure_kernel" "kern.sysv.semmns" "kern.tcsm_available" "kern.tcsm_enable" "kern.usrstack64" "kern.version" "kern.willshutdown" "kern.ipc.maxsockbuf" "kern.ipc.somaxconn" "machdep.cpu.brand_string" "machdep.cpu.core_count" "machdep.cpu.thread_count" "machdep.ptrauth_enabled" "net.inet.ip.portrange.first" "net.inet.ip.portrange.last" "security.mac.lockdown_mode_state" "sysctl.proc_cputype" "sysctl.proc_translated" "vm.loadavg" "vm.overcommit" "vm.page_pageable_internal_count" "vm.pagesize"))
    \\(allow sysctl-write (sysctl-name "kern.tcsm_enable" "kern.grade_cputype"))
    \\(allow ipc-posix-sem)
    \\(allow ipc-posix-shm* (ipc-posix-name-prefix "/psm_" "/wnsm_" "/__KMP_REGISTERED_LIB_" "/PostgreSQL."))
    \\(allow file-read* (literal "/"))
    \\(allow file-read-metadata (literal "/etc") (literal "/tmp") (literal "/var") (literal "/private") (literal "/private/tmp") (literal "/dev"))
    \\(allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero") (subpath "/dev/fd") (literal "/dev/stdin") (literal "/dev/stdout") (literal "/dev/stderr"))
    \\(allow file-read* (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/autofs_nowait"))
    \\(allow file-read* file-write-data file-ioctl (literal "/dev/dtracehelper"))
    \\(allow file-ioctl (literal "/dev/null") (literal "/dev/zero") (literal "/dev/random") (literal "/dev/urandom"))
    \\(allow file-read* file-write* (require-all (vnode-type REGULAR-FILE) (regex #"^/private/tmp/diff\.[A-Za-z0-9]+$")))
    \\(allow pseudo-tty)
    \\(allow file-read* file-write* file-ioctl (literal "/dev/ptmx"))
    \\(allow file-read* file-write* file-ioctl (require-all (regex #"^/dev/ttys[0-9]+$") (extension "com.apple.sandbox.pty")))
    \\
;

/// The system's programs, their libraries and settings, and apps. Nobody's own files.
// (/usr/bin/diff keeps what comes from a pipe in /tmp, whatever $TMPDIR says: that name alone is let in)
const system = [_][]const u8{
    "/usr",                                          "/bin",                     "/sbin",                             "/System",              "/opt",                "/Applications",
    "/Library/Apple",                                "/Library/Developer",       "/Library/Frameworks",               "/Library/Java",        "/Library/Perl",       "/Library/Python",
    "/Library/Ruby",                                 "/Library/TeX",             "/Library/Fonts",                    "/nix",                 "/private/etc",        "/private/var/select",
    "/Library/Preferences/com.apple.dt.Xcode.plist", "/private/var/db/timezone", "/private/var/db/xcode_select_link", "/private/var/db/dyld", "/private/var/db/oah", "/private/var/db/DarwinDirectory",
};
/// In those: the same drive under another name, databases of servers, names of this network's computers.
const system_shut = [_][]const u8{ "/System/Volumes", "/opt/homebrew/var", "/usr/local/var", "/opt/local/var", "/private/etc/hosts", "/private/etc/master.passwd", "/private/etc/ssh", "/private/etc/krb5.keytab" };
const system_again = [_][]const u8{"/System/Volumes/Preboot/Cryptexes"};

/// What is shut in HOME is "not there", as on Linux. With "not permitted" node ends at the first
/// folder over a script where it looks for a package.json, and git in a folder that has no .git.
/// False: this macOS does not know that word of the language (shell_mac.zig tries it).
pub var absent = true;

pub const Profile = struct {
    a: Allocator,
    read: std.ArrayList(u8) = .empty,
    write: std.ArrayList(u8) = .empty,
    shut: std.ArrayList(u8) = .empty, // last
    writes: std.ArrayList([]const u8) = .empty,
    held: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(a: Allocator) !Profile {
        var p: Profile = .{ .a = a };
        try p.read.appendSlice(a, head);
        for (system) |d| try p.reads(d);
        for (system_shut) |d| try p.hide(d);
        for (system_again) |d| try p.reads(d);
        return p;
    }

    /// To read, with the way there: a program asks what each folder over it is.
    pub fn reads(p: *Profile, d: []const u8) !void {
        const s = try quoted(p.a, d);
        try p.read.print(p.a, "(allow file-read-metadata file-test-existence (path-ancestors {s}))\n(allow file-read* file-test-existence file-map-executable (subpath {s}))\n", .{ s, s });
    }

    /// A folder's own names, and nothing of what is in the files or folders there.
    pub fn names(p: *Profile, d: []const u8) !void {
        const s = try quoted(p.a, d);
        try p.read.print(p.a, "(allow file-read-metadata file-test-existence (path-ancestors {s}))\n(allow file-read* file-test-existence (literal {s}))\n", .{ s, s });
    }

    /// The user's HOME: not even whether a file of some name is there. (Not for all paths: what is
    /// not there is judged by the path as it was typed, before links, and /var and /etc are links.)
    pub fn home(p: *Profile, d: []const u8) !void {
        try p.read.print(p.a, "(deny file-read* file-test-existence{s} (subpath {s}))\n", .{ as(), try quoted(p.a, d) });
    }

    fn as() []const u8 {
        return if (absent) " (with errno ENOENT)" else "";
    }

    pub fn hide(p: *Profile, d: []const u8) !void {
        try p.read.print(p.a, "(deny file-read* file-test-existence file-map-executable{s} (subpath {s}))\n", .{ as(), try quoted(p.a, d) });
    }

    /// Everything in it may be changed. The folder itself stays where it is.
    pub fn writable(p: *Profile, d: []const u8) !void {
        const s = try quoted(p.a, d);
        try p.write.print(p.a, "(allow file-read-metadata file-test-existence (path-ancestors {s}))\n(allow file-read* file-test-existence file-write* file-map-executable (subpath {s}))\n(allow network-bind network-inbound (local unix-socket (subpath {s})))\n(allow network-outbound (remote unix-socket (subpath {s})))\n", .{ s, s, s, s });
        try p.writes.append(p.a, d);
        try p.hold(d);
    }

    /// Not to be changed, and none of the folders over it can be moved away with it.
    pub fn fixed(p: *Profile, d: []const u8) !void {
        try p.shut.print(p.a, "(deny file-write* (subpath {s}))\n", .{try quoted(p.a, d)});
        try p.above(d);
    }

    /// Cannot be read or started, wherever it stands.
    pub fn gone(p: *Profile, d: []const u8) !void {
        try p.shut.print(p.a, "(deny file-read* file-write* file-map-executable process-exec* (subpath {s}))\n", .{try quoted(p.a, d)});
        try p.above(d);
    }

    /// The same for something that is not there yet. The drive takes ".GIT" for ".git".
    pub fn never(p: *Profile, d: []const u8) !void {
        const r = try anyCase(p.a, d);
        if (r.len > longest) try p.fixed(d) else try p.shut.print(p.a, "(deny file-write* (regex {s}))\n", .{try quoted(p.a, r)});
        try p.above(d);
    }

    fn above(p: *Profile, d: []const u8) !void {
        for (p.writes.items) |w| if (inside(d, w)) {
            var i = w.len + 1;
            while (std.mem.indexOfScalarPos(u8, d, i, '/')) |e| : (i = e + 1) try p.hold(d[0..e]);
        };
    }

    fn hold(p: *Profile, d: []const u8) !void {
        if ((try p.held.getOrPut(p.a, d)).found_existing) return;
        try p.shut.print(p.a, "(deny file-write-unlink file-write-create (literal {s}))\n", .{try quoted(p.a, d)});
    }

    /// What shell.zig's `show`, `showNamed` and gitbox.zig say to bwrap. An option that is not
    /// known here must not pass in silence.
    pub fn bwrap(p: *Profile, args: []const []const u8) !void {
        var fix: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < args.len) {
            const o = args[i];
            if (eql(o, "--tmpfs") and i + 1 < args.len) {
                try p.hide(args[i + 1]);
                i += 2;
                continue;
            }
            if (i + 2 >= args.len) return error.NotForSeatbelt;
            const from = args[i + 1];
            const to = args[i + 2];
            i += 3;
            const same = eql(from, to);
            if (eql(o, "--bind") and same) {
                if (!p.isWritable(to)) try p.writable(to) else {
                    // one worktree in the read-only folder of all of them; else only a place to hold
                    for (fix.items) |x| if (inside(to, x)) {
                        try p.shut.print(p.a, "(allow file-write* file-write-unlink file-write-create (subpath {s}))\n", .{try quoted(p.a, to)});
                        break;
                    };
                    try p.hold(to);
                }
            } else if (eql(o, "--ro-bind") or eql(o, "--ro-bind-try")) {
                if (eql(from, "/dev/null")) try p.hide(to) else {
                    if (p.isWritable(to)) {
                        try p.fixed(to);
                        try fix.append(p.a, to);
                    } else try p.reads(from); // (`to` elsewhere: the caller sees to it)
                }
            } else return error.NotForSeatbelt;
        }
    }

    fn isWritable(p: *const Profile, d: []const u8) bool {
        for (p.writes.items) |w| if (inside(d, w)) return true;
        return false;
    }

    /// The proxy of sandbox_net.zig, and `own`: local ports where nothing of this computer
    /// listens. `mark` tells the command's processes from all others (mac_procs.zig).
    pub fn text(p: *Profile, proxy: ?u16, own: []const u16, mark: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ p.read.items, p.write.items, p.shut.items }) |s| try out.appendSlice(p.a, s);
        try out.appendSlice(p.a, "(deny file-write-setugid file-write-mount file-write-unmount)\n");
        if (proxy) |n| try out.print(p.a, "(allow network-outbound (remote tcp \"localhost:{d}\"))\n", .{n});
        for (own) |n| try out.print(p.a, "(allow network-bind network-inbound (local tcp \"localhost:{d}\"))\n(allow network-outbound (remote tcp \"localhost:{d}\"))\n", .{ n, n });
        try out.print(p.a, "(allow mach-lookup (global-name \"{s}\"))\n", .{mark});
        return out.items;
    }
};

/// Under a command that wanted a server on any free port, as tests do. The language above knows no
/// range of ports, and with all of them open a command could stand in front of a local database
/// (tried 2026-12-24), so there is no rule for it.
pub const no_port = "It could not open a server on just any free port (port 0), as many tests do. The code is not at fault. " ++ @import("../shell/shell.zig").as_user;

/// Node's words for it; no file limit was reached.
pub const watch_error = "EMFILE: too many open files, watch";
pub const no_watch = "It could not watch files for changes, which node calls too many open files. " ++ @import("../shell/shell.zig").as_user;

/// Whether that is what went wrong: Go, node, Python and others say it each in their own way.
pub fn noPort(text: []const u8) bool {
    for ([_][]const u8{ "operation not permitted", "eperm", "permissiondenied" }) |w| {
        var i: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, i, w)) |at| : (i = at + w.len) {
            const near = text[at -| 300..@min(text.len, at + 100)]; // (Python names the call some lines before)
            for ([_][]const u8{ "bind:", "bind(", "listen eperm", "failed to listen", "failed to bind" }) |x| if (std.ascii.findIgnoreCase(near, x) != null) return true;
        }
    }
    return false;
}

/// Under a command that looked for programs: it sees none but its own, and killall even says that
/// there are none, so a server looks stopped while it runs.
pub const no_procs = "The sandbox cannot see the computer's other programs: ps, top, pgrep, pkill, killall and lsof find nothing here, also what runs. " ++ @import("../shell/shell.zig").as_user;

/// Whether one of those said so (their words on macOS 27). Some leave the exit code at 0, behind a pipe.
pub fn noProcs(text: []const u8) bool {
    for ([_][]const u8{
        "/bin/ps: Operation not permitted",
        "/usr/bin/top: Operation not permitted",
        "pgrep: Cannot get process list",
        "pkill: Cannot get process list",
        "lsof: can't get PID byte count: Operation not permitted",
        "No matching processes belonging to you were found",
    }) |s| if (std.mem.indexOf(u8, text, s) != null) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn inside(d: []const u8, in: []const u8) bool {
    return std.mem.startsWith(u8, d, in) and (d.len == in.len or d[in.len] == '/');
}

pub fn quoted(a: Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0 or s.len > longest or std.mem.indexOfScalar(u8, s, 0) != null) return error.NameTooLong;
    var out: std.ArrayList(u8) = try .initCapacity(a, 2 * s.len + 2);
    out.appendAssumeCapacity('"');
    for (s) |c| {
        if (c == '"' or c == '\\') out.appendAssumeCapacity('\\');
        out.appendAssumeCapacity(c);
    }
    out.appendAssumeCapacity('"');
    return out.items;
}

/// A regex for the path and what is under it, in capitals or not.
fn anyCase(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '^');
    for (s) |c| if (std.ascii.isAlphabetic(c)) {
        try out.print(a, "[{c}{c}]", .{ std.ascii.toLower(c), std.ascii.toUpper(c) });
    } else if (std.ascii.isDigit(c) or c >= 0x80 or std.mem.indexOfScalar(u8, "/_- ,@%=:~", c) != null) try out.append(a, c) else try out.print(a, "\\{c}", .{c});
    try out.appendSlice(a, "(/.*)?$");
    return out.items;
}

test "seatbelt: what may not be changed comes after what may, and the folders over it stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p = try Profile.init(a);
    try p.reads("/Users/u/.bun");
    try p.writable("/Users/u/p");
    // gitbox.zig's words: two files in one folder, then a worktree's main checkout
    try p.bwrap(&.{ "--bind", "/Users/u/p/.git", "/Users/u/p/.git", "--ro-bind", "/Users/u/p/.git/config", "/Users/u/p/.git/config", "--bind", "/Users/u/p/a", "/Users/u/p/a", "--ro-bind", "/Users/u/p/a/x", "/Users/u/p/a/x", "--bind", "/Users/u/p/a", "/Users/u/p/a", "--ro-bind", "/Users/u/p/a/y", "/Users/u/p/a/y", "--bind", "/Users/u/main/.git", "/Users/u/main/.git", "--ro-bind", "/Users/u/main/.git/worktrees", "/Users/u/main/.git/worktrees", "--bind", "/Users/u/main/.git/worktrees/w", "/Users/u/main/.git/worktrees/w", "--ro-bind", "/Users/u/main/.git/worktrees/w/gitdir", "/Users/u/main/.git/worktrees/w/gitdir" });
    try p.bwrap(&.{ "--ro-bind-try", "/Users/u/.fly", "/Users/u/.fly", "--ro-bind", "/dev/null", "/Users/u/.fly/config.yml", "--tmpfs", "/Users/u/.fly/auth" });
    try p.never("/Users/u/p/.zinc");
    try std.testing.expectError(error.NotForSeatbelt, p.bwrap(&.{ "--dev-bind", "/dev", "/dev" }));
    try std.testing.expectError(error.NotForSeatbelt, p.bwrap(&.{ "--bind", "/x", "/y" }));
    const t = try p.text(61000, &.{3000}, "zinc.run.1");
    const at = struct {
        fn f(s: []const u8, x: []const u8) !usize {
            return std.mem.indexOf(u8, s, x) orelse {
                std.debug.print("not there: {s}\n", .{x});
                return error.TestUnexpectedResult;
            };
        }
    }.f;
    try std.testing.expect(std.mem.startsWith(u8, t, "(version 1)\n(deny default)\n"));
    const last = try at(t, "file-map-executable (subpath \"/Users/u/main/.git\"))");
    for ([_][]const u8{
        "(deny file-write* (subpath \"/Users/u/p/.git/config\"))",
        "(deny file-write* (subpath \"/Users/u/p/a/x\"))",
        "(deny file-write* (subpath \"/Users/u/p/a/y\"))",
        "(deny file-write-unlink file-write-create (literal \"/Users/u/p\"))",
        "(deny file-write-unlink file-write-create (literal \"/Users/u/p/.git\"))",
        "(deny file-write-unlink file-write-create (literal \"/Users/u/p/a\"))",
        "(deny file-write* (regex \"^/[uU][sS][eE][rR][sS]/[uU]/[pP]/\\\\.[zZ][iI][nN][cC](/.*)?$\"))",
    }) |x| try std.testing.expect(try at(t, x) > last);
    try std.testing.expect(try at(t, "(deny file-read* file-test-existence file-map-executable (with errno ENOENT) (subpath \"/Users/u/.fly/auth\"))") > try at(t, "(subpath \"/Users/u/.fly\"))"));
    const all = try at(t, "(deny file-write* (subpath \"/Users/u/main/.git/worktrees\"))");
    const one = try at(t, "(allow file-write* file-write-unlink file-write-create (subpath \"/Users/u/main/.git/worktrees/w\"))");
    try std.testing.expect(all < one and one < try at(t, "(deny file-write* (subpath \"/Users/u/main/.git/worktrees/w/gitdir\"))"));
    _ = try at(t, "(remote tcp \"localhost:61000\")");
    _ = try at(t, "(local tcp \"localhost:3000\")");
    for ([_][]const u8{ "SecurityServer", "appleevent", "lsopen", "job-creation", "launchservices", "cfprefsd", "trustd", "pasteboard" }) |x| try std.testing.expect(std.mem.indexOf(u8, t, x) == null);
    try std.testing.expectEqualStrings("\"/a \\\"b\\\\c\"", try quoted(a, "/a \"b\\c"));
    try std.testing.expectError(error.NameTooLong, quoted(a, &@as([1001]u8, @splat('x'))));
}

test "seatbelt: a server on any free port is told from other refusals" {
    for ([_][]const u8{
        "panic: httptest: failed to listen on a port: listen tcp6 [::1]:0: bind: operation not permitted [recovered]",
        "Error: listen EPERM: operation not permitted 127.0.0.1\n    at Server.setupListenHandle",
        "    self.socket.bind(self.server_address)\n    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^\nPermissionError: [Errno 1] Operation not permitted",
        "Failed to bind: Os { code: 1, kind: PermissionDenied, message: \"Operation not permitted\" }",
    }) |s| try std.testing.expect(noPort(s));
    for ([_][]const u8{
        "bash: ../made: Operation not permitted",
        "bash: /bin/ps: Operation not permitted",
        "mkdir: .zinc: Operation not permitted\nbinding.gyp was found, 3 files listen for changes",
        "ok   bind: 3 tests, listen: 2 tests",
        "",
    }) |s| try std.testing.expect(!noPort(s));
    // where a program can show it first and fail much later, the place counts and not the rest
    const far: [2000]u8 = @splat('.');
    try std.testing.expect(!noPort("bind: ok\n" ++ far ++ "rm: x: Operation not permitted"));
}

test "seatbelt: a look for programs that found none is told" {
    for ([_][]const u8{
        "bash: /bin/ps: Operation not permitted\n",
        "sysmon request failed with error: sysmond service not found\npgrep: Cannot get process list\n",
        "No matching processes belonging to you were found\n",
    }) |s| try std.testing.expect(noProcs(s));
    for ([_][]const u8{ "bash: ../made: Operation not permitted", "  PID TTY TIME CMD", "" }) |s| try std.testing.expect(!noProcs(s));
}
