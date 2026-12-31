//! Anthropic's own tools took long, and it ended the reply in the middle (`pause_turn`). It goes on
//! when the reply so far is sent back, as many times as that comes: for the user it is one reply.
const std = @import("std");
const Got = @import("got.zig").Got;
const Item = @import("prep.zig").Item;
const Reader = @import("as_messages.zig").Reader;
const Allocator = std.mem.Allocator;

pub const most = 10; // then the reply ends as it is

pub const Part = struct {
    g: Got,
    r: Reader,
    proof: []const u8,
    n: usize = 1,
    out: usize, // tokens and dollars until then
    cost: f64,
    allowance: f64 = 0, // dollars of a plan, as with cost
    t0: i96,
    first: i96,

    pub fn of(was: ?Part, g: *Got, r: *Reader, cost: f64, allowance: f64, t0: i96, first: i96) !Part {
        try g.flush();
        g.proof.clearRetainingCapacity();
        try r.finish(g);
        return .{
            .g = g.*,
            .r = r.*,
            .proof = try g.a.dupe(u8, g.proof.written()),
            .n = if (was) |x| x.n + 1 else 1,
            .out = g.use.out + if (was) |x| x.out else 0,
            .cost = cost + if (was) |x| x.cost else 0,
            .allowance = allowance + if (was) |x| x.allowance else 0,
            .t0 = if (was) |x| x.t0 else t0,
            .first = if (was) |x| x.first else first,
        };
    }

    /// What the next request adds goes behind it. (Copies: that one can break off and be made again.)
    pub fn into(p: *const Part, g: *Got, r: *Reader) !void {
        g.* = p.g;
        const a = g.a;
        g.text = try p.g.text.clone(a);
        g.think = try p.g.think.clone(a);
        g.parts = try p.g.parts.clone(a);
        g.search.list = try p.g.search.list.clone(a);
        g.search.began = try p.g.search.began.clone(a);
        g.search.cited = try p.g.search.cited.clone(a);
        g.tag = .empty;
        g.proof = .init(a);
        g.use = .{};
        g.done = false;
        g.end = .none;
        g.had = g.size();
        r.* = .{ .kinds = try p.r.kinds.clone(a), .from = p.r.kinds.items.len, .place = p.r.place };
    }

    pub fn behind(p: *const Part, a: Allocator, items: []const Item) ![]const Item {
        return std.mem.concat(a, Item, &.{ items, &.{.{ .model = .{ .text = "", .proof = p.proof } }} });
    }
};
