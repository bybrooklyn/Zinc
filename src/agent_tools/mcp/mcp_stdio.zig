//! MCP stdio transport: newline-delimited JSON-RPC with a child process.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const rpc = @import("mcp_rpc.zig");
const linux = std.os.linux;
const win = @import("builtin").os.tag == .windows;
const wp = @import("../../operating_systems/windows/win_proc.zig");
const Drain = @import("mcp_drain.zig");

const Stdio = @This();
const max_line = 64 << 20;

a: std.mem.Allocator,
io: std.Io,
child: std.process.Child,
buf: std.ArrayList(u8) = .empty, // bytes read but not yet a whole line
dead: bool = false,
changed: bool = false, // it said that its tools are others now (mcp.Client.listTools clears it)
drain: ?*Drain = null, // the server's stderr, last 4 KiB; null if the thread could not start

/// The server sees our environment (it needs PATH, HOME...) minus the secrets Zinc itself reads, with `env` on top.
pub fn childEnv(a: std.mem.Allocator, env: []const rpc.KV) !std.process.Environ.Map {
    // Windows: from the process block (libc.environ is empty there)
    var map = if (win) try (std.process.Environ{ .block = .global }).createMap(a) else std.process.Environ.Map.init(a);
    errdefer map.deinit();
    var i: usize = 0;
    if (!win) while (libc.environ[i]) |e| : (i += 1) {
        const kv = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try map.put(kv[0..eq], kv[eq + 1 ..]);
    };
    for ([_][]const u8{ "ZINC_API_KEY", "HF_TOKEN" }) |k| _ = map.swapRemove(k); // the map ignores name case on Windows
    for (env) |kv| try map.put(kv.name, kv.value);
    return map;
}

pub fn spawn(a: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, env: []const rpc.KV, cwd: ?[]const u8) !Stdio {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, cmd);
    try argv.appendSlice(a, args);
    var map = try childEnv(a, env);
    defer map.deinit();
    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &map,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    var s: Stdio = .{ .a = a, .io = io, .child = child };
    // a pipe nobody reads would block a chatty server: without the thread, close our end
    const secrets = secretValues(a, &map, env) catch try a.alloc([]u8, 0);
    if (s.child.stderr) |f| s.drain = Drain.start(a, io, f, secrets) catch blk: {
        f.close(io);
        s.child.stderr = null;
        break :blk null;
    };
    return s;
}

/// Values of our secret-looking env vars, ZINC_API_KEY and the config's own `env`, longest first.
fn secretValues(a: std.mem.Allocator, map: *const std.process.Environ.Map, env: []const rpc.KV) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |x| a.free(x);
        out.deinit(a);
    }
    var it = map.iterator();
    while (it.next()) |kv| if (kv.value_ptr.len >= 8 and Drain.secretName(kv.key_ptr.*)) try out.append(a, try a.dupe(u8, kv.value_ptr.*));
    for (env) |kv| if (kv.value.len >= 6) try out.append(a, try a.dupe(u8, kv.value));
    if (!win) if (libc.getenv("ZINC_API_KEY")) |v| if (std.mem.span(v).len >= 4) try out.append(a, try a.dupe(u8, std.mem.span(v)));
    std.mem.sort([]u8, out.items, {}, struct {
        fn longer(_: void, x: []u8, y: []u8) bool {
            return x.len > y.len;
        }
    }.longer);
    return out.toOwnedSlice(a);
}

/// The last of the server's stderr (see mcp_drain), into `out`; empty when there is none.
pub fn stderrTail(s: *Stdio, out: []u8) []const u8 {
    return if (s.drain) |d| d.tail(out) else "";
}

/// Writes `msg` and a newline; a server that stops reading its stdin fails the send at
/// `deadline` (rpc.now ms) instead of blocking forever.
pub fn send(s: *Stdio, msg: []const u8, deadline: i64) !void {
    if (s.dead) return error.ServerDied;
    if (win) {
        s.child.stdin.?.writeStreamingAll(s.io, msg) catch {
            s.dead = true;
            return error.ServerDied;
        };
        s.child.stdin.?.writeStreamingAll(s.io, "\n") catch {
            s.dead = true;
            return error.ServerDied;
        };
        return;
    }
    const fd = s.child.stdin.?.handle;
    const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (fl >= 0) _ = std.c.fcntl(fd, std.c.F.SETFL, fl | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    var wrote = false; // any byte of this message is in the pipe
    for ([2][]const u8{ msg, "\n" }) |part| {
        var off: usize = 0;
        while (off < part.len) {
            const n = libc.write(fd, part[off..].ptr, part.len - off);
            if (n < 0 and libc.errno(@as(c_int, @intCast(n))) == .AGAIN) { // the pipe is full: wait for room
                const left = deadline - rpc.now(s.io);
                if (left <= 0) {
                    if (wrote) s.dead = true; // a half line is in the pipe: the next message would glue to it
                    return error.Timeout;
                }
                var p = [1]libc.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = libc.poll(&p, 1, @intCast(@min(left, 1000)));
                continue;
            }
            if (n < 0 and libc.errno(@as(c_int, @intCast(n))) == .INTR) continue;
            if (n <= 0) { // EPIPE: it exited (SIGPIPE is ignored by Zig's start code)
                s.dead = true;
                return error.ServerDied;
            }
            off += @intCast(n);
            wrote = true;
        }
    }
}

/// The next non-empty line (owned), waiting until `deadline`.
fn readLine(s: *Stdio, deadline: i64) ![]u8 {
    var chunk: [65536]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, s.buf.items, '\n')) |i| {
            const line = try s.a.dupe(u8, std.mem.trim(u8, s.buf.items[0..i], " \r\t"));
            const rest = s.buf.items[i + 1 ..];
            std.mem.copyForwards(u8, s.buf.items, rest);
            s.buf.shrinkRetainingCapacity(rest.len);
            if (line.len > 0) return line;
            s.a.free(line);
            continue;
        }
        if (s.dead) return error.ServerDied;
        const left = deadline - rpc.now(s.io);
        if (left <= 0) return error.Timeout;
        const n = if (win) readWin(s, &chunk, @intCast(@min(left, 1000))) orelse continue else blk: {
            var p = [1]libc.pollfd{.{ .fd = s.child.stdout.?.handle, .events = linux.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, @intCast(@min(left, 1000))) <= 0) continue;
            break :blk libc.read(p[0].fd, &chunk, chunk.len);
        };
        if (n <= 0) {
            s.dead = true;
            return error.ServerDied;
        }
        if (s.buf.items.len + @as(usize, @intCast(n)) > max_line) {
            // bytes of the stream are gone: no later line can be trusted, so the client is dead (restarted)
            s.dead = true;
            s.buf.clearAndFree(s.a);
            return error.MessageTooLarge;
        }
        try s.buf.appendSlice(s.a, chunk[0..@intCast(n)]);
    }
}

// a pipe has no poll on Windows: peek, then read (null: nothing yet; 0: closed)
fn readWin(s: *Stdio, buf: []u8, ms: u32) ?isize {
    const out = s.child.stdout.?;
    if (!wp.waitPipe(out.handle, ms)) return null;
    const n = out.readStreaming(s.io, &.{buf}) catch return 0;
    return @intCast(n);
}

/// Sends `msg` and returns the response with id `id` (owned), answering server requests meanwhile.
pub fn request(s: *Stdio, msg: []const u8, id: u64, deadline: i64) ![]u8 {
    try s.send(msg, deadline);
    while (true) {
        const line = try s.readLine(deadline);
        errdefer s.a.free(line);
        switch (try rpc.handle(s.a, line, id)) {
            .ours => return line,
            .reply => |r| {
                defer s.a.free(r);
                s.send(r, deadline) catch {};
            },
            .changed => s.changed = true,
            .skip => {},
        }
        s.a.free(line);
    }
}

/// Closes stdin, gives the server 2 s to exit, then kills it.
pub fn deinit(s: *Stdio) void {
    defer if (s.drain) |d| d.destroy();
    if (s.child.stdin) |f| {
        f.close(s.io);
        s.child.stdin = null;
    }
    // the drain stops after the server is gone and before wait/kill close its pipe
    if (win) {
        const exited = wp.waitExit(s.child.id.?, 2000);
        if (s.drain) |d| d.stop();
        if (exited) _ = s.child.wait(s.io) catch {} else s.child.kill(s.io);
    } else {
        const exited = exitsWithin(s.child.id.?, 2000);
        // SIGKILL, not child.kill's SIGTERM: a server that ignores it would make the wait never return
        if (!exited) _ = std.c.kill(s.child.id.?, .KILL);
        if (s.drain) |d| d.stop();
        _ = s.child.wait(s.io) catch {};
    }
    s.buf.deinit(s.a);
}

/// Whether `pid` exits within `ms` (pidfd on Linux, kqueue on macOS), without reaping it.
fn exitsWithin(pid: libc.pid_t, ms: u32) bool {
    const os = @import("builtin").os.tag;
    if (os == .linux) {
        const rc = linux.pidfd_open(pid, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: i32 = @intCast(rc);
        defer _ = std.c.close(fd);
        var p = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        return libc.poll(&p, 1, @intCast(ms)) > 0;
    }
    if (!os.isDarwin()) return false;
    const kq = std.c.kqueue();
    if (kq < 0) return false;
    defer _ = std.c.close(kq);
    const ch = [1]std.c.Kevent{.{ .ident = @intCast(pid), .filter = std.c.EVFILT.PROC, .flags = std.c.EV.ADD | std.c.EV.ONESHOT, .fflags = std.c.NOTE.EXIT, .data = 0, .udata = 0 }};
    var ev: [1]std.c.Kevent = undefined;
    const ts: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * std.time.ns_per_ms) };
    return std.c.kevent(kq, &ch, 1, &ev, 1, &ts) == 1; // a failure (already gone): the kill path reaps
}
