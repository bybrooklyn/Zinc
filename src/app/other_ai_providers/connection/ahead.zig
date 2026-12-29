//! While the user writes a message the way to the provider is made: a connection stands ready when
//! they press Enter, and the key is out of the keyring. Nothing of the chat is sent by that. A new
//! connection lives for 15 s only until its first request, so a long message has several, one after
//! the other.
const std = @import("std");
const wire = @import("wire.zig");
const Place = @import("pool.zig").Place;

pub const Also = struct { ctx: *anyopaque, f: *const fn (*anyopaque) void };

pub const Ahead = struct {
    mu: std.Io.Mutex = .init,
    url: [400]u8 = undefined,
    n: usize = 0,
    until: i64 = 0,
    also: ?Also = null, // done once, on the same thread
    on: bool = false,
    th: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),
    over: std.Io.Event = .unset,

    /// One stands ready for the next `for_ms`; called again and again.
    pub fn stir(x: *Ahead, w: *wire.Wire, url: []const u8, for_ms: i64, also: ?Also) void {
        const io = w.http.io;
        if (url.len > x.url.len) return;
        x.mu.lockUncancelable(io);
        defer x.mu.unlock(io);
        @memcpy(x.url[0..url.len], url);
        x.n = url.len;
        x.also = also;
        x.until = wire.ms(io) + for_ms;
        if (x.on or x.quit.load(.acquire)) return;
        if (x.th) |t| t.join(); // (it is over)
        x.th = std.Thread.spawn(.{}, run, .{ x, w }) catch null;
        x.on = x.th != null;
    }

    /// The request is on its way: no other one is needed.
    pub fn rest(x: *Ahead, io: std.Io) void {
        x.mu.lockUncancelable(io);
        defer x.mu.unlock(io);
        x.until = 0;
    }

    pub fn end(x: *Ahead, io: std.Io) void {
        x.quit.store(true, .release);
        x.over.set(io);
        if (x.th) |t| t.join();
        x.th = null;
    }

    /// Says when nobody needs it any more, and the program ends.
    pub fn stop(x: *Ahead) wire.Stop {
        return .{ .ctx = x, .f = ended };
    }

    fn ended(ctx: *anyopaque) bool {
        const x: *Ahead = @ptrCast(@alignCast(ctx));
        return x.quit.load(.acquire);
    }

    fn run(x: *Ahead, w: *wire.Wire) void {
        const io = w.http.io;
        var first = true;
        var nap: i64 = 200;
        while (true) {
            var url: [400]u8 = undefined;
            x.mu.lockUncancelable(io);
            if (x.quit.load(.acquire) or wire.ms(io) >= x.until) {
                x.on = false;
                return x.mu.unlock(io);
            }
            const n = x.n;
            const also = x.also;
            @memcpy(url[0..n], x.url[0..n]);
            x.mu.unlock(io);
            if (first) if (also) |f| f.f(f.ctx);
            first = false;
            nap = if (one(x, w, url[0..n])) 200 else @min(nap * 2, 5000);
            x.over.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(nap), .clock = .awake } }) catch {};
        }
    }

    fn one(x: *Ahead, w: *wire.Wire, url: []const u8) bool {
        var name: [std.Io.net.HostName.max_len]u8 = undefined;
        const place = Place.of(std.Uri.parse(url) catch return false, &name) catch return false;
        if (w.pool.has(&w.http, place.key)) return true;
        const c = w.link(&place, .{ .url = url, .connect_ms = 10_000, .stop = x.stop() }) catch return false;
        w.pool.give(&w.http, place.key, c, false);
        return true;
    }
};
