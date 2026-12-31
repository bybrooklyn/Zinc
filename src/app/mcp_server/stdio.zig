//! MCP over stdin and stdout: the other program starts this one and talks to it line by line.
//! Nothing but protocol may reach stdout, so the way there is a file of its own (run.zig) that
//! no other code and no child knows. When stdin ends, so does this, and all that runs with it.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const shutdown = @import("../../operating_systems/shutdown.zig");
const wire = @import("wire.zig");
const tools = @import("tools.zig");
const report = @import("report.zig");
const work = @import("work.zig");
const hub_zig = @import("hub.zig");
const Hub = hub_zig.Hub;

const Side = struct {
    io: std.Io,
    fd: libc.fd_t,
    mu: std.Io.Mutex = .init,
    broken: std.atomic.Value(bool) = .init(false),

    fn send(ctx: *anyopaque, line: []const u8) void {
        const s: *Side = @ptrCast(@alignCast(ctx));
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        for ([_][]const u8{ line, "\n" }) |x| {
            var off: usize = 0;
            while (off < x.len and !s.broken.load(.acquire)) {
                const n = libc.write(s.fd, x[off..].ptr, x.len - off);
                if (n > 0) off += @intCast(n) else if (libc.errno(n) != .INTR) s.broken.store(true, .release);
            }
        }
    }
};

/// Until `in` ends. False: a task did not stop in time.
pub fn serve(gpa: std.mem.Allocator, env: work.Env, in: libc.fd_t, out: libc.fd_t) !bool {
    var side: Side = .{ .io = env.io, .fd = out };
    var hub: Hub = .{ .gpa = gpa, .io = env.io };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var known = false; // the client greeted
    var skip = false; // the rest of a line that was too long
    var buf: [64 << 10]u8 = undefined;
    while (!side.broken.load(.acquire) and !shutdown.requested()) {
        _ = hub.reap();
        var p = [2]libc.pollfd{ .{ .fd = in, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 } };
        if (libc.poll(&p, 2, 1000) <= 0 or p[0].revents == 0) continue;
        const n = libc.read(in, &buf, buf.len);
        if (n < 0 and libc.errno(n) == .INTR) continue;
        if (n <= 0) break;
        try got.appendSlice(gpa, buf[0..@intCast(n)]);
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, got.items, from, '\n')) |at| : (from = at + 1) {
            if (!skip) try take(&hub, &side, &env, std.mem.trim(u8, got.items[from..at], " \t\r"), &known);
            skip = false;
        }
        got.replaceRangeAssumeCapacity(0, from, &.{});
        if (got.items.len > wire.max_message) { // told once, at its start; the rest is not kept
            if (!skip) try take(&hub, &side, &env, got.items, &known);
            skip = true;
            got.clearRetainingCapacity();
        }
    }
    return hub.close(10_000);
}

fn take(hub: *Hub, side: *Side, env: *const work.Env, line: []const u8, known: *bool) !void {
    if (line.len == 0) return;
    var ar: std.heap.ArenaAllocator = .init(hub.gpa);
    var kept = false;
    defer if (!kept) ar.deinit();
    const a = ar.allocator();
    const m = try wire.read(a, line, known.*);
    const r = switch (m) {
        .nothing => return,
        .cancel => |id| return hub.cancel(side, "", id),
        .fault => |f| return Side.send(side, try wire.fault(a, f)),
        .request => |r| r,
    };
    if (try wire.direct(a, &r, tools.list)) |s| {
        if (std.mem.eql(u8, r.method, "initialize")) known.* = true;
        return Side.send(side, s);
    }
    const ask = switch (try tools.read(a, &r)) {
        .unknown => return Side.send(side, try wire.fault(a, .{ .id = r.id, .code = .params, .text = "Unknown tool: there are task, look and reply." })),
        .wrong => |why| return Side.send(side, try wire.answer(a, &r, try report.refusal(a, why), false)),
        .ask => |x| x,
    };
    if (hub.runs(side, r.id)) return Side.send(side, try wire.fault(a, .{ .id = r.id, .code = .request, .text = "A request with this id still runs." }));
    // (`ar` was copied into the call: this one is not used again)
    const c = try hub.add(ar, r, ask, .{ .ctx = side, .send = Side.send }, env.*) orelse return Side.send(side, try wire.answer(a, &r, try report.refusal(a, "Zinc has eight tasks at once already. Ask again when one is done."), false));
    kept = true;
    c.thread = std.Thread.spawn(.{}, Hub.perform, .{ hub, c }) catch |e| {
        hub.remove(c);
        return e;
    };
}
