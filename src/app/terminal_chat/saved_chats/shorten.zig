//! /compact, and the same by itself once a chat fills four fifths of its context: the model
//! writes down what it needs to go on, and that stands for the conversation from then on.
//! What the user said stays word for word; the whole chat stays in /history.
const std = @import("std");
const convo = @import("../convo.zig");
const turn = @import("../turn.zig");
const count = @import("../screen/stats.zig").count;
const Chat = @import("../repl.zig").Chat;
const saved = @import("saved.zig");
const takeback = @import("takeback.zig");
const journal = @import("journal.zig");
const trim = @import("trim.zig");

const task =
    \\This conversation is about to be cut to make room. Write down what you need to go on without it. You will keep my messages, but nothing else.
    \\- What is done, and what you found out: files with the lines that matter, commands with what they showed, causes.
    \\- What is left, the next step first.
    \\- What was tried and did not work.
    \\Exact names, paths, numbers and error texts, in at most 600 words. No greeting, and do not call a tool.
;

/// The user's messages that are kept, newest first, hold at most this many bytes together.
const keep_words = 12 << 10;

/// Past this many tokens, with old output already out (trim.zig), a chat is slow: a summary helps.
const slow = 48 << 10;

/// (a provider's model does not get slow)
fn slowIn(r: *const @import("../who_answers/remote.zig").Remote) usize {
    return if (r.far() == null) slow else r.n_ctx;
}

/// About a tenth of a small context, or it would be full again at once.
fn keepIn(n_ctx: usize) usize {
    return if (n_ctx == 0) keep_words else @min(keep_words, n_ctx * 2 / 5);
}

test "a small context keeps fewer of the user's words" {
    try std.testing.expectEqual(@as(usize, 12 << 10), keepIn(65536));
    try std.testing.expectEqual(@as(usize, 3276), keepIn(8192));
    try std.testing.expectEqual(@as(usize, 12 << 10), keepIn(0));
}

pub fn due(c: *Chat) bool {
    if (c.eng != .remote) return false;
    const r = c.eng.remote;
    // (new results make it slow only once the model has seen them; room they need at once)
    return r.n_ctx > 0 and (r.last.context > @min(r.n_ctx / 5 * 4, slowIn(r) * 4 / 3) or r.last.context + c.fresh > r.n_ctx / 5 * 4);
}

/// From here on it is done while the user reads, before the next message has to wait for it.
pub fn soon(c: *Chat) bool {
    if (c.eng != .remote or c.convo.msgs.items.len < 4) return false;
    const r = c.eng.remote;
    if (r.far() != null or r.moved) return false; // it costs money: only when there has to be room. And who only looks at another model keeps the chat
    return r.n_ctx > 0 and r.last.context > @min(r.n_ctx / 10 * 7, slowIn(r));
}

pub const Until = struct { ctx: *anyopaque, f: *const fn (*anyopaque) bool };

/// The user's PreCompact hooks: what to keep above all, theirs added. A no of theirs ends it.
fn hooked(c: *Chat, a: std.mem.Allocator, focus: []const u8, until: ?Until, manual: bool) ![]const u8 {
    if (!c.hooks.any(.PreCompact)) return focus;
    c.hookLog();
    const trigger = if (manual) "manual" else "auto";
    var more: std.json.ObjectMap = .empty;
    try more.put(a, "trigger", .{ .string = trigger });
    try more.put(a, "custom_instructions", .{ .string = if (manual) focus else "" });
    const sink: turn.Sink = if (until) |u| .{ .ctx = u.ctx, .thinking = silent, .text = silent, .stop = u.f } else c.sink();
    const said = c.hooks.fire(a, c.io, .PreCompact, trigger, more, if (c.coder) |k| k.modeName() else "default", sink) catch |e| return if (e == error.Interrupted) stopped(c, until) else e;
    if (c.disp.docked and until == null) c.disp.doing("");
    if (said.warn.len > 0) try c.note("{s}", .{said.warn});
    if (said.deny) |why| {
        if (until == null) try c.note("A hook stopped the shortening: {s}", .{why});
        return error.ReplyFailed;
    }
    if (said.context.len == 0) return focus;
    return std.mem.concat(a, u8, &.{ focus, if (focus.len > 0) "\n" else "", said.context });
}

/// `until`: it may be given up, without a word, once this says so. `focus`: what to keep above all, in the user's words.
/// `manual`: the user asked for it (/compact).
pub fn run(c: *Chat, focus: []const u8, until: ?Until, manual: bool) !void {
    if (c.eng != .remote) return c.note("/compact works with a running server (`zn serve`)", .{});
    const r = c.eng.remote;
    const msgs = c.convo.msgs.items;
    if (msgs.len < 2) return c.note("Nothing to shorten yet.", .{});
    const was = r.last.context;
    const mid = msgs[msgs.len - 1].role != .assistant; // in the middle of an exchange
    const from = if (mid) c.lastExchange() orelse msgs.len else msgs.len; // it goes on in the new one
    var hooks_arena = std.heap.ArenaAllocator.init(c.gpa);
    defer hooks_arena.deinit();
    const sum = try ask(c, try hooked(c, hooks_arena.allocator(), focus, until, manual), until);
    defer c.gpa.free(sum);
    if (c.leave.now()) return error.ReplyFailed; // another terminal may be waiting for this very one

    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var kept: std.ArrayList(convo.Msg) = .empty;
    var room: usize = keepIn(r.n_ctx);
    var before: usize = 0; // of them stand before the summary
    var i = c.convo.msgs.items.len;
    while (i > 0) {
        i -= 1;
        const m = c.convo.msgs.items[i];
        const open = i == from; // the one being worked on, with its picture: a job that ended can be it
        if (!open and !m.words()) continue;
        if (!open and m.content.len > room and kept.items.len > 0) if (i > from) continue else break;
        room -|= m.content.len;
        try kept.append(a, .{ .role = .user, .content = try a.dupe(u8, m.content), .aside = !open, .images = if (open) try own(a, m.images) else &.{}, .videos = if (open) try ownMedia(a, m.videos) else &.{}, .audios = if (open) try ownMedia(a, m.audios) else &.{} });
        before += @intFromBool(i < from);
    }
    std.mem.reverse(convo.Msg, kept.items);
    const text = try std.mem.concat(a, u8, &.{ convo.sum_mark, sum });
    c.shortened += 1;
    // (what is in the store needs no journal; where that failed the journal stays)
    if (mid) if (saved.persist(c)) |_| journal.done(c) else |e| try c.fail("Not saved in {s} ({s}). Free space or fix that folder; it saves again at the next message.", .{ if (c.store) |s| s.dir else "(no store)", @errorName(e) });
    const failed = c.failed;
    try takeback.setAside(c, .compact, from); // the full one stays as it was saved
    for (kept.items[0..before]) |m| try c.convo.add(m);
    try c.convo.add(.{ .role = .user, .content = text, .aside = true });
    for (kept.items[before..]) |m| try c.convo.add(m);
    c.failed = switch (failed) { // what got no answer still waits for /retry: "too long" is told with /compact
        .none, .here => failed,
        .held => |t| .{ .held = try c.convo.arena.allocator().dupe(u8, t) },
        .out => |m| blk: {
            try c.convo.add(m);
            break :blk .{ .out = c.convo.pop().? };
        },
    };
    if (c.coder) |k| if (k.ground) |g| g.retell();
    if (c.coder) |k| k.undoRenumber(saved.rowOf(c.convo.msgs.items, c.lastExchange() orelse 0));
    try c.persist(); // from here on the work is in this one: it needs a name for its journal and its lock
    if (c.store) |s| if (c.conv_id) |id| if (c.back.past) |p| if (p.id) |old| s.append(a, id, .{ .t = "from", .id = old, .row = p.row }) catch {}; // (replay.zig shows that one above it)
    var bytes: usize = c.convo.system.len + r.project.len;
    for (c.convo.msgs.items) |m| bytes += m.content.len;
    r.last.context = bytes / 4; // until the next reply counts it
    c.counted = c.convo.msgs.items.len;
    c.fresh = 0;
    c.disp.seedMeters(r.last.context, r.n_ctx, 0);
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    try c.note("Shortened: {s} tokens are about {s} now. /undo brings it back.", .{ count(&b1, was), count(&b2, r.last.context) });
    const trigger = if (manual) "manual" else "auto";
    @import("../extensions/hook_more.zig").tell(c, .PostCompact, trigger, &.{ .{ "trigger", trigger }, .{ "compact_summary", sum } });
}

const tries = 3; // for one that calls a tool all the same

/// The model's own account, over the conversation as it stands (it is read already).
fn ask(c: *Chat, focus: []const u8, until: ?Until) ![]u8 {
    const r = c.eng.remote;
    const text = if (focus.len == 0) try c.gpa.dupe(u8, task) else try std.fmt.allocPrint(c.gpa, "{s}\nAbove all keep: {s}", .{ task, focus });
    defer c.gpa.free(text);
    const show = c.sink();
    if (show.tool_start) |f| try f(show.ctx, "Shortening the chat");
    const quiet: turn.Sink = if (until) |u| .{ .ctx = u.ctx, .thinking = silent, .text = silent, .again = turn.unseen, .stop = u.f } else .{ .ctx = show.ctx, .thinking = silent, .text = silent, .again = turn.unseen, .stop = show.stop, .progress = show.progress };
    const at = c.convo.msgs.items.len;
    defer c.convo.msgs.shrinkRetainingCapacity(at);
    try c.convo.add(.{ .role = .user, .content = text, .aside = true });
    r.no_calls = true;
    defer r.no_calls = false;
    for (0..tries) |i| {
        var x = trim.reply(c, quiet) catch |e| {
            if (e == error.Interrupted) return stopped(c, until);
            if (until == null) try c.fail("Could not shorten the chat: {s}", .{if (e == error.Server) std.mem.trimEnd(u8, if (std.mem.indexOf(u8, r.err_msg, "/retry")) |at_| r.err_msg[0..at_] else r.err_msg, " ;") else @errorName(e)}); // (it stays as it was, and it goes on by itself)
            return error.ReplyFailed;
        };
        defer x.deinit(c.gpa);
        const s = std.mem.trim(u8, x.text, " \r\n\t");
        if (s.len >= 40 and !x.stats.interrupted and x.calls.len == 0) return c.gpa.dupe(u8, s);
        if (x.stats.interrupted) return stopped(c, until);
        if (x.calls.len == 0 or i + 1 == tries) break;
        // (Claude is only told not to call one, as_messages.zig: then it is told again, behind what it has read)
        try c.convo.add(.{ .role = .assistant, .content = x.text, .reasoning = x.reasoning, .calls = x.calls, .by = x.by, .proof = x.proof });
        for (x.calls) |y| try c.convo.add(.{ .role = .tool, .content = "Not run. No tool now: write the account itself, as text.", .call_id = y.id });
    }
    if (until == null) try c.fail("Could not shorten the chat. /compact tries again, /clear starts a new one.", .{});
    return error.ReplyFailed;
}

/// The user broke in: no fault, and nothing has changed.
fn stopped(c: *Chat, until: ?Until) error{ ReplyFailed, WriteFailed, OutOfMemory } {
    if (until == null) c.note("Stopped. The chat stays as it was.", .{}) catch {};
    return error.ReplyFailed;
}

fn own(a: std.mem.Allocator, list: []const convo.Image) ![]const convo.Image {
    const out = try a.dupe(convo.Image, list);
    for (out) |*x| x.* = .{ .b64 = try a.dupe(u8, x.b64), .mime = try a.dupe(u8, x.mime) };
    return out;
}

fn ownMedia(a: std.mem.Allocator, list: []const convo.Media) ![]const convo.Media {
    const out = try a.dupe(convo.Media, list);
    for (out) |*x| x.* = .{ .b64 = try a.dupe(u8, x.b64), .mime = try a.dupe(u8, x.mime) };
    return out;
}

fn silent(_: *anyopaque, _: []const u8) anyerror!void {}
