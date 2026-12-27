//! A Chromium-family browser that is already installed, started headless with a new profile of its own,
//! talked to over two pipes (nobody else can connect), and cut off from all but this computer: its
//! proxy is a dead port but for the loopback names. It ends when the pipe closes, also when zn crashes.
//! Linux and macOS; nothing on Windows yet.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../sys/pc.zig").c;
const sandbox = @import("sandbox.zig");
const Allocator = std.mem.Allocator;

const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;

/// The browser's program, or null: then there is no tool.
pub fn find(a: Allocator, io: std.Io) !?[]const u8 {
    if (win) return null;
    if (mac) {
        const apps = [_][]const u8{ "Google Chrome.app/Contents/MacOS/Google Chrome", "Chromium.app/Contents/MacOS/Chromium", "Brave Browser.app/Contents/MacOS/Brave Browser", "Microsoft Edge.app/Contents/MacOS/Microsoft Edge" };
        const home = if (libc.getenv("HOME")) |h| std.mem.span(h) else "";
        for ([_][]const u8{ "", home }) |base| for (apps) |x| {
            const p = try std.mem.concat(a, u8, &.{ base, "/Applications/", x });
            std.Io.Dir.cwd().access(io, p, .{}) catch continue;
            return p;
        };
        return null;
    }
    for ([_][]const u8{ "chromium", "chromium-browser", "google-chrome-stable", "google-chrome", "brave", "brave-browser", "microsoft-edge-stable", "microsoft-edge" }) |n| {
        if (sandbox.which(a, io, n)) |p| return p;
    }
    return null;
}

const flags = [_][]const u8{
    "--headless=new",                                            "--remote-debugging-pipe",           "--no-first-run",
    "--no-default-browser-check",                                "--disable-sync",                    "--disable-extensions",
    "--disable-component-extensions-with-background-pages",      "--disable-component-update",        "--disable-background-networking",
    "--disable-default-apps",                                    "--disable-breakpad",                "--disable-crash-reporter",
    "--no-pings",                                                "--disable-domain-reliability",      "--metrics-recording-only",
    "--password-store=basic",                                    "--use-mock-keychain",               "--deny-permission-prompts",
    "--mute-audio",                                              "--hide-scrollbars",                 "--disable-gpu",
    "--disable-quic",                                            "--renderer-process-limit=2",        "--disable-features=Translate,OptimizationHints,MediaRouter",
    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp", "--proxy-server=http://127.0.0.1:9", "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1, EXCLUDE ::1",
    "about:blank",
};

pub const Running = struct {
    pid: libc.pid_t,
    r: i32,
    w: i32,
    profile: []const u8, // gpa's
    short: []const u8 = "", // its TMPDIR where the profile's path is too long for one; gpa's

    /// Closes the pipe, which ends it; after 2 s it is killed. The profile goes too.
    pub fn end(x: *Running, gpa: Allocator, io: std.Io) void {
        if (comptime win) return;
        _ = libc.close(x.w);
        var st: c_int = 0;
        var i: usize = 0;
        while (std.c.waitpid(x.pid, &st, 1) == 0) : (i += 1) { // 1: WNOHANG
            if (i == 200) {
                _ = std.c.kill(-x.pid, .KILL); // its own group, and it is not reaped yet
                _ = std.c.waitpid(x.pid, &st, 0);
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
        _ = libc.close(x.r);
        remove(io, x.profile);
        gpa.free(x.profile);
        if (x.short.len > 0) remove(io, x.short);
        gpa.free(x.short);
    }
};

fn remove(io: std.Io, dir: []const u8) void {
    for (0..20) |_| { // (its last children may still write)
        if (std.Io.Dir.cwd().deleteTree(io, dir)) |_| return else |_| {}
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
}

/// Profiles are `<base>-browser-<pid>-<n>`; those of a zn that is gone go now.
fn sweep(a: Allocator, io: std.Io, base: []const u8) !void {
    const dir = std.fs.path.dirname(base) orelse return;
    const prefix = try std.mem.concat(a, u8, &.{ std.fs.path.basename(base), "-browser-" });
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    var gone: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, prefix)) continue;
        const rest = e.name[prefix.len..];
        const pid = std.fmt.parseInt(libc.pid_t, rest[0 .. std.mem.indexOfScalar(u8, rest, '-') orelse continue], 10) catch continue;
        if (pid > 0 and std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0 and libc.errno(@as(c_int, -1)) == .SRCH) try gone.append(a, try a.dupe(u8, e.name));
    }
    for (gone.items) |n| d.deleteTree(io, n) catch {};
}

/// What does not go to the dead proxy: these ports of the loopback names, and no other. So it holds
/// for WebSockets too, which no request's judge sees before they connect.
fn bypass(a: Allocator, ports: []const u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "--proxy-bypass-list=<-loopback>");
    for (ports) |p| try out.print(a, ";localhost:{d};127.0.0.1:{d};[::1]:{d}", .{ p, p, p });
    return out.items;
}

/// `near`: Zinc's folder that the profile stands beside (never inside: commands write in it); "": in /tmp.
pub fn start(gpa: Allocator, io: std.Io, exe: []const u8, near: []const u8, ports: []const u16) !Running {
    if (comptime win) return error.Unsupported;
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const base = if (near.len > 0) near else try std.mem.concat(a, u8, &.{ if (libc.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp", "/zinc" });
    sweep(a, io, base) catch {};
    sweep(a, io, "/tmp/zinc") catch {};
    var n: usize = 0;
    const profile = while (n < 100) : (n += 1) {
        const p = try std.fmt.allocPrint(a, "{s}-browser-{d}-{d}", .{ base, libc.getpid(), n });
        std.Io.Dir.cwd().createDir(io, p, .fromMode(0o700)) catch |e| if (e == error.PathAlreadyExists) continue else return e;
        break p;
    } else return error.PathAlreadyExists;
    errdefer remove(io, profile);

    // an environment of its own: no display, no session bus, nothing of the user's
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", if (libc.getenv("PATH")) |v| std.mem.span(v) else "/usr/bin:/bin");
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME" }) |k| try env.put(k, profile);
    // it makes a socket under TMPDIR, and a socket's path holds 107 bytes: under a long one it ends at once
    var short: []const u8 = "";
    if (profile.len > 50) {
        short = try std.fmt.allocPrint(a, "/tmp/zinc-browser-{d}-t{d}", .{ libc.getpid(), n });
        std.Io.Dir.cwd().createDir(io, short, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e else {
            short = "";
        };
    }
    errdefer if (short.len > 0) remove(io, short);
    try env.put("TMPDIR", if (profile.len <= 50) profile else if (short.len > 0) short else return error.PathAlreadyExists);
    try env.put("DBUS_SESSION_BUS_ADDRESS", "disabled:");
    try env.put("LANG", "C.UTF-8");

    var argv: std.ArrayList([]const u8) = .empty;
    // 3 and 4 are where it reads and writes
    try argv.appendSlice(a, &.{ "/bin/sh", "-c", "exec \"$0\" \"$@\" 3<&0 4>&1 0</dev/null 1>/dev/null", exe, try std.mem.concat(a, u8, &.{ "--user-data-dir=", profile }) });
    try argv.append(a, try bypass(a, ports));
    try argv.appendSlice(a, &flags);
    const kept = try gpa.dupe(u8, profile);
    errdefer gpa.free(kept);
    const kept_short = try gpa.dupe(u8, short);
    errdefer gpa.free(kept_short);
    const child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore, .pgid = 0 });
    return .{ .pid = child.id.?, .r = child.stdout.?.handle, .w = child.stdin.?.handle, .profile = kept, .short = kept_short };
}
