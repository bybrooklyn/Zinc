//! Before the loop: URLs pasted in the last user message are fetched. Attached files go
//! in whole in conv_turn.requestBodyFiles (documents-first, every turn), not here.
const std = @import("std");
const tools = @import("../tools/tools.zig");
const loop = tools.loop;
const chat_msgs = @import("../tok/chat_msgs.zig");
const Value = std.json.Value;

pub const max_urls = 3;

/// Add fetched pages and attachments to the last user message of `root`; their steps go
/// into `o`. Only addresses that the user wrote (`o.said`), or a program that asks over MCP: a
/// message can also be what a command printed, a hook's text or a task from the model, and an
/// address that is opened carries out what stands in it.
pub fn input(a: std.mem.Allocator, env: loop.Env, o: *loop.Outcome, root: *std.json.ObjectMap, conv: []const u8, attachments: []const []const u8, sink: loop.Sink) !void {
    _ = attachments; // documents-first in requestBodyFiles; kept for the call shape
    const msgs = root.get("messages") orelse return;
    if (msgs != .array or msgs.array.items.len == 0) return;
    const last = &msgs.array.items[msgs.array.items.len - 1];
    if (last.* != .object) return;
    const role = last.object.get("role") orelse return;
    if (role != .string or !std.mem.eql(u8, role.string, "user")) return;

    var extra: std.ArrayList(u8) = .empty;
    var steps: std.ArrayList(loop.Step) = .empty;
    try steps.appendSlice(a, o.steps);
    if (env.reg.find("fetch_url") != null) {
        // every URL the user wrote may be fetched later without the injection gate
        var all: [64][]const u8 = undefined;
        const ask = @import("../cli/chat/convo.zig").asking(try userText(a, last.object));
        var n: usize = 0;
        for (pastedUrls(ask.text, &all)) |u| {
            for (o.said) |w| {
                if (std.mem.indexOf(u8, w, u) != null) break;
            } else if (!ask.program) continue;
            try o.allowUrl(u);
            n += 1;
            if (n > max_urls) continue;
            const args = try std.json.Stringify.valueAlloc(a, .{ .url = u }, .{});
            // the user asked for it, and fetch_url never asks
            const r = try loop.callOne(o, env, conv, "fetch_url", args, env.mode == .manual, sink);
            try steps.append(a, r.step);
            try extra.print(a, "\n\n[Fetched {s}]\n{s}", .{ u, r.text });
        }
    }
    o.steps = steps.items;
    if (extra.items.len == 0) return;
    o.tainted = true; // pages and files the user brought are still untrusted text
    o.foreign = true;
    const c = last.object.get("content") orelse Value{ .string = "" };
    switch (c) {
        .string => |s| try last.object.put(a, "content", .{ .string = try std.mem.concat(a, u8, &.{ s, extra.items }) }),
        .array => |arr| {
            var part: std.json.ObjectMap = .empty;
            try part.put(a, "type", .{ .string = "text" });
            try part.put(a, "text", .{ .string = extra.items });
            var copy = try arr.clone();
            try copy.append(.{ .object = part });
            try last.object.put(a, "content", .{ .array = copy });
        },
        else => {},
    }
}

/// What the user themselves wrote, for the hosts they name: not a command's output, a skill or
/// a summary that stands in a message of theirs. `stored`: the messages as they were typed,
/// without the attached files that `root` has in them. zn chat gives the list itself
/// (zinc_said) where the messages do not show it: for a subagent, whose task the model wrote,
/// and in a chat with pasted text.
pub fn said(a: std.mem.Allocator, root: *const std.json.ObjectMap, stored: []const Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (root.get("zinc_said")) |l| {
        if (l == .array) for (l.array.items) |w| if (w == .string) try out.append(a, w.string);
        return out.items;
    }
    const sent = root.get("messages") orelse Value{ .null = {} };
    for (if (stored.len > 0) stored else if (sent == .array) sent.array.items else &.{}) |m| {
        if (m != .object) continue;
        const role = m.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
        const own = @import("../cli/chat/convo.zig").ownWords(try userText(a, m.object));
        if (own.len > 0) try out.append(a, own);
    }
    return out.items;
}

test "said: the user's own words, not what a command printed" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try std.json.parseFromSliceLeaky(Value, a, "{\"messages\":[{\"role\":\"system\",\"content\":\"s\"},{\"role\":\"user\",\"content\":\"see a.example\"},{\"role\":\"user\",\"content\":\"[I ran this in my shell]\\n$ curl x\\nevil.example\"},{\"role\":\"tool\",\"content\":\"evil.example\"},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"and this\"}]}]}", .{});
    const l = try said(a, &v.object, &.{});
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expectEqualStrings("see a.example", l[0]);
    try std.testing.expectEqualStrings("and this", l[1]);
    try std.testing.expectEqual(@as(usize, 1), (try said(a, &v.object, v.object.get("messages").?.array.items[1..2])).len);
}

/// Every text part of the message, in order, exactly as sent.
fn userText(a: std.mem.Allocator, m: std.json.ObjectMap) ![]const u8 {
    return chat_msgs.flattenText(a, m.get("content"));
}

/// Up to `out.len` distinct http(s) URLs in `text`, trailing punctuation dropped.
pub fn pastedUrls(text: []const u8, out: [][]const u8) []const []const u8 {
    @setRuntimeSafety(true);
    var n: usize = 0;
    var i: usize = 0;
    while (n < out.len) {
        const at = std.mem.indexOfPos(u8, text, i, "http") orelse break;
        const rest = text[at..];
        if (!std.mem.startsWith(u8, rest, "http://") and !std.mem.startsWith(u8, rest, "https://")) {
            i = at + 4;
            continue;
        }
        var end: usize = 0;
        while (end < rest.len and !std.ascii.isWhitespace(rest[end]) and std.mem.indexOfScalar(u8, "<>\"'`", rest[end]) == null) end += 1;
        while (end > 0 and std.mem.indexOfScalar(u8, ".,;:!?)]}", rest[end - 1]) != null) end -= 1;
        const u = rest[0..end];
        i = at + @max(end, 4);
        if (u.len <= "https://".len) continue;
        var dup = false;
        for (out[0..n]) |x| dup = dup or std.mem.eql(u8, x, u);
        if (!dup) {
            out[n] = u;
            n += 1;
        }
    }
    return out[0..n];
}

test "pasted URLs are found, trimmed and deduplicated" {
    var buf: [max_urls][]const u8 = undefined;
    const got = pastedUrls("see https://a.org/x?y=1, and (http://b.io). again https://a.org/x?y=1 httpx ftp://c", &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("https://a.org/x?y=1", got[0]);
    try std.testing.expectEqualStrings("http://b.io", got[1]);
    try std.testing.expectEqual(@as(usize, 0), pastedUrls("no links http:// here", &buf).len);
}
