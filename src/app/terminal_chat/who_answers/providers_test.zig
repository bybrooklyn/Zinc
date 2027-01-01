//! /providers and /model as a user goes through them, against a provider on this computer.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const Two = @import("who_test.zig").Two;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const says = rig.says;
const panel = @import("../screen/panel.zig");
const signin = @import("signin.zig");
const oauth = @import("../../other_ai_providers/sign_in/oauth.zig");
const wire = @import("../../other_ai_providers/connection/wire.zig");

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
    // its row in YOUR PROVIDERS leads, with Tab, to its key: gone, and back in the list with a word about it
    s.asked.clearRetainingCapacity();
    s.press = &.{ "\x1b[B\x1b[B\t", "2\r" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "type to search");
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "ready");
    try has(s.asked.items, "Its key goes, too.");
    try has(s.asked.items, "Give it another key");
    try has(s.asked.items, "is removed. Zinc's own model answers again.");
    try t.expect(s.w.now.load(.acquire) == null and s.w.s.d.providers.len == 0);
    try t.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(io, s.w.keys.file, a, .limited(1 << 20)), "SECRET") == null);
}

test "models: a bare address finds its /v1, and its models stand first then" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .kind = "application/json", .body = "{\"data\":[{\"id\":\"only\",\"max_model_len\":9000}]}" }});
    defer s.deinit();
    try t.expect(try s.g.c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/providers ", s.f.url("") })));
    try has(s.asked.items, "is connected.");
    try has(s.asked.items, "› only");
    try has(s.asked.items, "9K");
    try t.expect(std.mem.endsWith(u8, s.w.s.d.providers[0].url, "/v1") and s.w.helps() == null); // (one on this computer does not help by itself)
}

const claudes =
    \\{"data":[{"id":"claude-opus-4-8","display_name":"Claude Opus 4.8","created_at":"2026-05-28T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000005","completion":"0.000025"}},
    \\{"id":"claude-opus-5-6","display_name":"Claude Opus 5.6","created_at":"2026-12-21T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.000004","completion":"0.00002"}},
    \\{"id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5","created_at":"2026-10-07T00:00:00Z","max_input_tokens":1000000,"pricing":{"prompt":"0.0000001","completion":"0.0000005"}},
    \\{"id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5","created_at":"2025-10-15T00:00:00Z","max_input_tokens":200000}]}
;

test "models: recent first, typing finds the rest; a model's price and context stand in its row" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "type to search");
    try has(s.asked.items, "RECENT");
    try has(s.asked.items, "›    Qwen4");
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "NOT SET UP (");
    try has(s.asked.items, "Anthropic");
    try has(s.asked.items, "  Thinking   auto  off  low  medium  high  xhigh  max\n");
    try has(s.asked.items, "  64K tokens of context, free\n");
    try has(s.asked.items, "tab details");
    // one that is not recent is found by typing its name
    s.press = &.{"opus 4\r"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Claude Opus 4.8 from Anthropic answers now.");
    s.press = &.{"opus 5\r"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Claude Opus 5.6 from Anthropic answers now.");
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "›    Claude Opus 5.6");
    try has(s.asked.items, "$5/$25");
    try has(s.asked.items, "$4/$20");
    try has(s.asked.items, "1M");
    try has(s.asked.items, "  1M tokens of context, $4 in and $20 out for a million\n");
    try t.expectEqual(@as(usize, 1), s.f.seen.items.len); // asked once
}

test "models: favorites stand in RECENT and who answers is marked; a gone one is not offered" {
    if (win) return error.SkipZigTest;
    const many = "{\"data\":[{\"id\":\"a-1\"},{\"id\":\"b-1\"},{\"id\":\"c-1\"},{\"id\":\"d-1\"},{\"id\":\"e-1\"},{\"id\":\"f-1\"},{\"id\":\"g-1\"}]}";
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .path = "/a/v1/models", .kind = "application/json", .body = many }, .{ .path = "/b/v1/models", .kind = "application/json", .body = "{\"data\":[{\"id\":\"z-1\"}]}" } });
    defer s.deinit();
    try s.w.s.connect(.{ .id = "at-a", .name = "A", .url = s.f.url("/a/v1") });
    try s.w.s.connect(.{ .id = "at-b", .name = "B", .url = s.f.url("/b/v1") });
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "›    Qwen4"); // (who answers stands marked, before any stranger's model)
    try has(s.asked.items, "YOUR PROVIDERS");
    try t.expect(std.mem.indexOf(u8, s.asked.items, "a-1") == null); // (not recent: not on the first screen)
    for ("abcdef") |x| _ = try s.w.s.favor("at-a", .{ .id = &.{ x, '-', '1' } }); // (the store keeps a copy)
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "a-1");
    try has(s.asked.items, "›    Qwen4"); // (still there, at the end of the favorites)
    try t.expect(std.mem.indexOf(u8, s.asked.items, "f-1") == null); // (six is six)
    // one that its provider has no more is not offered
    _ = try s.w.s.use("at-b", .{ .id = "old" });
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try t.expect(std.mem.indexOf(u8, s.asked.items, "old") == null);
}

test "models: what is known stands at once, a slow provider says so and nobody waits for it" {
    if (win) return error.SkipZigTest;
    const lists = @import("lists.zig");
    const libc = @import("../../../operating_systems/pc.zig").c;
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
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "Anthropic");
    lists.patience_ms = 0;
    defer lists.patience_ms = 3000;
    s.press = &.{"opus 5\r"}; // and it can be picked all the same
    try t.expect(try s.g.c.line("/model"));
    try t.expect(wire.ms(io) - t0 < 2000);
    try has(s.g.out.written(), "Claude Opus 5.6 from Anthropic answers now.");
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "YOUR PROVIDERS");
    try has(s.asked.items, "no answer yet");
}

test "models: Tab opens the details, where a favorite is made and taken away" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes, .stays = true }});
    defer s.deinit();
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    s.press = &.{ "haiku 4\t", "1\r" }; // Tab on it: its details, and Favorite in them
    try t.expect(try s.g.c.line("/model"));
    try t.expectEqualStrings("claude-haiku-4-5", s.w.s.d.favorites[0].model.id);
    s.asked.clearRetainingCapacity();
    s.press = &.{ "\t", "1\r" }; // (the mark is at who answers: Zinc's own)
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "Claude Haiku 4.5");
    try t.expect(s.w.s.d.favorites.len == 2);
    var zinc_fav = false;
    for (s.w.s.d.favorites) |*p| zinc_fav = zinc_fav or std.mem.eql(u8, p.provider, "zinc");
    try t.expect(zinc_fav);
    s.asked.clearRetainingCapacity();
    s.press = &.{"\x1b[A\t"}; // up to the favorite: its details say Unfavorite now
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "Unfavorite");
}

test "/config: who helps Qwen when it gets stuck" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .kind = "application/json", .body = claudes, .stays = true }});
    defer s.deinit();
    s.g.r.port = 0; // (the settings are kept without a server)
    try t.expect(try s.g.c.line("/config"));
    try t.expect(std.mem.indexOf(u8, s.asked.items, "stuck") == null);
    try s.w.s.connect(.{ .id = "anthropic", .url = s.f.url("/v1"), .format = .messages });
    const row = comptime blk: { // the first behind the settings themselves
        var keys: []const u8 = "";
        for (0..11 + @as(usize, @intFromBool(@import("builtin").os.tag == .macos))) |_| keys = keys ++ "\x1b[B";
        break :blk keys ++ "\r";
    };
    s.press = &.{ row, "3\r", "haiku 5\r" };
    try t.expect(try s.g.c.line("/config"));
    try has(s.asked.items, "When Qwen gets stuck   Nobody helps yet");
    try has(s.asked.items, "It asks another model by itself");
    try has(s.asked.items, "  Who helps Qwen?\n  Search  type a name, 4 in all\n");
    try has(s.asked.items, "When Qwen gets stuck   Claude Haiku 5.5, by itself");
    try t.expect(s.w.s.d.advice == .yes and std.mem.eql(u8, s.w.s.d.helper.?, "anthropic/claude-haiku-5-5"));
    try t.expect(s.w.now.load(.acquire) == null); // Zinc's own answers as before
}

test "models: what cannot be is said where it was asked for, and the list stays" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{});
    defer s.deinit();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(s.g.ar.allocator(), &.{ s.w.data, "config.json" }), .data = "{\"port\":1}" }); // no server of somebody else's
    s.w.zinc = false;
    s.w.home.name = "";
    s.press = &.{"\x1b[B\r"}; // down to the not-set-up row, and enter browses it
    try t.expect(try s.g.c.line("/providers nowhere"));
    try has(s.asked.items, "Zinc does not know nowhere.");
    try has(s.asked.items, "Add a provider");
    try has(s.asked.items, "DeepSeek");
    try has(s.asked.items, "  Connecting it lets Zinc send it this chat and the code it reads.\n");
    try has(s.asked.items, "enter connects it");
    // nobody can answer: Zinc's own is a download away, and Enter on it says so over the list
    s.asked.clearRetainingCapacity();
    s.press = &.{ "\r", "\x1b" };
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "RECENT");
    try has(s.asked.items, "Qwen4 35B is not on this computer yet. To get it leave zinc and run zn setup");
}

test "providers: the browser brings OpenRouter's key without a paste" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/api/v1/auth/keys", .kind = "application/json", .body = "{\"key\":\"sk-or-v1-made\"}" }});
    defer s.deinit();
    s.w.openrouter = s.f.url("");
    if (@import("../screen/term.zig").far()) return error.SkipZigTest; // (over ssh there is no door)
    const Browser = struct {
        s: *Two,
        fn show(ctx: *anyopaque, p: *panel.Panel) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.visit() catch unreachable;
            for (0..200) |_| {
                if (p.gone.?.load(.acquire)) break;
                @import("../../other_ai_providers/connection/fake.zig").nap(10);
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

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
const providers = @import("providers.zig");
const table = @import("../../other_ai_providers/models/table.zig");

test "providers: a key that is in the environment stands first, is taken at one Enter, and shows nowhere" {
    if (win or std.c.getenv("GROQ_API_KEY") != null) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .kind = "application/json", .body = two_models }});
    defer s.deinit();
    _ = setenv("GROQ_API_KEY", "gsk-SECRET-55", 1);
    defer _ = unsetenv("GROQ_API_KEY");
    s.w.found_keys = true;
    s.press = &.{ "groq\t", "\x1b" }; // Tab on Groq: its details say where its key was found
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "key found in GROQ_API_KEY");
    try t.expectEqual(@as(usize, 0), s.f.seen.items.len); // (nothing was sent for that)
    s.asked.clearRetainingCapacity();
    var e = table.find("groq").?.*;
    e.url = s.f.url("/v1");
    try t.expect(try providers.connect(&s.g.c, &s.w, s.g.ar.allocator(), s.g.c.disp.panel.?, e, true) != null);
    try t.expectEqualStrings("", s.asked.items); // (no question)
    try has(s.f.seen.items[0].head, "Bearer gsk-SECRET-55");
    try t.expect(std.mem.indexOf(u8, s.g.out.written(), "SECRET") == null);
}

test "providers: Enter on the empty key line opens the key page of the list, then the paste is taken" {
    if (@import("builtin").os.tag != .linux or @import("../screen/term.zig").far() or std.c.getenv("GROQ_API_KEY") != null) return error.SkipZigTest;
    const desktop = @import("../../../operating_systems/desktop.zig");
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .kind = "application/json", .body = two_models }});
    defer s.deinit();
    const a = s.g.ar.allocator();
    // a browser that only writes down what it was given
    const script = try std.fs.path.join(a, &.{ s.w.data, "browser" });
    const seen = try std.mem.concat(a, u8, &.{ script, ".seen" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = "#!/bin/sh\necho \"$@\" > \"$0.seen.new\" && mv \"$0.seen.new\" \"$0.seen\"\n", .flags = .{ .permissions = .executable_file } });
    desktop.stand_in = script;
    defer desktop.stand_in = null;
    const had = std.c.getenv("WAYLAND_DISPLAY") != null;
    if (!had) _ = setenv("WAYLAND_DISPLAY", "zinc-test-no-such-display", 1);
    defer if (!had) {
        _ = unsetenv("WAYLAND_DISPLAY");
    };
    var e = table.find("groq").?.*;
    e.url = s.f.url("/v1");
    e.keys = "https://elsewhere.invalid/"; // (only the built-in list's page is opened)
    s.press = &.{ "\r", "\x1b[200~gsk-SECRET-66\x1b[201~\r" };
    try t.expect(try providers.connect(&s.g.c, &s.w, a, s.g.c.disp.panel.?, e, false) != null);
    try has(s.asked.items, "Enter on the empty line opens the key page: https://console.groq.com/keys");
    try has(s.asked.items, "Opened the key page in your browser.");
    var got: []const u8 = "";
    for (0..300) |_| {
        got = std.Io.Dir.cwd().readFileAlloc(io, seen, a, .limited(4096)) catch {
            @import("../../other_ai_providers/connection/fake.zig").nap(10);
            continue;
        };
        break;
    }
    try t.expectEqualStrings("xdg-open https://console.groq.com/keys\n", got);
    try t.expect(std.mem.indexOf(u8, s.asked.items, "SECRET") == null);
}
