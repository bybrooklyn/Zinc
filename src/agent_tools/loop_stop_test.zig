//! Stopping a turn while it writes, runs or waits.
const std = @import("std");
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
const loop_test = @import("loop_test.zig");
pub const testing = loop_test.testing;
const Script = loop_test.Script;
const Events = loop_test.Events;
const setup = loop_test.setup;
const call_rf = loop_test.call_rf;

/// A sink whose stop flag the test (or a tool) sets: what Tap.stopped reads in a conversation.
const Stopper = struct {
    log: Events,
    flag: std.atomic.Value(bool) = .init(false),
    /// set the flag when this zinc event type goes out (the user presses Stop then)
    on: ?[]const u8 = null,
    pub fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const s: *Stopper = @ptrCast(@alignCast(ctx));
        try Events.f(&s.log, ev);
        if (s.on) |w| if (ev == .zinc and std.mem.indexOf(u8, ev.zinc, w) != null) s.flag.store(true, .release);
    }
    fn stopped(ctx: *anyopaque) bool {
        const s: *Stopper = @ptrCast(@alignCast(ctx));
        return s.flag.load(.acquire);
    }
    fn sink(s: *Stopper) loop.Sink {
        return .{ .ctx = s, .f = f, .stopped = stopped };
    }
};

/// A tool that presses Stop while it runs (its ctx: the flag).
fn pressStop(t: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
    const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(t.ctx.?));
    flag.store(true, .release);
    return .{ .text = try c.arena.dupe(u8, "ran"), .summary = "Ran" };
}

const call_stop = "<tool_call>\n<function=stopper>\n</function>\n</tool_call>";

test "stop: while a call runs the rest are cancelled, nothing more is generated, the ids answer every call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    const tenv: tool.Env = .{};
    // serial (/v1) and parallel (harness; the tools run alone, in order, as run_code does)
    for ([_]bool{ false, true }) |parallel| {
        var st: Stopper = .{ .log = .{ .a = a } };
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try setup(&reg);
        try reg.add(.{ .name = "stopper", .description = "s", .schema = "{}", .verb = "Running", .serial = true, .ctx = &st.flag, .call = pressStop });
        const prompt = try tok.encode(a, "hi");
        var script: Script = .{ .tok = &tok, .replies = &.{ call_stop ++ call_rf, "done" } };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel }, .{ .prompt = prompt, .thinking = false }, st.sink());
        defer o.deinit();
        try testing.expect(o.stopped);
        try testing.expectEqualStrings("stop", o.finish());
        try testing.expectEqual(@as(usize, 1), script.prompts.items.len); // no step after the stop
        try testing.expectEqual(@as(usize, 2), o.steps.len);
        try testing.expect(o.steps[0].ok);
        try testing.expectEqualStrings("Stopped by the user", o.steps[1].summary);
        try testing.expectEqualStrings("Stopped by the user: the call was not run.", o.steps[1].text);
        try testing.expect(o.ids_steps);
        try testing.expectEqualStrings(call_stop ++ call_rf ++ "<|im_end|>\n<|im_start|>tool\nran\n<|im_end|>\n<|im_start|>tool\nStopped by the user: the call was not run.\n<|im_end|>\n<|im_start|>assistant\n<think></think>", try tok.decode(a, o.ids[prompt.len..]));
        // the cancelled call never started; if it had (parallel: tool_start in phase 1), its end has the same id
        if (std.mem.indexOf(u8, st.log.log.items, "\"name\":\"read_file\"")) |_| {
            const want = try std.fmt.allocPrint(a, "\"type\":\"tool_end\",\"id\":\"{s}\"", .{o.steps[1].id});
            try testing.expect(std.mem.indexOf(u8, st.log.log.items, want) != null);
        }
    }
}

test "stop: during the generation its calls are cancelled, never run; before it nothing is generated" {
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
    {
        var st: Stopper = .{ .log = .{ .a = a } };
        var script: Script = .{ .tok = &tok, .replies = &.{ "Looking." ++ call_rf, "done" }, .flag = &st.flag }; // pressed mid-step
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = true }, st.sink());
        defer o.deinit();
        try testing.expect(o.stopped);
        try testing.expectEqual(@as(usize, 1), script.prompts.items.len);
        try testing.expectEqual(@as(usize, 1), o.steps.len);
        try testing.expectEqualStrings("Stopped by the user", o.steps[0].summary);
        try testing.expect(std.mem.indexOf(u8, st.log.log.items, "tool_start") == null); // never ran
        try testing.expectEqualStrings("Looking." ++ call_rf ++ "<|im_end|>\n<|im_start|>tool\nStopped by the user: the call was not run.\n<|im_end|>\n<|im_start|>assistant\n<think></think>", try tok.decode(a, o.ids[prompt.len..]));
    }
    {
        // stopped in its thinking: the ids close it, as the stored reasoning renders
        var st: Stopper = .{ .log = .{ .a = a } };
        var script: Script = .{ .tok = &tok, .replies = &.{"Hmm, let me"}, .flag = &st.flag, .open_think = true };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = true }, st.sink());
        defer o.deinit();
        try testing.expect(o.stopped);
        try testing.expectEqualStrings("Hmm, let me</think>", try tok.decode(a, o.ids[prompt.len..]));
    }
    {
        var st: Stopper = .{ .log = .{ .a = a } };
        st.flag.store(true, .release); // stopped while pasted URLs were fetched
        var script: Script = .{ .tok = &tok, .replies = &.{"done"} };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, st.sink());
        defer o.deinit();
        try testing.expect(o.stopped);
        try testing.expectEqual(@as(usize, 0), script.prompts.items.len);
        try testing.expectEqual(@as(usize, 0), o.gens.len);
    }
}

test "stop: an approval wait ends at once, the call stopped, not denied" {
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
    var st: Stopper = .{ .log = .{ .a = a }, .on = "\"type\":\"tool_approval\"" };
    var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" } };
    const t0 = @import("../operating_systems/os.zig").monoNs();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = .manual, .approval_timeout_ms = 5000 }, .{ .prompt = prompt, .thinking = false, .conversation = "c11" }, st.sink());
    defer o.deinit();
    try testing.expect((@import("../operating_systems/os.zig").monoNs() - t0) / std.time.ns_per_ms < 1000);
    try testing.expect(o.stopped);
    try testing.expectEqual(@as(usize, 1), script.prompts.items.len);
    try testing.expectEqualStrings("Stopped by the user", o.steps[0].summary);
    try testing.expectEqualStrings(call_rf ++ "<|im_end|>\n<|im_start|>tool\nStopped by the user: the call was not run.\n<|im_end|>\n<|im_start|>assistant\n<think></think>", try tok.decode(a, o.ids[prompt.len..]));
}

test "a cut reply's repeated calls and a doom stop: the ids answer every call they hold" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    {
        // one call written three times by a looping reply cut by a cap: run once, one card,
        // but each repeat gets a tool turn (before: 3 calls, 1 result)
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try setup(&reg);
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf ++ call_rf ++ call_rf}, .truncated = true };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = true }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), o.steps.len);
        const ids = try tok.decode(a, o.ids[prompt.len..]);
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, ids, "<tool_call>"));
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, ids, "<|im_start|>tool\n"));
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, ids, "the same call came earlier in this reply"));
    }
    {
        // the doom guard's stop: the third failure's result is in the ids, then the note
        // (before: the ids ended in that call, unanswered, and the note was not in them)
        const Fail = struct {
            fn call(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
                return .{ .ok = false, .text = try c.arena.dupe(u8, "nope"), .summary = "failed" };
            }
        };
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = Fail.call });
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 6, .doom_guard = true }, .{ .prompt = prompt, .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 3), o.steps.len);
        try testing.expect(o.ids_steps and !o.kv_ahead);
        const ids = try tok.decode(a, o.ids[prompt.len..]);
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, ids, "<tool_call>"));
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, ids, "<|im_start|>tool\n"));
        try testing.expect(std.mem.endsWith(u8, ids, "<|im_start|>assistant\n<think></think>\n\n[Stopped: the same tool call kept failing in a loop. Try a different approach.]"));
        // the note rides the last reply's part too (a stored conversation renders from it)
        try testing.expect(std.mem.endsWith(u8, o.content_parts[o.content_parts.len - 1], "Try a different approach.]"));
    }
}
