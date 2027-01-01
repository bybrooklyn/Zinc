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

/// Whether the command only tells something (or stops a job), so that it need not wait.
pub fn tells(cmd: cmds.Cmd) bool {
    return switch (cmd) {
        .help, .stats, .context, .instructions, .skills, .tasks, .bad, .unknown => true,
        .hooks, .plugins, .mcp => |arg| !std.mem.startsWith(u8, arg, "add"),
        .think => |t| t == null,
        .sudo => |arg| std.mem.eql(u8, arg, "off"), // (it can be ended at any time)
        .max => |n| n == null,
        else => false,
    };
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
