//! The sign-ins that go through the browser (providers/openrouter.zig, chatgpt.zig), as the
//! user sees them: a page opens, a panel waits, and closes by itself when they are done.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const panel = @import("../screen/panel.zig");
const clip = @import("../typing/clip.zig");
const term = @import("../screen/term.zig");
const Who = @import("who.zig").Who;
const wire = @import("../../other_ai_providers/connection/wire.zig");
const oauth = @import("../../other_ai_providers/sign_in/oauth.zig");
const openrouter = @import("../../other_ai_providers/sign_in/openrouter.zig");
const chatgpt = @import("../../other_ai_providers/sign_in/chatgpt.zig");

pub fn stopOf(c: *Chat) wire.Stop {
    const s = c.sink();
    return .{ .ctx = s.ctx, .f = s.stop };
}

/// Waits at the door on its own thread.
const Porter = struct {
    door: oauth.Door,
    a: Allocator,
    path: []const u8,
    state: []const u8,
    came: std.atomic.Value(bool) = .init(false),
    leave: std.atomic.Value(bool) = .init(false),
    answer: ?[]const u8 = null,

    fn run(p: *Porter) void {
        p.answer = p.door.wait(p.a, p.path, p.state, .{ .ctx = p, .f = left }) catch null;
        if (p.answer != null) p.came.store(true, .release);
    }
    fn left(ctx: *anyopaque) bool {
        const p: *Porter = @ptrCast(@alignCast(ctx));
        return p.leave.load(.acquire);
    }
};

const Visit = struct { name: []const u8, url: []const u8, door: ?oauth.Door, path: []const u8, state: []const u8, paste: []const u8 };

/// Send the user to a page and wait for what comes back: by the door, or pasted. Null: they left.
fn visit(c: *Chat, a: Allocator, show: anytype, v: Visit) !?[]const u8 {
    const opened = v.door != null and !term.far() and oauth.browse(c.io, v.url);
    clip.copy(c.gpa, c.io, c.disp.out, v.url) catch {};
    if (!opened) { // the address has to be there to copy
        const quiet = c.notes_to;
        c.notes_to = null;
        defer c.notes_to = quiet;
        try c.note("Open this address in a browser. It is in your clipboard:\n{s}", .{v.url});
    }
    var p: Porter = undefined;
    var th: ?std.Thread = null;
    if (v.door) |d| {
        p = .{ .door = d, .a = a, .path = v.path, .state = v.state };
        th = std.Thread.spawn(.{}, Porter.run, .{&p}) catch null;
    }
    const q = [_]panel.Question{.{ .text = try std.fmt.allocPrint(a, "Waiting for {s}", .{v.name}), .note = if (opened) "Allow it in the browser. No page there? Its address is in your clipboard." else "Allow it in the browser.", .choices = &.{.{ .label = "Cancel" }}, .other = v.paste, .at = 1 }};
    var box: panel.Panel = .init(c.gpa, "", &q);
    box.own = true;
    defer box.deinit();
    if (th != null) box.gone = &p.came;
    show.f(show.ctx, &box);
    if (th) |t| {
        p.leave.store(true, .release);
        t.join();
        if (p.answer) |x| return x;
    }
    return if (box.state == .done and box.words(0).len > 0) try a.dupe(u8, box.words(0)) else null;
}

/// A key for Zinc from OpenRouter; null: none, and it was said why.
pub fn openRouter(c: *Chat, w: *Who, a: Allocator, show: anytype) !?[]const u8 {
    const verifier = oauth.random(c.io);
    const state = oauth.random(c.io);
    const door: ?oauth.Door = if (term.far()) null else oauth.Door.open() catch null;
    defer if (door) |d| d.close();
    const back = try visit(c, a, show, .{ .name = "OpenRouter", .url = try openrouter.page(a, &verifier, if (door) |d| d.port else null, &state), .door = door, .path = openrouter.path, .state = &state, .paste = "Paste the code the page shows" }) orelse return null;
    const code = try openrouter.codeOf(a, back) orelse {
        try c.fail("OpenRouter gave no code: it was not allowed, or this is something else", .{});
        return null;
    };
    return openrouter.exchange(a, &w.wire, w.openrouter, code, &verifier, stopOf(c)) catch |e| {
        try c.fail("{s}", .{if (e == error.Refused) "OpenRouter does not take this code: it works once, for ten minutes. Try again." else "OpenRouter did not answer. Try again."});
        return null;
    };
}

/// The user's ChatGPT plan; the first access token. Null: none, and it was said why.
pub fn plan(c: *Chat, w: *Who, a: Allocator, show: anytype) !?[]const u8 {
    const keep = w.ar.allocator();
    if (w.s.d.host.len == 0) {
        w.s.d.host = try chatgpt.hostId(keep, c.io);
        try w.s.save(); // before the first sign-in: it stays the same from then on
    }
    const door = oauth.Door.open() catch {
        try c.fail("no port on this computer is free for the answer", .{});
        return null;
    };
    defer door.close();
    const t: chatgpt.Try = try .init(a, c.io, w.s.d.host, w.s.d.gpt, door.port);
    const back = try visit(c, a, show, .{ .name = "ChatGPT", .url = try t.page(a), .door = door, .path = chatgpt.path, .state = &t.state, .paste = "Paste the address the browser ended at" }) orelse return null;
    const h = try w.holder();
    const s = t.finish(keep, c.io, &w.wire, h.at, back, stopOf(c)) catch |e| {
        if (e == error.OtherAccount) { // it gets a registration of its own
            w.s.d.gpt = null;
            try w.s.save();
        }
        try c.fail("{s}", .{switch (e) {
            error.Declined => "ChatGPT was not allowed to connect Zinc. Nothing changed.",
            error.NoPlan => "You are signed in, but Zinc was not allowed to use your plan. Sign in again and allow it, or use an API key.",
            error.OtherAccount => "That is another ChatGPT account than before. Sign in once more to connect that one.",
            error.NotOurs => "The answer did not belong to this sign-in. Try again.",
            error.Unreachable, error.BrokenOff, error.Timeout => "OpenAI did not answer. Try again.",
            else => "ChatGPT did not finish the sign-in. Try again.",
        }});
        return null;
    };
    w.s.d.gpt = .{ .client_id = s.client_id, .subject = s.subject };
    try w.s.save();
    const at = w.keys.put(a, h.id, try std.json.Stringify.valueAlloc(a, s, .{})) catch |e| {
        try c.fail("the sign-in could not be kept in {s} ({s})", .{ w.keys.file, @errorName(e) });
        return null;
    };
    if (at == .file) try c.note("The sign-in is in {s}, which only you can read.", .{w.keys.file});
    h.now = s;
    return s.access_token;
}
