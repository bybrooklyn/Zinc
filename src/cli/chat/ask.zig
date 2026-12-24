//! ask_user: the model puts one to four questions to the user, each with ready answers
//! (panel.zig shows them), and gets the answers as text.
const std = @import("std");
const panel = @import("panel.zig");
const project = @import("../../tools/project.zig");
const tools = @import("tools.zig");
const Allocator = std.mem.Allocator;

pub const name = "ask_user";

pub const json =
    \\{"type":"function","function":{"name":"ask_user","description":"Ask the user one to four questions with ready answers to pick from; they can also type their own. Use it when the request can mean different things and the choice changes the work, or to settle the plan before a big change. Give each answer a short label and say what it leads to; put the one you would take first and add (Recommended). Do not ask what you can find out yourself.","parameters":{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object","properties":{"question":{"type":"string"},"header":{"type":"string","description":"one or two words"},"options":{"type":"array","items":{"type":"object","properties":{"label":{"type":"string"},"description":{"type":"string"}},"required":["label"]}},"multi_select":{"type":"boolean"}},"required":["question","options"]}}},"required":["questions"]}}}
;

/// Shows the questions; the answers in words, or null when the user closed them.
pub const Asker = *const fn (*anyopaque, Allocator, []const panel.Question) anyerror!?[]const []const u8;

pub fn run(a: Allocator, o: std.json.ObjectMap, ctx: *anyopaque, f: Asker) !project.Result {
    const qs = parse(a, o) catch return .{ .ok = false, .summary = "Asked nothing", .text = "ask_user takes questions: a list of one to four, each with question and options, and each option with a label." };
    const got = try f(ctx, a, qs) orelse return .{ .ok = true, .summary = "Asked you, no answer", .text = "The user closed the questions without an answer. Go on with the reading you think best and say which it was, or stop if you cannot." };
    var out: std.Io.Writer.Allocating = .init(a);
    var seen: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("The user's answers:\n");
    for (qs, got) |q, x| {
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
            .string => |s| try cs.append(a, .{ .label = tools.flat(a, s) }),
            .object => |p| try cs.append(a, .{ .label = tools.flat(a, str(p, "label") orelse continue), .note = tools.flat(a, str(p, "description") orelse "") }),
            else => {},
        };
        const many = if (x.object.get("multi_select")) |m| m == .bool and m.bool else false;
        try qs.append(a, .{ .text = str(x.object, "question") orelse return error.Bad, .head = tools.flat(a, str(x.object, "header") orelse ""), .choices = cs.items, .many = many and cs.items.len > 1 });
    }
    return qs.items;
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
    const r = try run(a, o, &x, T.first);
    try std.testing.expectEqualStrings("The user's answers:\n- Which one? A\n- Why? typed\n", r.text);
    try std.testing.expectEqualStrings("Kind: A\nWhy?: typed\n", r.preview);
    try std.testing.expect(r.ok and (try run(a, o, &x, T.closed)).ok);
    for ([_][]const u8{ "{}", "{\"questions\":[]}", "{\"questions\":[{}]}", "{\"questions\":\"no\"}" }) |s| try std.testing.expect(!(try run(a, try T.of(a, s), &x, T.first)).ok);
    const t = try T.of(a, "{\"questions\":\"[{\\\"question\\\":\\\"Q?\\\",\\\"options\\\":[\\\"A\\\"]}]\"}");
    try std.testing.expect((try run(a, t, &x, T.first)).ok);
    // a line break in an answer would put the rows under it, and the cursor, in the wrong place
    const odd = try parse(a, try T.of(a, "{\"questions\":[{\"question\":\"Q?\",\"header\":\"a\\nb\",\"options\":[{\"label\":\"Ask\\nfirst\",\"description\":\"x\\ty\"}]}]}"));
    try std.testing.expectEqualStrings("Ask first|x y|a b", try std.mem.join(a, "|", &.{ odd[0].choices[0].label, odd[0].choices[0].note, odd[0].head }));
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}); // a sound schema
}
