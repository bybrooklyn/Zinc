//! Which logins a chat knew when, over a restart (convo.zig, `know`). A message that a provider has
//! read must reach it again as it was, and what was held back in it must stay so, also when the
//! login is not in the project's files any more. The logins themselves are written nowhere: the
//! file (sent.zig) says for each in which place of its own messages it stands, in the order in which
//! they became known. One that stands in none makes no difference to them.
const std = @import("std");
const convo = @import("../convo.zig");
const Convo = convo.Convo;
const Allocator = std.mem.Allocator;

/// Where one stands: in the text `t` of message `m` (0: content, 1: thinking, from 2 on the calls'),
/// or, with `t` null, in the system text that model `m` was given first.
pub const Place = struct { m: usize, t: ?usize, at: usize, n: usize };

/// The line in the file. `gens`: of each model's first words (convo.First.gen).
pub const Line = struct { at: []const ?Place = &.{}, gens: []const usize = &.{} };

fn text(c: *const Convo, m: usize, t: ?usize) ?[]const u8 {
    const k = t orelse return if (m < c.firsts.items.len) c.firsts.items[m].system else null;
    if (m >= c.msgs.items.len) return null;
    const x = &c.msgs.items[m];
    return switch (k) {
        0 => x.content,
        1 => x.reasoning,
        else => if (k - 2 < x.calls.len) x.calls[k - 2].args else null,
    };
}

pub const Known = struct {
    at: std.ArrayList(?Place) = .empty, // for each of Convo.held
    looked: usize = 0, // the messages before this one have been looked through

    pub fn deinit(k: *Known, gpa: Allocator) void {
        k.at.deinit(gpa);
        k.* = .{};
    }

    /// Bring it up to the chat, whose messages before `same` are those of the last time.
    pub fn follow(k: *Known, gpa: Allocator, c: *const Convo, same: usize) !void {
        if (same < k.looked) {
            for (k.at.items) |*x| if (x.*) |p| if (p.t != null and p.m >= same) {
                x.* = null;
                k.looked = 0; // it may stand in an earlier one
            };
            k.looked = @min(k.looked, same);
        }
        if (k.at.items.len < c.held.items.len) k.looked = 0;
        while (k.at.items.len < c.held.items.len) try k.at.append(gpa, null);
        for (c.held.items, k.at.items) |v, *x| if (x.* == null and v.len > 0) {
            x.* = for (c.firsts.items, 0..) |f, i| {
                if (std.mem.indexOf(u8, f.system, v)) |at| break .{ .m = i, .t = null, .at = at, .n = v.len };
            } else for (k.looked..c.msgs.items.len) |i| {
                const p = for (0..2 + c.msgs.items[i].calls.len) |t| {
                    if (std.mem.indexOf(u8, text(c, i, t).?, v)) |at| break Place{ .m = i, .t = t, .at = at, .n = v.len };
                } else continue;
                break p;
            } else null;
        };
        k.looked = c.msgs.items.len;
    }

    pub fn line(k: *const Known, a: Allocator, c: *const Convo) !Line {
        const gens = try a.alloc(usize, c.firsts.items.len);
        for (c.firsts.items, gens) |f, *g| g.* = f.gen;
        return .{ .at = k.at.items, .gens = gens };
    }
};

/// Into the chat `c`, whose messages were read out of the file with it, all of them.
pub fn restore(c: *Convo, l: Line) !void {
    const a = c.arena.allocator();
    for (l.at, 0..) |x, i| {
        const v: ?[]const u8 = if (x) |p| blk: {
            const s = text(c, p.m, p.t) orelse break :blk null;
            break :blk if (p.n > 0 and p.at <= s.len and p.n <= s.len - p.at) s[p.at..][0..p.n] else null;
        } else null;
        // (it stands nowhere: its number is kept by something that stands nowhere either)
        try c.held.append(a, if (v) |s| try a.dupe(u8, s) else try std.fmt.allocPrint(a, "\x00{d}\x00", .{i}));
    }
    for (c.firsts.items, 0..) |*f, i| f.gen = if (i < l.gens.len) l.gens[i] else 0;
}
