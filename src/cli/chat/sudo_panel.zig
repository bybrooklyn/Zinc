//! /sudo: the panel, and the terminal lent to sudo for the password. What is on, and for how long,
//! is sudo.zig's.
const std = @import("std");
const panel = @import("panel.zig");
const sudo = @import("sudo.zig");
const Chat = @import("repl.zig").Chat;
const win = @import("builtin").os.tag == .windows;

const Way = struct { span: sudo.Span, every: bool };
const ways = [_]Way{ .{ .span = .turn, .every = false }, .{ .span = .chat, .every = false }, .{ .span = .turn, .every = true }, .{ .span = .chat, .every = true } };

/// What /sudo and its word mean; null: the panel asks.
fn of(arg: []const u8) union(enum) { off, way: Way, ask, unknown } {
    var w: Way = .{ .span = .turn, .every = false };
    var any = false;
    var it = std.mem.tokenizeScalar(u8, arg, ' ');
    while (it.next()) |x| {
        any = true;
        if (std.mem.eql(u8, x, "off")) return .off;
        if (std.mem.eql(u8, x, "turn") or std.mem.eql(u8, x, "once")) w.span = .turn else if (std.mem.eql(u8, x, "chat")) w.span = .chat else if (std.mem.eql(u8, x, "ask")) w.every = true else return .unknown;
    }
    return if (any) .{ .way = w } else .ask;
}

pub fn run(c: *Chat, arg: []const u8) !void {
    if (win) return c.note("Windows has no sudo: run what needs an administrator in a window of its own.", .{});
    const k = c.coder orelse return c.note("/sudo needs Zinc's tools, and they are off in this chat.", .{});
    const s = &k.sudo;
    const way: Way = switch (of(arg)) {
        .off => {
            if (s.on == null) return c.note("sudo is off.", .{});
            s.stop();
            return c.note("sudo is off again.", .{});
        },
        .unknown => return c.note("/sudo turn, /sudo chat, with ask behind it to be asked each time, or /sudo off", .{}),
        .way => |w| w,
        .ask => try choose(c, s) orelse return,
    };
    const p = c.disp.panel orelse return c.note("sudo asks for the password on the terminal, and there is none here.", .{});
    if (k.cache == null) return c.note("Zinc runs no commands on this system, so there is nothing for sudo to do.", .{});
    s.lend = .{ .ctx = @ptrCast(@constCast(&c.disp)), .f = again };
    var job: Job = .{ .c = c, .s = s, .way = way };
    var box: panel.Panel = .init(c.gpa, "", &.{});
    defer box.deinit();
    box.own = true;
    box.aside = .{ .ctx = &job, .f = Job.begin };
    p.f(p.ctx, &box);
    if (job.no.len > 0 or s.on == null) return c.note("{s}", .{if (job.no.len > 0) job.no else "sudo stays off."});
    try c.note("sudo is on for {s}. {s} /sudo off ends it.", .{
        if (way.span == .turn) "your next message" else "this chat",
        if (way.every) "It asks before each command." else "Installing and updating just runs, all else asks.",
    });
}

fn choose(c: *Chat, s: *sudo.Sudo) !?Way {
    const p = c.disp.panel orelse return .{ .span = .turn, .every = false };
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (s.on == null) {
        const near = try sudo.neighbours(a, c.io);
        if (near.len > 0) try c.note("This terminal also runs {s}{s}. While sudo is on, {s} could use it too.", .{ try std.mem.join(a, ", ", near[0..@min(near.len, 5)]), if (near.len > 5) " and more" else "", if (near.len == 1) "it" else "they" });
    }
    var cs: [5]panel.Choice = undefined;
    cs[0..4].* = .{
        .{ .label = "For my next message", .note = "installing and updating just runs, all else asks" },
        .{ .label = "For this chat", .note = "the same, until the chat ends or /sudo off" },
        .{ .label = "For my next message, and ask each time" },
        .{ .label = "For this chat, and ask each time" },
    };
    cs[4] = .{ .label = "Turn it off" };
    const n: usize = if (s.on != null) 5 else 4;
    const q = [_]panel.Question{.{
        .text = if (s.on) |x| (if (x == .turn) "sudo is on for your next message." else "sudo is on for this chat.") else "Let Zinc run commands as root?",
        .note = "sudo asks for your password itself. Zinc never sees it.",
        .choices = cs[0..n],
        .other = "",
        .at = if (s.on == null) 0 else 4,
    }};
    var box: panel.Panel = .init(c.gpa, "", &q);
    box.own = true;
    defer box.deinit();
    p.f(p.ctx, &box);
    if (box.state != .done) return null;
    if (box.cur[0] == 4) {
        s.stop();
        try c.note("sudo is off again.", .{});
        return null;
    }
    return ways[box.cur[0]];
}

/// What happens while the terminal is lent, on the thread that reads its keys.
const Job = struct {
    c: *Chat,
    s: *sudo.Sudo,
    way: Way,
    no: []const u8 = "",

    fn begin(ctx: *anyopaque) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.no = j.s.begin(j.c.gpa, j.c.io, j.way.span, j.way.every) catch |e| @errorName(e);
    }
};

/// The ticket ran out at rest: sudo asks once more.
fn again(ctx: *anyopaque, l: *sudo.Live) void {
    const d: *@import("display.zig").Display = @ptrCast(@alignCast(ctx));
    const p = d.panel orelse return;
    const T = struct {
        fn f(x: *anyopaque) void {
            _ = @as(*sudo.Live, @ptrCast(@alignCast(x))).prompt();
        }
    };
    var box: panel.Panel = .init(d.gpa, "", &.{});
    defer box.deinit();
    box.aside = .{ .ctx = l, .f = T.f };
    p.f(p.ctx, &box);
}

test "sudo panel: the words behind /sudo" {
    const t = std.testing;
    try t.expect(of("") == .ask and of("off") == .off and of("for ever") == .unknown);
    try t.expect(of("chat").way.span == .chat and !of("chat").way.every);
    try t.expect(of("turn ask").way.span == .turn and of("turn ask").way.every);
    try t.expect(of("once").way.span == .turn);
}
