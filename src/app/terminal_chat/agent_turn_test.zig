//! Tests of agent_turn.zig.
const std = @import("std");
const loop = @import("../../agent_tools/loop.zig");
const tools_settings = @import("../../agent_tools/permissions/settings.zig");
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const tools_mod = @import("../../agent_tools/tools.zig");
const conv_mod = @import("convo.zig");
const turn = @import("turn.zig");
const agent_turn = @import("agent_turn.zig");
const Agent = agent_turn.Agent;
const convNonce = agent_turn.convNonce;
const StopSink = agent_turn.StopSink;
const stepParams = agent_turn.stepParams;
const Gen = agent_turn.Gen;
const Live = agent_turn.Live;

test "allowed tools filter the registry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tools_mod.tool.Registry = .{ .gpa = std.testing.allocator };
    defer reg.deinit();
    const T = struct {
        fn call(_: *const tools_mod.tool.Tool, _: *tools_mod.tool.Ctx, _: std.json.ObjectMap) anyerror!tools_mod.tool.Result {
            return .{ .text = "x" };
        }
    };
    try reg.add(.{ .name = "read_file", .description = "r", .schema = "{}", .call = T.call });
    try reg.add(.{ .name = "run_code", .description = "c", .schema = "{}", .call = T.call });
    // build a fake engine-free Agent just for the filter via a dummy session-free path:
    // allowedName does not touch the engine.
    var ag: Agent = .{ .gpa = a, .io = std.testing.io, .eng = undefined, .reg = &reg, .tenv = .{}, .allowed = &.{"run_code"} };
    try std.testing.expect(!ag.allowedName("read_file"));
    try std.testing.expect(ag.allowedName("run_code"));
    ag.allowed = null;
    try std.testing.expect(ag.allowedName("read_file"));
}

test "approval mode: the setting decides, --allowed-tools is the explicit approval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tools_mod.tool.Registry = .{ .gpa = std.testing.allocator };
    defer reg.deinit();
    const T = struct {
        fn call(_: *const tools_mod.tool.Tool, _: *tools_mod.tool.Ctx, _: std.json.ObjectMap) anyerror!tools_mod.tool.Result {
            return .{ .text = "x" };
        }
    };
    try reg.add(.{ .name = "read_file", .description = "r", .schema = "{}", .call = T.call });
    // engine-free: loopEnv reads only allowed/pin/approval_mode and the setting
    var ag: Agent = .{ .gpa = a, .io = std.testing.io, .eng = undefined, .reg = &reg, .tenv = .{}, .eng_is_stub = true };
    const gen: Gen = .{ .a = &ag, .run_arena = a, .tools = &.{}, .thinking = false };
    var gen_mut = gen;
    const no_tools: std.json.Value = .{ .array = .init(a) };
    // no list, no pin: the saved setting (default auto) decides
    try std.testing.expectEqual(tools_settings.get().mode, ag.loopEnv(a, &gen_mut, no_tools, 8).mode);
    // pinned manual: honoured over the setting
    ag.approval_mode = .manual;
    ag.pin_mode = true;
    try std.testing.expectEqual(tools_settings.Mode.manual, ag.loopEnv(a, &gen_mut, no_tools, 8).mode);
    // --allowed-tools given: the explicit approval list for -p, so auto even
    // when the setting (pinned here) is manual
    ag.allowed = &.{"read_file"};
    try std.testing.expectEqual(tools_settings.Mode.auto, ag.loopEnv(a, &gen_mut, no_tools, 8).mode);
}

test "prepare frees the previous last_images (#5)" {
    // the real prepare on the tiny tokenizer (no image: expandImages returns
    // empty): a previous gpa-owned last_images must be freed, or the testing
    // allocator reports the leak at test end. Without the free in prepare
    // this test's allocator accounting fails.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // a stub engine: tok/ascii_only only (prepare returns before expandImages
    // when there are no images, and expandImages itself needs no vision here)
    var tok = try @import("chat_test.zig").tinyTokenizer(a);
    defer tok.deinit();
    var eng: turn.Engine = .{ .gpa = gpa, .session = undefined, .tok = &tok };
    defer eng.deinit();
    const Image = @import("../../engine/chats/session.zig").Image;
    const imgs = try gpa.alloc(Image, 1);
    imgs[0] = .{ .start = 1, .h = 1, .w = 1, .emb = &.{}, .hash = 7 };
    eng.last_images = imgs;
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    var ag: Agent = .{ .gpa = gpa, .io = std.testing.io, .eng = &eng, .reg = &reg, .tenv = .{} };
    var convo = conv_mod.Convo.init(gpa);
    defer convo.deinit();
    try convo.add(.{ .role = .user, .content = "hi" });
    _ = try ag.prepare(a, &convo, &.{});
    // prepare replaced last_images with a fresh empty copy; the old one is
    // freed by prepare, the new one by eng.deinit above
    try std.testing.expectEqual(@as(usize, 0), eng.last_images.len);
}

test "B7: Agent.conversation names the loop workspace instead of a nonce" {
    // Scripted generator (chat_test.zig's pattern) driving the real loop
    // with conversation="c1": the run_code handler must see "c1".
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tok = try @import("chat_test.zig").tinyTokenizer(a);
    defer tok.deinit();
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    const Rec = struct {
        var seen: []const u8 = "";
        fn call(_: *const tools_mod.tool.Tool, c: *tools_mod.tool.Ctx, args: std.json.ObjectMap) anyerror!tools_mod.tool.Result {
            _ = args;
            seen = c.arena.dupe(u8, c.conversation) catch c.conversation;
            return .{ .text = "ok", .summary = "Ran" };
        }
    };
    try reg.add(.{ .name = "run_code", .description = "run", .schema = "{}", .call = Rec.call });
    // The choice runMax makes (conversation ?? nonce), then the loop with it.
    const ag_dummy: Agent = .{ .gpa = gpa, .io = std.testing.io, .eng = undefined, .reg = &reg, .tenv = .{}, .conversation = "c1" };
    const conv_id: []const u8 = if (ag_dummy.conversation) |cid| cid else try std.fmt.allocPrint(a, "chat-{x:0>12}", .{convNonce()});
    const Script = struct {
        tok: *const @import("../../engine/tokenizer/bpe.zig").Tokenizer,
        replies: []const []const u8,
        n: usize = 0,
        fn step(ctx: *anyopaque, alloc: std.mem.Allocator, prompt: []const u32, _: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
            _ = prompt;
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const text = s.replies[@min(s.n, s.replies.len - 1)];
            s.n += 1;
            var calls: std.ArrayList([]const u8) = .empty;
            var rest = text;
            while (std.mem.indexOf(u8, rest, "<tool_call>")) |at| {
                const end = std.mem.indexOf(u8, rest, "</tool_call>").?;
                try calls.append(alloc, rest[at + "<tool_call>".len .. end]);
                rest = rest[end + "</tool_call>".len ..];
            }
            if (std.mem.indexOf(u8, text, "<tool_call>") != 0) try sink.send(.{ .content = std.mem.sliceTo(text, '<') });
            return .{ .ids = try s.tok.encode(alloc, text), .calls = calls.items };
        }
    };
    const Sink = struct {
        fn f(_: *anyopaque, _: loop.Event) anyerror!void {}
    };
    var sink: Sink = .{};
    var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>\n<function=run_code>\n<parameter=code>\nprint(1)\n</parameter>\n</function>\n</tool_call>", "done" } };
    const tenv: tools_mod.tool.Env = .{};
    var o: loop.Outcome = .{ .arena = .init(gpa) };
    defer o.deinit();
    const prompt = try tok.encode(a, "run it");
    try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 8 }, .{ .prompt = prompt, .thinking = false, .conversation = conv_id }, .{ .ctx = &sink, .f = Sink.f });
    try std.testing.expectEqualStrings("c1", Rec.seen);
    try std.testing.expectEqual(@as(usize, 1), o.steps.len);
}

test "a </think> in one step leaves the next step's decoder in thinking" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tok = try @import("chat_test.zig").tinyTokenizer(a);
    defer tok.deinit();
    var eng: turn.Engine = .{ .gpa = gpa, .session = undefined, .tok = &tok };
    defer eng.deinit();
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    var ag: Agent = .{ .gpa = gpa, .io = std.testing.io, .eng = &eng, .reg = &reg, .tenv = .{} };
    var g: Gen = .{ .a = &ag, .run_arena = a, .tools = &.{}, .thinking = true };
    const Sink = struct {
        reasoning: usize = 0,
        content: usize = 0,
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (ev) {
                .reasoning => s.reasoning += 1,
                .content => s.content += 1,
                else => {},
            }
        }
    };
    var sk: Sink = .{};
    const sink: loop.Sink = .{ .ctx = &sk, .f = Sink.f };
    var step1: Live = .{ .g = &g, .a = a, .thinking = g.thinking, .dec = .initWithThinking(a, g.thinking), .sink = sink };
    defer step1.dec.deinit();
    defer step1.ids.deinit(gpa);
    defer step1.think.deinit(gpa);
    defer step1.out.deinit(gpa);
    try step1.onToken('h');
    try step1.onToken(203); // </think>
    try std.testing.expect(!step1.thinking);
    try std.testing.expect(g.thinking);
    // step 2 starts from the turn's flag: its reasoning is reasoning
    var step2: Live = .{ .g = &g, .a = a, .thinking = g.thinking, .dec = .initWithThinking(a, g.thinking), .sink = sink };
    defer step2.dec.deinit();
    defer step2.ids.deinit(gpa);
    defer step2.think.deinit(gpa);
    defer step2.out.deinit(gpa);
    sk = .{};
    try step2.onToken('h');
    try step2.dec.flush(&step2, Live.onEvent);
    try std.testing.expectEqual(@as(usize, 1), step2.reasoning);
    try std.testing.expect(sk.reasoning > 0 and sk.content == 0);
}

test "a tool step samples with the mode defaults when nothing was configured" {
    const p = stepParams(.{}, true, true);
    try std.testing.expectEqual(@as(f32, 1.0), p.temperature);
    try std.testing.expectEqual(@as(f32, 0.0), p.presence_penalty);
    var given: sampler.SampleParams = .{ .temperature = 0.2 };
    given.given = sampler.SampleParams.given_temperature;
    try std.testing.expectEqual(@as(f32, 0.2), stepParams(given, false, true).temperature);
}

test "the Agent's stop hook reaches the loop through the sink" {
    const T = struct {
        var stop = false;
        fn want(_: *anyopaque) bool {
            return stop;
        }
        fn ev(_: *anyopaque, _: loop.Event) anyerror!void {}
    };
    var reg: tools_mod.tool.Registry = .{ .gpa = std.testing.allocator };
    defer reg.deinit();
    var dummy: u8 = 0;
    var ag: Agent = .{ .gpa = std.testing.allocator, .io = std.testing.io, .eng = undefined, .reg = &reg, .tenv = .{}, .stop_requested = T.want };
    var ss: StopSink = .{ .inner = .{ .ctx = &dummy, .f = T.ev, .can_ask = false }, .a = &ag };
    const sk = ss.sink();
    try std.testing.expect(!sk.can_ask);
    try std.testing.expect(!sk.isStopped());
    T.stop = true;
    defer T.stop = false;
    try std.testing.expect(sk.isStopped());
}

test "offered keeps registration order and applies the allowed list" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    const T = struct {
        fn call(_: *const tools_mod.tool.Tool, _: *tools_mod.tool.Ctx, _: std.json.ObjectMap) anyerror!tools_mod.tool.Result {
            return .{ .text = "x" };
        }
    };
    // registered out of alphabetical order on purpose
    try reg.add(.{ .name = "zebra", .description = "z", .schema = "{}", .call = T.call });
    try reg.add(.{ .name = "apple", .description = "a", .schema = "{}", .call = T.call });
    try reg.add(.{ .name = "mango", .description = "m", .schema = "{}", .call = T.call });
    var ag: Agent = .{ .gpa = a, .io = std.testing.io, .eng = undefined, .reg = &reg, .tenv = .{} };
    const nameOf = struct {
        fn f(v: std.json.Value) []const u8 {
            return v.object.get("function").?.object.get("name").?.string;
        }
    };
    // no list: everything, in registration order
    var v = try ag.offered(a);
    try std.testing.expectEqual(@as(usize, 3), v.len);
    try std.testing.expectEqualStrings("zebra", nameOf.f(v[0]));
    try std.testing.expectEqualStrings("apple", nameOf.f(v[1]));
    try std.testing.expectEqualStrings("mango", nameOf.f(v[2]));
    // a list filters but never reorders (order follows the registry, not the list)
    ag.allowed = &.{ "mango", "zebra" };
    v = try ag.offered(a);
    try std.testing.expectEqual(@as(usize, 2), v.len);
    try std.testing.expectEqualStrings("zebra", nameOf.f(v[0]));
    try std.testing.expectEqualStrings("mango", nameOf.f(v[1]));
    // an empty list offers nothing; a list of unknown names offers nothing
    ag.allowed = &.{};
    try std.testing.expectEqual(@as(usize, 0), (try ag.offered(a)).len);
    ag.allowed = &.{"nope"};
    try std.testing.expectEqual(@as(usize, 0), (try ag.offered(a)).len);
    // wantStop: no hook means never stopped
    try std.testing.expect(!ag.wantStop());
}
