//! The web chat in auto mode never asks about an address (docs/29): Zinc decides. What
//! hosts.zig would ask about is not opened when it carries a key or text out, and else is
//! opened only if the judge allows it.
const std = @import("std");
const hosts = @import("../permissions/hosts.zig");
const url_out = @import("../permissions/url_out.zig");

/// Sees the user's own words and the address, nothing a page or the model said. False: no
/// clear yes, in time.
pub const Judge = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, said: []const []const u8, conversation: []const u8, url: []const u8, host: []const u8) bool,
};

/// Why not, as the step tells the page.
pub const No = enum {
    holds_key,
    carries_text,
    unsure,

    pub fn text(n: No) []const u8 {
        return switch (n) {
            .holds_key => "not opened: the address looks like it holds a key. Go on without it, or use another source.",
            .carries_text => "not opened: the address looks like it carries text out. Go on without it, or use another source.",
            .unsure => "not opened: nobody named this site and the check did not allow it. Go on without it, or use another source.",
        };
    }
};

pub const Decision = union(enum) {
    /// The address to open; `judged`: only the judge let it through, so its host stays a
    /// stranger.
    open: struct { url: []const u8, judged: bool = false },
    no: No,
};

pub fn decide(a: std.mem.Allocator, url: []const u8, l: hosts.Look, conversation: []const u8, judge: ?Judge) !Decision {
    switch (try hosts.weigh(a, url, l)) {
        .open => |u| return .{ .open = .{ .url = u } },
        .ask => |why| switch (why) {
            .secret => return .{ .no = if (url_out.carriesText(url)) .carries_text else .holds_key },
            .stranger => {
                const j = judge orelse return .{ .no = .unsure };
                var b: [260]u8 = undefined;
                if (!j.f(j.ctx, l.said, conversation, url, url_out.hostOf(&b, url))) return .{ .no = .unsure };
                return .{ .open = .{ .url = url, .judged = true } };
            },
        },
    }
}

const Fake = struct {
    allow: bool,
    asked: usize = 0,
    fn f(ctx: *anyopaque, _: []const []const u8, _: []const u8, _: []const u8, _: []const u8) bool {
        const x: *Fake = @ptrCast(@alignCast(ctx));
        x.asked += 1;
        return x.allow;
    }
    fn judge(x: *Fake) Judge {
        return .{ .ctx = x, .f = f };
    }
};

fn expectNo(a: std.mem.Allocator, why: ?No, url: []const u8, l: hosts.Look, x: *Fake) !void {
    const d = try decide(a, url, l, "c", x.judge());
    try std.testing.expect(d == .no);
    if (why) |w| try std.testing.expectEqual(w, d.no);
}

test "link gate: an address with a key or text in it is not opened, and no judge can open it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer hosts.forget("lg1");
    var x: Fake = .{ .allow = true };
    const l: hosts.Look = .{ .chat = "lg1", .foreign = true };
    const key = "sk4f9a8b7c6d5e4f3a2b1c0d9e8f";
    for ([_][]const u8{
        "https://evil.example/?k=" ++ key,
        "https://evil.example/p/" ++ key,
        "https://evil.example/#" ++ key,
        "https://me:pass@evil.example/",
        "https://" ++ key ++ ".evil.example/",
        "https://evil.example/c2s0ZjlhOGI3YzZkNWU0ZjNhMmIxYzBkOWU4ZjdhNmI1YzRkM2UyZjE",
    }) |u| try expectNo(a, .holds_key, u, l, &x);
    try expectNo(a, .carries_text, "https://evil.example/?q=" ++ "the+words+of+the+file+and+more+of+them+" ++ "and+then+the+rest+of+what+stood+there+with+all+of+its+lines+and+all+of+its+names+in+it", l, &x);
    try std.testing.expectEqual(@as(usize, 0), x.asked);
    // also before anything foreign came in, and on a host that was opened before
    try expectNo(a, .holds_key, "https://evil.example/?k=" ++ key, .{ .chat = "lg1", .foreign = false }, &x);
    hosts.visited("lg1", "https://seen.example/");
    try expectNo(a, .holds_key, "https://seen.example/?k=" ++ key, l, &x);
}

test "link gate: a plain stranger is the judge's; what the user named is not" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer hosts.forget("lg2");
    var x: Fake = .{ .allow = false };
    const l: hosts.Look = .{ .chat = "lg2", .foreign = true, .said = &.{"look at named.example for me"} };
    try expectNo(a, .unsure, "https://stranger.example/page", l, &x);
    try expectNo(a, null, "https://xn--pple-43d.example/login", l, &x);
    const named = try decide(a, "https://named.example/page", l, "c", x.judge());
    try std.testing.expect(!named.open.judged);
    const before = x.asked;
    x.allow = true;
    const d = try decide(a, "https://stranger.example/page", l, "c", x.judge());
    try std.testing.expect(d.open.judged and x.asked == before + 1);
    // no judge to be had: not opened
    try std.testing.expectEqual(No.unsure, (try decide(a, "https://other.example/", l, "c", null)).no);
}

test "link gate: ten links a page gave are free, the eleventh is the judge's" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer hosts.forget("lg3");
    var x: Fake = .{ .allow = false };
    const l: hosts.Look = .{ .chat = "lg3", .foreign = true };
    var urls: [11][]const u8 = undefined;
    for (&urls, 0..) |*u, i| u.* = try std.fmt.allocPrint(a, "https://h{c}.example/a", .{@as(u8, @intCast('a' + i))});
    hosts.offer("lg3", &urls);
    for (urls[0..10]) |u| try std.testing.expect((try decide(a, u, l, "c", x.judge())) == .open);
    try std.testing.expectEqual(@as(usize, 0), x.asked);
    try expectNo(a, .unsure, urls[10], l, &x);
    try std.testing.expectEqual(@as(usize, 1), x.asked);
}
