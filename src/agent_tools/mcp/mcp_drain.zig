//! Reads a stdio MCP server's stderr on a thread and keeps the last 4 KiB, so a server that
//! fails to start can say why. It always reads, so the server never blocks on a full pipe.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const linux = std.os.linux;
const win = @import("builtin").os.tag == .windows;
const wp = @import("../../operating_systems/windows/win_proc.zig");

pub const keep = 4096;
const Drain = @This();

a: std.mem.Allocator,
io: std.Io,
file: std.Io.File, // owned by the child: closed by its wait/kill, after `stop`
th: ?std.Thread = null,
stopping: std.atomic.Value(bool) = .init(false),
eof: std.atomic.Value(bool) = .init(false),
mu: std.Io.Mutex = .init,
buf: [keep]u8 = undefined,
len: usize = 0,
wrapped: bool = false,
secrets: [][]u8, // values to blank out of what we show (owned)

/// `secrets` is taken over (freed in `destroy`, also on failure).
pub fn start(a: std.mem.Allocator, io: std.Io, file: std.Io.File, secrets: [][]u8) !*Drain {
    const d = a.create(Drain) catch |e| {
        freeSecrets(a, secrets);
        return e;
    };
    d.* = .{ .a = a, .io = io, .file = file, .secrets = secrets };
    d.th = std.Thread.spawn(.{}, run, .{d}) catch |e| {
        d.destroy();
        return e;
    };
    return d;
}

fn freeSecrets(a: std.mem.Allocator, s: [][]u8) void {
    for (s) |x| a.free(x);
    a.free(s);
}

/// Stops the thread (within ~100 ms); call before the child's wait/kill closes the pipe.
pub fn stop(d: *Drain) void {
    d.stopping.store(true, .release);
    if (d.th) |t| t.join();
    d.th = null;
}

pub fn destroy(d: *Drain) void {
    d.stop();
    freeSecrets(d.a, d.secrets);
    d.a.destroy(d);
}

fn run(d: *Drain) void {
    var chunk: [1024]u8 = undefined;
    while (!d.stopping.load(.acquire)) {
        const n: isize = if (win) blk: {
            if (!wp.waitPipe(d.file.handle, 100)) continue;
            break :blk @intCast(d.file.readStreaming(d.io, &.{&chunk}) catch 0);
        } else blk: {
            var p = [1]libc.pollfd{.{ .fd = d.file.handle, .events = linux.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, 100) <= 0) continue;
            break :blk libc.read(p[0].fd, &chunk, chunk.len);
        };
        if (n <= 0) break;
        d.append(chunk[0..@intCast(n)]);
    }
    d.eof.store(true, .release);
}

fn append(d: *Drain, c: []const u8) void {
    d.mu.lockUncancelable(d.io);
    defer d.mu.unlock(d.io);
    if (c.len >= keep) {
        @memcpy(&d.buf, c[c.len - keep ..]);
        d.len = keep;
        d.wrapped = true;
        return;
    }
    if (d.len + c.len > keep) {
        const drop = d.len + c.len - keep;
        std.mem.copyForwards(u8, d.buf[0 .. d.len - drop], d.buf[drop..d.len]);
        d.len -= drop;
        d.wrapped = true;
    }
    @memcpy(d.buf[d.len..][0..c.len], c);
    d.len += c.len;
}

/// The kept text into `out` (at least `keep` bytes), cleaned for display: waits up to 150 ms for the
/// pipe to reach EOF (the server just exited), drops a cut first line, blanks secrets and control bytes.
pub fn tail(d: *Drain, out: []u8) []u8 {
    var i: usize = 0;
    while (i < 15 and !d.eof.load(.acquire)) : (i += 1) std.Io.sleep(d.io, .fromMilliseconds(10), .awake) catch {};
    d.mu.lockUncancelable(d.io);
    defer d.mu.unlock(d.io);
    var s: []const u8 = d.buf[0..d.len];
    if (d.wrapped) { // the first line is cut: part of a secret could hide in it
        const nl = std.mem.indexOfScalar(u8, s[0..@min(s.len, 1024)], '\n');
        s = s[if (nl) |k| k + 1 else @min(s.len, 512)..];
    }
    var n: usize = 0;
    var j: usize = 0;
    scan: while (j < s.len and n < out.len) {
        for (d.secrets) |sec| if (std.mem.startsWith(u8, s[j..], sec)) {
            const m = "[redacted]";
            const k = @min(m.len, out.len - n);
            @memcpy(out[n..][0..k], m[0..k]);
            n += k;
            j += sec.len;
            continue :scan;
        };
        const ch = s[j];
        j += 1;
        if (ch == '\n' or ch == '\t' or (ch >= 0x20 and ch != 0x7f)) {
            out[n] = ch;
            n += 1;
        }
    }
    const t = std.mem.trim(u8, out[0..n], " \r\n\t");
    std.mem.copyForwards(u8, out[0..t.len], t);
    return out[0..t.len];
}

/// Env names that hold secrets; the values (at least 8 bytes) are blanked from shown stderr.
pub fn secretName(name: []const u8) bool {
    for ([_][]const u8{ "KEY", "TOKEN", "SECRET", "PASS", "AUTH", "CRED" }) |w|
        if (std.ascii.findIgnoreCase(name, w) != null) return true;
    return false;
}
