//! /providers and /model as a user goes through them, against a provider on this computer.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const Two = @import("who_test.zig").Two;
const rig = @import("coder_test.zig");
const has = rig.has;
const says = rig.says;
const panel = @import("panel.zig");
const signin = @import("signin.zig");
const oauth = @import("../providers/oauth.zig");
const wire = @import("../providers/wire.zig");

const two_models = "{\"data\":[{\"id\":\"small-1\",\"context_length\":32768},{\"id\":\"large-1\",\"context_length\":200000}]}";

test "models: an address that wants a key, a wrong one first; the key shows nowhere" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .path = "/v1/models", .status = "401 Unauthorized", .body = "{}" },
        .{ .path = "/v1/models", .status = "401 Unauthorized", .body = "{}" },
        .{ .path = "/v1/models", .kind = "application/json", .body = two_models },
        .{ .path = "/v1/chat/completions", .body = comptime says("Hello from large.") },
    });
    defer s.deinit();
    const url = s.f.url("");
    // the keys, then its models stand in the list, and one is found by a part of its name
    s.press = &.{ "\x1b[200~sk-WRONG-11\x1b[201~\r", "\x1b[200~sk-SECRET-77\x1b[201~\r", "large\r" };
    try t.expect(try s.g.c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/providers ", url, "/v1" })));
    try has(s.asked.items, "It does not take that key.");
    try has(s.asked.items, "is connected.");
    try has(s.g.out.written(), "large-1 from 127.0.0.1:");
    try s.g.c.send("hi");
    try has(s.g.out.written(), "Hello from large.");
    try has(s.f.seen.items[3].head, "Bearer sk-SECRET-77");
    const a = s.g.ar.allocator();
    for ([_][]const u8{ s.g.out.written(), s.asked.items, try std.Io.Dir.cwd().readFileAlloc(io, s.w.s.file, a, .limited(1 << 20)), try s.g.c.convo.toJson(a), s.f.seen.items[3].body }) |x| try t.expect(std.mem.indexOf(u8, x, "SECRET") == null);
    // its own row leads to its key: gone, and back in the list with a word about it
    s.asked.clearRetainingCapacity();
    s.press = &.{ "127\r", "2" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "Its key goes, too.");
    try has(s.asked.items, "Give it another key");
    try has(s.asked.items, "is removed. Zinc's own model answers again.");
    try t.expect(s.w.now.load(.acquire) == null and s.w.s.d.providers.len == 0);
    try t.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(io, s.w.keys.file, a, .limited(1 << 20)), "SECRET") == null);
}

test "models: a bare address finds its /v1; who helps Qwen, and how, is set in the same place" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .kind = "application/json", .body = "{\"data\":[{\"id\":\"only\",\"max_model_len\":9000}]}" }});
    defer s.deinit();
    s.press = &.{ "stuck\r", "by itself\r", "only\r" }; // then back, and back
    try t.expect(try s.g.c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/providers ", s.f.url("") })));
    try has(s.asked.items, "nobody helps yet"); // (one on this computer is not taken by itself)
    try has(s.asked.items, "ask only, by itself");
    try t.expect(std.mem.endsWith(u8, s.w.s.d.providers[0].url, "/v1") and s.w.helper().?.model.ctx == 9000 and s.w.s.d.advice == .yes);
    try has(s.g.r.project, "\"name\":\"advice\"");
    try t.expect(s.w.now.load(.acquire) == null); // Zinc's own answers as before
}

const claudes =
    \\{"data":[{"id":"claude-opus-4-8","display_name":"Claude Opus 4.8","created_at":"2026-05-28T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000005","completion":"0.000025"}},
    \\{"id":"claude-opus-5-6","display_name":"Claude Opus 5.6","created_at":"2026-12-21T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000004","completion":"0.00002"}},
    \\{"id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5","created_at":"2026-10-07T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.0000001","completion":"0.0000005"}},
    \\{"id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5","created_at":"2025-10-15T00:00:00Z","max_input_tokens":200000}]}
;

test "models: grouped by who runs them, the newest of each family in front, with what they cost" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    s.w.paid("anthropic/claude-opus-5-6", "", 1.21);
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items,
        \\  On this computer
        \\›   Qwen4                       free and private   answers now
        \\
        \\  Anthropic                     $1.21 today
        \\    Claude Opus 5.6             Long coding work and hard questions
        \\    Claude Haiku 5.5            Quick answers, searching, small jobs
        \\    2 older models
        \\
        \\  Connect another
    );
    try has(s.asked.items, "OpenRouter, ChatGPT, OpenAI and ");
    try has(s.asked.items, "When Qwen gets stuck");
    // an old one is found all the same, and the dot goes with who answers
    s.press = &.{"opus 4\r"};
    try t.expect(try s.g.c.line("/providers"));
    try has(s.g.out.written(), "Claude Opus 4.8 from Anthropic answers now.");
    s.asked.clearRetainingCapacity();
    s.press = &.{};
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "›   Claude Opus 4.8             Long coding work and hard questions   answers now");
    try has(s.asked.items, "1 older model\n");
    try t.expectEqual(@as(usize, 1), s.f.seen.items.len); // asked once
}

test "models: what is known stands at once, a slow provider says so and nobody waits for it" {
    if (win) return error.SkipZigTest;
    const lists = @import("lists.zig");
    const libc = @import("../../sys/pc.zig").c;
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .kind = "application/json", .body = claudes }, .{ .kind = "application/json", .body = two_models } });
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    try t.expect(try s.g.c.line("/model")); // it answers, and what it has is kept
    // a server that takes the call and says nothing
    const mute = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(mute);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try t.expectEqual(0, libc.bind(mute, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    try t.expectEqual(0, libc.listen(mute, 4));
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(mute, @ptrCast(&addr), &len);
    s.w.unlist("anthropic");
    try s.w.s.connect(.{ .id = "anthropic", .url = try std.fmt.allocPrint(s.g.ar.allocator(), "http://127.0.0.1:{d}/v1", .{std.mem.bigToNative(u16, addr.port)}), .format = .messages });
    s.slow = true;
    s.asked.clearRetainingCapacity();
    const t0 = wire.ms(io);
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "asking");
    lists.patience_ms = 0;
    defer lists.patience_ms = 3000;
    s.press = &.{"opus 5\r"}; // and it can be picked all the same
    try t.expect(try s.g.c.line("/model"));
    try t.expect(wire.ms(io) - t0 < 2000);
    try has(s.asked.items, "no answer yet");
    try has(s.asked.items, "Claude Opus 5.6");
    try has(s.g.out.written(), "Claude Opus 5.6 from Anthropic answers now.");
}

test "models: Tab puts a model on top, for every provider, and takes it down again" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes, .stays = true }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    s.press = &.{"haiku"}; // (a search first: the mark is on the newest)
    try t.expect(try s.g.c.line("/model"));
    s.press = &.{"haiku\t"};
    try t.expect(try s.g.c.line("/model"));
    try t.expectEqualStrings("claude-haiku-5-5", s.w.s.d.favorites[0].model.id);
    s.asked.clearRetainingCapacity();
    s.press = &.{};
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items,
        \\  Favorites
        \\    Claude Haiku 5.5            Quick answers, searching, small jobs
        \\
        \\  On this computer
        \\›   Qwen4                       free and private   answers now
        \\
        \\  Anthropic
        \\    Claude Opus 5.6             Long coding work and hard questions
        \\    2 older models
    );
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s.asked.items, "Claude Haiku 5.5")); // it stands there once
    // it is picked there as anywhere, and what is said of it stands under the list
    s.press = &.{"\x1b[A\r"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Claude Haiku 5.5 from Anthropic answers now.");
    s.press = &.{"\t"};
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "›   Claude Haiku 5.5            Quick answers, searching, small jobs   answers now");
    try has(s.asked.items, "  Claude Haiku 5.5 from Anthropic\n  Context     1M tokens\n  Price       $0.10 in, $0.50 out for a million tokens\n");
    try t.expectEqual(@as(usize, 0), s.w.s.d.favorites.len);
}

test "models: a smaller model of the same provider is offered for subagents that only search" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes, .stays = true }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    try t.expect(try s.g.c.line("/model Claude Haiku 5.5"));
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model")); // nothing is smaller than this one
    try t.expect(std.mem.indexOf(u8, s.asked.items, "Subagents") == null);
    try t.expect(try s.g.c.line("/model Claude Opus 5.6"));
    s.asked.clearRetainingCapacity();
    s.press = &.{ "subagents\r", "\x1b[B\r" };
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "Subagents that only search");
    try has(s.asked.items, "A smaller model costs less and may find less. Claude Opus 5.6 still decides what it gets.");
    try has(s.asked.items, "›   Claude Opus 5.6             $4 in, $20 out   now");
    try has(s.asked.items, "    Claude Haiku 5.5            $0.10 in, $0.50 out");
    try has(s.asked.items, "Subagents that only search go to Claude Haiku 5.5 now.");
    try t.expectEqualStrings("anthropic/claude-haiku-5-5", s.w.s.d.scout.?);
    try t.expectEqualStrings("anthropic/claude-opus-5-6", s.w.s.d.main.?);
    s.press = &.{ "subagents\r", "\x1b[A\r" };
    try t.expect(try s.g.c.line("/model"));
    try t.expect(s.w.s.d.scout == null);
}

test "models: what cannot be is said where it was asked for, and the list stays" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{});
    defer s.deinit();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(s.g.ar.allocator(), &.{ s.w.data, "config.json" }), .data = "{\"port\":1}" }); // no server of somebody else's
    s.w.zinc = false;
    s.w.home.name = "";
    s.press = &.{ "qwen\r", "connect\r", "kimi\x1b", "zz\r" };
    try t.expect(try s.g.c.line("/providers nowhere"));
    try has(s.asked.items, "Zinc does not know nowhere.");
    try has(s.asked.items, "not here yet, 42 GB");
    try has(s.asked.items, "Qwen4 35B is not on this computer yet. To get it leave zinc and run zn setup");
    try has(s.asked.items, "Connecting one lets Zinc send it this chat");
    try has(s.asked.items, " more, type to search");
    try has(s.asked.items, "Any server that speaks like OpenAI or Anthropic");
    try t.expect(std.mem.indexOf(u8, s.asked.items, "Moonshot") == null); // (folded, and found all the same)
    try t.expect(std.mem.indexOf(u8, s.asked.items, "When Qwen gets stuck") == null); // it cannot run here
}

test "providers: the browser brings OpenRouter's key without a paste" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/api/v1/auth/keys", .kind = "application/json", .body = "{\"key\":\"sk-or-v1-made\"}" }});
    defer s.deinit();
    s.w.openrouter = s.f.url("");
    if (@import("term.zig").far()) return error.SkipZigTest; // (over ssh there is no door)
    const Browser = struct {
        s: *Two,
        fn show(ctx: *anyopaque, p: *panel.Panel) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.visit() catch unreachable;
            for (0..200) |_| {
                if (p.gone.?.load(.acquire)) break;
                @import("../providers/fake.zig").nap(10);
            }
            p.state = .closed;
        }
        fn visit(b: *@This()) !void {
            const a = b.s.g.ar.allocator();
            // what the page would do: back to the address it was given
            const out = try std.mem.replaceOwned(u8, a, b.s.g.out.written(), "\n", "");
            const at = std.mem.indexOf(u8, out, "https://openrouter.ai/auth?").?;
            const url = out[at .. std.mem.indexOfAnyPos(u8, out, at, " \x1b") orelse out.len];
            const back = (try oauth.param(a, url, "callback_url")).?;
            const state = (try oauth.param(a, url, "state")).?;
            _ = try b.s.w.wire.fetch(a, .{ .method = .GET, .url = try std.fmt.allocPrint(a, "{s}?code=c-9&state={s}", .{ back, state }) });
        }
    };
    var b: Browser = .{ .s = &s };
    const key = try signin.openRouter(&s.g.c, &s.w, s.g.ar.allocator(), .{ .ctx = @as(*anyopaque, &b), .f = Browser.show });
    try t.expectEqualStrings("sk-or-v1-made", key.?);
    try has(s.f.seen.items[0].body, "\"code\":\"c-9\"");
}
