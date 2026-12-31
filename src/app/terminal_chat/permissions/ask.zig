//! ask_user: the model puts one to four questions to the user, each with ready answers
//! (panel.zig shows them), and gets the answers as text.
const std = @import("std");
const panel = @import("../screen/panel.zig");
const project = @import("../../../agent_tools/files/project.zig");
const tools = @import("../coding/tools.zig");
const Allocator = std.mem.Allocator;

pub const name = "ask_user";

pub const json =
    \\{"type":"function","function":{"name":"ask_user","description":"Ask the user when a choice is theirs and changes the work, or to settle the plan before a big change. Never what you can find out yourself. One to four questions.","parameters":{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object","properties":{"question":{"type":"string","description":"at most 10 words, with the name of the thing: Keep your name in ~/.gitconfig?"},"why":{"type":"string","description":"only the fact that decides it, at most 15 words"},"header":{"type":"string","description":"one or two words"},"options":{"type":"array","description":"two or three, first the one you would take, with (Recommended); typing something else is always possible","items":{"type":"object","properties":{"label":{"type":"string","description":"what you will do, 2 to 5 words, not Yes or No"},"description":{"type":"string","description":"what the user has then, at most 10 words"}},"required":["label"]}},"multi_select":{"type":"boolean"}},"required":["question","options"]}}},"required":["questions"]}}}
;

/// Shows the questions; the answers in words, or null when the user closed them.
pub const Asker = *const fn (*anyopaque, Allocator, []const panel.Question) anyerror!?[]const []const u8;

pub fn run(a: Allocator, o: std.json.ObjectMap, ctx: *anyopaque, f: Asker, wish: ?*@import("pr_wish.zig").Wish) !project.Result {
    const qs = parse(a, o) catch return .{ .ok = false, .summary = "Asked nothing", .text = "ask_user takes questions: a list of one to four, each with question and options, and each option with a label." };
    const got = try f(ctx, a, qs) orelse return .{ .ok = true, .summary = "Asked you, no answer", .text = "The user closed the questions without an answer. Go on with the reading you think best and say which it was, or stop if you cannot." };
    var out: std.Io.Writer.Allocating = .init(a);
    var seen: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("The user's answers:\n");
    for (qs, got) |q, x| {
        if (wish) |w| w.answered(x);
        try out.writer.print("- {s} {s}\n", .{ q.text, x });
        try seen.writer.print("{s}: {s}\n", .{ if (q.head.len > 0) q.head else q.text, x });
    }
    return .{ .ok = true, .text = out.written(), .preview = seen.written(), .summary = if (qs.len == 1) "Asked you a question" else try std.fmt.allocPrint(a, "Asked you {d} questions", .{qs.len}) };
}

fn parse(a: Allocator, o: std.json.ObjectMap) ![]const panel.Question {
    var v = o.get("questions") orelse return error.Bad;
    if (v == .string) v = try std.json.parseFromSliceLeaky(std.json.Value, a, v.string, .{}); // the list as text
    if (v != .array or v.array.items.len == 0) return error.Bad;
    var qs: std.ArrayList(panel.Question) = .empty;
    for (v.array.items[0..@min(v.array.items.len, panel.max_questions)]) |x| {
        if (x != .object) return error.Bad;
        var cs: std.ArrayList(panel.Choice) = .empty;
        if (x.object.get("options")) |l| if (l == .array) for (l.array.items[0..@min(l.array.items.len, 9)]) |c| switch (c) {
            .string => |s| try cs.append(a, choice(tools.flat(a, s), "")),
            .object => |p| try cs.append(a, choice(tools.flat(a, str(p, "label") orelse continue), tools.flat(a, str(p, "description") orelse ""))),
            else => {},
        };
        const many = @import("../../../agent_tools/tool.zig").yes(x.object, "multi_select");
        const q = short(std.mem.trim(u8, str(x.object, "question") orelse return error.Bad, " \n"), tools.flat(a, str(x.object, "why") orelse ""));
        try qs.append(a, .{ .text = q[0], .note = tools.flat(a, q[1]), .head = tools.flat(a, str(x.object, "header") orelse ""), .choices = cs.items, .many = many and cs.items.len > 1 });
    }
    return qs.items;
}

/// "Keep them (Recommended)": the word stands at the end of the row, and is no part of the answer.
fn choice(label: []const u8, note: []const u8) panel.Choice {
    const l = std.mem.trimEnd(u8, label, " ");
    const word = "(recommended)";
    if (l.len > word.len and std.ascii.endsWithIgnoreCase(l, word)) return .{ .label = std.mem.trimEnd(u8, l[0 .. l.len - word.len], " "), .note = note, .first = true };
    return .{ .label = l, .note = note };
}

/// The question by itself, and what stands before it as the reason, where the model wrote both into
/// one: "Your login shell is bash. Switch to zsh?"
pub fn short(q: []const u8, why: []const u8) [2][]const u8 {
    if (why.len > 0 or !std.mem.endsWith(u8, q, "?")) return .{ q, why };
    var i = q.len - 1;
    while (i > 1) : (i -= 1) {
        const ends = q[i] == '\n' or (q[i] == ' ' and std.mem.indexOfScalar(u8, ".!:", q[i - 1]) != null and !std.mem.endsWith(u8, q[0..i], ".."));
        if (!ends) continue;
        const rest = std.mem.trimStart(u8, q[i..], " \n");
        // ("e.g. this one?" is no sentence of its own)
        if (rest.len < 8 or !(std.ascii.isUpper(rest[0]) or rest[0] >= 0x80)) continue;
        if (std.mem.startsWith(u8, rest, "What should I do") or std.mem.startsWith(u8, rest, "What do you want")) break; // (alone it says nothing)
        return .{ rest, std.mem.trimEnd(u8, q[0..i], " \n:") };
    }
    return .{ q, why };
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

test "chat ask_user: questions in, answers out; what is no question says how" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn first(_: *anyopaque, al: Allocator, qs: []const panel.Question) anyerror!?[]const []const u8 {
            const out = try al.alloc([]const u8, qs.len);
            for (qs, out) |q, *x| x.* = if (q.choices.len > 0) q.choices[0].label else "typed";
            return out;
        }
        fn closed(_: *anyopaque, _: Allocator, _: []const panel.Question) anyerror!?[]const []const u8 {
            return null;
        }
        fn of(al: Allocator, s: []const u8) !std.json.ObjectMap {
            return (try std.json.parseFromSliceLeaky(std.json.Value, al, s, .{})).object;
        }
    };
    var x: u8 = 0;
    const o = try T.of(a, "{\"questions\":[{\"question\":\"Which one?\",\"header\":\"Kind\",\"options\":[{\"label\":\"A\",\"description\":\"d\"},\"B\"]},{\"question\":\"Why?\",\"options\":[]}]}");
    const r = try run(a, o, &x, T.first, null);
    try std.testing.expectEqualStrings("The user's answers:\n- Which one? A\n- Why? typed\n", r.text);
    try std.testing.expectEqualStrings("Kind: A\nWhy?: typed\n", r.preview);
    try std.testing.expect(r.ok and (try run(a, o, &x, T.closed, null)).ok);
    for ([_][]const u8{ "{}", "{\"questions\":[]}", "{\"questions\":[{}]}", "{\"questions\":\"no\"}" }) |s| try std.testing.expect(!(try run(a, try T.of(a, s), &x, T.first, null)).ok);
    const t = try T.of(a, "{\"questions\":\"[{\\\"question\\\":\\\"Q?\\\",\\\"options\\\":[\\\"A\\\"]}]\"}");
    try std.testing.expect((try run(a, t, &x, T.first, null)).ok);
    // a line break in an answer would put the rows under it, and the cursor, in the wrong place
    const odd = try parse(a, try T.of(a, "{\"questions\":[{\"question\":\"Q?\",\"header\":\"a\\nb\",\"options\":[{\"label\":\"Ask\\nfirst\",\"description\":\"x\\ty\"}]}]}"));
    try std.testing.expectEqualStrings("Ask first|x y|a b", try std.mem.join(a, "|", &.{ odd[0].choices[0].label, odd[0].choices[0].note, odd[0].head }));
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}); // a sound schema
}

test "chat ask_user: the question is short, what stood before it is the reason, and the word goes to the end of the row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    for ([_][3][]const u8{
        .{ "Your login shell is bash. Switch to zsh?", "Switch to zsh?", "Your login shell is bash." },
        .{ "Your files differ.\nThe repo has more. Keep your lines?", "Keep your lines?", "Your files differ.\nThe repo has more." },
        .{ "Your files differ. What should I do with them?", "Your files differ. What should I do with them?", "" },
        .{ "Keep your name in ~/.gitconfig?", "Keep your name in ~/.gitconfig?", "" },
        .{ "Use a cache, e.g. redis or memcached?", "Use a cache, e.g. redis or memcached?", "" },
        .{ "Which one? It matters.", "Which one? It matters.", "" }, // it does not end with the question
        .{ "Rename store.py? It is used twice. Sure?", "Rename store.py? It is used twice. Sure?", "" }, // too little of a question
    }) |x| {
        const got = short(x[0], "");
        try eq(x[1], got[0]);
        try eq(x[2], got[1]);
    }
    const o = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"questions\":[{\"question\":\"It is long. Keep it?\",\"why\":\"The one in utils has none.\",\"options\":[{\"label\":\"Keep it (Recommended)\",\"description\":\"d\"},\"Drop it (recommended) \",\"Leave (Recommended) it\"]}]}", .{})).object;
    const q = (try parse(a, o))[0];
    try eq("It is long. Keep it?", q.text); // a reason of its own: nothing is taken apart
    try eq("The one in utils has none.", q.note);
    try eq("Keep it|Drop it|Leave (Recommended) it", try std.mem.join(a, "|", &.{ q.choices[0].label, q.choices[1].label, q.choices[2].label }));
    try std.testing.expect(q.choices[0].first and q.choices[1].first and !q.choices[2].first);
}
