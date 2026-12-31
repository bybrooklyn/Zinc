//! run_command on Windows, in PowerShell: Git Bash does not start in the only sandbox Windows has
//! for this (its runtime crashes there: github.com/microsoft/mxc/issues/1061). That sandbox is
//! CreateProcessSecurityEnvironment (psec.zig), without an administrator and without changes to
//! any file's rights. The rules are Linux's (shell.zig): the project, a HOME and a scratch folder of its
//! own are writable, of the user's folder only the programs on PATH can be read, there is no network,
//! and all of it ends with the command.
//!
//! Off unless ZINC_WIN_COMMANDS=1: nobody has seen it hold on a real PC yet. `zn sandbox-check`
//! tries to break each rule there, and `check` does so once before the first command.
const std = @import("std");
const c = @import("../../operating_systems/pc.zig").c;
const shell = @import("shell.zig");
const gitbox = @import("../git/gitbox.zig");
const psec = @import("../sandbox/psec.zig");
const win_run = @import("win_run.zig");
const Options = shell.Options;
const Out = shell.Out;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;
const join = std.fs.path.join;
const H = *anyopaque;

const switch_name = "ZINC_WIN_COMMANDS";
const off = "Commands are off on Windows for now: what keeps them to the project is new and has not been tried on a real PC. " ++ switch_name ++ "=1 turns them on, and `zn sandbox-check` tests it";
pub const too_old = "Commands are off: what keeps them to the project needs Windows 11 24H2 or newer, with the updates since August 2026";

const Api = struct {
    create: *const fn (spec: *const anyopaque, n: u32, flags: u32, env: *?H) callconv(.winapi) i32,
    close: *const fn (env: H) callconv(.winapi) void,

    fn load() ?Api {
        const dll = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("processmodel.dll"), null, 0x800) orelse return null; // from System32 only
        return .{
            .create = @ptrCast(GetProcAddress(dll, "CreateProcessSecurityEnvironment") orelse return null),
            .close = @ptrCast(GetProcAddress(dll, "CloseProcessSecurityEnvironment") orelse return null),
        };
    }
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?H, flags: u32) callconv(.winapi) ?H;
    extern "kernel32" fn GetProcAddress(m: H, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
};

// No clipboard, no windows of others, no other desktop, no settings of the computer, no log-off.
const ui = 0x1ff;

pub fn run(a: Allocator, io: std.Io, o: Options) !Out {
    if (o.outside) return runOutside(a, io, o);
    if (o.over != null) return error.NoOverlay;
    const api = Api.load() orelse return error.SandboxMissing;
    try cwd().createDirPath(io, o.cache);
    const cache = try cwd().realPathFileAlloc(io, o.cache, a);
    const tmp_dir = o.tmp orelse try std.fmt.allocPrint(a, "{s}-tmp-{x}", .{ cache, random(io) });
    try cwd().createDirPath(io, tmp_dir);
    defer if (o.tmp == null) cwd().deleteTree(io, tmp_dir) catch {};
    const tmp = try cwd().realPathFileAlloc(io, tmp_dir, a);
    const script = try scripts(a, io, tmp, o.command);
    defer for (script) |p| cwd().deleteFile(io, p) catch {};
    var box = try gitbox.plan(a, io, o.root, &.{});
    for (try @import("../permissions/agent_dirs.zig").shut(a, io, o.root)) |p| try fixed(a, io, &box, p);

    for (o.fixed) |p| try fixed(a, io, &box, p);
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved;
    box.held = o.held;

    var held: std.ArrayList(H) = .empty;
    defer for (held.items) |h| win_run.letGo(h);
    const spec = try rules(a, io, o, &box, cache, tmp, &held);
    var env: ?H = null;
    if (api.create(spec.ptr, @intCast(spec.len), 0, &env) < 0) return error.SandboxRefused;
    const e = env orelse return error.SandboxRefused;
    defer api.close(e); // after the last process
    const vars = try environment(a, io, cache, tmp, &box);
    const free = if (@import("../../operating_systems/os.zig").macMem()) |m| m.avail else 0;
    const t0 = shell.ms(io);
    var child = try win_run.start(a, .{ .line = try line(a, io, script[1]), .dir = o.root, .vars = &vars, .env = e, .memory = @intCast(@max(4 << 30, free / 2)), .processes = 1024, .ui = ui });
    defer child.close();
    var out: shell.Kept = .{};
    var said: ?[]const u8 = null;
    const end = pump(a, io, &child, &out, t0, o, &box, &said) catch |x| {
        child.kill();
        return x;
    };
    child.kill(); // what it left running, too
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved;
    if (box.broken()) |w| said = w;
    const left = try box.after(a);
    const code: i32 = if (end == .exited) child.code() else 128 + 9;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, try out.said(a, io, o, code != 0));
    if (said) |w| try shell.note(a, &text, "Stopped: {s}.", .{w});
    if (left.gone) |w| try shell.note(a, &text, "{s}.", .{w});
    return .{ .text = text.items, .code = if (said != null) 126 else code, .end = end, .ms = @intCast(shell.ms(io) - t0) };
}

/// The project is writable but for git's own programs and settings. A folder with a read-only
/// one in it could be renamed there and the new one filled anew, so each on the way is held.
fn rules(a: Allocator, io: std.Io, o: Options, box: *const gitbox.Box, cache: []const u8, tmp: []const u8, held: *std.ArrayList(H)) ![]const u8 {
    var write: std.ArrayList([]const u8) = .empty;
    var read: std.ArrayList([]const u8) = .empty;
    try write.appendSlice(a, &.{ cache, tmp });
    try read.appendSlice(a, o.ro);
    const home = std.mem.span(c.getenv("USERPROFILE") orelse "");
    var it = std.mem.tokenizeScalar(u8, std.mem.span(c.getenv("PATH") orelse ""), ';');
    while (it.next()) |x| { // (what lies in Windows and Program Files can be read anyway)
        const d = cwd().realPathFileAlloc(io, x, a) catch continue;
        if (home.len > 0 and std.ascii.startsWithIgnoreCase(d, home) and d.len > home.len + 1) try read.append(a, d);
    }
    try held.append(a, try win_run.hold(a, o.root) orelse return error.FileNotFound);
    if (o.look) {
        try read.append(a, o.root);
    } else {
        try write.append(a, o.root);
        var i: usize = 0;
        while (i + 2 < box.args.items.len) : (i += 3) {
            const p = box.args.items[i + 2];
            if (!inside(p, o.root)) continue;
            if (std.mem.startsWith(u8, box.args.items[i], "--ro-bind")) try read.append(a, p);
            var at: ?[]const u8 = p; // it, and all on the way to it
            while (at) |d| : (at = std.fs.path.dirname(d)) {
                if (!inside(d, o.root)) break;
                if (try win_run.hold(a, d)) |h| try held.append(a, h);
            }
        }
    }
    return psec.encode(a, .{ .write = write.items, .read = read.items, .shut = o.hide, .ui = ui });
}

/// Read-only where it is, and not to come where it is not.
fn fixed(a: Allocator, io: std.Io, box: *gitbox.Box, p: []const u8) !void {
    if (cwd().access(io, p, .{})) |_| try box.args.appendSlice(a, &.{ "--ro-bind", p, p }) else |_| try box.absent.append(a, p);
}

fn inside(p: []const u8, dir: []const u8) bool {
    return p.len > dir.len and std.ascii.startsWithIgnoreCase(p, dir) and std.fs.path.isSep(p[dir.len]);
}

fn random(io: std.Io) [6]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    return r;
}

/// The command as a file, and one that runs it: text comes as UTF-8, the last program's exit
/// code is the command's. (A command line holds 32,767 letters, and PowerShell 5 reads a file
/// as UTF-8 only with these three bytes in front.)
fn scripts(a: Allocator, io: std.Io, tmp: []const u8, command: []const u8) ![2][]const u8 {
    const r = random(io);
    const one = try std.fmt.allocPrint(a, "{s}\\command-{x}.ps1", .{ tmp, r });
    const two = try std.fmt.allocPrint(a, "{s}\\run-{x}.ps1", .{ tmp, r });
    try cwd().writeFile(io, .{ .sub_path = one, .data = try std.mem.concat(a, u8, &.{ "\xef\xbb\xbf", command, "\r\n" }) });
    try cwd().writeFile(io, .{ .sub_path = two, .data = try std.fmt.allocPrint(a, "\xef\xbb\xbf" ++
        \\[Console]::OutputEncoding = $OutputEncoding = New-Object Text.UTF8Encoding $false
        \\$ProgressPreference = 'SilentlyContinue'
        \\$global:LASTEXITCODE = 0
        \\. '{s}'
        \\$ok = $?
        \\if ($LASTEXITCODE) {{ exit $LASTEXITCODE }}
        \\if (-not $ok) {{ exit 1 }}
        \\
    , .{try std.mem.replaceOwned(u8, a, one, "'", "''")}) });
    return .{ one, two };
}

/// PowerShell 7 where it is installed for all users, else the one in Windows.
fn line(a: Allocator, io: std.Io, script: []const u8) ![]const u8 {
    const seven = try join(a, &.{ std.mem.span(c.getenv("ProgramFiles") orelse "C:\\Program Files"), "PowerShell\\7\\pwsh.exe" });
    const five = try join(a, &.{ std.mem.span(c.getenv("SystemRoot") orelse "C:\\Windows"), "System32\\WindowsPowerShell\\v1.0\\powershell.exe" });
    const exe = if (cwd().access(io, seven, .{})) |_| seven else |_| five;
    return std.fmt.allocPrint(a, "\"{s}\" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"{s}\"", .{ exe, script });
}

/// What Windows' programs need of ours, and nothing else: no token gets in.
fn environment(a: Allocator, io: std.Io, cache: []const u8, tmp: []const u8, box: *const gitbox.Box) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    for ([_][:0]const u8{ "PATH", "PATHEXT", "SystemRoot", "SystemDrive", "windir", "ComSpec", "ProgramData", "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432", "CommonProgramFiles", "CommonProgramFiles(x86)", "CommonProgramW6432", "ALLUSERSPROFILE", "PUBLIC", "OS", "NUMBER_OF_PROCESSORS", "PROCESSOR_ARCHITECTURE", "PROCESSOR_IDENTIFIER", "PROCESSOR_LEVEL", "PROCESSOR_REVISION", "USERNAME", "USERDOMAIN", "COMPUTERNAME" }) |n|
        if (c.getenv(n)) |v| try env.put(n, std.mem.span(v));
    const roaming = try join(a, &.{ cache, "AppData", "Roaming" });
    const local = try join(a, &.{ cache, "AppData", "Local" }); // (npm, go, NuGet and PowerShell itself keep a cache there; the user's cannot be read)
    for ([_][]const u8{ roaming, local }) |d| try cwd().createDirPath(io, d);
    const set = [_][2][]const u8{ .{ "HOME", cache }, .{ "USERPROFILE", cache }, .{ "APPDATA", roaming }, .{ "LOCALAPPDATA", local }, .{ "TEMP", tmp }, .{ "TMP", tmp }, .{ "TMPDIR", tmp }, .{ "TERM", "dumb" }, .{ "NO_COLOR", "1" }, .{ "GIT_PAGER", "cat" }, .{ "GIT_EDITOR", "true" }, .{ "GIT_OPTIONAL_LOCKS", "0" }, .{ "GIT_TERMINAL_PROMPT", "0" } };
    for (set) |s| try env.put(s[0], s[1]);
    for (box.env.items) |s| try env.put(s[0], if (std.mem.eql(u8, s[1], gitbox.git_file)) "" else s[1]);
    return env;
}

fn pump(a: Allocator, io: std.Io, child: *win_run.Child, out: *shell.Kept, t0: i64, o: Options, box: ?*const gitbox.Box, said: *?[]const u8) !shell.End {
    const deadline = t0 + @as(i64, o.timeout_s) * 1000;
    var next = t0;
    var buf: [65536]u8 = undefined;
    defer if (o.log) |l| {
        l.follow(io, out.all.items, ""); // wanted in its last moment
        l.close(io);
    };
    while (true) {
        if (o.log) |l| l.follow(io, out.all.items, "");
        const now = shell.ms(io);
        if (now >= next) {
            next = now + 50;
            if (o.stop) |f| if (f(o.stop_ctx)) return .stopped;
            if (now >= deadline) return .timeout;
            if (box) |b| if (b.broken()) |why| {
                said.* = why;
                return .stopped;
            };
        }
        switch (child.read(&buf)) {
            .bytes => |n| {
                try out.add(a, buf[0..n]);
                if (o.log) |l| l.follow(io, out.all.items, buf[0..n]);
                if (o.peek) |p| p.add(o.peek_n, buf[0..n]);
            },
            // the shell is over: what it started in the background keeps the pipe, not us
            .nothing => if (child.ended(10)) return .exited,
            .over => if (child.ended(10)) return .exited,
        }
    }
}

/// As the user, when they said yes to it or typed it themselves.
fn runOutside(a: Allocator, io: std.Io, o: Options) !Out {
    const tmp = try cwd().realPathFileAlloc(io, std.mem.span(c.getenv("TEMP") orelse return error.NoTemp), a);
    const script = try scripts(a, io, tmp, o.command);
    defer for (script) |p| cwd().deleteFile(io, p) catch {};
    const t0 = shell.ms(io);
    var child = try win_run.start(a, .{ .line = try line(a, io, script[1]), .dir = o.root });
    defer child.close();
    var out: shell.Kept = .{};
    var said: ?[]const u8 = null;
    const end = pump(a, io, &child, &out, t0, o, null, &said) catch |x| {
        child.kill();
        return x;
    };
    if (end != .exited) child.kill();
    const code: i32 = if (end == .exited) child.code() else 128 + 9;
    return .{ .text = try out.said(a, io, o, code != 0), .code = code, .end = end, .ms = @intCast(shell.ms(io) - t0) };
}

/// Whether every rule holds here. Trying them takes PowerShell some seconds, so what held is
/// remembered for as long as Windows' part of it and this program are the same files.
fn keeps(gpa: Allocator, io: std.Io) bool {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const now = both(a, io) catch "";
    const file = join(a, &.{ std.mem.span(c.getenv("LOCALAPPDATA") orelse ""), "zinc", "cache", "sandbox-held" }) catch "";
    if (now.len > 0) if (cwd().readFileAlloc(io, file, a, .limited(4096))) |was| {
        if (std.mem.eql(u8, was, now)) return true;
    } else |_| {};
    if (!@import("../sandbox/sandbox_try.zig").holds(gpa, io)) return false;
    if (now.len > 0) {
        cwd().createDirPath(io, std.fs.path.dirname(file).?) catch {};
        @import("../../operating_systems/private.zig").write(io, file, now) catch {};
    }
    return true;
}

/// Size and time of the two files.
fn both(a: Allocator, io: std.Io) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const dll = try join(a, &.{ std.mem.span(c.getenv("SystemRoot") orelse return error.NoRoot), "System32", "processmodel.dll" });
    for ([_][]const u8{ dll, try std.process.executablePathAlloc(io, a) }) |p| {
        const st = try cwd().statFile(io, p, .{});
        try out.print(a, "{d} {d}\n", .{ st.size, st.mtime.nanoseconds });
    }
    return out.items;
}

var works: std.atomic.Value(u8) = .init(0); // 0 not tried, 1 yes, 2 no, 3 too old

/// Null when the sandbox holds here, else why there are no commands.
pub fn check(gpa: Allocator, io: std.Io) ?[]const u8 {
    if (!std.mem.eql(u8, std.mem.span(c.getenv(switch_name) orelse ""), "1")) return off;
    if (works.load(.acquire) == 0) works.store(if (Api.load() == null) 3 else if (keeps(gpa, io)) 1 else 2, .release);
    return switch (works.load(.acquire)) {
        1 => null,
        3 => too_old,
        else => "Commands are off: Windows did not keep them to the project (`zn sandbox-check` says how)",
    };
}
