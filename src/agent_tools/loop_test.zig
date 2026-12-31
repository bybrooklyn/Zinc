//! The loop over a scripted generator: prompts only grow, client calls end the turn, the
//! step limit holds, manual mode waits for a decision.
const std = @import("std");
const libc = @import("../operating_systems/pc.zig").c;
pub const testing = std.testing;
const loop = @import("loop.zig");
const tool = @import("tool.zig");
pub const approvals = @import("permissions/approvals.zig");
const builtins = @import("builtins.zig");
const files_test = @import("files/files_test.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
pub const prefetch = @import("web/prefetch.zig");
const engines = @import("web/engines.zig");
const webtools = @import("web/webtools.zig");

pub const Script = struct {
    tok: *const @import("../engine/tokenizer/bpe.zig").Tokenizer,
    replies: []const []const u8, // raw model text per step
    prompts: std.ArrayList([]const u32) = .empty,
    choices: std.ArrayList(loop.Choice) = .empty,
    last: []const u32 = &.{},
    /// set during the first step (the "answer now" race in tests)
    flag: ?*std.atomic.Value(bool) = null,
    truncated: bool = false,
    /// the reply never closes its thinking (every token is reasoning)
    open_think: bool = false,
    dropped_first: []const u8 = "",

    pub fn step(ctx: *anyopaque, a: std.mem.Allocator, prompt: []const u32, choice: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
        const s: *Script = @ptrCast(@alignCast(ctx));
        try s.prompts.append(a, prompt);
        try s.choices.append(a, choice);
        if (s.flag) |f| if (s.prompts.items.len == 1) f.store(true, .release); // pressed mid-step
        const i = @min(s.prompts.items.len - 1, s.replies.len - 1);
        const text = s.replies[i];
        var calls: std.ArrayList([]const u8) = .empty;
        var rest = text;
        while (std.mem.indexOf(u8, rest, "<tool_call>")) |at| {
            const end = std.mem.indexOf(u8, rest, "</tool_call>") orelse break; // a call the cut left open
            try calls.append(a, rest[at + "<tool_call>".len .. end]);
            rest = rest[end + "</tool_call>".len ..];
        }
        if (std.mem.indexOf(u8, text, "<tool_call>") != 0) try sink.send(.{ .content = std.mem.sliceTo(text, '<') });
        const reused = if (s.last.len > 0 and std.mem.startsWith(u32, prompt, s.last)) s.last.len else 0;
        const ids = try s.tok.encode(a, text);
        s.last = try std.mem.concat(a, u32, &.{ prompt, ids });
        return .{ .ids = ids, .calls = calls.items, .reused = reused, .truncated = s.truncated, .reasoning = if (s.open_think) ids.len else 0, .dropped_call = if (s.prompts.items.len == 1) s.dropped_first else "" };
    }
};

pub const Echo = struct {
    pub fn call(_: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
        return .{ .text = try std.fmt.allocPrint(c.arena, "page for {s}", .{tool.str(args, "path") orelse "?"}), .summary = "Read 1 page", .sources = &.{.{ .n = 1, .title = "T", .url = "http://x" }} };
    }
};

pub const Events = struct {
    a: std.mem.Allocator,
    log: std.ArrayList(u8) = .empty,
    fctx: ?*const fn (ctx: *anyopaque, ev: loop.Event) anyerror!void = null,
    fopaque: ?*anyopaque = null,
    fail_on: ?[]const u8 = null,
    pub fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const e: *Events = @ptrCast(@alignCast(ctx));
        if (e.fail_on) |w| if (ev == .step and std.mem.eql(u8, ev.step.name, w)) return error.Boom;
        if (e.fctx) |fc| return fc(e.fopaque.?, ev);
        switch (ev) {
            .zinc => |z| try e.log.print(e.a, "{s}\n", .{z}),
            .client_call => |c| try e.log.print(e.a, "client {s} {s}\n", .{ c.name, c.arguments }),
            else => {},
        }
    }
};

pub fn setup(reg: *tool.Registry) !void {
    try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = Echo.call });
}

pub fn fakeSearch(a: std.mem.Allocator, _: std.Io, _: engines.Config, _: @import("web/web.zig").Options, _: []const u8, _: ?engines.Recency) anyerror!engines.Found {
    const hs = try a.alloc(@import("web/ddg.zig").Hit, 1);
    hs[0] = .{ .title = "T1", .url = "https://example.org/a", .snippet = "snip" };
    return .{ .hits = hs, .engine = "fake" };
}

pub const call_rf = "<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";

// --- streamed prefill (tools-instant/serial) ---
pub const StreamSlow = struct {
    pub fn callSlow(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
        const page = "The quick brown fox jumps over the lazy dog. " ++ "Pack my box with five dozen liquor jugs. " ++ "How vexingly quick daft zebras jump! " ++ "Sphinx of black quartz, judge my vow.";
        var i: usize = 0;
        while (i < page.len) {
            const n = @min(page.len, i + 13);
            c.send(page[i..n]);
            i = n;
        }
        return .{ .text = try c.arena.dupe(u8, page), .summary = "Slow page" };
    }
    pub fn callDie(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
        c.send("The quick brown fox jumps over the lazy dog. Partial output before the crash.");
        return error.Boom;
    }
    pub fn callRenumber(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
        c.send("[1] alpha page\nsome body text here\n");
        return .{ .text = "[9] alpha page\nsome body text here\n", .summary = "Read" }; // final differs from emitted: rollback
    }
    pub fn callWarm(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
        c.warm = true; // warm shell served it: no stream
        return .{ .text = "warm page", .summary = "Warm" };
    }
};

pub const Rec = struct {
    fed: std.ArrayList(u32) = .empty, // c allocator: the worker feeds
    begins: usize = 0,
    finishes: usize = 0,
    rollbacks: usize = 0,
    releases: usize = 0,
    begin_bases: std.ArrayList(usize) = .empty, // history len at each begin
    fed_at_rollback: usize = 0,
    fail_at: usize = 0,
    fail_begin: bool = false,
    fed_n: usize = 0,
    cap_fed: usize = 0, // tokens fed by the stream under the cap test
    pub fn prefiller(r: *Rec) loop.Prefiller {
        return .{ .ctx = r, .begin = begin, .feed = feed, .finish = finish, .release_for_tool = release, .rollback = rollback };
    }
    pub fn begin(ctx: *anyopaque, _: std.mem.Allocator, history: []const u32, _: []const loop.Seg) anyerror!void {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        if (r.fail_begin) return error.Boom;
        r.begins += 1;
        r.begin_bases.append(std.heap.c_allocator, history.len) catch {};
    }
    fn feed(ctx: *anyopaque, _: std.mem.Allocator, ids: []const u32) anyerror!void {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        if (r.fail_at > 0 and r.fed_n + ids.len >= r.fail_at) return error.Boom;
        r.fed_n += ids.len;
        try r.fed.appendSlice(std.heap.c_allocator, ids);
    }
    pub fn finish(ctx: *anyopaque, _: std.mem.Allocator, _: []const loop.Seg) anyerror!void {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        r.finishes += 1;
    }
    pub fn release(ctx: *anyopaque) void {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        r.releases += 1;
    }
    pub fn rollback(ctx: *anyopaque) void {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        r.rollbacks += 1;
        r.fed_at_rollback = r.fed.items.len;
        r.fed.clearRetainingCapacity();
    }
    pub fn deinit(r: *Rec) void {
        r.fed.deinit(std.heap.c_allocator);
        r.begin_bases.deinit(std.heap.c_allocator);
    }
};

pub const slow_call = "<tool_call>\n<function=slow>\n</function>\n</tool_call>";

/// 39 digits + " rest...": byte 39 is a space, exactly the last shown byte at
/// max_result 40, so the clip note's newline joins it in one pre-token piece.
fn clipFull(a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..39) |i| try out.append(a, @intCast('0' + i % 10));
    try out.appendSlice(a, " rest of the page and more text\n");
    return out.items;
}

pub const ClipSpace = struct {
    pub fn call(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
        const full = try clipFull(c.arena);
        c.send(full[0..40]); // emit exactly the shown prefix, as run_code does via capEmit
        return .{ .text = full, .summary = "Clipped" };
    }
};

/// Byte-level (GPT-2 unicode) tokenizer minimal for B6: printable ASCII +
/// newline, plus merges: id 0 = \u{120} (space), 95 = \u{10a} (newline),
/// 96 = their merge (space+newline one token, as in the real vocabulary).
pub fn b6Tokenizer(gpa: std.mem.Allocator) !@import("../engine/tokenizer/bpe.zig").Tokenizer {
    var vocab: std.ArrayList([]const u8) = .empty;
    defer vocab.deinit(gpa);
    errdefer for (vocab.items) |t| gpa.free(t);
    for (0x20..0x7f) |ci| {
        const tok: []const u8 = if (ci == ' ') "\u{120}" else &.{@intCast(ci)};
        try vocab.append(gpa, try gpa.dupe(u8, tok));
    }
    try vocab.append(gpa, try gpa.dupe(u8, "\u{10a}")); // 95: newline
    try vocab.append(gpa, try gpa.dupe(u8, "\u{120}\u{10a}")); // 96: space+newline
    for ([_][]const u8{ "<|im_end|>", "<|im_start|>", "<think>", "</think>", "<tool_call>", "</tool_call>", "<|endoftext|>" }) |s|
        try vocab.append(gpa, try gpa.dupe(u8, s)); // 97..103
    const t = try @import("../engine/tokenizer/bpe.zig").Tokenizer.init(gpa, vocab.items, &.{.{ 0, 95, 96 }}, &.{
        .{ "<|im_end|>", 97 },     .{ "<|im_start|>", 98 }, .{ "<think>", 99 },
        .{ "</think>", 100 },      .{ "<tool_call>", 101 }, .{ "</tool_call>", 102 },
        .{ "<|endoftext|>", 103 },
    });
    for (vocab.items) |v| gpa.free(v); // init duped them
    return t;
}

test "truncated step runs each distinct completed call once" {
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
    // same call repeated 5 times by a looping truncated generation: runs once
    {
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf ++ call_rf ++ call_rf ++ call_rf ++ call_rf}, .truncated = true };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expect(o.truncated);
        try testing.expectEqual(@as(usize, 1), o.steps.len);
        try testing.expectEqual(@as(usize, 1), o.gens.len);
    }
    // two different calls both run (once each, order kept)
    {
        const call_b = "<tool_call>\n<function=read_file>\n<parameter=path>\nb\n</parameter>\n</function>\n</tool_call>";
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf ++ call_b ++ call_rf ++ call_b}, .truncated = true };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 2), o.steps.len);
        try testing.expectEqualStrings("a", o.steps[0].args.object.get("path").?.string);
        try testing.expectEqualStrings("b", o.steps[1].args.object.get("path").?.string);
    }
}

test "built-in calls run and the prompt grows by appending only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "ok" ++ call_rf, "done" } };
    var ev: Events = .{ .a = a };
    const tenv: tool.Env = .{};
    const prompt = try tok.encode(a, "hi");
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 3), o.gens.len);
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expectEqualStrings("okdone", o.content);
    try testing.expectEqualStrings("stop", o.finish());
    for (o.gens[1..], o.gens[0 .. o.gens.len - 1]) |g, prev| try testing.expectEqual(prev.prompt + prev.produced, g.reused);
    const p1 = try tok.decode(a, script.prompts.items[1]);
    try testing.expect(std.mem.endsWith(u8, p1, "</tool_call><|im_end|>\n<|im_start|>tool\npage for a\n<|im_end|>\n<|im_start|>assistant\n<think></think>"));
    // content_parts: one per reply, joined = content; last part is the final answer
    try testing.expectEqual(@as(usize, 3), o.content_parts.len);
    try testing.expectEqualStrings("", o.content_parts[0]);
    try testing.expectEqualStrings("ok", o.content_parts[1]);
    try testing.expectEqualStrings("done", o.content_parts[2]);
    try testing.expectEqual(@as(usize, 3), o.reasoning_parts.len);
    try testing.expectEqualStrings("okdone", o.content);
    try testing.expectEqual(loop.Choice.request, script.choices.items[0]);
    try testing.expectEqual(loop.Choice.auto, script.choices.items[1]);
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "\"type\":\"tool_start\",\"id\":\"t") != null);
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "\"summary\":\"Reading \u{201c}a\u{201d}\"") != null);
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "\"sources\":[{\"n\":1,\"title\":\"T\",\"url\":\"http://x\",") != null);
}

test "updates: content with tool_calls in one round, two rounds, second-only, none" {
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
    // text before the call in the same reply lands in that round's part
    {
        var script: Script = .{ .tok = &tok, .replies = &.{ "checking" ++ call_rf, "final" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqualStrings("checking", o.content_parts[0]);
        try testing.expectEqualStrings("final", o.content_parts[1]);
        try testing.expectEqualStrings("checkingfinal", o.content);
        try testing.expectEqual(@as(usize, 0), o.steps[0].round);
    }
    // text only in the second reply: first part empty
    {
        var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "only second" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqualStrings("", o.content_parts[0]);
        try testing.expectEqualStrings("only second", o.content_parts[1]);
        try testing.expectEqualStrings("only second", o.content);
    }
    // no text at all: parts are empty strings, content is empty
    {
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 1 }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), o.content_parts.len);
        // the only step is also the last: its call did not run, and B5 says so, in its part too
        try testing.expect(std.mem.indexOf(u8, o.content, "[Stopped: the step limit was reached") != null);
        try testing.expectEqualStrings(o.content, o.content_parts[0]);
        try testing.expectEqualStrings("length", o.finish());
    }
}

test "a client tool ends the turn; the step limit ends it without tools" {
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
        var script: Script = .{ .tok = &tok, .replies = &.{"<tool_call>\n<function=mine>\n<parameter=x>\n1\n</parameter>\n</function>\n</tool_call>"} };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqualStrings("tool_calls", o.finish());
        try testing.expectEqualStrings("mine", o.client_calls[0].name);
        try testing.expectEqualStrings("client mine {\"x\": \"1\"}\n", ev.log.items);
    }
    {
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 3 }, .{ .prompt = prompt, .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 3), o.gens.len);
        try testing.expectEqual(@as(usize, 3), o.steps.len); // the last one did not run
        try testing.expectEqualStrings("Not run (step limit)", o.steps[2].summary);
        try testing.expectEqual(loop.Choice.none, script.choices.items[2]);
        const p1 = try tok.decode(a, script.prompts.items[1]);
        try testing.expect(std.mem.endsWith(u8, p1, "<|im_start|>assistant\n<think>"));
    }
}

test "B5: a tool call on the last step is not dropped silently (finish length, note)" {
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
    var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 2 }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqualStrings("length", o.finish());
    try testing.expect(std.mem.endsWith(u8, o.content, "\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]"));
    // a stored conversation rebuilds its text from the parts (conv_tools.run): the note is there too
    try testing.expect(std.mem.endsWith(u8, o.content_parts[o.content_parts.len - 1], "[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]"));
    // the call that ran, then the last step's call as a step that says it did not run
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expect(o.steps[0].ok);
    try testing.expectEqualStrings("Not run (step limit)", o.steps[1].summary);
    try testing.expectEqual(@as(usize, 1), o.steps[1].round);
    try testing.expectEqual(@as(usize, 2), script.prompts.items.len); // nothing generated after
    // the stored ids answer both calls, then the note (they extend the session's tokens)
    try testing.expect(!o.kv_ahead);
    try testing.expectEqualStrings(call_rf ++ tool_turn ++ call_rf ++ "<|im_end|>\n<|im_start|>tool\nNot run: the step limit was reached before this call ran.\n<|im_end|>\n<|im_start|>assistant\n<think></think>\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]", try tok.decode(a, o.ids[prompt.len..]));
}

/// The tool turn after call_rf, up to the next reply's open (thinking off).
const tool_turn = "<|im_end|>\n<|im_start|>tool\npage for a\n<|im_end|>\n<|im_start|>assistant\n<think></think>";

test "a turn that ends with no reply to its calls: the ids hold their results, never an open call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const half = "<tool_call>\n<function=read_file>\n<parameter=path>\n";
    // ahead: the ids leave out what the session processed (the open call), so the
    // conversation primes the stored history back before the next turn (conv_turn)
    const cases = [_]struct { reply: []const u8, thinking: bool, steps: usize, want: []const u8, open: bool = false, ahead: bool = false }{
        // cut (a time cap, max_tokens) after a complete call: it ran; an empty answer follows
        .{ .reply = call_rf, .thinking = false, .steps = 1, .want = call_rf ++ tool_turn },
        .{ .reply = call_rf, .thinking = true, .steps = 1, .want = call_rf ++ "<|im_end|>\n<|im_start|>tool\npage for a\n<|im_end|>\n<|im_start|>assistant\n<think></think>" },
        // cut inside a call: what was written of it never ran, so the ids end before it
        .{ .reply = "Let me look." ++ half, .thinking = false, .steps = 0, .want = "Let me look.", .ahead = true },
        // a call ran, the next was cut mid-way: the first keeps its result, the second goes
        .{ .reply = call_rf ++ half, .thinking = false, .steps = 1, .want = call_rf ++ tool_turn, .ahead = true },
        // cut in its thinking: the ids close it, as the stored reasoning renders
        .{ .reply = "Hmm, let me", .thinking = true, .steps = 0, .want = "Hmm, let me</think>", .open = true },
    };
    for (cases) |c| {
        const prompt = try tok.encode(a, "hi");
        var script: Script = .{ .tok = &tok, .replies = &.{c.reply}, .truncated = true, .open_think = c.open };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = prompt, .thinking = c.thinking }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqualStrings("length", o.finish());
        try testing.expectEqual(c.steps, o.steps.len);
        try testing.expectEqual(@as(usize, 1), script.prompts.items.len); // nothing generated after
        try testing.expectEqualStrings(c.want, try tok.decode(a, o.ids[prompt.len..]));
        try testing.expectEqual(c.steps > 0, o.ids_steps); // a stored reply splices them as "steps"
        try testing.expectEqual(c.ahead, o.kv_ahead);
    }
}

test "however a turn ends on calls that nobody here answers, its ids hold a result for each" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    const mine = "<tool_call>\n<function=mine>\n</function>\n</tool_call>";
    const bad = "<tool_call>\n<function=reed_file>\n</function>\n</tool_call>";
    const half = "<tool_call>\n<function=read_file>\n<parameter=path>\n";
    const offered = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"type\":\"function\",\"function\":{\"name\":\"mine\"}}]", .{});
    const waits = "Not run: this reply also held a call the client must answer first.";
    const unknown = "no tool named 'reed_file'";
    // `kept`: the reply as it stands in the ids; `texts`: one result for each call that is not the client's
    const cases = [_]struct { reply: []const u8, kept: ?[]const u8 = null, harness: bool = false, cut: bool = false, last: bool = false, texts: []const []const u8, client: usize = 0, ahead: bool = false }{
        // the client's call alone: it answers, so nothing is added
        .{ .reply = mine, .texts = &.{}, .client = 1 },
        // one of ours beside it, also with a call that the cut left open
        .{ .reply = call_rf ++ mine, .texts = &.{waits}, .client = 1 },
        .{ .reply = call_rf ++ mine ++ half, .kept = call_rf ++ mine, .cut = true, .texts = &.{waits}, .client = 1, .ahead = true },
        // a call of a tool that is not there, beside the client's
        .{ .reply = bad ++ mine, .harness = true, .texts = &.{unknown}, .client = 1 },
        // the same alone, at the step limit and in a cut reply
        .{ .reply = bad, .harness = true, .last = true, .texts = &.{unknown} },
        .{ .reply = bad ++ half, .kept = bad, .harness = true, .cut = true, .texts = &.{unknown}, .ahead = true },
    };
    for (cases, 0..) |c, i| for ([_]bool{ false, true }) |thinking| {
        errdefer std.debug.print("case {d}, thinking {}\n", .{ i, thinking });
        const prompt = try tok.encode(a, "hi");
        var script: Script = .{ .tok = &tok, .replies = &.{c.reply}, .truncated = c.cut };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .harness = c.harness, .max_steps = if (c.last) 1 else 4 }, .{ .prompt = prompt, .thinking = thinking, .tools = if (c.harness) offered else null }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), script.prompts.items.len); // nothing generated after
        try testing.expectEqual(c.client, o.client_calls.len);
        try testing.expectEqualStrings(if (c.client > 0) "tool_calls" else "length", o.finish());
        const ids = try tok.decode(a, o.ids[prompt.len..]);
        const kept = c.kept orelse c.reply;
        try testing.expect(std.mem.startsWith(u8, ids, kept));
        try testing.expectEqual(c.texts.len, std.mem.count(u8, ids, "<|im_start|>tool\n"));
        var at = kept.len;
        for (c.texts) |x| at = std.mem.indexOfPos(u8, ids, at, x) orelse return error.TestExpectedEqual;
        try testing.expect(std.mem.endsWith(u8, ids, if (c.texts.len > 0) "\n<|im_end|>\n<|im_start|>assistant\n<think></think>" else kept));
        try testing.expectEqual(c.texts.len > 0, o.ids_steps);
        try testing.expectEqual(c.ahead, o.kv_ahead);
    };
}

test "answer now during a tool round cancels the call (pairing kept) and an answer follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    // pressed: the call is cancelled, pairing kept, the final step is `none`, then an answer
    {
        var flag = std.atomic.Value(bool).init(false);
        var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" }, .flag = &flag };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f, .answer_now = &flag });
        defer o.deinit();
        try testing.expectEqualStrings("done", o.content);
        try testing.expectEqual(@as(usize, 1), o.steps.len);
        try testing.expect(!o.steps[0].ok);
        try testing.expectEqualStrings("Cancelled by the user", o.steps[0].summary);
        try testing.expectEqual(loop.Choice.none, script.choices.items[1]);
        const p1 = try tok.decode(a, script.prompts.items[1]);
        // pairing: the call was in the reply; its cancelled result follows in the tool turn
        try testing.expect(std.mem.indexOf(u8, p1, "<tool_call>") != null);
        try testing.expect(std.mem.indexOf(u8, p1, "Cancelled by the user (answer now)") != null);
    }
    // not pressing changes nothing: the call runs
    {
        var flag = std.atomic.Value(bool).init(false);
        var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f, .answer_now = &flag });
        defer o.deinit();
        try testing.expect(o.steps[0].ok);
        try testing.expectEqualStrings("Read 1 page", o.steps[0].summary);
    }
    // cancelled calls never count toward the doom streak: three answer-now cancels
    // of the same failing call, with the guard on, must not trip it
    {
        var flag = std.atomic.Value(bool).init(false);
        var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" }, .flag = &flag };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .doom_guard = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f, .answer_now = &flag });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 1), o.steps.len); // cancelled, not doom-stopped
        try testing.expect(std.mem.indexOf(u8, o.content, "same tool call") == null);
        try testing.expect(std.mem.indexOf(u8, ev.log.items, "doom_loop") == null);
    }
}

test "doom guard needs the harness flag; off, the same failing call loops to the step cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    const Fail = struct {
        fn call(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
            return .{ .ok = false, .text = try std.fmt.allocPrint(c.arena, "{s}", .{"nope"}), .summary = "failed" };
        }
    };
    try reg.add(.{ .name = "read_file", .description = "read", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .verb = "Reading", .subject = "path", .call = Fail.call });
    const prompt = try tok.encode(a, "hi");
    // off (the /v1 default): runs to the step cap, no doom note
    {
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{};
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 6 }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 6), o.gens.len);
        try testing.expect(std.mem.indexOf(u8, o.content, "same tool call") == null);
        try testing.expect(std.mem.indexOf(u8, ev.log.items, "doom_loop") == null);
    }
    // on (harness): stops after the third identical failure
    {
        var script: Script = .{ .tok = &tok, .replies = &.{call_rf} };
        var ev: Events = .{ .a = a };
        const tenv: tool.Env = .{};
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 6, .doom_guard = true }, .{ .prompt = prompt, .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 3), o.steps.len);
        try testing.expect(std.mem.indexOf(u8, o.content, "same tool call") != null);
        try testing.expect(std.mem.indexOf(u8, ev.log.items, "doom_loop") != null);
    }
}

test {
    _ = @import("loop_streaming_test.zig");
    _ = @import("loop_approvals_test.zig");
    _ = @import("loop_parallel_test.zig");
    _ = @import("loop_stop_test.zig");
    _ = @import("loop_harness_test.zig");
}

/// A client that answers each `tool_hook` as it arrives.
const Hooking = struct {
    log: Events,
    decision: approvals.Decision,
    note: []const u8,

    fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const d: *@This() = @ptrCast(@alignCast(ctx));
        try Events.f(&d.log, ev);
        if (ev != .zinc or std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") == null) return;
        const at = std.mem.indexOf(u8, ev.zinc, "\"id\":\"").?;
        _ = approvals.decideWith(std.mem.sliceTo(ev.zinc[at + 6 ..], '"'), "ch", d.decision, d.note);
    }
};

test "hooks server: a no before a call keeps it from running, words after one go under its result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    for ([_]bool{ false, true }) |parallel| for ([_]approvals.Decision{ .deny, .allow }) |decision| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var h: Hooking = .{ .log = .{ .a = a }, .decision = decision, .note = if (decision == .deny) "not here" else "\nseen it" };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true, .after = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "ch" }, .{ .ctx = &h, .f = Hooking.f });
        defer o.deinit();
        const next = try tok.decode(a, script.prompts.items[1]);
        try testing.expectEqual(decision == .allow, std.mem.indexOf(u8, next, "page for a") != null);
        try testing.expectEqual(decision == .allow, o.steps[0].ok);
        try testing.expect(std.mem.indexOf(u8, next, if (decision == .deny) "not here" else "seen it") != null);
        // a stopped call is asked about once, one that ran twice
        try testing.expectEqual(@as(usize, if (decision == .deny) 1 else 2), std.mem.count(u8, h.log.log.items, "\"type\":\"tool_hook\""));
    };
}

test "hooks server: a client that is lost while a hook is asked ends the wait at once, and the call does not run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    const Gone = struct {
        log: Events,
        asked: bool = false,
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            try Events.f(&d.log, ev);
            if (ev == .zinc and std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") != null) d.asked = true;
        }
        fn tick(ctx: *anyopaque) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            if (d.asked) return error.ClientDisconnected; // as http.checkConnection says it
        }
    };
    for ([_]bool{ false, true }) |parallel| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var g: Gone = .{ .log = .{ .a = a } };
        const t0 = @import("../operating_systems/os.zig").monoNs();
        try testing.expectError(error.ClientDisconnected, loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cg" }, .{ .ctx = &g, .f = Gone.f, .tick = Gone.tick }));
        try testing.expect((@import("../operating_systems/os.zig").monoNs() - t0) / std.time.ns_per_ms < 2000);
        try testing.expect(std.mem.indexOf(u8, g.log.log.items, "\"type\":\"tool_start\"") == null);
        const at = std.mem.indexOf(u8, g.log.log.items, "\"id\":\"").?;
        try testing.expect(!approvals.decide(std.mem.sliceTo(g.log.log.items[at + 6 ..], '"'), "cg", .allow)); // nothing waits
    }
}

test "hooks server: answer now while a hook is asked is no yes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    const Now = struct {
        flag: std.atomic.Value(bool) = .init(false),
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .zinc and std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") != null) d.flag.store(true, .release);
        }
    };
    var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
    var n: Now = .{};
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .hooks = .{ .before = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cn" }, .{ .ctx = &n, .f = Now.f, .answer_now = &n.flag });
    defer o.deinit();
    try testing.expect(!o.steps[0].ok);
}

test "hooks server: a client that stays and never answers, or cannot be asked, gets its call cancelled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    for ([_]bool{ false, true }) |parallel| for ([_]bool{ false, true }) |can_ask| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var log: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true, .wait_ms = 100 } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cq" }, .{ .ctx = &log, .f = Events.f, .can_ask = can_ask });
        defer o.deinit();
        try testing.expect(!o.steps[0].ok);
        try testing.expect(std.mem.indexOf(u8, try tok.decode(a, script.prompts.items[1]), "could not be asked") != null);
        try testing.expect(std.mem.indexOf(u8, log.log.items, "\"type\":\"tool_start\"") == null);
    };
}
