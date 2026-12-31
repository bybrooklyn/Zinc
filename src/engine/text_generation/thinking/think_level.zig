//! Thinking levels: names and numbers, the adaptive default, and the API fields that ask for
//! one. A level is a token budget (engine/text_generation/thinking/think_budget.zig), never a template change, so
//! switching levels keeps cached prefixes.
const std = @import("std");
const Obj = std.json.ObjectMap;
const msgs = @import("../../tokenizer/chat_msgs.zig");

pub const Level = union(enum) { auto, off, tokens: usize };

pub const low = 512;
pub const medium = 2048;
pub const high = 8192;
pub const xhigh = 32768;
pub const max = 65536; // (a provider's model has a step of that name over xhigh)

/// "auto", "off", "low", "medium", "high", "xhigh" (and synonyms) or a token count.
pub fn parse(s: []const u8) ?Level {
    const map = std.StaticStringMap(Level).initComptime(.{
        .{ "auto", Level.auto },                .{ "adaptive", Level.auto },            .{ "on", Level.auto },
        .{ "off", Level.off },                  .{ "none", Level.off },                 .{ "disabled", Level.off },
        .{ "minimal", Level{ .tokens = 256 } }, .{ "low", Level{ .tokens = low } },     .{ "medium", Level{ .tokens = medium } },
        .{ "high", Level{ .tokens = high } },   .{ "xhigh", Level{ .tokens = xhigh } }, .{ "max", Level{ .tokens = max } },
    });
    if (map.get(s)) |l| return l;
    const n = std.fmt.parseInt(usize, s, 10) catch return null;
    return if (n == 0) .off else .{ .tokens = @min(n, 1 << 20) };
}

/// "auto", "off", a level's name, or the count.
pub fn name(buf: []u8, l: Level) []const u8 {
    return switch (l) {
        .auto => "auto",
        .off => "off",
        .tokens => |n| switch (n) {
            low => "low",
            medium => "medium",
            high => "high",
            xhigh => "xhigh",
            max => "max",
            else => std.fmt.bufPrint(buf, "{d}", .{n}) catch "?",
        },
    };
}

/// The level as the server's settings name it (settings_api.zig): of a count, the first that holds it.
pub fn setting(l: Level) []const u8 {
    return switch (l) {
        .auto => "auto",
        .off => "off",
        .tokens => |n| if (n <= low) "low" else if (n <= medium) "medium" else if (n <= high) "high" else "xhigh",
    };
}

test "a level keeps its own name in the settings, a count gets the first that holds it" {
    for ([_][]const u8{ "auto", "off", "low", "medium", "high", "xhigh" }) |s| try std.testing.expectEqualStrings(s, setting(parse(s).?));
    for ([_][2][]const u8{ .{ "100", "low" }, .{ "513", "medium" }, .{ "8000", "high" }, .{ "max", "xhigh" } }) |x| try std.testing.expectEqualStrings(x[1], setting(parse(x[0]).?));
}

/// The cap for a reply; null: no thinking. Auto is `high` for every message: a brake only, the
/// model decides how long it thinks.
pub fn budget(l: Level) ?usize {
    return switch (l) {
        .off => null,
        .tokens => |n| n,
        .auto => high,
    };
}

/// The level's budget for an API turn (docs/29): the client's ask, else `high`.
pub fn budgetFor(root: Obj) ?usize {
    return budget(fromRequest(root));
}

/// Auto's budget for a typed message: a short chatty one gets `low`, a longer ask
/// `high`. Zinc's own bracketed notes ([...]) are not the user's words and do not count.
pub fn adaptive(s: []const u8) usize {
    var words: usize = 0;
    var note = false;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |w| {
        if (note) {
            if (std.mem.indexOfScalar(u8, w, ']') != null) note = false;
            continue;
        }
        if (std.mem.startsWith(u8, w, "[")) {
            if (std.mem.indexOfScalar(u8, w[1..], ']') == null) note = true;
            continue;
        }
        words += 1;
    }
    return if (words <= 3) low else if (words <= 12) high / 2 else high;
}

test "adaptive: short chat gets low, an ask gets more, bracketed notes do not count" {
    try std.testing.expectEqual(@as(usize, low), adaptive("hi"));
    try std.testing.expectEqual(@as(usize, high / 2), adaptive("write a game in rust"));
    try std.testing.expectEqual(@as(usize, high), adaptive("write a game in rust that runs in the browser without any build step at all please"));
    try std.testing.expectEqual(@as(usize, low), adaptive("[Another agent asks this over MCP, not the user, and nobody can answer a question.]\nOver MCP: x"));
}

/// What a chat request asks for: an explicit count (thinking_budget, Anthropic
/// budget_tokens), an effort (reasoning_effort, reasoning.effort, output_config.effort),
/// thinking off (enable_thinking false, thinking disabled), else auto.
pub fn fromRequest(root: Obj) Level {
    const kw = obj(root, "chat_template_kwargs");
    if (int(root, "thinking_budget") orelse if (kw) |k| int(k, "thinking_budget") else null) |n| return if (n <= 0) .off else .{ .tokens = @min(@as(usize, @intCast(n)), 1 << 20) };
    if (flag(root, "enable_thinking") == false or (if (kw) |k| flag(k, "enable_thinking") == false else false)) return .off;
    if (obj(root, "thinking")) |th| {
        const kind = str(th, "type") orelse "";
        if (std.mem.eql(u8, kind, "disabled")) return .off;
        if (std.mem.eql(u8, kind, "enabled")) if (int(th, "budget_tokens")) |n| return if (n <= 0) .off else .{ .tokens = @min(@as(usize, @intCast(n)), 1 << 20) };
        // adaptive: not an answer by itself; output_config.effort below may still speak
    }
    const effort = str(root, "reasoning_effort") orelse (if (kw) |k| str(k, "reasoning_effort") else null) orelse
        (if (obj(root, "reasoning")) |r| str(r, "effort") else null) orelse
        (if (obj(root, "output_config")) |o| str(o, "effort") else null) orelse return .auto;
    const l = parse(effort) orelse .auto;
    return if (l == .tokens and l.tokens == max) .{ .tokens = xhigh } else l; // (over the API both have always been one)
}

/// The last user message as sent: its string content, or the text of its first
/// text part; "" when there is no user message or it carries no text (a
/// tool_result turn). Unlike typedUser, it does not look back to an earlier
/// turn, and it strips nothing.
pub fn lastUser(root: Obj) []const u8 {
    if (root.get("input")) |in| if (in == .string) return in.string;
    const list = root.get("messages") orelse root.get("input") orelse return "";
    if (list != .array) return "";
    var i = list.array.items.len;
    while (i > 0) {
        i -= 1;
        const m = list.array.items[i];
        if (m != .object or !std.mem.eql(u8, str(m.object, "role") orelse "", "user")) continue;
        const c = m.object.get("content") orelse return "";
        if (c == .string) return c.string;
        if (c != .array) return "";
        for (c.array.items) |p| {
            if (p == .string) return p.string;
            if (p != .object) continue;
            if (str(p.object, "text")) |t| return t;
        }
        return "";
    }
    return "";
}

/// Only the user's typed words of the last user message: documents-first parts
/// ("[Attached file …]") and fetched pasted-page parts ("[Fetched …]") are
/// dropped. For prefetch queries (prefetch.zig): never send file/page text out.
pub fn typedUser(a: std.mem.Allocator, root: Obj) ![]const u8 {
    if (root.get("input")) |in| if (in == .string) return stripReminders(a, stripAdded(in.string));
    const list = root.get("messages") orelse root.get("input") orelse return "";
    if (list != .array) return "";
    var i = list.array.items.len;
    while (i > 0) {
        i -= 1;
        const m = list.array.items[i];
        if (m != .object or !std.mem.eql(u8, str(m.object, "role") orelse "", "user")) continue;
        const c = m.object.get("content") orelse return "";
        if (c == .string) {
            const t = stripAdded(c.string);
            // typed words only; a string turn with none falls through to an earlier one
            const clean = try stripReminders(a, t);
            if (clean.len > 0) return clean;
            continue;
        }
        if (c != .array) return "";
        var out: std.ArrayList(u8) = .empty;
        for (c.array.items) |p| {
            if (p != .object) continue;
            const t = str(p.object, "text") orelse continue;
            const tt = std.mem.trim(u8, t, " \t\r\n");
            if (std.mem.startsWith(u8, tt, "[Attached file") or std.mem.startsWith(u8, tt, "[Attached archive") or std.mem.startsWith(u8, tt, "[Fetched ")) continue;
            const clean = try stripReminders(a, tt);
            if (clean.len == 0) continue;
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, clean);
        }
        if (out.items.len > 0) return out.items;
        // no typed words here (a tool_result-only turn): judge an earlier user turn
    }
    return "";
}

/// Remove `<system-reminder>…</system-reminder>` spans (injected text, not typed words).
fn stripReminders(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const open = "<system-reminder>";
    const close = "</system-reminder>";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], open)) {
            const end = std.mem.indexOfPos(u8, s, i + open.len, close) orelse {
                try out.appendSlice(a, s[i..]);
                break;
            };
            if (out.items.len > 0 and !std.ascii.isWhitespace(out.items[out.items.len - 1])) try out.append(a, ' ');
            i = end + close.len;
            while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn stripAdded(s0: []const u8) []const u8 {
    var s = s0;
    while (true) {
        const t = std.mem.trimStart(u8, s, " \t\r\n");
        if (!std.mem.startsWith(u8, t, "[Attached file") and !std.mem.startsWith(u8, t, "[Attached archive") and !std.mem.startsWith(u8, t, "[Fetched ")) break;
        const at = std.mem.indexOf(u8, t, "\n\n") orelse return "";
        s = t[at + 2 ..];
    }
    if (std.mem.indexOf(u8, s, "\n\n[Fetched ")) |at| s = s[0..at];
    return std.mem.trim(u8, s, " \t\r\n");
}

fn obj(o: Obj, k: []const u8) ?Obj {
    const v = o.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
fn str(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}
fn int(o: Obj, k: []const u8) ?i64 {
    const v = o.get(k) orelse return null;
    return if (v == .integer) v.integer else null;
}
fn flag(o: Obj, k: []const u8) ?bool {
    const v = o.get(k) orelse return null;
    return if (v == .bool) v.bool else null;
}

test "levels parse and name" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 512), parse("low").?.tokens);
    try std.testing.expectEqual(@as(usize, 1500), parse("1500").?.tokens);
    try std.testing.expect(parse("0").? == .off);
    try std.testing.expect(parse("on").? == .auto);
    try std.testing.expect(parse("lots") == null);
    try std.testing.expectEqualStrings("medium", name(&b, parse("medium").?));
    try std.testing.expectEqualStrings("1500", name(&b, .{ .tokens = 1500 }));
    try std.testing.expectEqual(@as(?usize, null), budget(.off));
}

test "auto is high, an explicit level or count stands" {
    try std.testing.expectEqual(@as(?usize, high), budget(.auto));
    try std.testing.expectEqual(@as(?usize, low), budget(.{ .tokens = low }));
    try std.testing.expectEqual(@as(?usize, 5), budget(.{ .tokens = 5 }));
    const ab = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":16000}}", .{});
    defer ab.deinit();
    try std.testing.expectEqual(@as(?usize, 16000), budgetFor(ab.value.object));
    const noask = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{}", .{});
    defer noask.deinit();
    try std.testing.expectEqual(@as(?usize, high), budgetFor(noask.value.object));
}

test "API fields map to levels" {
    const cases = [_]struct { body: []const u8, want: Level }{
        .{ .body = "{}", .want = .auto },
        .{ .body = "{\"reasoning_effort\":\"low\"}", .want = .{ .tokens = low } },
        .{ .body = "{\"reasoning_effort\":\"medium\"}", .want = .{ .tokens = medium } },
        .{ .body = "{\"reasoning_effort\":\"none\"}", .want = .off },
        .{ .body = "{\"chat_template_kwargs\":{\"enable_thinking\":false}}", .want = .off },
        .{ .body = "{\"thinking_budget\":700}", .want = .{ .tokens = 700 } },
        .{ .body = "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":3000}}", .want = .{ .tokens = 3000 } },
        .{ .body = "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":8193}}", .want = .{ .tokens = 8193 } },
        .{ .body = "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":16000}}", .want = .{ .tokens = 16000 } },
        .{ .body = "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":32768}}", .want = .{ .tokens = xhigh } },
        .{ .body = "{\"thinking\":{\"type\":\"disabled\"}}", .want = .off },
        .{ .body = "{\"thinking\":{\"type\":\"adaptive\"}}", .want = .auto },
        .{ .body = "{\"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"max\"}}", .want = .{ .tokens = xhigh } },
        .{ .body = "{\"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"low\"}}", .want = .{ .tokens = low } },
        .{ .body = "{\"output_config\":{\"effort\":\"max\"}}", .want = .{ .tokens = xhigh } },
        .{ .body = "{\"reasoning\":{\"effort\":\"high\"}}", .want = .{ .tokens = high } },
    };
    for (cases) |c| {
        const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, c.body, .{});
        defer v.deinit();
        try std.testing.expectEqualDeep(c.want, fromRequest(v.value.object));
    }
    const typed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Attached file secret.txt]\\nSECRETFILE\\n\\n\"},{\"type\":\"text\",\"text\":\"search for zig\"}]}]}", .{});
    defer typed.deinit();
    var tarena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tarena.deinit();
    try std.testing.expectEqualStrings("search for zig", try typedUser(tarena.allocator(), typed.value.object));
    // typed words only: reminder stripped, tool_result-only turn falls back to the typed turn
    const cc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"<system-reminder>ctx</system-reminder>write a game in rust\"}]},{\"role\":\"assistant\",\"content\":\"ok\"},{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"body\"}]}]}", .{});
    defer cc.deinit();
    try std.testing.expectEqualStrings("write a game in rust", try typedUser(tarena.allocator(), cc.value.object));
    // lastUser: the last user turn as sent, no stripping, no looking back
    try std.testing.expectEqualStrings("[Attached file secret.txt]\nSECRETFILE\n\n", lastUser(typed.value.object));
    try std.testing.expectEqual(@as(usize, 0), lastUser(cc.value.object).len);
    const plain = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .{});
    defer plain.deinit();
    try std.testing.expectEqualStrings("hi", lastUser(plain.value.object));
}
