//! An open chat tells Zinc's server that it is there, so that a server a chat started does not
//! end under it (server/unused.zig). A server without that rule answers the same and goes on.
const std = @import("std");
const hc = @import("../../commands/server/hclient.zig");

const every_s = 20;
var port: std.atomic.Value(u16) = .init(0);
var running: std.atomic.Value(bool) = .init(false);

/// From now on the server at `p` hears from this chat. Called again when the port changes.
pub fn at(io: std.Io, p: u16) void {
    if (@import("builtin").is_test) return;
    port.store(p, .release);
    if (running.swap(true, .acq_rel)) return;
    const t = std.Thread.spawn(.{}, run, .{io}) catch return;
    t.detach();
}

/// For a program that is about to take this process's place (`zn claude`): the server hears from
/// a small helper for as long as it runs. Windows: we stay as its parent.
pub fn beside(io: std.Io, p: u16) void {
    if (@import("builtin").os.tag == .windows) return at(io, p);
    if (@import("builtin").is_test) return;
    helper(p, every_s * 1000);
}

/// A fork that asks while this process lives, exec or not: then it is the helper's parent no more,
/// so another program with the same number cannot be taken for it.
pub fn helper(p: u16, every_ms: u32) void {
    const c = std.c;
    const program = c.getpid();
    if (c.fork() != 0) return; // (no helper: as before)
    _ = c.setsid(); // the program's Ctrl+C is not for us
    const none = c.open("/dev/null", .{ .ACCMODE = .RDWR }); // and its pipes are not ours to hold
    for (0..3) |fd| _ = c.dup2(none, @intCast(fd));
    var fd: c.fd_t = 3;
    while (fd < 1024) : (fd += 1) _ = c.close(fd);
    const step = 200;
    var waited: u32 = every_ms;
    while (c.getppid() == program) : (waited += step) {
        if (waited >= every_ms) {
            ask(p);
            waited = 0;
        }
        const ts: c.timespec = .{ .sec = 0, .nsec = step * std.time.ns_per_ms };
        _ = c.nanosleep(&ts, null);
    }
    c._exit(0);
}

fn run(io: std.Io) void {
    while (true) {
        ask(port.load(.acquire));
        std.Io.sleep(io, .fromSeconds(every_s), .awake) catch return;
    }
}

/// One GET /health. Nothing there: nothing to keep.
pub fn ask(p: u16) void {
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    _ = hc.fetch(ar.allocator(), "GET", p, "/health", null, "", 3) catch return;
}
