//! Tests of conv_turn.zig.
const std = @import("std");
const cs = @import("conv_store.zig");
const conv_tools = @import("conv_tools.zig");
const conv_turn = @import("conv_turn.zig");
const Value = conv_turn.Value;
const Sink = conv_turn.Sink;
const Turn = conv_turn.Turn;
const extend = conv_turn.extend;
const TurnSettings = conv_turn.TurnSettings;
const requestBody = conv_turn.requestBody;
const settingsFor = conv_turn.settingsFor;
const Progress = conv_turn.Progress;
const clean = conv_turn.clean;
const fallbackTitle = conv_turn.fallbackTitle;

test "conversation progress: a mid-turn snapshot keeps the steps and their taint; the next prompt has them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var store: cs.Store = .{ .io = std.testing.io, .dir = try std.fmt.allocPrint(a, "{s}/.zinc/conversations", .{home}) };
    const cid = try store.create(a, "");
    try store.putMsg(a, cid, try cs.message(a, "u1", "user", "zebras?"));
    var halt: std.atomic.Value(bool) = .init(false);
    var sink: Sink = .{ .fd = -1, .gone = true };
    var prog: Progress = .{ .store = &store, .conv = cid, .reply_id = "r1" };
    var t: Turn = .{ .a = a, .cfg = .{}, .conv_id = cid, .body = "{}", .sink = &sink, .stop = &halt, .progress = Progress.f, .progress_ctx = &prog };
    // mid-turn: round 0 said a line and called web_search; its step is in
    try t.content_parts.append(a, "Looking.");
    try t.content.appendSlice(a, "Looking.");
    var step: std.json.ObjectMap = .empty;
    try step.put(a, "id", .{ .string = "t1" });
    try step.put(a, "name", .{ .string = "web_search" });
    try step.put(a, "args", .{ .object = .empty });
    try step.put(a, "text", .{ .string = "[1] zebras have stripes" });
    try step.put(a, "round", .{ .integer = 0 });
    try t.tools.append(a, .{ .object = step });
    t.tainted = true;
    Progress.f(&t);
    // after a restart, as conv_api loads it
    var c = try store.load(a, cid);
    const m = c.msgs.items[c.msgs.items.len - 1];
    try std.testing.expect(m.object.get("streaming").?.bool);
    const steps = m.object.get("tools") orelse return error.NoToolsInSnapshot; // before: none
    try std.testing.expectEqual(@as(usize, 1), steps.array.items.len);
    try std.testing.expect(conv_tools.taintedHistory(c.msgs.items)); // the gate stays shut
    try c.msgs.append(a, try cs.message(a, "u2", "user", "go on"));
    const body = try requestBody(a, c.msgs.items, .{ .thinking = "off" }, null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "zebras have stripes") != null);
}

test "conversation progress: later saves append only the growth, and load back whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var store: cs.Store = .{ .io = std.testing.io, .dir = try std.fmt.allocPrint(a, "{s}/.zinc/conversations", .{home}) };
    const cid = try store.create(a, "");
    var halt: std.atomic.Value(bool) = .init(false);
    var sink: Sink = .{ .fd = -1, .gone = true };
    var prog: Progress = .{ .store = &store, .conv = cid, .reply_id = "r1" };
    var t: Turn = .{ .a = a, .cfg = .{}, .conv_id = cid, .body = "{}", .sink = &sink, .stop = &halt, .progress = Progress.f, .progress_ctx = &prog };
    const step = struct {
        fn mk(al: std.mem.Allocator, id: []const u8, text: []const u8) !Value {
            var o: std.json.ObjectMap = .empty;
            try o.put(al, "id", .{ .string = id });
            try o.put(al, "name", .{ .string = "web_search" });
            try o.put(al, "args", .{ .object = .empty });
            try o.put(al, "text", .{ .string = text });
            try o.put(al, "round", .{ .integer = 0 });
            return .{ .object = o };
        }
    };
    try t.content_parts.append(a, try a.dupe(u8, "A"));
    try t.content.appendSlice(a, "A");
    try t.tools.append(a, try step.mk(a, "t1", "one"));
    Progress.f(&t); // the first snapshot: whole
    // growth: more text in the same part, a second step, the taint
    try extend(&t, &t.content_parts.items[0], "B");
    try t.content.appendSlice(a, "B");
    try t.tools.append(a, try step.mk(a, "t2", "two"));
    t.tainted = true;
    Progress.f(&t);
    var c = try store.load(a, cid);
    const m = c.msgs.items[0].object;
    try std.testing.expectEqualStrings("AB", cs.str(m, "content").?);
    try std.testing.expectEqualStrings("AB", m.get("content_parts").?.array.items[0].string);
    try std.testing.expectEqual(@as(usize, 2), m.get("tools").?.array.items.len);
    try std.testing.expect(m.get("tainted").?.bool);
    c.deinit();
    // a save with no growth appends nothing at all
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ store.dir, cid });
    const before = (try std.Io.Dir.cwd().statFile(std.testing.io, p, .{})).size;
    Progress.f(&t);
    try std.testing.expectEqual(before, (try std.Io.Dir.cwd().statFile(std.testing.io, p, .{})).size);
}

test "titles: cleaned, else the first words" {
    try std.testing.expectEqualStrings("Cats and purring", clean("  \"Cats and purring.\"\nmore").?);
    try std.testing.expect(clean("\n\n") == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msgs = [_]Value{try cs.message(arena.allocator(), "m", "user", "why do cats purr when they are happy?")};
    try std.testing.expectEqualStrings("why do cats purr when they", fallbackTitle(&msgs));
    // Zinc's own opening (learn) is skipped: the title is the learner's first words
    var ours = try cs.message(arena.allocator(), "m2", "user", "Start teaching say where I am");
    try ours.object.put(arena.allocator(), "ours", .{ .bool = true });
    const mixed = [_]Value{ ours, msgs[0] };
    try std.testing.expectEqualStrings("why do cats purr when they", fallbackTitle(&mixed));
    try std.testing.expectEqualStrings("", fallbackTitle(mixed[0..1]));
}

test "updates: requestBody rebuilds per-round replies byte-identically (text kept with its calls)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // user, assistant with two rounds (text+call, final), next user
    var step: std.json.ObjectMap = .empty;
    try step.put(a, "id", .{ .string = "t1" });
    try step.put(a, "name", .{ .string = "web_search" });
    try step.put(a, "args", .{ .object = .empty });
    try step.put(a, "text", .{ .string = "result text" });
    try step.put(a, "round", .{ .integer = 0 });
    var steps = std.json.Array.init(a);
    try steps.append(.{ .object = step });
    var reply = try cs.message(a, "r1", "assistant", "updatefinal");
    try reply.object.put(a, "tools", .{ .array = steps });
    var cp: std.json.Array = .init(a);
    try cp.append(.{ .string = "update" });
    try cp.append(.{ .string = "final" });
    try reply.object.put(a, "content_parts", .{ .array = cp });
    var rp: std.json.Array = .init(a);
    try rp.append(.{ .string = "think0" });
    try rp.append(.{ .string = "think1" });
    try reply.object.put(a, "reasoning_parts", .{ .array = rp });
    const msgs = [_]Value{ try cs.message(a, "u1", "user", "hi"), reply, try cs.message(a, "u2", "user", "again") };
    const s: TurnSettings = .{ .thinking = "off" };
    const b1 = try requestBody(a, &msgs, s, null);
    const b2 = try requestBody(a, &msgs, s, null);
    try std.testing.expectEqualStrings(b1, b2); // deterministic: the prefix is stable
    const v = try std.json.parseFromSliceLeaky(Value, a, b1, .{});
    const mm = v.object.get("messages").?.array.items;
    // user, assistant(update+call), tool, assistant(final), user
    try std.testing.expectEqual(@as(usize, 5), mm.len);
    try std.testing.expectEqualStrings("update", mm[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("think0", mm[1].object.get("reasoning_content").?.string);
    try std.testing.expect(mm[1].object.get("tool_calls") != null);
    try std.testing.expectEqualStrings("tool", mm[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("final", mm[3].object.get("content").?.string);
    try std.testing.expectEqualStrings("think1", mm[3].object.get("reasoning_content").?.string);
    // legacy shape (no parts): empty-content tool_calls message, whole content answer
    var legacy = try cs.message(a, "r2", "assistant", "whole");
    try legacy.object.put(a, "tools", .{ .array = try steps.clone() });
    const lmsgs = [_]Value{ try cs.message(a, "u1", "user", "hi"), legacy };
    const lb = try requestBody(a, &lmsgs, s, null);
    try std.testing.expect(std.mem.indexOf(u8, lb, "\"content\":\"\",\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lb, "\"content\":\"whole\"") != null);
}

test "rich answers: a system section only when the turn asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = [_]Value{try cs.message(a, "m", "user", "hi")};
    const off = try requestBody(a, &msgs, .{ .system = "Be brief.", .runtime = "Now.", .thinking = "high" }, null);
    try std.testing.expectEqualStrings("{\"reasoning_effort\":\"high\",\"messages\":[{\"role\":\"system\",\"content\":\"Be brief.\"},{\"role\":\"system\",\"content\":\"Now.\"},{\"role\":\"user\",\"content\":\"hi\"}]}", off);
    // auto sends no effort: the budget follows the message
    const auto = try requestBody(a, &msgs, .{ .thinking = "auto" }, null);
    try std.testing.expectEqualStrings("{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", auto);
    // after the stable text (the prefix new chats share), before the runtime block
    const on = try requestBody(a, &msgs, .{ .system = "Be brief.", .runtime = "Now.", .thinking = "high", .rich = true }, null);
    const v = try std.json.parseFromSliceLeaky(Value, a, on, .{});
    const m = v.object.get("messages").?.array.items;
    try std.testing.expectEqual(4, m.len);
    try std.testing.expectEqualStrings(@import("../web_page/rich.zig").text, m[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("Now.", m[2].object.get("content").?.string);
    const req = try std.json.parseFromSliceLeaky(Value, a, "{\"rich\":true}", .{});
    try std.testing.expect(settingsFor(a, .{}, req).rich);
    try std.testing.expect(!settingsFor(a, .{}, null).rich);
}

test "imported content_parts that is empty or not an array falls back to content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var odd: [3]Value = .{ .{ .array = .init(a) }, .{ .integer = 5 }, .{ .string = "x" } };
    for (&odd) |cp| {
        var reply = try cs.message(a, "r1", "assistant", "kept answer");
        try reply.object.put(a, "content_parts", cp);
        const msgs = [_]Value{ try cs.message(a, "u1", "user", "hi"), reply };
        const b = try requestBody(a, &msgs, .{ .thinking = "off" }, null);
        try std.testing.expect(std.mem.indexOf(u8, b, "\"content\":\"kept answer\"") != null);
    }
}

test "a streamed part grows in place: deltas do not copy the whole part each time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var halt: std.atomic.Value(bool) = .init(false);
    var sink: Sink = .{ .fd = -1, .gone = true };
    var t: Turn = .{ .a = a, .cfg = .{}, .conv_id = "c", .body = "{}", .sink = &sink, .stop = &halt };
    try t.content_parts.append(a, "start ");
    var snap: []const u8 = "";
    for (0..20_000) |i| {
        try extend(&t, &t.content_parts.items[0], "abcd");
        if (i == 99) snap = t.content_parts.items[0];
    }
    try std.testing.expectEqual(@as(usize, 6 + 80_000), t.content_parts.items[0].len);
    try std.testing.expectEqual(@as(usize, 6 + 400), snap.len);
    try std.testing.expect(std.mem.startsWith(u8, t.content_parts.items[0], "start abcdabcd"));
    try std.testing.expect(arena.queryCapacity() < 4 << 20); // copying every prefix needs 3 GB
}
