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

test "providers: an address that wants a key; the key shows nowhere" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .path = "/v1/models", .status = "401 Unauthorized", .body = "{}" },
        .{ .path = "/v1/models", .kind = "application/json", .body = two_models },
        .{ .path = "/v1/chat/completions", .body = comptime says("Hello from large.") },
    });
    defer s.deinit();
    const url = s.f.url("");
    // the key, the model by a part of its name, and that it answers from now on
    s.press = &.{ "\x1b[200~sk-SECRET-77\x1b[201~\r", "large\r", "2" };
    try t.expect(try s.g.c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/providers ", url, "/v1" })));
    try has(s.g.out.written(), "large-1 from 127.0.0.1:");
    try has(s.asked.items, "What should large-1 do?");
    try s.g.c.send("hi");
    try has(s.g.out.written(), "Hello from large.");
    try has(s.f.seen.items[2].head, "Bearer sk-SECRET-77");
    const a = s.g.ar.allocator();
    for ([_][]const u8{ s.g.out.written(), s.asked.items, try std.Io.Dir.cwd().readFileAlloc(io, s.w.s.file, a, .limited(1 << 20)), try s.g.c.convo.toJson(a), s.f.seen.items[2].body }) |x| try t.expect(std.mem.indexOf(u8, x, "SECRET") == null);
    // a look at the list, and gone again with its key
    s.press = &.{ "1", "3" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "with a key");
    try has(s.g.out.written(), "is removed. Zinc's own model answers again.");
    try t.expect(s.w.now.load(.acquire) == null and s.w.s.d.providers.len == 0);
    try t.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(io, s.w.keys.file, a, .limited(1 << 20)), "SECRET") == null);
}

test "providers: a bare address finds its /v1, and one model to help needs one question" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .path = "/v1/models", .kind = "application/json", .body = "{\"data\":[{\"id\":\"only\",\"max_model_len\":9000}]}" }});
    defer s.deinit();
    s.press = &.{"1"};
    try t.expect(try s.g.c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/providers ", s.f.url("") })));
    try has(s.g.out.written(), "only helps when Zinc's own model is stuck. The first time you are asked whether it may.");
    try t.expect(std.mem.endsWith(u8, s.w.s.d.providers[0].url, "/v1") and s.w.helper().?.model.ctx == 9000);
    try has(s.g.r.project, "\"name\":\"advice\"");
    s.press = &.{};
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "Who should answer?");
    try has(s.asked.items, "Qwen4");
    try has(s.asked.items, "on this computer, answers now");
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
