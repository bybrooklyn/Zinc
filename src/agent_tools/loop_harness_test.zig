//! Calls that are wrong, unknown or cut: counted, told, answered.
const std = @import("std");
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
const loop_test = @import("loop_test.zig");
pub const testing = loop_test.testing;
const Script = loop_test.Script;
const Echo = loop_test.Echo;
const Events = loop_test.Events;
const setup = loop_test.setup;

test "harness: unknown tool is counted, fed back as a tool error, and the turn continues" {
    const tf = @import("../server/api/formats/tool_fail.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const bad = "<tool_call>\n<function=reed_file>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";
    var script: Script = .{ .tok = &tok, .replies = &.{ bad, "fixed" } };
    var ev: Events = .{ .a = a };
    const before = tf.counts();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqualStrings("fixed", o.content);
    try std.testing.expectEqual(@as(usize, 0), o.client_calls.len);
    try std.testing.expectEqual(@as(u64, before[1] + 1), tf.counts()[1]);
    const p1 = try tok.decode(a, script.prompts.items[1]);
    try testing.expect(std.mem.indexOf(u8, p1, "no tool named 'reed_file'") != null);
    try testing.expect(std.mem.indexOf(u8, p1, "available: read_file") != null);
}

test "harness: schema mismatch is counted, fed back, and the tool never runs" {
    const tf = @import("../server/api/formats/tool_fail.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    // path is declared string; the model sends it as an integer via JSON form
    var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>{\"name\":\"read_file\",\"arguments\":{\"path\":42}}</tool_call>", "done" } };
    var ev: Events = .{ .a = a };
    const before = tf.counts();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqualStrings("done", o.content);
    try std.testing.expectEqual(@as(u64, before[2] + 1), tf.counts()[2]);
    try std.testing.expectEqual(@as(usize, 1), o.steps.len);
    try testing.expect(!o.steps[0].ok);
    try testing.expect(std.mem.indexOf(u8, o.steps[0].text, "expected string") != null);
}

test "harness: a dropped builtin parameter is counted and fed back, never run" {
    const tf = @import("../server/api/formats/tool_fail.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const bad = "<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n<parameter=x>\n1\n</function>\n</tool_call>";
    var script: Script = .{ .tok = &tok, .replies = &.{ bad, "recovered" } };
    var ev: Events = .{ .a = a };
    const before = tf.counts();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqualStrings("recovered", o.content);
    try testing.expectEqual(@as(usize, 0), o.steps.len);
    try testing.expectEqual(@as(u64, before[0] + 1), tf.counts()[0]);
    const p1 = try tok.decode(a, script.prompts.items[1]);
    try testing.expect(std.mem.indexOf(u8, p1, "could not be parsed") != null);
}

test "harness: in-thinking and truncated drops are fed back as tool errors" {
    const tf = @import("../server/api/formats/tool_fail.zig");
    for ([_]struct { dropped: []const u8, want: []const u8, kind: usize }{ .{ .dropped = "in_thinking", .want = "inside <think>", .kind = 4 }, .{ .dropped = "truncated", .want = "cut off", .kind = 3 } }) |tc| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tok = try fixture.tokenizer(testing.allocator);
        defer tok.deinit();
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try setup(&reg);
        const tenv: tool.Env = .{};
        var script: Script = .{ .tok = &tok, .replies = &.{ "thinking", "answered" }, .dropped_first = tc.dropped };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expect(std.mem.endsWith(u8, o.content, "answered")); // first reply's text precedes it
        _ = tf;
        const p1 = try tok.decode(a, script.prompts.items[1]);
        try testing.expect(std.mem.indexOf(u8, p1, tc.want) != null);
    }
}

test "api turn: an unknown name still routes to the client, uncounted" {
    const tf = @import("../server/api/formats/tool_fail.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    var script: Script = .{ .tok = &tok, .replies = &.{"<tool_call>\n<function=mine>\n</function>\n</tool_call>"} };
    var ev: Events = .{ .a = a };
    const before = tf.counts();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1), o.client_calls.len);
    try std.testing.expectEqual(@as(u64, before[1]), tf.counts()[1]);
}

test "harness review: bad call + offered client tool never leaks the pseudo-call; the client call stands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const offered = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"type\":\"function\",\"function\":{\"name\":\"mine\"}}]", .{});
    var script: Script = .{ .tok = &tok, .replies = &.{"<tool_call>\n<function=reed_file>\n</function>\n</tool_call><tool_call>\n<function=mine>\n</function>\n</tool_call>"} };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .tools = offered }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1), o.client_calls.len);
    try testing.expectEqualStrings("mine", o.client_calls[0].name);
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "__tool_error__") == null);
}

test "harness review: bad call on the last step is answered in the ids and nothing more generates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>\n<function=reed_file>\n</function>\n</tool_call>", "more" } };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true, .max_steps = 1 }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1), script.prompts.items.len);
    try testing.expectEqual(@as(usize, 0), o.client_calls.len);
    const ids = try tok.decode(a, o.ids[prompt.len..]);
    try testing.expect(std.mem.indexOf(u8, ids, "no tool named 'reed_file'") != null);
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "__tool_error__") == null);
}

test "harness review: schema accepts nullable, untyped and union-typed arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "maybe", .description = "m", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":[\"string\",\"null\"]},\"n\":{}}}", .call = Echo.call });
    const tenv: tool.Env = .{};
    var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>{\"name\":\"maybe\",\"arguments\":{\"path\":null,\"n\":42}}</tool_call>", "done" } };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1), o.steps.len);
    try testing.expect(o.steps[0].ok);
}

test "harness review: a truncated step feeds its drop back once, then ends (no extra generation)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    var script: Script = .{ .tok = &tok, .replies = &.{ "thinking", "answered" }, .dropped_first = "truncated", .truncated = true };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = true }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1), script.prompts.items.len);
    const ids = try tok.decode(a, o.ids[prompt.len..]);
    try testing.expect(std.mem.indexOf(u8, ids, "cut off before it finished") != null);
}
