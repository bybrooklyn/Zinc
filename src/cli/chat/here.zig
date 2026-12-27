//! An open chat tells Zinc's server that it is there, so that a server a chat started does not
//! end under it (server/unused.zig). A server without that rule answers the same and goes on.
const std = @import("std");
const hc = @import("../hclient.zig");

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
