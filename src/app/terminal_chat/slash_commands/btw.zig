//! /btw: a quick question beside the work, also while it goes on. It is asked on its own, with
//! a short account of the chat and no tools; the answer stands over the line until Esc and
//! never becomes part of the conversation. What a command says while Zinc works stands there too
//! (beside.zig).
const std = @import("std");
const theme = @import("../screen/theme.zig");
const convo = @import("../convo.zig");
const turn = @import("../turn.zig");
const text = @import("../screen/text.zig");
const Remote = @import("../who_answers/remote.zig").Remote;
const Renderer = @import("../screen/render.zig").Renderer;
const Theme = theme.Theme;
const beside = @import("beside.zig");
const Allocator = std.mem.Allocator;

const system =
    \\You answer one quick side question of a user who is working with a coding agent in this terminal. You get a short account of their chat and the question. Answer in a few plain sentences, in Markdown, at most 120 words. Say so when the account does not tell.
;
const max_account = 12 << 10; // about 3,000 tokens: it has to be quick

/// What was said and done, without the results: the newest part of it.
pub fn account(a: Allocator, c: *const convo.Convo) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    // (it is called at every step: of a long chat only the messages that can be in it are looked at)
    var first: usize = c.msgs.items.len;
    var least: usize = 0; // so much they write at least
    while (first > 0 and least <= max_account) {
        first -= 1;
        const m = &c.msgs.items[first];
        least += if (m.role == .tool) 3 else @min(1400, (if (m.words()) m.request() else m.content).len);
    }
    for (c.msgs.items[first..]) |*m| switch (m.role) {
        .user => try w.print("User: {s}\n", .{cut(if (m.words()) m.request() else m.content, 1500)}),
        .assistant => {
            if (m.content.len > 0) try w.print("Agent: {s}\n", .{cut(m.content, 2500)});
            for (m.calls) |x| try w.print("Agent ran {s} {s}\n", .{ x.name, cut(x.args, 200) });
        },
        .tool => try w.print("  {s}\n", .{cut(m.content[0 .. std.mem.indexOfScalar(u8, m.content, '\n') orelse m.content.len], 160)}),
    };
    const s = out.written();
    if (s.len <= max_account) return s;
    const from = std.mem.indexOfScalarPos(u8, s, s.len - max_account, '\n') orelse s.len - max_account;
    return s[from..];
}

fn cut(s: []const u8, n: usize) []const u8 {
    return text.completePrefix(s[0..@min(s.len, n)]);
}

/// One question and its answer as it comes. Its own thread writes, the box's draws.
pub const Btw = struct {
    gpa: Allocator,
    io: std.Io,
    remote: Remote, // a copy, made before the chat uses the other
    mu: std.Io.Mutex = .init,
    question: []u8 = "",
    answer: std.ArrayList(u8) = .empty,
    state: enum { none, asking, done } = .none,
    stop: std.atomic.Value(bool) = .init(false),
    made: bool = false, // the answer is a command's, its lines as they will stand
    th: ?std.Thread = null,

    pub fn deinit(b: *Btw) void {
        b.close();
        b.answer.deinit(b.gpa);
    }

    pub fn close(b: *Btw) void {
        b.stop.store(true, .release);
        if (b.th) |t| t.join();
        b.th = null;
        b.gpa.free(b.question);
        b.question = "";
        b.answer.clearRetainingCapacity();
        b.state = .none;
        b.made = false;
    }

    /// The command `line`, answered from a still of the chat.
    pub fn tell(b: *Btw, line: []const u8, from: *beside.Still, look: beside.Look) !void {
        b.close();
        b.question = try b.gpa.dupe(u8, line);
        b.made = true;
        b.state = .asking;
        errdefer b.state = .none;
        b.th = try std.Thread.spawn(.{}, told, .{ b, from, look });
    }

    fn told(b: *Btw, from: *beside.Still, look: beside.Look) void {
        var out: std.Io.Writer.Allocating = .init(b.gpa);
        defer out.deinit();
        const cmd = @import("commands.zig").parse(b.question).?;
        from.say(b.io, cmd, &out.writer, look) catch |e| out.writer.print("{s}\n", .{@errorName(e)}) catch {};
        b.add(out.written());
        b.mu.lockUncancelable(b.io);
        defer b.mu.unlock(b.io);
        b.state = .done;
    }

    /// `acc`: account() of the chat, copied here.
    pub fn ask(b: *Btw, question: []const u8, acc: []const u8) !void {
        b.close();
        b.stop.store(false, .release);
        b.question = try b.gpa.dupe(u8, question);
        const own = try b.gpa.dupe(u8, acc);
        errdefer b.gpa.free(own);
        b.state = .asking;
        errdefer b.state = .none;
        b.th = try std.Thread.spawn(.{}, run, .{ b, own });
    }

    fn run(b: *Btw, acc: []u8) void {
        defer b.gpa.free(acc);
        b.work(acc) catch |e| if (!b.stop.load(.acquire)) b.add(if (e == error.Server) b.remote.err_msg else @errorName(e));
        b.mu.lockUncancelable(b.io);
        defer b.mu.unlock(b.io);
        b.state = .done;
    }

    fn work(b: *Btw, acc: []const u8) !void {
        const r = &b.remote;
        r.tools = false;
        r.project = "";
        r.project_instructions = false;
        r.conv_id = "";
        r.resumed_conv_id = null;
        r.ahead = null;
        r.once = true;
        r.keep = null;
        r.max_tokens = 500;
        r.whole = false;
        var c: convo.Convo = .init(b.gpa);
        defer c.deinit();
        try c.setSystem(system);
        c.think = .off;
        const q = try std.fmt.allocPrint(b.gpa, "The chat so far:\n{s}\n\nThe question: {s}", .{ if (acc.len > 0) acc else "(nothing yet)", b.question });
        defer b.gpa.free(q);
        try c.add(.{ .role = .user, .content = q });
        var got = try r.reply(&c, .{ .ctx = b, .thinking = silent, .text = onText, .stop = onStop, .again = onAgain });
        got.deinit(b.gpa);
    }

    fn add(b: *Btw, s: []const u8) void {
        b.mu.lockUncancelable(b.io);
        defer b.mu.unlock(b.io);
        b.answer.appendSlice(b.gpa, s) catch {};
    }

    fn onText(ctx: *anyopaque, s: []const u8) anyerror!void {
        const b: *Btw = @ptrCast(@alignCast(ctx));
        b.add(s);
    }
    fn onAgain(ctx: *anyopaque, _: []const u8) anyerror!void {
        const b: *Btw = @ptrCast(@alignCast(ctx));
        b.mu.lockUncancelable(b.io);
        defer b.mu.unlock(b.io);
        b.answer.clearRetainingCapacity();
    }
    fn silent(_: *anyopaque, _: []const u8) anyerror!void {}
    fn onStop(ctx: *anyopaque) bool {
        const b: *Btw = @ptrCast(@alignCast(ctx));
        return b.stop.load(.acquire);
    }

    /// Its rows, a '\n' after each: the question, then at most `high` rows of the answer.
    pub fn rows(b: *Btw, w: *std.Io.Writer, a: Allocator, width: usize, high: usize, color: bool, th: *const Theme) !void {
        if (b.state == .none or (b.made and b.state == .asking)) return; // (a command has its words in a moment)
        b.mu.lockUncancelable(b.io);
        defer b.mu.unlock(b.io);
        const off = if (color) theme.reset else "";
        try w.print("  {s}{f}{s}\n", .{ if (color) theme.bold else "", text.safe(cut(b.question, width -| 4)), off });
        const s = std.mem.trim(u8, b.answer.items, if (b.made) "\n" else " \n");
        if (s.len == 0) return w.print("  {s}{s}{s}\n", .{ if (color) theme.dim else "", if (b.state == .done) "no answer" else "asking", off });
        const all = if (b.made) blk: {
            var l: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |x| try l.append(a, x);
            break :blk l.items;
        } else try Renderer.lines(a, text.completePrefix(s), width -| 4, .{ .out = undefined, .color = color, .th = th });
        for (all[0..@min(all.len, high)]) |l| try w.print("  {s}{s}\n", .{ l, off });
        if (all.len > high) try w.print("  {s}… {d} more rows{s}\n", .{ if (color) theme.dim else "", all.len - high, off });
        if (b.state == .done) try w.print("  {s}esc closes it{s}\n", .{ if (color) theme.dim else "", off });
    }
};

/// "/btw what is a slug?" -> the question; null: it is something else.
pub fn of(line: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, line, " \t\r\n");
    if (!std.mem.startsWith(u8, t, "/btw ")) return null;
    return std.mem.trim(u8, t[5..], " ");
}

test "btw: the account has what was said and done, not the results, and keeps the newest" {
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    var c: convo.Convo = .init(a);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "fix the slug" });
    try c.add(.{ .role = .assistant, .content = "Looking.", .calls = &.{.{ .id = "1", .name = "read_file", .args = "{\"path\":\"a.py\"}" }} });
    try c.add(.{ .role = .tool, .content = "a.py, 2 lines:\nsecret line\n", .call_id = "1" });
    try std.testing.expectEqualStrings("User: fix the slug\nAgent: Looking.\nAgent ran read_file {\"path\":\"a.py\"}\n  a.py, 2 lines:\n", try account(ar.allocator(), &c));
    for (0..200) |i| try c.add(.{ .role = .user, .content = if (i == 199) "the last" else "more and more and more words for a long chat, on and on it goes" });
    const s = try account(ar.allocator(), &c);
    try std.testing.expect(s.len <= max_account and std.mem.endsWith(u8, s, "User: the last\n"));
    try std.testing.expectEqualStrings("why?", of(" /btw  why? ").?);
    try std.testing.expect(of("/btw") == null and of("/btwx y") == null and of("btw y") == null);
}
