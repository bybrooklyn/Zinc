//! Keeps a long chat fast. Past about 48K tokens the card no longer holds all of the attention and
//! the model writes at half its speed, long before the context is full. So what is cheap to get
//! again goes out of the request first: the output of old steps and the old thinking. What the
//! model said, called and changed stays, and so does the saved conversation. When that is not
//! enough, a summary takes over (shorten.zig).
const std = @import("std");
const convo = @import("convo.zig");
const Chat = @import("repl.zig").Chat;

/// Tokens of context at which a running exchange is trimmed: where the server says it gets slow,
/// but a chat of a sensible size is left alone.
pub fn full(c: *const Chat) usize {
    const card = if (c.eng == .remote) c.eng.remote.card_ctx else 0;
    return if (card == 0) 48 << 10 else std.math.clamp(card / 20 * 19, 24 << 10, 128 << 10);
}
/// The same while the user reads: then it costs nobody any time.
pub const idle = 32 << 10;
const keep = 12 << 10; // the newest, whole
/// A trim that saves less than this is not worth reading the rest again.
const worth = 8 << 10;
const small = 400; // bytes of a result that stay as they are

const gone = "\n[The rest of this old output was taken out to keep the chat fast. Run or read it again if you need it.]";

fn tokens(bytes: usize) usize {
    return bytes * 10 / 36;
}

/// Trim when the context is past `limit`. True: it did, and `last.context` says the new size.
pub fn run(c: *Chat, limit: usize) !bool {
    if (c.eng != .remote) return false;
    const r = c.eng.remote;
    // a provider's model is as fast in a long chat, and what it has read costs less than reading anew
    const most = if (r.far() == null) limit else if (r.n_ctx == 0) return false else r.n_ctx / 10 * 7;
    if (r.last.context < most) return false;
    const saved = try cut(c.convo.arena.allocator(), c.convo.msgs.items, false);
    if (saved < worth) return false;
    _ = try cut(c.convo.arena.allocator(), c.convo.msgs.items, true);
    r.last.context -|= saved;
    c.disp.seedMeters(r.last.context, r.n_ctx, 0);
    return true;
}

/// Tokens that go; `do`: take them out.
fn cut(a: std.mem.Allocator, msgs: []convo.Msg, do: bool) !usize {
    var seen: usize = 0;
    var saved: usize = 0;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const m = &msgs[i];
        const whole = seen < keep;
        seen += tokens(m.sent().len + if (m.mute) 0 else m.reasoning.len);
        if (whole) continue;
        if (m.role == .assistant and !m.mute and m.reasoning.len > 0) {
            saved += tokens(m.reasoning.len);
            if (do) m.mute = true;
        }
        if (m.role != .tool or m.brief != null or m.content.len <= small) continue;
        const line = m.content[0..@min(std.mem.indexOfScalar(u8, m.content, '\n') orelse small, small)];
        const head = @import("text.zig").completePrefix(line);
        saved += tokens(m.content.len - head.len -| gone.len);
        if (do) m.brief = try std.mem.concat(a, u8, &.{ head, gone });
    }
    return saved;
}

test "trim: old output and old thinking go, the newest and every word of the chat stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const long: []const u8 = try std.mem.concat(a, u8, &.{ "a.zig, 900 lines:\n", try a.alloc(u8, 60_000) });
    var m = [_]convo.Msg{
        .{ .role = .user, .content = "do it" },
        .{ .role = .assistant, .content = "Reading.", .reasoning = "hm" },
        .{ .role = .tool, .content = long, .call_id = "1" },
        .{ .role = .assistant, .content = "Now the test.", .reasoning = long },
        .{ .role = .tool, .content = "ok", .call_id = "2" },
        .{ .role = .tool, .content = long, .call_id = "3" },
    };
    const saves = try cut(a, &m, false);
    try std.testing.expect(m[2].brief == null and saves > 25_000);
    try std.testing.expectEqual(saves, try cut(a, &m, true));
    try std.testing.expect(std.mem.startsWith(u8, m[2].sent(), "a.zig, 900 lines:\n[The rest"));
    try std.testing.expect(m[3].mute and m[5].brief == null and m[4].brief == null);
    try std.testing.expectEqualStrings("Now the test.", m[3].sent());
    try std.testing.expectEqualStrings(long, m[2].content); // what is saved
    try std.testing.expectEqual(@as(usize, 0), try cut(a, &m, true));
}
