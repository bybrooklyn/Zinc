//! The one Models screen behind /model and /providers, as a user goes through it.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const Two = @import("who_test.zig").Two;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const says = rig.says;

const claudes =
    \\{"data":[{"id":"claude-opus-4-8","display_name":"Claude Opus 4.8","created_at":"2026-05-28T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000005","completion":"0.000025"}},
    \\{"id":"claude-opus-5-6","display_name":"Claude Opus 5.6","created_at":"2026-12-21T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000004","completion":"0.00002"}},
    \\{"id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5","created_at":"2026-10-07T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.0000001","completion":"0.0000005"}},
    \\{"id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5","created_at":"2025-10-15T00:00:00Z","max_input_tokens":200000}]}
;

fn anthropic(s: *Two) !void {
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    _ = try s.w.s.use("anthropic", .{ .id = "claude-opus-4-8", .name = "Claude Opus 4.8", .ctx = 1_000_000, .price = .{ .in = 5, .out = 25 } });
    try s.w.use(&s.g.r, "anthropic/claude-opus-4-8");
}

test "models screen: recent and providers first, typing finds a model, ctrl-a browses, an unset provider asks for its key there" {
    if (win or std.c.getenv("DEEPSEEK_API_KEY") != null) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes }});
    defer s.deinit();
    try anthropic(&s);
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "type to search");
    try has(s.asked.items, "RECENT");
    try has(s.asked.items, "›    Claude Opus 4.8");
    try has(s.asked.items, "answering now");
    try has(s.asked.items, "$5/$25");
    try has(s.asked.items, "1M");
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "NOT SET UP (");
    // typing finds a model of a set-up provider that is not recent
    s.press = &.{"haiku 5\r"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Claude Haiku 5.5 from Anthropic answers now.");
    // /providers opens the same screen
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "type to search");
    try has(s.asked.items, "RECENT");
    // down to the not-set-up row, enter browses, and DeepSeek asks for its key in the screen
    s.asked.clearRetainingCapacity();
    s.press = &.{ "\x1b[B\x1b[B\x1b[B\x1b[B\r", "deepseek\r", "\x1b" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "Add a provider");
    try has(s.asked.items, "Paste your DeepSeek key");
    try t.expect(s.w.s.d.provider("deepseek") == null);
}

// Anthropic's own streaming, as its model answers: 40,000 tokens were read, 1,000 written.
const long40000 = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40000,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"One.\"}}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1000}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const longAgain = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40000,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Two.\"}}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1000}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const summary = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40000,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"A summary of what matters, kept word for word here.\"}}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":20}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "models screen: switching in a long chat offers compacting on the old model first" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .path = "/v1/models", .kind = "application/json", .body = claudes, .stays = true },
        .{ .body = long40000 },
        .{ .body = longAgain },
        .{ .body = summary },
    });
    defer s.deinit();
    try anthropic(&s);
    try s.g.c.send("hi");
    // just switch: nothing is compacted
    s.press = &.{"2\r"};
    try t.expect(try s.g.c.line("/model claude-opus-5-6"));
    try has(s.g.out.written(), "Claude Opus 5.6 from Anthropic answers now.");
    try t.expect(std.mem.indexOf(u8, s.g.out.written(), "Shortened:") == null);
    // on the new model the chat is written there, and long there too
    try s.g.c.send("again");
    // compact first, on the model that has the chat, then switch
    s.press = &.{"1\r"};
    try t.expect(try s.g.c.line("/model claude-opus-4-8"));
    try has(s.g.out.written(), "Shortened:");
    try has(s.g.out.written(), "Claude Opus 4.8 from Anthropic answers now.");
    try t.expect(std.mem.eql(u8, s.w.now.load(.acquire).?.model.id, "claude-opus-4-8"));
}

test "/model: zinc, qwen and qwen4 name Zinc's own; a last force (or force alone) forces it" {
    const models = @import("models.zig");
    const Case = struct { arg: []const u8, own: bool, force: bool };
    for ([_]Case{
        .{ .arg = "zinc", .own = true, .force = false },
        .{ .arg = "Qwen4", .own = true, .force = false },
        .{ .arg = "qwen force", .own = true, .force = true },
        .{ .arg = "zinc force", .own = true, .force = true },
        .{ .arg = "QWEN4  FORCE", .own = true, .force = true },
        .{ .arg = "force", .own = true, .force = true },
        .{ .arg = "", .own = false, .force = false },
        .{ .arg = "big force", .own = false, .force = false },
        .{ .arg = "zinc now please", .own = false, .force = false },
        .{ .arg = "anthropic/claude-opus-4-8", .own = false, .force = false },
    }) |c| {
        const got = models.ownArg(c.arg);
        try t.expectEqual(c.own, got.own);
        try t.expectEqual(c.force, got.force);
    }
}

test "models screen: a provider whose key was refused says so, with enter to fix it" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .status = "401 Unauthorized", .body = "{}", .stays = true }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "at-x", .name = "Friend", .url = s.f.url("/v1"), .key = .stored });
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "Friend");
    try has(s.asked.items, "key not taken [enter to fix]");
}
