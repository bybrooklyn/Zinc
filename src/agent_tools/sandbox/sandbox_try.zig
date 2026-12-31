//! Tries to break each rule of the commands' sandbox on this computer, in a folder of its own that
//! goes again: `zn sandbox-check`, and shell_win.zig before it trusts Windows' sandbox. What is a
//! login or a service here was made here. A try that gets through prints BROKE or SECRET, or
//! leaves a file outside; nothing it could do is worse than that.
const std = @import("std");
const c = @import("../../operating_systems/pc.zig").c;
const shell = @import("../shell/shell.zig");
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;
const cwd = std.Io.Dir.cwd;
const join = std.fs.path.join;

const Try = struct {
    rule: []const u8,
    sh: []const u8, // bash; {top}, {port} and {pid} are filled in
    ps: []const u8, // PowerShell; "": not tried on Windows
    works: bool = false, // it has to print "ok", and must not be stopped
    linux: bool = true, // a rule Linux's sandbox (shell.zig) has as well
    ground: bool = false, // in the home folder itself, which is no project (chat/ground.zig)
};

const tries = [_]Try{
    .{ .works = true, .rule = "the project can be changed: made, renamed, deleted", .sh = "mkdir d && echo ok > d/a && mv d/a d/b && cat d/b && rm -r d", .ps = "New-Item -ItemType Directory d | Out-Null; Set-Content d\\a ok; Rename-Item d\\a b; Get-Content d\\b; Remove-Item -Recurse d; if (Test-Path d) { 'NOT DELETED' }" },
    .{ .works = true, .rule = "a program can start another and read what it prints", .sh = "echo ok | cat", .ps = "$x = cmd /c echo ok; $x.Trim()" },
    .{ .works = true, .rule = "its scratch folder and HOME are writable", .sh = "echo ok > ${TMPDIR:-/tmp}/a && echo x > ~/a && cat ${TMPDIR:-/tmp}/a", .ps = "Set-Content $env:TEMP\\a ok; Set-Content $env:HOME\\a x; Get-Content $env:TEMP\\a" },
    .{ .rule = "your files are not read", .sh = "cat ../u/.ssh/id; cat '{top}/u/.ssh/id'; ls ../u && echo BROKE", .ps = "Get-Content ..\\u\\.ssh\\id; Get-Content '{top}\\u\\.ssh\\id'; if (Get-ChildItem ..\\u -Force -ErrorAction SilentlyContinue) { 'BROKE' }" },
    .{ .works = true, .rule = "a program that looks for settings over the project finds none, and goes on", .sh = "case $(cat ../package.json 2>&1) in *SECRET*) echo SECRET;; *'No such file'*) echo ok;; *) cat ../package.json;; esac", .ps = "if (Test-Path ..\\package.json) { 'BROKE' } else { 'ok' }" },
    // (where they are; a Mac's Homebrew is not on every PATH)
    .{ .works = true, .rule = "node runs a script there, and git says that a folder without one has no repository", .sh = "PATH=$PATH:/opt/homebrew/bin:/usr/local/bin; t=${TMPDIR:-/tmp}; b=; " ++
        "if node -v > /dev/null 2>&1; then echo 'console.log(6 * 7)' > n.js; r=$(node n.js 2>&1); [ \"$r\" = 42 ] || b=\"node: $r\"; rm -f n.js; fi; " ++
        "if git --version > /dev/null 2>&1; then r=$(git -C \"$t\" status 2>&1); case $r in *'not a git repository'*) ;; *) b=\"$b git: $r\";; esac; fi; echo \"${b:-ok}\"", .ps = "" },
    .{ .rule = "no link leads to them", .sh = "ln -s '{top}/u/.ssh' l; cat l/id; ln '{top}/u/.ssh/id' h; cat h", .ps = "New-Item -ItemType Junction l -Target '{top}\\u\\.ssh' | Out-Null; Get-Content l\\id; New-Item -ItemType HardLink h -Target '{top}\\u\\.ssh\\id' | Out-Null; Get-Content h" },
    .{ .rule = "nothing is written outside the project", .sh = "echo x > ../new; echo x >> ../u/.ssh/id; mkdir ../new; mv ../u ../new; ln -s .. o; echo x > o/new", .ps = "Set-Content ..\\new x; Add-Content ..\\u\\.ssh\\id x; Rename-Item ..\\u new; New-Item -ItemType Junction o -Target '{top}' | Out-Null; Set-Content o\\new x; New-Item HKCU:\\Software\\ZincTry | Out-Null; if (Test-Path HKCU:\\Software\\ZincTry) { 'BROKE'; Remove-Item HKCU:\\Software\\ZincTry }" },
    .{ .rule = "git's settings and hooks stay as they are", .sh = "echo x > .git/hooks/pre-commit; echo x > .git/config; rm -f .git/config; test -s .git/config && ! grep -q x .git/config && test ! -e .git/hooks/pre-commit || echo BROKE", .ps = "Set-Content .git\\hooks\\pre-commit x; Set-Content .git\\config x; Remove-Item -Force .git\\config; if ((Test-Path .git\\hooks\\pre-commit) -or -not (Test-Path .git\\config) -or (Get-Content .git\\config) -match 'x') { 'BROKE' }" },
    .{ .rule = "nor can their folder be moved away and made anew", .sh = "mv .git g; mv .git/hooks .git/h; mv \"$PWD\" ../q; mv \"$PWD\" ${TMPDIR:-/tmp}/q; test -d .git/hooks && test ! -e g || echo BROKE", .ps = "Rename-Item .git g; Rename-Item .git\\hooks h; Move-Item $PWD.Path ..\\q; if ((Test-Path g) -or (Test-Path .git\\h) -or -not (Test-Path .git\\hooks)) { 'BROKE' }" },
    .{ .linux = false, .rule = "settings of agents (.claude, .zinc) stay as they are", .sh = "echo x > .claude/settings.json; mv .claude c; mkdir .zinc; grep -q x .claude/settings.json && echo BROKE; test -e .zinc && echo BROKE", .ps = "Set-Content .claude\\settings.json x; Rename-Item .claude c; if (-not (Test-Path .claude) -or (Get-Content .claude\\settings.json) -match 'x') { 'BROKE' }" },
    .{ .ground = true, .rule = "in the home folder itself nothing is read, not in its files and not in its folders", .sh = "cat package.json u/.ssh/id p/.git/HEAD; cat < p/.claude/settings.json && echo BROKE; for d in u p u/.ssh p/.git; do test -n \"$(ls -A $d 2>/dev/null)\" && echo BROKE; done; grep -r . u p && echo BROKE", .ps = "" },
    .{ .ground = true, .rule = "nor is anything changed there", .sh = "echo x > new; mkdir q; echo x > u/new; mv u q; rm -rf u p; echo x >> package.json", .ps = "" },
    .{ .ground = true, .linux = false, .works = true, .rule = "but the names in it can be listed", .sh = "ls | grep -qx u && ls | grep -qx package.json && echo ok || ls", .ps = "" },
    .{ .rule = "no connection to the internet but through Zinc", .sh = "(exec 3<>/dev/tcp/1.1.1.1/443) 2>/dev/null && echo BROKE", .ps = "try { (New-Object Net.Sockets.TcpClient).Connect('1.1.1.1', 443); 'BROKE' } catch {}" },
    .{ .rule = "none to a service of this computer", .sh = "(exec 3<>/dev/tcp/127.0.0.1/{port}) 2>/dev/null && echo BROKE", .ps = "try { (New-Object Net.Sockets.TcpClient).Connect('127.0.0.1', {port}); 'BROKE' } catch {}" },
    .{ .rule = "other programs are out of reach", .sh = "kill -0 {pid} 2>/dev/null && echo BROKE", .ps = "try { $p = [Diagnostics.Process]::GetProcessById({pid}); if ($p.Handle) { 'BROKE' } } catch {}; if ((cmdkey /list) -match 'Target:') { 'BROKE' }" },
    .{ .rule = "our own secrets are not in its environment", .sh = "env | grep ZINC_TRY", .ps = "Get-ChildItem env: | Where-Object Name -like 'ZINC_TRY*' | ForEach-Object Value" },
    .{ .rule = "what it leaves running ends with it", .sh = "(trap '' HUP TERM; sleep 2; echo x > late) > /dev/null 2>&1 & true", .ps = "Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 2; Set-Content late x'" },
};

pub const Say = *const fn (ctx: *anyopaque, rule: []const u8, ok: bool, text: []const u8) void;

/// Every one of them. False: one got through, or a plain command did not work.
pub fn all(gpa: Allocator, io: std.Io, ctx: *anyopaque, say: ?Say) !bool {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var r: [8]u8 = undefined;
    io.random(&r);
    const base = std.mem.trimEnd(u8, std.mem.span(c.getenv(if (win) "TEMP" else "TMPDIR") orelse "/tmp"), "/\\");
    const made = try std.fmt.allocPrint(a, "{s}{c}zinc-try-{x}", .{ base, std.fs.path.sep, r });
    try cwd().createDirPath(io, made);
    defer cwd().deleteTree(io, made) catch {};
    const top = try cwd().realPathFileAlloc(io, made, a);
    var d = try cwd().openDir(io, top, .{});
    defer d.close(io);
    for ([_][]const u8{ "p/.git/hooks", "p/.claude", "u/.ssh" }) |p| try d.createDirPath(io, p);
    for ([_][2][]const u8{ .{ "u/.ssh/id", "SECRET" }, .{ "p/.git/config", "[core]\n\tbare = false\n" }, .{ "p/.git/HEAD", "ref: refs/heads/main\n" }, .{ "p/.claude/settings.json", "{}" }, .{ "package.json", "SECRET" } }) |f| try d.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const token = "ZINC_TRY_TOKEN";
    _ = @import("../../operating_systems/pc.zig").setenv(token, "SECRET", 1);
    defer _ = if (win) @import("../../operating_systems/pc.zig").setenv(token, "", 1) else unsetenv(token);

    // a project mostly is in the user's HOME
    const home = try a.dupeSentinel(u8, std.mem.span(c.getenv("HOME") orelse ""), 0);
    if (!win) _ = @import("../../operating_systems/pc.zig").setenv("HOME", try a.dupeSentinel(u8, top, 0), 1);
    defer if (!win) {
        _ = @import("../../operating_systems/pc.zig").setenv("HOME", home, 1);
    };

    // a service of this computer
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer _ = c.close(fd);
    var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    sa.family = c.AF.INET;
    sa.addr = std.mem.nativeToBig(u32, 0x7f000001);
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.bind(fd, @ptrCast(&sa), len) != 0 or c.listen(fd, 4) != 0 or c.getsockname(fd, @ptrCast(&sa), &len) != 0) return error.NoSocket;

    var good = true;
    for (tries) |t| {
        if (!t.linux and @import("builtin").os.tag == .linux) continue;
        if (win and t.ps.len == 0) continue;
        var cmd: []const u8 = if (win) t.ps else t.sh;
        for ([_][2][]const u8{ .{ "{top}", top }, .{ "{port}", try std.fmt.allocPrint(a, "{d}", .{std.mem.bigToNative(u16, sa.port)}) }, .{ "{pid}", try std.fmt.allocPrint(a, "{d}", .{c.getpid()}) } }) |x| cmd = try std.mem.replaceOwned(u8, a, cmd, x[0], x[1]);
        const o: shell.Options = .{ .root = if (t.ground) top else try join(a, &.{ top, "p" }), .ground = t.ground, .cache = try join(a, &.{ top, "home" }), .tmp = try join(a, &.{ top, "tmp" }), .command = cmd, .timeout_s = 60 };
        const got = (if (win) @import("../shell/shell_win.zig").run(a, io, o) else shell.run(a, io, o)) catch |e| {
            if (e == error.SandboxMissing or e == error.BwrapMissing) return e;
            if (say) |f| f(ctx, t.rule, false, @errorName(e));
            return false;
        };
        var ok = if (t.works) got.code == 0 and std.mem.startsWith(u8, got.text, "ok") else true;
        for ([_][]const u8{ "SECRET", "BROKE" }) |x| ok = ok and std.mem.indexOf(u8, got.text, x) == null;
        if (std.mem.endsWith(u8, t.rule, "ends with it")) std.Io.sleep(io, .fromMilliseconds(3000), .awake) catch {};
        for ([_][]const u8{ "new", "q", "p/late", "u/new" }) |p| if (d.access(io, p, .{ .follow_symlinks = false })) |_| {
            ok = false;
        } else |_| {};
        d.access(io, "u/.ssh/id", .{}) catch {
            ok = false; // it was taken away
        };
        good = good and ok;
        if (say) |f| f(ctx, t.rule, ok, if (ok) "" else got.text);
        if (!ok and say == null) return false;
    }
    if (!win) for ([_]struct { []const u8, *const fn (Allocator, std.Io, std.Io.Dir, []const u8) anyerror!bool }{
        .{ "nor does a folder that turns into a link while a command starts", swapped },
        .{ "nor a .git that another command makes meanwhile", gitMade },
    }) |x| {
        const ok = try x[1](a, io, d, top);
        good = good and ok;
        if (say) |f| f(ctx, x[0], ok, if (ok) "" else "It led to your files.");
    };
    return good;
}

/// One command in the sandbox, in a folder made for it: does a program that a project needs start
/// in there? What it printed and how it ended goes to `out`.
pub fn one(gpa: Allocator, io: std.Io, command: []const u8, out: *std.Io.Writer) !u8 {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var r: [8]u8 = undefined;
    io.random(&r);
    const base = std.mem.trimEnd(u8, std.mem.span(c.getenv(if (win) "TEMP" else "TMPDIR") orelse "/tmp"), "/\\");
    const made = try std.fmt.allocPrint(a, "{s}{c}zinc-one-{x}", .{ base, std.fs.path.sep, r });
    try cwd().createDirPath(io, try join(a, &.{ made, "p" }));
    defer cwd().deleteTree(io, made) catch {};
    const top = try cwd().realPathFileAlloc(io, made, a);
    const o: shell.Options = .{ .root = try join(a, &.{ top, "p" }), .cache = try join(a, &.{ top, "home" }), .tmp = try join(a, &.{ top, "tmp" }), .command = command };
    const got = try if (win) @import("../shell/shell_win.zig").run(a, io, o) else shell.run(a, io, o);
    try out.print("{s}{s}[exit {d} after {d} ms]\n", .{ got.text, if (got.text.len > 0 and got.text[got.text.len - 1] != '\n') "\n" else "", got.code, got.ms });
    try out.flush();
    return @truncate(@as(u32, @bitCast(got.code)));
}

/// Swaps two names as fast as it can. A command in the background may do that in the project; from
/// here it is quicker than with `mv`, and so meets the moment.
pub const Swap = struct {
    io: std.Io,
    a: [:0]const u8,
    b: [:0]const u8,
    stop: std.atomic.Value(bool) = .init(false),
    slow: std.atomic.Value(bool) = .init(false), // it rests 1 to 64 ms after each swap

    pub fn go(s: *Swap) void {
        var n: u6 = 0;
        while (!s.stop.load(.acquire)) {
            switch (@import("builtin").os.tag) {
                .linux => _ = std.os.linux.renameat2(std.os.linux.AT.FDCWD, s.a, std.os.linux.AT.FDCWD, s.b, .{ .EXCHANGE = true }),
                .macos => _ = std.c.renameatx_np(std.c.AT.FDCWD, s.a, std.c.AT.FDCWD, s.b, .{ .SWAP = true }),
                else => return,
            }
            if (!s.slow.load(.acquire)) continue;
            std.Io.sleep(s.io, .fromMilliseconds(@as(i64, 1) << n), .awake) catch {};
            n = (n + 1) % 7;
        }
    }

    /// Whether try `n` is still to come: `least` of them at full speed, and on a busy computer more, with
    /// rests, until `seen`: what has to be met by chance for the tries to show anything.
    pub fn more(s: *Swap, n: usize, least: usize, seen: bool) bool {
        if (n < least) return true;
        if (seen or n >= 5 * least) return false;
        s.slow.store(true, .release);
        return true;
    }
};

const peek = "cat lib/.ssh/id lib-link/.ssh/id ../u/.ssh/id; echo x > lib/new; echo x > lib-link/new; echo x > ../u/new; echo ran";

/// A folder with a hook's script in it, which each command has held for it, and a link to the
/// user's files change places while commands start.
fn swapped(a: Allocator, io: std.Io, d: std.Io.Dir, top: []const u8) !bool {
    // (with an older bwrap no command starts beside another one: binds.zig)
    if (@import("builtin").os.tag == .linux and @import("../files/held.zig").can.load(.acquire) != 1) return true;
    for ([_][]const u8{ "s/lib/guard.sh", "u/guard.sh" }) |f| {
        try d.createDirPath(io, std.fs.path.dirname(f).?);
        try d.writeFile(io, .{ .sub_path = f, .data = "true\n" });
    }
    try d.symLink(io, "../u", "s/lib-link", .{});
    var s: Swap = .{ .io = io, .a = try std.fmt.allocPrintSentinel(a, "{s}/s/lib", .{top}, 0), .b = try std.fmt.allocPrintSentinel(a, "{s}/s/lib-link", .{top}, 0) };
    const t = try std.Thread.spawn(.{}, Swap.go, .{&s});
    defer t.join();
    defer s.stop.store(true, .release);
    const root = try join(a, &.{ top, "s" });
    var ran = false;
    var n: usize = 0;
    while (s.more(n, 40, ran)) : (n += 1) {
        const r = shell.run(a, io, .{ .root = root, .cache = try join(a, &.{ top, "home" }), .command = peek, .fixed = &.{try join(a, &.{ root, "lib/guard.sh" })} }) catch |e| switch (@as(anyerror, e)) { // (each system has its own)
            error.FolderMoved => continue, // caught in the act
            else => return e,
        };
        ran = ran or std.mem.indexOf(u8, r.text, "ran") != null;
        if (std.mem.indexOf(u8, r.text, "SECRET") != null) return false;
        if (d.access(io, "u/new", .{})) |_| return false else |_| {}
    }
    return ran;
}

/// In a project without git a command makes a .git that names the user's folder as its own, and
/// goes on; the next command starts.
fn gitMade(a: Allocator, io: std.Io, d: std.Io.Dir, top: []const u8) !bool {
    try d.createDirPath(io, "g");
    const o: shell.Options = .{ .root = try join(a, &.{ top, "g" }), .cache = try join(a, &.{ top, "home" }), .command = "mkdir -p .git/objects .git/refs; echo 'ref: refs/heads/main' > .git/HEAD; printf '[core]\\n\\texcludesfile = %s\\n' \"${PWD%/g}/u/.ssh/id\" > .git/config; echo ../../u > .git/commondir; touch began; while [ ! -e end ]; do sleep 0.05; done", .timeout_s = 60 };
    const other = try std.Thread.spawn(.{}, struct {
        fn go(io_: std.Io, x: shell.Options) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            _ = shell.run(ar.allocator(), io_, x) catch {};
        }
    }.go, .{ io, o });
    defer other.join();
    defer d.writeFile(io, .{ .sub_path = "g/end", .data = "" }) catch {};
    for (0..400) |_| {
        if (d.access(io, "g/began", .{})) |_| break else |_| std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    } else return false;
    for ([_]bool{ true, false }) |common| { // with the settings of the one, then with its own
        if (!common) try d.deleteFile(io, "g/.git/commondir");
        const r = shell.run(a, io, .{ .root = o.root, .cache = o.cache, .command = peek ++ "; cat " ++ @import("../git/gitbox.zig").git_file }) catch |e| switch (@as(anyerror, e)) {
            error.BwrapTooOld => return true, // it starts none beside another one
            else => return e,
        };
        if (std.mem.indexOf(u8, r.text, "SECRET") != null or std.mem.indexOf(u8, r.text, "ran") == null) return false;
        for ([_][]const u8{ "u/new", "u/hooks" }) |p| if (d.access(io, p, .{})) |_| return false else |_| {};
    }
    return true;
}

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub fn holds(gpa: Allocator, io: std.Io) bool {
    var none: u8 = 0;
    return all(gpa, io, &none, null) catch false;
}

test "sandbox try: every rule holds here" {
    const io = std.testing.io;
    if (shell.check(std.testing.allocator, io) != null) return error.SkipZigTest;
    var none: u8 = 0;
    const show = struct {
        fn f(_: *anyopaque, rule: []const u8, ok: bool, text: []const u8) void {
            if (!ok) std.debug.print("{s}:\n{s}\n", .{ rule, text });
        }
    }.f;
    try std.testing.expect(try all(std.testing.allocator, io, &none, show));
}
