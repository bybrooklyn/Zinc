//! What there is to say of one model, as data: the Models screen draws it. What nobody said is not
//! here: a null or an empty word, never a guess.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Who = @import("who.zig").Who;
const lists = @import("lists.zig");
const spend = @import("spend.zig");
const thinks = @import("thinks.zig");
const says = @import("../providers/says.zig");
const ollama = @import("../providers/ollama.zig");
const table = @import("../providers/table.zig");
const model = @import("../providers/model.zig");
const tl = @import("../../tok/think_level.zig");

pub const Facts = struct {
    name: []const u8,
    from: []const u8, // "Anthropic", "Ollama Cloud"
    away: bool, // a chat with it leaves this computer
    says: []const u8 = "", // our own words, or the catalogue's (says.zig)
    steps: []const []const u8 = &.{}, // how hard it can think; empty: it cannot be told
    at: ?usize = null, // where it is now
    room: usize = 0, // tokens of context (0: not known): the provider, its catalogue, or Ollama
    gets: usize = 0, // what Ollama really gives it here, where that is known and less
    pictures: ?bool = null,
    price: ?model.Price = null, // for a million tokens
    disk: u64 = 0, // bytes on this computer
    chats: []const f64 = &.{}, // what the last chats with it cost, the newest first: our own count
};

/// `log`: this month's costs (spend.month). `chat`: how hard the chat thinks.
pub fn of(a: Allocator, w: *Who, g: *const lists.Group, e: *const table.Entry, m: *const model.Model, chat: tl.Level, log: []const u8) !Facts {
    const by = try std.fmt.allocPrint(a, "{s}/{s}", .{ g.id, m.id });
    const s = try thinks.steps(a, e, m);
    const names = try a.alloc([]const u8, s.len);
    for (s, names) |l, *n| n.* = thinks.name(try a.alloc(u8, 24), l);
    const active = if (w.now.load(.acquire)) |c| std.mem.eql(u8, c.by, by) else false;
    return .{
        .name = m.label(),
        .from = g.name,
        .away = ollama.away(e, m),
        .says = says.of(try a.create([says.longest + 4]u8), m),
        .steps = names,
        .at = if (s.len > 0) thinks.at(e, m, s, if (active) chat else thinks.of(w, by, w.general orelse chat)) else null,
        .room = if (m.most > 0) m.most else m.ctx,
        .gets = if (m.most > 0 and m.ctx > 0 and m.ctx < m.most) m.ctx else 0,
        .pictures = if (m.eyes) true else if (m.about.len > 0 or m.most > 0) false else null, // (a list of names says neither)
        .price = if (g.plan) null else m.price,
        .disk = m.disk,
        .chats = if (g.plan) &.{} else try spend.chats(a, log, by, 3),
    };
}
