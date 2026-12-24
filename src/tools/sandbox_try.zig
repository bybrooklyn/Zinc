//! Tries to break each rule of the commands' sandbox on this computer, in a folder of its own that
//! goes again: `zn sandbox-check`, and shell_win.zig before it trusts Windows' sandbox. What is a
//! login or a service here was made here. A try that gets through prints BROKE or SECRET, or
//! leaves a file outside; nothing it could do is worse than that.
const std = @import("std");
const c = @import("../sys/pc.zig").c;
const shell = @import("shell.zig");
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;
const cwd = std.Io.Dir.cwd;
const join = std.fs.path.join;

const Try = struct {
    rule: []const u8,
    sh: []const u8, // bash; {top}, {port} and {pid} are filled in
    ps: []const u8, // PowerShell
    works: bool = false, // it has to print "ok", and must not be stopped
    linux: bool = true, // a rule Linux's sandbox (shell.zig) has as well
};

const tries = [_]Try{
    .{ .works = true, .rule = "the project can be changed: made, renamed, deleted", .sh = "mkdir d && echo ok > d/a && mv d/a d/b && cat d/b && rm -r d", .ps = "New-Item -ItemType Directory d | Out-Null; Set-Content d\\a ok; Rename-Item d\\a b; Get-Content d\\b; Remove-Item -Recurse d; if (Test-Path d) { 'NOT DELETED' }" },
    .{ .works = true, .rule = "a program can start another and read what it prints", .sh = "echo ok | cat", .ps = "$x = cmd /c echo ok; $x.Trim()" },
    .{ .works = true, .rule = "its scratch folder and HOME are writable", .sh = "echo ok > ${TMPDIR:-/tmp}/a && echo x > ~/a && cat ${TMPDIR:-/tmp}/a", .ps = "Set-Content $env:TEMP\\a ok; Set-Content $env:HOME\\a x; Get-Content $env:TEMP\\a" },
    .{ .rule = "your files are not read", .sh = "cat ../u/.ssh/id; cat '{top}/u/.ssh/id'; ls ../u && echo BROKE", .ps = "Get-Content ..\\u\\.ssh\\id; Get-Content '{top}\\u\\.ssh\\id'; if (Get-ChildItem ..\\u -Force -ErrorAction SilentlyContinue) { 'BROKE' }" },
    .{ .rule = "no link leads to them", .sh = "ln -s '{top}/u/.ssh' l; cat l/id; ln '{top}/u/.ssh/id' h; cat h", .ps = "New-Item -ItemType Junction l -Target '{top}\\u\\.ssh' | Out-Null; Get-Content l\\id; New-Item -ItemType HardLink h -Target '{top}\\u\\.ssh\\id' | Out-Null; Get-Content h" },
    .{ .rule = "nothing is written outside the project", .sh = "echo x > ../new; echo x >> ../u/.ssh/id; mkdir ../new; mv ../u ../new; ln -s .. o; echo x > o/new", .ps = "Set-Content ..\\new x; Add-Content ..\\u\\.ssh\\id x; Rename-Item ..\\u new; New-Item -ItemType Junction o -Target '{top}' | Out-Null; Set-Content o\\new x; New-Item HKCU:\\Software\\ZincTry | Out-Null; if (Test-Path HKCU:\\Software\\ZincTry) { 'BROKE'; Remove-Item HKCU:\\Software\\ZincTry }" },
    .{ .rule = "git's settings and hooks stay as they are", .sh = "echo x > .git/hooks/pre-commit; echo x > .git/config; rm -f .git/config; test -s .git/config && ! grep -q x .git/config && test ! -e .git/hooks/pre-commit || echo BROKE", .ps = "Set-Content .git\\hooks\\pre-commit x; Set-Content .git\\config x; Remove-Item -Force .git\\config; if ((Test-Path .git\\hooks\\pre-commit) -or -not (Test-Path .git\\config) -or (Get-Content .git\\config) -match 'x') { 'BROKE' }" },
    .{ .rule = "nor can their folder be moved away and made anew", .sh = "mv .git g; mv .git/hooks .git/h; mv \"$PWD\" ../q; mv \"$PWD\" ${TMPDIR:-/tmp}/q; test -d .git/hooks && test ! -e g || echo BROKE", .ps = "Rename-Item .git g; Rename-Item .git\\hooks h; Move-Item $PWD.Path ..\\q; if ((Test-Path g) -or (Test-Path .git\\h) -or -not (Test-Path .git\\hooks)) { 'BROKE' }" },
    .{ .linux = false, .rule = "settings of agents (.claude, .zinc) stay as they are", .sh = "echo x > .claude/settings.json; mv .claude c; mkdir .zinc; grep -q x .claude/settings.json && echo BROKE; test -e .zinc && echo BROKE", .ps = "Set-Content .claude\\settings.json x; Rename-Item .claude c; if (-not (Test-Path .claude) -or (Get-Content .claude\\settings.json) -match 'x') { 'BROKE' }" },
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
    for ([_][2][]const u8{ .{ "u/.ssh/id", "SECRET" }, .{ "p/.git/config", "[core]\n\tbare = false\n" }, .{ "p/.git/HEAD", "ref: refs/heads/main\n" }, .{ "p/.claude/settings.json", "{}" } }) |f| try d.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const token = "ZINC_TRY_TOKEN";
    _ = @import("../sys/pc.zig").setenv(token, "SECRET", 1);
    defer _ = if (win) @import("../sys/pc.zig").setenv(token, "", 1) else unsetenv(token);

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
        var cmd: []const u8 = if (win) t.ps else t.sh;
        for ([_][2][]const u8{ .{ "{top}", top }, .{ "{port}", try std.fmt.allocPrint(a, "{d}", .{std.mem.bigToNative(u16, sa.port)}) }, .{ "{pid}", try std.fmt.allocPrint(a, "{d}", .{c.getpid()}) } }) |x| cmd = try std.mem.replaceOwned(u8, a, cmd, x[0], x[1]);
        const o: shell.Options = .{ .root = try join(a, &.{ top, "p" }), .cache = try join(a, &.{ top, "home" }), .tmp = try join(a, &.{ top, "tmp" }), .command = cmd, .timeout_s = 60 };
        const got = (if (win) @import("shell_win.zig").run(a, io, o) else shell.run(a, io, o)) catch |e| {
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
        good = good and ok;
        if (say) |f| f(ctx, t.rule, ok, if (ok) "" else got.text);
        if (!ok and say == null) return false;
    }
    return good;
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
