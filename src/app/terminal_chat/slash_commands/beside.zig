//! Commands that only tell something are answered at once while Zinc works, over the line, where
//! /btw is answered too. Until 2026-12-24 they waited for the end of the work, and the one key
//! that hurried them along stopped it. They read a still of the chat, which its own thread takes
//! at each step. The texts in it are the chat's: the still is gone before they are, and who
//! reads holds it.
const std = @import("std");
const cmds = @import("commands.zig");
const repl = @import("../repl.zig");
const Chat = repl.Chat;
const Msg = @import("../convo.zig").Msg;
const Remote = @import("../who_answers/remote.zig").Remote;
const Theme = @import("../screen/theme.zig").Theme;

pub const Look = struct { width: usize = 80, color: bool = false, th: *const Theme = &.{} };

/// When a command typed while Zinc works happens. `word`: answered at once over the line, from
/// the still (say, below): it only tells, or ends sudo or a job. `now`: runs at once on its own
/// thread against the chat (composer/sending.zig atOnce, repl.zig runNow): it only shows or
/// changes a setting the turn thread reads at its next request or tool question, and nothing
/// the running request has already taken. `next`: taken by the chat's own thread at its next
/// step (chat/sending.zig applyNow): it opens a panel or rebuilds what a request is made of.
/// A panel cannot open from the box's thread: ask would block the very thread that must feed
/// its keys, and there is one panel slot (composer/questions.zig ask). On the chat's thread it
/// stands between two steps, like a question for a tool: the running request is never broken,
/// what is set counts from the next request, and the generation pauses while a panel stands.
/// `wait`: queued for its turn: it starts model work, changes the conversation, or enables
/// project code, so it counts from the next message, not from the middle of this one.
pub const When = enum { word, now, next, wait };

pub fn when(cmd: cmds.Cmd) When {
    return switch (cmd) {
        .help, .stats, .context, .instructions, .skills, .tasks, .bad, .unknown, .save => .word,
        .hooks, .plugins, .mcp => |arg| if (std.mem.startsWith(u8, arg, "add")) .wait else .word,
        .think => |t| if (t == null) .word else .now, // (show the setting, or set it)
        .max => |n| if (n == null) .word else .now,
        .system => |s| if (s.len == 0) .word else .next, // (setting it rebuilds the prompt text)
        .sudo => |arg| if (std.mem.eql(u8, arg, "off")) .word else .wait, // (on: from the next message)
        .temp, .top_p, .top_k, .presence, .frequency, .repetition, .seed, .yolo, .remote => .now,
        .model, .providers, .config, .memory, .diff, .copy, .find, .restart => .next, // (/restart execs on the chat's thread, but its stream is stopped at Enter: composer/sending.zig)
        .plan => |what| if (what.len == 0) .now else .wait, // (toggle, or a task to plan)
        .clear, .image, .load, .retry, .undo, .redo, .rewind, .history, .compact, .superverify, .recon, .feedback, .exit, .subagents, .cont => .wait,
    };
}

/// Whether the command only tells something (or stops a job), so that it need not wait.
pub fn tells(cmd: cmds.Cmd) bool {
    return when(cmd) == .word;
}

pub const Still = struct {
    ar: std.heap.ArenaAllocator,
    mu: std.Io.Mutex = .init,
    there: std.atomic.Value(bool) = .init(false),
    chat: Chat = undefined,
    remote: Remote = undefined,

    /// On the chat's thread, between two steps.
    pub fn take(s: *Still, c: *const Chat) void {
        if (c.eng != .remote) return;
        s.mu.lockUncancelable(c.io);
        defer s.mu.unlock(c.io);
        s.there.store(false, .release);
        _ = s.ar.reset(.retain_capacity);
        const msgs = s.ar.allocator().dupe(Msg, c.convo.msgs.items) catch return; // (each can still be cut down: trim.zig)
        s.remote = c.eng.remote.*;
        s.chat = c.*;
        s.chat.eng = .{ .remote = &s.remote };
        s.chat.convo.msgs = .fromOwnedSlice(msgs);
        s.there.store(true, .release);
    }

    /// Before the chat's texts go, and when the work ends: then a command runs in the chat itself.
    pub fn drop(s: *Still, io: std.Io) void {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        s.there.store(false, .release);
    }

    /// What the command says, as it would stand in the chat.
    pub fn say(s: *Still, io: std.Io, cmd: cmds.Cmd, w: *std.Io.Writer, look: Look) !void {
        std.debug.assert(tells(cmd));
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (!s.there.load(.acquire)) return;
        const c = &s.chat;
        c.disp = .{ .out = w, .io = io, .color = look.color, .width = look.width, .th = look.th, .gpa = c.gpa };
        c.log = w;
        c.log_color = look.color;
        _ = try c.run(cmd);
    }
};

test "chat composer: beside the work a command reads the chat as it was at the last step, and nothing once that is gone" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    try c.convo.add(.{ .role = .user, .content = "fix the slug" });
    var s: Still = .{ .ar = .init(a) };
    defer s.ar.deinit();
    s.take(&c);
    try c.convo.add(.{ .role = .user, .content = "and the title" }); // the work goes on meanwhile
    c.convo.msgs.items[0].content = "";
    r.n_ctx = 1;
    var said: std.Io.Writer.Allocating = .init(a);
    defer said.deinit();
    try s.say(io, .context, &said.writer, .{});
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "fix the slug") != null and std.mem.indexOf(u8, said.written(), "of 64K") != null);
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "title") == null);
    try std.testing.expectEqualStrings("", out.written()); // nothing of it in the chat
    said.clearRetainingCapacity();
    s.drop(io);
    try s.say(io, .context, &said.writer, .{});
    try std.testing.expectEqualStrings("", said.written());
    for ([_][]const u8{ "/undo", "/hooks add", "/mcp add x", "/think low", "/clear", "/config", "/exit", "/compact", "/yolo" }) |l| try std.testing.expect(!tells(cmds.parse(l).?));
}

test "beside: a command that only tells is told now, a setting or panel at the next step, work waits" {
    const eq = std.testing.expectEqual;
    // told over the line at once, from the still: it only shows (or stops a job, or ends sudo)
    for ([_][]const u8{ "/help", "/help all", "/usage", "/status", "/cost", "/stats", "/context", "/instructions", "/skills", "/jobs", "/jobs 2", "/jobs stop 1", "/tasks", "/think", "/max", "/sudo off", "/hooks", "/plugins", "/mcp", "/mcp NAME", "/save chat.txt", "/system", "/theme", "/nope" }) |l| {
        const c = cmds.parse(l).?;
        try eq(When.word, when(c));
        try std.testing.expect(tells(c));
    }
    // runs at once, on its own thread, while the turn goes on: it only shows or changes a
    // setting the next request or tool question reads; the running request is never broken
    for ([_][]const u8{ "/think low", "/think off", "/think show", "/think hide", "/temp 0.7", "/top_p 0.9", "/top_k 40", "/presence 0.1", "/frequency 0.2", "/repetition 1.1", "/seed 3", "/seed random", "/max 100", "/plan", "/yolo", "/yolo on", "/yolo off", "/remote", "/remote on", "/remote off", "/remote reset" }) |l| {
        const c = cmds.parse(l).?;
        try eq(When.now, when(c));
        try std.testing.expect(!tells(c));
    }
    // taken at the next step, on the chat's thread: a panel, a prompt rebuild, a look at
    // what the turn thread is changing. /restart is taken there too, but Enter stops the
    // running stream first, so that step comes at once (composer/sending.zig)
    for ([_][]const u8{ "/model", "/model zinc", "/providers", "/providers groq", "/config", "/settings", "/permissions", "/system be brief", "/system -", "/memory", "/diff", "/diff a.py", "/copy", "/find needle", "/restart" }) |l| {
        const c = cmds.parse(l).?;
        try eq(When.next, when(c));
        try std.testing.expect(!tells(c));
    }
    // queued for its turn: it starts model work, changes the conversation, or enables code
    for ([_][]const u8{ "/clear", "/new", "/undo", "/redo", "/rewind", "/retry", "/continue", "/compact", "/load x.json", "/image x.png", "/history", "/resume chair", "/exit", "/quit", "/subagents", "/superverify", "/recon", "/feedback", "/plan plan it", "/sudo", "/sudo once", "/hooks add", "/plugins add", "/mcp add" }) |l| {
        const c = cmds.parse(l).?;
        try eq(When.wait, when(c));
        try std.testing.expect(!tells(c));
    }
}
