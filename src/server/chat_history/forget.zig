//! Deleting a chat takes along what the server kept of it: its slot, its restore points, writes that wait
//! and its files (cache/conv, cache/*.state). They hold its words. What another chat goes on from stays,
//! as far as that one shares it, and so does a system text alone.
const std = @import("std");
const http = @import("../api/http.zig");
const cs = @import("conv_store.zig");
const live = @import("conv_live.zig");
const kept = @import("../../engine/chats/conv_store.zig");
const prefix_cache = @import("../../engine/chats/prefix_cache.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const Allocator = std.mem.Allocator;

/// Which states are the deleted chat's.
pub const Mine = struct {
    key: u32,
    /// The marks of the other stored chats.
    known: []const u32 = &.{},
    /// Longer messages of it, as tokens: they tell a state that has the mark of no stored chat (one from before
    /// there were marks, or a draft).
    words: []const []const u32 = &.{},
    turn: ?u32 = null,

    pub fn is(m: *const Mine, chat: u32, tokens: []const u32) bool {
        if (chat == m.key) return true;
        if (std.mem.indexOfScalar(u32, m.known, chat) != null) return false;
        return for (m.words) |w| {
            if (std.mem.indexOf(u32, tokens, w) != null) break true;
        } else false;
    }
    /// A system text alone has nothing of the chat, and new chats start from it.
    pub fn keeps(m: *const Mine, tokens: []const u32) bool {
        return prefix_cache.systemOnly(tokens, m.turn orelse return false);
    }
};

/// Of chat `id`, read before it is deleted.
pub fn of(a: Allocator, tok: ?*const bpe.Tokenizer, st: *cs.Store, id: []const u8) !Mine {
    const c = try st.load(a, id);
    var known: std.ArrayList(u32) = .empty;
    for (try st.list(a, "")) |e| if (!std.mem.eql(u8, e.id, id)) try known.append(a, kept.chatKey(e.id));
    var words: std.ArrayList([]const u32) = .empty;
    if (tok) |t| for (c.msgs.items) |m| {
        if (m != .object or !std.mem.eql(u8, cs.str(m.object, "role") orelse "", "user")) continue;
        const text = cs.str(m.object, "content") orelse continue;
        // the start is enough (a pasted book need not be read); where it is cut its last tokens are others
        const start = text[0..@import("../../agent_tools/tool.zig").capBytes(text, 4096)];
        const ids = try t.encodeOrdinary(a, start);
        const n = @min(if (start.len < text.len) ids.len -| 8 else ids.len, 256);
        if (n >= 16) try words.append(a, ids[0..n]);
    };
    return .{ .key = kept.chatKey(id), .known = known.items, .words = words.items, .turn = if (tok) |t| t.special_to_id.get("<|im_start|>") else null };
}

/// End the reply that is being written in the chat; false: it did not end in time.
pub fn quiet(io: std.Io, id: []const u8) bool {
    for (0..500) |_| {
        if (!live.stop(id)) return true;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return false;
    }
    return !live.running(id);
}

/// After the chat's own file is gone: the rest. How many states went.
pub fn states(a: Allocator, cfg: http.ServerConfig, m: *const Mine) !usize {
    var n: usize = 0;
    var others: std.ArrayList(kept.Held) = .empty;
    const s = cfg.scheduler orelse return if (cfg.slots) |sl| if (sl.settings.conv) |cv| cv.forget(m, &.{}) else 0 else 0;
    {
        s.pause(); // (other chats' replies wait for this, not for the files)
        defer s.unpause();
        for (s.slots.sessions) |*x| if (x.*) |*ss| for ([_][]const u32{ ss.history.items, ss.snap_tokens.items }) |t| {
            if (!m.is(ss.st.chat, t)) try others.append(a, .{ .chat = ss.st.chat, .tokens = try a.dupe(u32, t) });
        };
        for (s.cache.entries.items) |e| if (!m.is(e.snap.chat, e.tokens)) try others.append(a, .{ .chat = e.snap.chat, .tokens = try a.dupe(u32, e.tokens) });
        n += s.slots.forget(m, Mine.is);
        const Of = struct { m: *const Mine, others: []const kept.Held };
        n += s.cache.forget(Of{ .m = m, .others = others.items }, struct {
            fn gone(o: Of, e: *prefix_cache.Entry) bool {
                if (!o.m.is(e.snap.chat, e.tokens) or o.m.keeps(e.tokens)) return false;
                e.snap.chat = kept.heir(o.others, e.tokens) orelse return true;
                return false;
            }
        }.gone);
    }
    s.saver.forget(m, Mine.is);
    if (s.slots.settings.conv) |cv| n += try cv.forget(m, others.items);
    return n;
}
