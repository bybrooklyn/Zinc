//! A tool's result that is read while it still comes.
const std = @import("std");
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
const loop_test = @import("loop_test.zig");
pub const testing = loop_test.testing;
const Script = loop_test.Script;
const Events = loop_test.Events;
const StreamSlow = loop_test.StreamSlow;
const Rec = loop_test.Rec;
const slow_call = loop_test.slow_call;
const ClipSpace = loop_test.ClipSpace;
const b6Tokenizer = loop_test.b6Tokenizer;

const die_call = "<tool_call>\n<function=die>\n</function>\n</tool_call>";

test "streamed tool result: fed tokens prefix the final text; a dying tool rolls back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    try reg.add(.{ .name = "die", .description = "d", .schema = "{}", .call = StreamSlow.callDie });
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), rec.finishes);
        try testing.expectEqual(@as(usize, 0), rec.rollbacks);
        try testing.expect(rec.fed.items.len > 10);
        const p1 = script.prompts.items[1];
        var found = false;
        if (rec.fed.items.len > 0 and p1.len >= rec.fed.items.len) {
            var i: usize = 0;
            while (i + rec.fed.items.len <= p1.len) : (i += 1) {
                if (std.mem.eql(u32, rec.fed.items, p1[i .. i + rec.fed.items.len])) {
                    found = true;
                    break;
                }
            }
        }
        try testing.expect(found);
    }
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ die_call, "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), rec.rollbacks);
        try testing.expect(!o.steps[0].ok);
        try testing.expectEqualStrings("done", o.content);
        const p1 = try tok.decode(a, script.prompts.items[1]);
        try testing.expect(std.mem.indexOf(u8, p1, "error: Boom") != null);
    }
}

test "streamed prefill: driver failure rolls back; cap stops streaming; parallel never streams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    try reg.add(.{ .name = "clipsp", .description = "c", .schema = "{}", .call = ClipSpace.call });
    // OOM/failure before finish: the worker is joined and rolled back
    {
        var rec: Rec = .{ .fail_at = 5 };
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{ .max_result = 1 << 20 };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), rec.rollbacks);
        try testing.expectEqual(@as(usize, 0), rec.finishes);
        try testing.expect(o.steps[0].ok);
        const p1 = try tok.decode(a, script.prompts.items[1]);
        try testing.expect(std.mem.indexOf(u8, p1, "The quick brown fox") != null);
        try testing.expectEqualStrings("done", o.content);
    }
    // output over the cap stops streaming at the cap (no rollback past it)
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{ .max_result = 40 }; // page is ~170 bytes
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        // fed tokens decode to <= the 40-byte cap (plus the clip note's tokens
        // are fed as the tail, never past the cap by the streamed prefix)
        const fed_text = try tok.decode(a, rec.fed.items);
        try testing.expect(fed_text.len <= 40 + 8); // a token can straddle by <1 piece
        try testing.expect(std.mem.indexOf(u8, o.steps[0].text, "[... cut:") != null);
    }
    // B6: a space exactly at the cap joins the clip note's newline into one
    // token; the streamed tail + note must equal the one-segment encoding
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var btok = try b6Tokenizer(testing.allocator);
        defer btok.deinit();
        var script: Script = .{ .tok = &btok, .replies = &.{ "<tool_call>\n<function=clipsp>\n</function>\n</tool_call>", "done" } };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{ .max_result = 40 };
        var o = try loop.run(testing.allocator, .{ .tok = &btok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try btok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 0), rec.rollbacks);
        try testing.expectEqual(@as(usize, 1), rec.finishes);
        const segs = [_]loop.Seg{.{ .text = o.steps[0].text, .special = false }};
        const want = try btok.encodeSegments(a, &segs);
        try std.testing.expectEqualSlices(u32, want, rec.fed.items);
    }
    // a parallel env still streams a single-call round
    // (serial); only a multi-call parallel round never streams.
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{ .max_result = 1 << 20 };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller(), .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), rec.begins);
        try testing.expectEqual(@as(usize, 1), rec.finishes);
        try testing.expect(o.steps[0].ok);
    }
    {
        var rec: Rec = .{};
        defer rec.deinit();
        const slow2 = "<tool_call>\n<function=slow>\n</function>\n</tool_call>";
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call ++ slow2, "done" } };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{ .max_result = 1 << 20 };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller(), .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 2), o.steps.len);
        try testing.expectEqual(@as(usize, 0), rec.begins);
        try testing.expectEqual(@as(usize, 0), rec.fed.items.len);
        try testing.expect(o.steps[0].ok and o.steps[1].ok);
    }
}

test "streamed prefill: after a rollback the next call streams from the history base" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "renum", .description = "r", .schema = "{}", .call = StreamSlow.callRenumber });
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    const renum_call = "<tool_call>\n<function=renum>\n</function>\n</tool_call>";
    var rec: Rec = .{};
    defer rec.deinit();
    var script: Script = .{ .tok = &tok, .replies = &.{ renum_call ++ slow_call, "done" } };
    var ev: Events = .{ .a = a };
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expectEqualStrings("[9] alpha page\nsome body text here\n", o.steps[0].text);
    try testing.expectEqual(@as(usize, 1), rec.rollbacks); // renumbered: rolled back
    // the second call began from the step history, not the bad prefix;
    // both begins saw the same base (history), the second not the fed tokens
    try testing.expectEqual(@as(usize, 2), rec.begin_bases.items.len);
    try testing.expectEqual(rec.begin_bases.items[0], rec.begin_bases.items[1]);
    try testing.expect(o.steps[1].ok);
    try testing.expectEqualStrings("done", o.content);
}

test "streamed prefill: a warm-shell call never begins a stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "warm_code", .description = "w", .schema = "{}", .call = StreamSlow.callWarm });
    // warm flag is set only by the tool itself; here the tool sets it before
    // emitting nothing, so the streamer (created pre-call) must stay unbegun:
    // the worker begins lazily at the first byte and there is none.
    const warm_call = "<tool_call>\n<function=warm_code>\n</function>\n</tool_call>";
    var rec: Rec = .{};
    defer rec.deinit();
    var script: Script = .{ .tok = &tok, .replies = &.{ warm_call, "done" } };
    var ev: Events = .{ .a = a };
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 0), rec.begins);
    try testing.expectEqual(@as(usize, 0), rec.finishes);
    try testing.expectEqualStrings("warm page", o.steps[0].text);
}

test "streamed prefill: parallel env with one call streams; a never-begun streamer stops the step's streaming" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    try reg.add(.{ .name = "warm_code", .description = "w", .schema = "{}", .call = StreamSlow.callWarm });
    const warm_call = "<tool_call>\n<function=warm_code>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    // parallel env, single call: must stream (the harness single-call fast path)
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller(), .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), rec.begins);
        try testing.expectEqual(@as(usize, 1), rec.finishes);
        try testing.expect(rec.fed.items.len > 10);
    }
    // warm (never emits, never begins) then slow in the same step: the slow
    // call must NOT begin on the never-begun streamer's empty base
    {
        var rec: Rec = .{};
        defer rec.deinit();
        var script: Script = .{ .tok = &tok, .replies = &.{ warm_call ++ slow_call, "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller(), .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 2), o.steps.len);
        try testing.expectEqual(@as(usize, 0), rec.begins);
        try testing.expectEqual(@as(usize, 0), rec.finishes);
    }
}

test "a sink failure on .step after streaming rolls back and joins the worker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    var rec: Rec = .{};
    defer rec.deinit();
    var script: Script = .{ .tok = &tok, .replies = &.{ slow_call, "done" } };
    var ev: Events = .{ .a = a, .fail_on = "slow" };
    try testing.expectError(error.Boom, loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller() }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f }));
    // the streamed tokens were rolled back before the error escaped (never
    // freed under a running worker)
    try testing.expectEqual(@as(usize, 1), rec.rollbacks);
}

test "streamed prefill: after a call that did not stream, the rest of the step does not stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "warm_code", .description = "w", .schema = "{}", .call = StreamSlow.callWarm });
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    const warm_call = "<tool_call>\n<function=warm_code>\n</function>\n</tool_call>";
    var rec: Rec = .{};
    defer rec.deinit();
    // one serial step: the warm call never begins, so the slow call after it must not stream either
    var script: Script = .{ .tok = &tok, .replies = &.{ warm_call ++ slow_call, "done" } };
    var ev: Events = .{ .a = a };
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .prefill = rec.prefiller(), .parallel = false }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expectEqual(@as(usize, 0), rec.begins);
    try testing.expect(o.steps[0].ok and o.steps[1].ok);
}
