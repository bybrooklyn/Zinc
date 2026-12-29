//! While nothing comes of a reply, Zinc's server is asked beside it how it is (/health, on a thread
//! of its own): the user reads why it takes so long, and one that hangs is not waited for for ever.
const std = @import("std");
const hc = @import("../../commands/server/hclient.zig");
const term = @import("../screen/term.zig");
const Sink = @import("../turn.zig").Sink;
const libc = @import("../../../operating_systems/pc.zig").c;

pub var ask_ms: i64 = 2000; // of silence, then it is asked; tests shorten both
pub var hang_ms: i64 = 90_000; // without a word there either: it hangs

const Is = enum(u8) { fine, queued, warming, silent };

pub const Hush = struct {
    port: u16,
    name: []const u8, // who is waited for
    sink: Sink,
    since: i64 = 0, // 0: something just came
    x: ?*Asked = null,
    said: Is = .fine,
    pct: u8 = 0,

    /// Nothing came for a moment. `begun`: a part of the reply is there, and the live line says
    /// itself that it goes no further. True: the server hangs.
    pub fn tick(h: *Hush, begun: bool) !bool {
        const now = term.nowMs();
        if (h.since == 0) h.since = now;
        if (now - h.since < ask_ms) return false;
        const x = h.x orelse blk: {
            h.x = Asked.start(h.port) catch return false;
            break :blk h.x.?;
        };
        const quiet = now - x.good.load(.acquire);
        if (quiet > hang_ms) return true;
        const is: Is = if (quiet > 7000) .silent else @fromBackingInt(x.is.load(.acquire));
        const pct = x.pct.load(.acquire);
        if (begun or (is == h.said and (is != .warming or pct == h.pct))) return false;
        h.said = is;
        h.pct = pct;
        var b: [200]u8 = undefined;
        const line = switch (is) {
            .fine => {
                if (h.sink.waits) |f| f(h.sink.ctx, h.name);
                return false;
            },
            .queued => std.fmt.bufPrint(&b, "{s} works for another chat first", .{h.name}),
            .warming => std.fmt.bufPrint(&b, "{s} is still coming into memory, {d}% is there", .{ h.name, pct }),
            .silent => std.fmt.bufPrint(&b, "Zinc's server does not answer. It may be busy, or hang", .{}),
        } catch return false;
        if (h.sink.tool_start) |f| try f(h.sink.ctx, line);
        return false;
    }

    /// Something came.
    pub fn heard(h: *Hush) void {
        h.since = 0;
        if (h.said != .fine) if (h.sink.waits) |f| f(h.sink.ctx, h.name);
        h.said = .fine;
        h.over();
    }

    pub fn over(h: *Hush) void {
        const x = h.x orelse return;
        h.x = null;
        x.gone.store(true, .release);
        x.drop();
    }
};

pub var second_ms: i64 = 1000; // of `pause`; tests shorten it

/// Seconds until it is asked again, counted down in the live line, until the user breaks in.
pub fn pause(sink: Sink, name: []const u8, why: []const u8, secs: u64) !void {
    const end = term.nowMs() + @as(i64, @intCast(secs)) * second_ms;
    var said: i64 = 0;
    while (true) {
        const left = end - term.nowMs();
        if (left <= 0) return;
        if (sink.stop(sink.ctx)) return error.Interrupted;
        const s = if (said == 0) @as(i64, @intCast(secs)) else @divTrunc(left + second_ms - 1, second_ms);
        var b: [200]u8 = undefined;
        if (s != said) if (sink.tool_start) |f| try f(sink.ctx, std.fmt.bufPrint(&b, "{s} {s}. Trying again in {d} s", .{ name, why, s }) catch "Trying again soon");
        said = s;
        const ts: libc.timespec = .{ .sec = 0, .nsec = @min(left, 50) * std.time.ns_per_ms };
        _ = libc.nanosleep(&ts, null);
    }
}

/// It lives until its thread and the reply have both let it go: nobody waits for an answer of it.
const Asked = struct {
    port: u16,
    is: std.atomic.Value(u8) = .init(0),
    pct: std.atomic.Value(u8) = .init(0),
    good: std.atomic.Value(i64), // when it last answered
    gone: std.atomic.Value(bool) = .init(false),
    holders: std.atomic.Value(u8) = .init(2),

    const pages = std.heap.page_allocator;

    fn start(port: u16) !*Asked {
        const x = try pages.create(Asked);
        errdefer pages.destroy(x);
        x.* = .{ .port = port, .good = .init(term.nowMs()) };
        const th = try std.Thread.spawn(.{}, run, .{x});
        th.detach();
        return x;
    }

    fn run(x: *Asked) void {
        defer x.drop();
        while (!x.gone.load(.acquire)) {
            x.look();
            for (0..20) |_| {
                if (x.gone.load(.acquire)) return;
                const ts: libc.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
                _ = libc.nanosleep(&ts, null);
            }
        }
    }

    fn look(x: *Asked) void {
        var ar: std.heap.ArenaAllocator = .init(pages);
        defer ar.deinit();
        const r = hc.fetch(ar.allocator(), "GET", x.port, "/health", null, "", 5) catch return;
        const s = of(ar.allocator(), r.body) orelse return;
        x.pct.store(s[1], .release);
        x.is.store(@backingInt(s[0]), .release);
        x.good.store(term.nowMs(), .release);
    }

    fn drop(x: *Asked) void {
        if (x.holders.fetchSub(1, .acq_rel) == 1) pages.destroy(x);
    }
};

/// What /health says of it, and how much of the model is in memory. Null: that is no Zinc.
fn of(a: std.mem.Allocator, body: []const u8) ?struct { Is, u8 } {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    if (v != .object or v.object.get("engine") == null) return null;
    if (v.object.get("waiting")) |w| if (w == .integer and w.integer > 0) return .{ .queued, 0 };
    if (v.object.get("warming")) |w| if (w == .object) if (w.object.get("progress")) |p| {
        const f: f64 = switch (p) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => 0,
        };
        return .{ .warming, @intFromFloat(std.math.clamp(f, 0, 1) * 100) };
    };
    return .{ .fine, 0 };
}

test "pulse: what the server's own account means for who waits" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expect(of(a, "{\"engine\":\"zinc\",\"waiting\":0}").?[0] == .fine and of(a, "{\"engine\":\"zinc\"}").?[0] == .fine);
    try std.testing.expect(of(a, "{\"engine\":\"zinc\",\"waiting\":2,\"warming\":{\"progress\":0.5}}").?[0] == .queued);
    const w = of(a, "{\"engine\":\"zinc\",\"waiting\":0,\"warming\":{\"phase\":\"experts\",\"progress\":0.437}}").?;
    try std.testing.expect(w[0] == .warming and w[1] == 43);
    try std.testing.expect(of(a, "<html>") == null and of(a, "{\"status\":\"ok\"}") == null);
}
