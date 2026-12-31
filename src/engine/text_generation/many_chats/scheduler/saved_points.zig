//! Which points of a chat are worth keeping, and where one is made.
const std = @import("std");
const prefix_cache = @import("../../../chats/prefix_cache.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
const Scheduler = scheduler.Scheduler;

/// Whether the chat that a restore point is of sits in a slot or is being read, and will be filed
/// whole. That file ends where the chat ends and cannot be cut back, so the same text with another
/// ending needs a point: the last one stays longest, and is written when it goes; the shorter ones
/// are not. Not the end of the system text: new chats start from that one.
pub fn heldWhole(ctx: *anyopaque, e: *const prefix_cache.Entry) bool {
    const s: *Scheduler = @ptrCast(@alignCast(ctx));
    const store = s.slots.settings.conv orelse return false;
    for (s.slots.sessions) |*x| if (x.*) |*ss| {
        if (ss.tenant == e.tenant and ss.aside == .no and ss.st.spans.items.len == 0 and s.within(e, ss.history.items, store.min_tokens)) return true;
    };
    for (s.active.items) |t| {
        if (t.tenant == e.tenant and !t.once and !t.spec and t.images.len == 0 and s.within(e, t.prompt, store.min_tokens)) return true;
    }
    return false;
}

pub fn within(s: *const Scheduler, e: *const prefix_cache.Entry, chat: []const u32, min: usize) bool {
    if (chat.len < min or e.len > chat.len or !std.mem.eql(u32, e.tokens, chat[0..e.len])) return false;
    return if (s.slots.settings.turn == null) e.kind == .periodic else !e.base; // (null: no telling the system text)
}

/// Whether the idle release writes a restore point beside the chats themselves, which are filed by now:
/// the end of a system text; the last one before what a person wrote last, for that is what gets edited;
/// and the longest of a chat that has no file of its own (pictures).
pub fn worthIdle(ctx: *anyopaque, e: *const prefix_cache.Entry) bool {
    const s: *Scheduler = @ptrCast(@alignCast(ctx));
    const turn = s.slots.settings.turn orelse return true;
    if (e.tenant != 0) return false;
    if (e.base) return true;
    if (e.aside) return false;
    for (s.slots.sessions) |*x| if (x.*) |*ss| {
        const chat = ss.history.items;
        if (ss.tenant != 0 or ss.aside != .no or e.len > chat.len or !std.mem.eql(u32, e.tokens, chat[0..e.len])) continue;
        if (ss.st.spans.items.len > 0) return !s.cache.extended(e);
        const said = prefix_cache.lastSaid(chat, turn);
        if (e.len > said) continue;
        for (s.cache.entries.items) |y| {
            if (y.len > e.len and y.len <= said and std.mem.eql(u32, y.tokens, chat[0..y.len])) break;
        } else {
            // the chat's file from the last pause often ends as far on: then that one serves
            const f = s.cache.spill.?.match(chat[0..@min(said + 1, chat.len)], e.snap.codec) orelse return true;
            return f.n + 256 <= e.len;
        }
    };
    return false;
}

/// Where prompt parts from every slot's conversation (its own included).
pub fn near(s: *Scheduler, prompt: []const u32) usize {
    var best: usize = 0;
    for (s.slots.sessions) |*x| if (x.*) |*o| {
        best = @max(best, o.near(prompt));
    };
    return best;
}

/// The kind of t's prefix-cache mark at `at` (null: none there).
pub fn markAt(s: *Scheduler, t: *Ticket, at: usize) ?@import("../../../chats/prefix_cache.zig").Kind {
    const fixed = s.marks.get(t) orelse [3]usize{ 0, 0, 0 };
    if (at == 0 or s.sessionOf(t.slot).nextMark(t.prompt, at - 1, fixed, firstImage(t)) != at) return null;
    return if (std.mem.indexOfScalar(usize, &fixed, at) == null) .periodic else .marked;
}

pub fn firstImage(t: *const Ticket) ?usize {
    return if (t.images.len > 0) t.images[0].start else null;
}
