//! /sudo: one question, and the terminal lent to sudo for the password. What is on, and for how
//! long, is sudo.zig's.
const std = @import("std");
const panel = @import("../screen/panel.zig");
const sudo = @import("sudo.zig");
const Chat = @import("../repl.zig").Chat;
const Display = @import("../screen/display.zig").Display;
const win = @import("builtin").os.tag == .windows;
const eql = std.mem.eql;

/// What the word behind /sudo means.
fn of(arg: []const u8) union(enum) { off, on: sudo.Span, unknown } {
    const x = std.mem.trim(u8, arg, " ");
    return if (x.len == 0) .{ .on = .chat } else if (eql(u8, x, "once")) .{ .on = .turn } else if (eql(u8, x, "off")) .off else .unknown;
}

pub fn run(c: *Chat, arg: []const u8) !void {
    if (win) return c.note("Windows has no sudo: run what needs an administrator in a window of its own.", .{});
    const k = c.coder orelse return c.note("/sudo needs Zinc's tools, and they are off in this chat.", .{});
    const s = &k.sudo;
    if (s.broken()) s.end();
    const span = switch (of(arg)) {
        .off => {
            const was = s.on != null;
            s.stop();
            return c.note("{s}", .{if (was) "sudo is off again." else "sudo is off."});
        },
        .unknown => return c.note("/sudo, /sudo once for the next message only, or /sudo off", .{}),
        .on => |x| x,
    };
    if (s.on == .chat or s.on == span) return c.note("sudo is on for {s} already. /sudo off ends it.", .{name(s.on.?)});
    const p = c.disp.panel orelse return c.note("{s}", .{sudo.nowhere});
    if (k.cache == null) return c.note("Zinc runs no commands on this system, so there is nothing for sudo to do.", .{});
    if (!try yes(c, p, span)) return c.note("sudo stays off.", .{});
    const no = try s.begin(c.gpa, c.io, span);
    if (no.len > 0) return c.note("{s}", .{no});
    try c.note("sudo is on for {s}. Installing and updating just runs, all else asks. /sudo off ends it.", .{name(span)});
}

fn name(x: sudo.Span) []const u8 {
    return if (x == .chat) "this chat" else "your next message";
}

fn yes(c: *Chat, p: anytype, span: sudo.Span) !bool {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const near = try sudo.neighbours(a, c.io);
    if (near.len > 0) try c.note("This terminal also runs {s}{s}. While sudo is on, {s} could use it too.", .{ try std.mem.join(a, ", ", near[0..@min(near.len, 5)]), if (near.len > 5) " and more" else "", if (near.len == 1) "it" else "they" });
    const q = [_]panel.Question{.{
        .text = if (span == .chat) "Let Zinc run commands as root in this chat?" else "Let Zinc run commands as root for your next message?",
        .note = "Installing and updating just runs, all else asks.",
        .choices = &.{ .{ .label = "Yes", .note = "sudo asks for your password then, Zinc never sees it", .letter = 'y' }, .{ .label = "No", .letter = 'n' } },
        .other = "",
    }};
    var box: panel.Panel = .init(c.gpa, "", &q);
    box.own = true;
    box.local = true; // (a yes lets sudo ask for the password on the terminal: no other screen says it)
    defer box.deinit();
    p.f(p.ctx, &box);
    return box.state == .done and box.cur[0] == 0;
}

/// The terminal of this chat, for sudo.zig.
pub fn lend(d: *Display) sudo.Lend {
    const T = struct {
        fn f(ctx: *anyopaque, job: sudo.Job) bool {
            const x: *Display = @ptrCast(@alignCast(ctx));
            const p = x.panel orelse return false;
            var box: panel.Panel = .init(x.gpa, "", &.{});
            defer box.deinit();
            box.local = true; // (sudo asks for the password on the lent terminal)
            box.aside = .{ .ctx = job.ctx, .f = job.f };
            p.f(p.ctx, &box);
            return true;
        }
    };
    return .{ .ctx = d, .f = T.f };
}

test "sudo panel: the words behind /sudo" {
    const t = std.testing;
    try t.expect(of("").on == .chat and of("once").on == .turn and of("off") == .off);
    for ([_][]const u8{ "for ever", "turn", "chat", "ask", "once ask" }) |x| try t.expect(of(x) == .unknown);
}
