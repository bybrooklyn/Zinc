//! Which model does a subagent's work: the chat's own, or the one the user set for them in /model, or
//! the one they ask for in a message ("use haiku for that"). The model that hands the work out names
//! one only then, and that is checked: another model costs other money, and may be somebody else's.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const who = @import("../who_answers/who.zig");
const Who = who.Who;
const Conn = @import("../../other_ai_providers/connection/conn.zig").Conn;
const Model = @import("../../other_ai_providers/models/model.zig").Model;
const list = @import("../../other_ai_providers/models/models.zig");
const lists = @import("../who_answers/lists.zig");
const wire = @import("../../other_ai_providers/connection/wire.zig");

/// same: whoever has the chat.
pub const As = union(enum) { same, own, other: *const Conn };

pub const Choice = struct {
    as: As = .same,
    note: []const u8 = "", // to the model that asked: why it is not the one it named
};

pub fn label(c: *const Chat, as: As) []const u8 {
    return switch (as) {
        .same => "",
        .own => if (c.eng == .remote) (if (c.eng.remote.who) |w| w.ownName() else "") else "",
        .other => |x| x.model.label(),
    };
}

/// `want`: what the call names, "" mostly. Null: there is no such model here, `why` says which there are.
pub fn choose(c: *Chat, a: Allocator, want_: []const u8, why: *[]const u8) !?Choice {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return .{};
    var usual: Choice = .{ .as = try w.subagents() };
    if (usual.as == .same and w.now.load(.acquire) != null and std.mem.eql(u8, w.s.d.subs orelse "", who.zinc)) usual.note = try std.fmt.allocPrint(a, "The user set {s} for subagents, and it does not run now: this one ran on your own model.", .{w.ownName()});
    const want = std.mem.trim(u8, want_, " \t\r\n\"'");
    if (want.len == 0) return usual;
    const now = w.now.load(.acquire);
    if (try isOwn(a, w, want)) {
        const own = try std.mem.concat(a, u8, &.{ w.ownName(), " zinc qwen4 qwen local" });
        if (now == null) return .{};
        if (!w.zinc) {
            why.* = try std.fmt.allocPrint(a, "{s} does not run here now. Leave model out.", .{w.ownName()});
            return null;
        }
        return if (try said(c, a, own, now)) .{ .as = .own } else try unasked(a, usual, w.ownName());
    }
    const s = c.sink();
    const x = try find(w, a, want, .{ .ctx = s.ctx, .f = s.stop }) orelse {
        why.* = try std.fmt.allocPrint(a, "No connected model is called \"{s}\". Leave model out, or tell the user what there is: /model shows it.", .{want});
        return null;
    };
    const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ x.provider, x.model.id });
    if (now) |n| if (std.mem.eql(u8, n.by, name)) return .{};
    if (usual.as == .other and std.mem.eql(u8, usual.as.other.by, name)) return usual;
    const called = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ x.model.label(), x.model.id, x.provider });
    if (!try said(c, a, called, now)) return try unasked(a, usual, x.model.label());
    try w.s.know(x.provider, x.model);
    return .{ .as = .{ .other = try w.conn(name) orelse return usual } };
}

fn unasked(a: Allocator, usual: Choice, name: []const u8) !Choice {
    var x = usual;
    x.note = try std.fmt.allocPrint(a, "It did not run on {s}: the user has not asked for that model.", .{name});
    return x;
}

const Found = struct { provider: []const u8, model: Model };

/// The newest model of that name: of the provider that has the chat, or else of the first one that has any.
pub fn find(w: *Who, a: Allocator, want: []const u8, stop: wire.Stop) !?Found {
    for ([_]bool{ false, true }) |ask| {
        if (ask) { // what they have is not known yet
            lists.all(w, stop) catch return null;
        }
        const gs = try lists.groups(w, a, "");
        for ([_]enum { full, name, words }{ .full, .name, .words }) |by| for (gs) |*g| {
            if (w.s.d.provider(g.id) == null) continue; // (only found on this computer, not connected)
            for (try list.latest(a, g.models)) |i| {
                const m = &g.models[i];
                const fits = switch (by) {
                    .full => std.ascii.eqlIgnoreCase(try std.fmt.allocPrint(a, "{s}/{s}", .{ g.id, m.id }), want), // (OpenRouter's "anthropic/claude-x" is not Anthropic's)
                    .name => std.ascii.eqlIgnoreCase(m.id, want) or std.ascii.eqlIgnoreCase(m.label(), want),
                    .words => all(try std.fmt.allocPrint(a, "{s} {s} {s}", .{ m.id, m.label(), g.id }), want),
                };
                if (fits) return .{ .provider = g.id, .model = m.* };
            }
        };
    }
    return null;
}

/// The model "provider/model" can answer: it was chosen before, or its provider has it. (One that
/// was only named, for one run or a subagent, is not kept in providers.json.)
pub fn learn(w: *Who, a: Allocator, name: []const u8, stop: wire.Stop) !bool {
    if (w.s.d.pick(name) != null) return true;
    const x = for (w.s.d.providers) |*p| {
        if (name.len > p.id.len and name[p.id.len] == '/' and std.mem.startsWith(u8, name, p.id)) break try find(w, a, name, stop) orelse return false;
    } else return false;
    if (!std.mem.eql(u8, try std.fmt.allocPrint(a, "{s}/{s}", .{ x.provider, x.model.id }), name)) return false; // (only one like it)
    try w.s.know(x.provider, x.model);
    return true;
}

/// Zinc's own model, by any of its names.
pub fn isOwn(a: Allocator, w: *const Who, want: []const u8) !bool {
    return all(try std.mem.concat(a, u8, &.{ w.ownName(), " zinc qwen4 qwen local" }), want);
}

const between = " \t\r\n/-_:.,;!?()\"'`";

/// Each word of `want` stands in `name`.
fn all(name: []const u8, want: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, want, between);
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) if (!word(name, x)) return false;
    return n > 0;
}

fn word(s: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, s, between);
    while (it.next()) |y| if (std.ascii.eqlIgnoreCase(x, y)) return true;
    return false;
}

/// The user typed a word of its name in this chat, one that the name of the chat's own model does not have.
fn said(c: *Chat, a: Allocator, name: []const u8, now: ?*const Conn) !bool {
    const mine = if (now) |n| try std.fmt.allocPrint(a, "{s} {s}", .{ n.model.label(), n.by }) else "";
    var it = std.mem.tokenizeAny(u8, name, between);
    while (it.next()) |x| {
        if (x.len < 2 or std.ascii.isDigit(x[0]) or word(mine, x)) continue;
        for (c.convo.msgs.items) |*m| if (m.role == .user and word(try c.pasted.without(a, m.said()), x)) return true;
    }
    return false;
}

test "sub_model: a name is found by its words, whatever stands between them" {
    const t = std.testing;
    for ([_][]const u8{ "haiku", "Haiku 5.5", "claude-haiku-5-5", "anthropic/haiku" }) |x| try t.expect(all("claude-haiku-5-5 Claude Haiku 5.5 anthropic", x));
    for ([_][]const u8{ "opus", "haiku 4", "", " / " }) |x| try t.expect(!all("claude-haiku-5-5 Claude Haiku 5.5 anthropic", x));
}
