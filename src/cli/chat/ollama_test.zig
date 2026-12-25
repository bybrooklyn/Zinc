//! Ollama's own models and those it passes on to its cloud: the second kind is far away in all
//! that Zinc does with it.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const rig = @import("coder_test.zig");
const has = rig.has;
const Two = @import("who_test.zig").Two;
const fake = @import("../providers/fake.zig");

const names = "{\"object\":\"list\",\"data\":[{\"id\":\"gemma4:31b\",\"object\":\"model\",\"created\":1},{\"id\":\"glm-5.2:cloud\"},{\"id\":\"mine:latest\"}]}";
const tags =
    \\{"models":[{"name":"gemma4:31b","model":"gemma4:31b","size":19872345678},
    \\{"name":"glm-5.2:cloud","remote_model":"glm-5.2","remote_host":"https://ollama.com:443","size":380},
    \\{"name":"mine:latest","remote_model":"glm-5.2","remote_host":"https://ollama.com:443","size":381}]}
;
const lists = [_]fake.Answer{
    .{ .path = "/v1/models", .kind = "application/json", .body = names, .stays = true },
    .{ .path = "/api/tags", .kind = "application/json", .body = tags, .stays = true },
};

/// How many requests carried something of a chat.
fn sent(s: *const Two) usize {
    var n: usize = 0;
    for (s.f.seen.items) |x| n += @intFromBool(std.mem.startsWith(u8, x.head, "POST /v1/"));
    return n;
}

test "ollama: what runs in its cloud stands apart, is asked about once, and gets no login" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &(lists ++ .{fake.Answer{ .path = "/chat/completions", .body = comptime rig.says("Hi."), .stays = true }}));
    defer s.deinit();
    try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1") });
    s.press = &.{ "glm\r", "\x1b[B\r" }; // No
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "  Ollama Cloud    ");
    try has(s.asked.items, "    runs at Ollama, not on this computer\n");
    const here = std.mem.indexOf(u8, s.asked.items, "gemma4:31b").?;
    const there = std.mem.indexOf(u8, s.asked.items, "Ollama Cloud").?;
    try t.expect(here < there and there < std.mem.indexOf(u8, s.asked.items, "glm-5.2:cloud").? and there < std.mem.indexOf(u8, s.asked.items, "mine:latest").?);
    try has(s.asked.items, "glm-5.2:cloud runs at Ollama, not on this computer. Use it?");
    try has(s.asked.items, "Zinc sends it this chat and the code it reads.");
    try t.expect(s.w.s.d.main == null and !s.w.s.d.providers[0].passes);
    s.press = &.{ "glm\r", "\r" }; // Yes
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "glm-5.2:cloud from Ollama answers now. This chat goes to it, and what it reads of the project.");
    try t.expect(s.w.s.d.providers[0].passes and s.w.now.load(.acquire).?.far());
    try s.g.tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "API_KEY=zebra-zebra-77\n" });
    try s.g.c.send("mine is zebra-zebra-77");
    try t.expectEqual(@as(usize, 1), sent(&s));
    const body = s.f.seen.items[s.f.seen.items.len - 1].body;
    try has(body, "[held back: a login]");
    try t.expect(std.mem.indexOf(u8, body, "zebra-zebra") == null);
    // the other one needs no second yes; the one that runs here is as near as it was
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model mine:latest"));
    try t.expect(try s.g.c.line("/model gemma4:31b"));
    try t.expectEqualStrings("", s.asked.items);
    try t.expect(!s.w.now.load(.acquire).?.far());
    try has(s.g.out.written(), "gemma4:31b from Ollama answers now.\n");
    try s.g.c.send("mine is zebra-zebra-77");
    try has(s.f.seen.items[s.f.seen.items.len - 1].body, "zebra-zebra-77");
    // and it helps Zinc's own model only because it is far and allowed
    try t.expectEqualStrings("mine:latest", s.w.helps().?.model.id);
}

test "ollama: how long a context is and how large a model is on this computer come from Ollama itself" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &(lists ++ .{
        fake.Answer{ .path = "/api/show", .kind = "application/json", .stays = true, .body = "{\"capabilities\":[\"completion\",\"tools\",\"vision\"],\"model_info\":{\"general.architecture\":\"gemma4\",\"gemma4.context_length\":131072,\"gemma4.vision.context_length\":9}}" },
        fake.Answer{ .path = "/api/ps", .kind = "application/json", .stays = true, .body = "{\"models\":[{\"name\":\"gemma4:31b\",\"context_length\":4096}]}" },
    }));
    defer s.deinit();
    try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1"), .passes = true });
    try t.expect(try s.g.c.line("/model"));
    s.w.zinc = false; // nobody answers: the mark is at the first model that can
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "›   gemma4:31b                  Chat and small jobs\n");
    try has(s.asked.items, "  gemma4:31b from Ollama\n  Context     128K tokens, 4K of them here, reads pictures\n  Size        19.9 GB\n  Ollama gives gemma4:31b 4K tokens, too few for work on files.");
    s.w.zinc = true;
    // the chat counts with what the model really has here, which is less, and in the cloud with all of it
    try t.expect(try s.g.c.line("/model gemma4:31b"));
    try t.expect(s.g.r.n_ctx == 4096 and s.g.r.vision);
    try t.expect(try s.g.c.line("/model glm-5.2:cloud"));
    try t.expectEqual(@as(usize, 131072), s.g.r.n_ctx);
}

test "ollama: a model that gets little context says so once, and nothing is sent that Ollama would cut" {
    if (win) return error.SkipZigTest;
    const J = "application/json";
    for ([_]bool{ false, true }) |tiny| {
        var s: Two = undefined;
        try s.init(&.{}, &(lists ++ .{
            fake.Answer{ .path = "/api/ps", .kind = J, .body = "{\"models\":[]}" }, // for the list,
            fake.Answer{ .path = "/api/ps", .kind = J, .body = "{\"models\":[]}" }, // and as it is picked: it is loaded then
            fake.Answer{ .path = "/api/generate", .kind = J, .body = "{\"done\":true}", .stays = true },
            fake.Answer{ .path = "/api/ps", .kind = J, .stays = true, .body = if (tiny) "{\"models\":[{\"name\":\"gemma4:31b\",\"context_length\":1024}]}" else "{\"models\":[{\"name\":\"gemma4:31b\",\"context_length\":12288}]}" },
            fake.Answer{ .path = "/chat/completions", .body = comptime rig.says("Hi."), .stays = true },
        }));
        defer s.deinit();
        try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1") });
        try t.expect(try s.g.c.line("/model gemma4:31b"));
        const say = if (tiny) "Ollama gives gemma4:31b 1K tokens, too few for work on files. OLLAMA_CONTEXT_LENGTH=65536 ollama serve gives it more" else "Ollama gives gemma4:31b 12K tokens, too few for work on files.";
        try has(s.g.out.written(), say);
        try t.expectEqual(@as(usize, if (tiny) 1024 else 12288), s.g.r.n_ctx);
        s.g.c.send("hello") catch {};
        try t.expectEqual(@as(usize, if (tiny) 0 else 1), sent(&s));
        try t.expectEqual(@as(usize, if (tiny) 2 else 1), std.mem.count(u8, s.g.out.written(), "too few for work on files"));
        if (tiny) continue;
        s.g.c.send("a long one " ++ &@as([60_000]u8, @splat('y'))) catch {};
        try t.expectEqual(@as(usize, 1), sent(&s));
        try has(s.g.out.written(), "This chat is longer than what Ollama gives gemma4:31b here. /compact makes room, /clear starts a new one.");
    }
}

test "ollama: one that only makes vectors is not in the list" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &(lists ++ .{fake.Answer{ .path = "/api/show", .kind = "application/json", .stays = true, .body = "{\"capabilities\":[\"embedding\"]}" }}));
    defer s.deinit();
    try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1") });
    try t.expect(try s.g.c.line("/model"));
    try t.expect(std.mem.indexOf(u8, s.asked.items, "gemma4:31b") == null);
}

test "ollama: the mark stands at the model that answers from the first moment, also while Ollama is slow, or gone" {
    if (win) return error.SkipZigTest;
    for ([_]bool{ true, false }) |slow| {
        var s: Two = undefined;
        try s.init(&.{}, if (slow) &.{.{ .hang = true, .stays = true }} else &.{.{ .status = "500 No", .stays = true }});
        defer s.deinit();
        try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1"), .passes = true });
        _ = try s.w.s.use("ollama", .{ .id = "gemma4:31b" });
        try s.w.use(&s.g.r, "ollama/gemma4:31b");
        s.slow = slow;
        try t.expect(try s.g.c.line("/model"));
        try has(s.asked.items, if (slow) "›   gemma4:31b                  Chat and small jobs   answers now" else "›   Ollama                      does not answer");
    }
}

test "ollama: a model that was picked before Zinc knew where it runs gets nothing until the user says yes" {
    if (win) return error.SkipZigTest;
    for ([_][]const u8{ "mine:latest", "glm-5.2:cloud" }) |id| {
        var s: Two = undefined;
        try s.init(&.{}, &(lists ++ .{fake.Answer{ .body = comptime rig.says("Hi."), .stays = true }}));
        defer s.deinit();
        try s.w.s.connect(.{ .id = "ollama", .url = s.f.url("/v1") });
        _ = try s.w.s.use("ollama", .{ .id = id }); // as it was stored: nothing of a host
        var b: [80]u8 = undefined;
        try s.w.use(&s.g.r, try std.fmt.bufPrint(&b, "ollama/{s}", .{id}));
        try t.expect(s.w.helps() == null); // nor is it asked for help
        try s.g.c.changed();
        s.g.c.send("hello") catch {};
        try t.expectEqual(@as(usize, 0), sent(&s));
        try has(s.g.out.written(), " runs at Ollama, not on this computer. Pick it in /model to let it have this chat.");
    }
}
