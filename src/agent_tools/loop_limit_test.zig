//! A tool round whose next step no longer fits the context ends the turn, and says so: an
//! event and finish "length", never a silent stop that reads as a finished answer.
const std = @import("std");
const testing = std.testing;
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");

const call_rf = "<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";

/// Step 0 asks for a tool; step 1 fails as the engine would past the limit.
const Full = struct {
    tok: *const @import("../engine/tokenizer/bpe.zig").Tokenizer,
    err: anyerror,
    n: usize = 0,
    fn step(ctx: *anyopaque, a: std.mem.Allocator, _: []const u32, _: loop.Choice, _: loop.Sink) anyerror!loop.StepOut {
        const f: *Full = @ptrCast(@alignCast(ctx));
        f.n += 1;
        if (f.n > 1) return f.err;
        const calls = try a.alloc([]const u8, 1);
        calls[0] = call_rf["<tool_call>".len .. call_rf.len - "</tool_call>".len];
        return .{ .ids = try f.tok.encode(a, call_rf), .calls = calls };
    }
};

fn read(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
    return .{ .text = try c.arena.dupe(u8, "page"), .summary = "Read" };
}

const Log = struct {
    a: std.mem.Allocator,
    log: std.ArrayList(u8) = .empty,
    fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const l: *Log = @ptrCast(@alignCast(ctx));
        if (ev == .zinc) try l.log.print(l.a, "{s}\n", .{ev.zinc});
    }
};

test "kv fit: a tool loop past the context at step 1 reports it (event, finish length)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = read });
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    for ([_]anyerror{ error.ContextTooLargeForMemory, error.ContextTooLong }) |e| {
        var full: Full = .{ .tok = &tok, .err = e };
        var ev: Log = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &full, .step = Full.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Log.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 2), full.n); // the tool ran, the next step did not fit
        try testing.expectEqualStrings("length", o.finish());
        try testing.expect(std.mem.indexOf(u8, ev.log.items, "\"type\":\"context_full\"") != null);
        // the ids keep the call's result and an empty answer (a stored reply splices them in)
        try testing.expectEqualStrings(call_rf ++ "<|im_end|>\n<|im_start|>tool\npage\n<|im_end|>\n<|im_start|>assistant\n<think></think>", try tok.decode(a, o.ids[prompt.len..]));
    }
}

/// Calls read_file until it is told to stop, then answers.
const Keen = struct {
    tok: *const @import("../engine/tokenizer/bpe.zig").Tokenizer,
    n: usize = 0,
    none: usize = 0, // steps without tools
    heed: bool = true,
    fn step(ctx: *anyopaque, a: std.mem.Allocator, _: []const u32, choice: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
        const k: *Keen = @ptrCast(@alignCast(ctx));
        k.n += 1;
        if (choice == .none) {
            k.none += 1;
            if (k.heed) {
                try sink.send(.{ .content = "done" });
                return .{ .ids = try k.tok.encode(a, "done"), .calls = &.{} };
            }
        }
        const calls = try a.alloc([]const u8, 1);
        calls[0] = call_rf["<tool_call>".len .. call_rf.len - "</tool_call>".len];
        return .{ .ids = try k.tok.encode(a, call_rf), .calls = calls };
    }
};

var reads: usize = 0;
fn readAnew(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
    reads += 1;
    return .{ .text = try std.fmt.allocPrint(c.arena, "page {d}", .{reads}), .summary = "Read" };
}

test "a long turn: no limit of 8, the same result again and again ends it, the safety net gives a last step" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    const prompt = try tok.encode(a, "hi");
    const tenv: tool.Env = .{};
    const Case = struct { same: bool, max: usize, context: usize, heed: bool, steps: usize, says: []const u8 };
    for ([_]Case{
        // the same call, the same result: a note at the third, the end at the fourth
        .{ .same = true, .max = 200, .context = 0, .heed = true, .steps = 4, .says = "No more tools in this turn" },
        // results that differ: it goes on to the safety net
        .{ .same = false, .max = 12, .context = 0, .heed = true, .steps = 11, .says = "That was the last tool step" },
        .{ .same = false, .max = 12, .context = 0, .heed = false, .steps = 12, .says = "That was the last tool step" },
        // a context nearly full ends the calls while the answer still fits
        .{ .same = false, .max = 200, .context = 8, .heed = true, .steps = 1, .says = "The context is nearly full" },
    }) |c| {
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = if (c.same) read else readAnew });
        var keen: Keen = .{ .tok = &tok, .heed = c.heed };
        var ev: Log = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &keen, .step = Keen.step }, .reg = &reg, .tenv = &tenv, .max_steps = c.max, .long = true, .context = c.context, .doom_guard = true }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Log.f });
        defer o.deinit();
        try testing.expectEqual(c.steps, o.steps.len);
        try testing.expectEqual(@as(usize, 1), keen.none);
        // no bracketed sentence in the reply; the note is under the result the model read
        try testing.expect(std.mem.indexOfScalar(u8, o.content, '[') == null);
        const last = o.steps[if (c.heed) o.steps.len - 1 else o.steps.len - 2];
        try testing.expect(std.mem.indexOf(u8, last.text, c.says) != null);
        try testing.expect(std.mem.indexOf(u8, try tok.decode(a, o.ids), c.says) != null);
        if (c.same) try testing.expect(std.mem.indexOf(u8, o.steps[2].text, "third time in a row") != null);
    }
}

test "a reply that the repeat guard ended says so, once, and only to the terminal's own turns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    const Loops = struct {
        fn step(ctx: *anyopaque, al: std.mem.Allocator, _: []const u32, _: loop.Choice, _: loop.Sink) anyerror!loop.StepOut {
            const t: *const @import("../engine/tokenizer/bpe.zig").Tokenizer = @ptrCast(@alignCast(ctx));
            return .{ .ids = try t.encode(al, "again again again"), .calls = &.{}, .looped = true };
        }
    };
    for ([_]bool{ true, false }) |ours| {
        var ev: Log = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = @ptrCast(&tok), .step = Loops.step }, .reg = &reg, .tenv = &tenv, .harness = ours }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Log.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, if (ours) 1 else 0), std.mem.count(u8, ev.log.items, "\"type\":\"looped\""));
        try testing.expectEqualStrings("stop", o.finish());
    }
}

test "no tool now: a call of the server's own tools goes to the client and does not run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    const Ran = struct {
        var n: usize = 0;
        fn f(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
            n += 1;
            return .{ .text = try c.arena.dupe(u8, "page"), .summary = "Read" };
        }
    };
    Ran.n = 0;
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = Ran.f });
    const tenv: tool.Env = .{};
    const offered = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"description\":\"read\",\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}}]", .{});
    const Body = struct { []const u8, usize };
    for ([_]Body{ .{ "{\"tool_choice\":\"none\"}", 0 }, .{ "{\"tool_choice\":\"auto\"}", 1 }, .{ "{}", 1 } }) |x| {
        Ran.n = 0;
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, x[0], .{})).object;
        var full: Full = .{ .tok = &tok, .err = error.ContextTooLong };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &full, .step = Full.step }, .reg = try @import("../server/api/agent/agent.zig").runs(a, root, &reg), .tenv = &tenv, .harness = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .tools = offered }, .{ .ctx = &full, .f = nothing });
        defer o.deinit();
        try testing.expectEqual(x[1], Ran.n);
        if (x[1] == 0) try testing.expectEqualStrings("read_file", o.client_calls[0].name);
    }
}

fn nothing(_: *anyopaque, _: loop.Event) anyerror!void {}

/// One call the page was shown, and one of a tool that is not there; then the answer.
const Shown = struct {
    tok: *const @import("../engine/tokenizer/bpe.zig").Tokenizer,
    n: usize = 0,
    fn step(ctx: *anyopaque, a: std.mem.Allocator, _: []const u32, _: loop.Choice, _: loop.Sink) anyerror!loop.StepOut {
        const s: *Shown = @ptrCast(@alignCast(ctx));
        s.n += 1;
        if (s.n > 2) return .{ .ids = try s.tok.encode(a, "done"), .calls = &.{} };
        // a tool that is not there, then one that is
        const calls = try a.alloc([]const u8, 1);
        calls[0] = if (s.n == 1) "<function=nope>\n</function>" else "<function=run_code>\n</function>";
        const ids = try a.alloc([]const u8, 1);
        ids[0] = if (s.n == 1) "tsecond" else "tfirst";
        return .{ .ids = try s.tok.encode(a, "x"), .calls = calls, .call_ids = ids };
    }
};

const long_line: []const u8 = &@as([5000]u8, @splat('y'));

fn printer(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
    c.send("one\ntw");
    c.send("o\n");
    c.send(long_line);
    c.send("\nrest");
    return .{ .text = "done", .summary = "Ran" };
}

test "a call keeps the id it was shown with, one that is no step is dropped, output comes in lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "run_code", .description = "run", .schema = "{\"type\":\"object\"}", .verb = "Running", .subject = "", .call = printer });
    const tenv: tool.Env = .{};
    var gen: Shown = .{ .tok = &tok };
    var ev: Log = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &gen, .step = Shown.step }, .reg = &reg, .tenv = &tenv, .harness = true, .long = true, .live = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Log.f });
    defer o.deinit();
    const log = ev.log.items;
    try testing.expectEqualStrings("tfirst", o.steps[0].id);
    try testing.expectEqual(@as(usize, 2), o.steps[0].after);
    try testing.expect(std.mem.indexOf(u8, log, "\"id\":\"tfirst\",\"after\":2") != null);
    try testing.expect(std.mem.indexOf(u8, log, "\"type\":\"tool_start\",\"id\":\"tfirst\"") != null);
    try testing.expect(std.mem.indexOf(u8, log, "{\"type\":\"tool_drop\",\"id\":\"tsecond\"") != null);
    var got: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| {
        const v = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        const out = v.get("output") orelse continue;
        try testing.expect(out.string.len <= 4096);
        try got.appendSlice(a, out.string);
    }
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "one\ntwo\n", long_line, "\nrest" }), got.items);
    // the stored step shows what the live view showed
    try testing.expectEqualStrings(got.items, o.steps[0].output.?);
}
