//! task: the model hands a piece of work to a helper, the same model in a conversation of its
//! own with the same tools. Only the helper's answer comes back, so a wide search or a long
//! read does not fill the chat. Its prompt starts with the chat's own system text and tools,
//! which the server holds already.
const std = @import("std");
const convo = @import("convo.zig");
const turn = @import("turn.zig");
const coder = @import("coder.zig");
const panel = @import("panel.zig");
const tool = @import("../../tools/tool.zig");
const Chat = @import("repl.zig").Chat;
const Allocator = std.mem.Allocator;

pub const name = "task";

pub const json =
    \\{"type":"function","function":{"name":"task","description":"Give a self-contained piece of work to a helper that starts fresh with the same tools; only its answer comes back. Good for a wide search or a long read whose details you do not need here. It cannot see this conversation: put all it needs into prompt, and say what the answer must contain.","parameters":{"type":"object","properties":{"title":{"type":"string","description":"three to six words"},"prompt":{"type":"string"}},"required":["title","prompt"]}}}
;

const rules = "\n\nYou are a helper for this one task: nobody sees your steps, only your last message. Make it the answer itself, with file:line for what you found, in at most 300 words, and say what you could not find.";
const max_replies = 40;
const max_answer = 12 << 10;

pub fn run(c: *Chat, a: Allocator, x: convo.Call, sink: turn.Sink) !coder.Coder.Answer {
    const k = c.coder orelse return .{ .text = "there is no project to work in" };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch std.json.Value.null;
    const prompt = if (v == .object) tool.str(v.object, "prompt") else null;
    const title = (if (v == .object) tool.str(v.object, "title") else null) orelse "a task";
    const t0 = std.Io.Clock.awake.now(c.io).nanoseconds;
    var q: Quiet = .{ .to = sink, .line = try std.fmt.allocPrint(a, "Helper: {s}", .{title}), .a = a };
    const got = if (prompt) |p| try work(c, k, a, p, &q) else Got{ .ok = false, .text = "prompt is missing" };
    const ms: i64 = @intCast(@divTrunc(std.Io.Clock.awake.now(c.io).nanoseconds - t0, std.time.ns_per_ms));
    const call = try std.json.Stringify.valueAlloc(a, .{ .name = x.name, .arguments = x.args }, .{});
    const sum = try std.fmt.allocPrint(a, "Helper: {s}, {d} step{s}", .{ title, q.steps, if (q.steps == 1) "" else "s" });
    if (sink.tool) |f| try f(sink.ctx, call, sum, if (got.ok) "" else got.text, got.ok, ms);
    if (sink.tool_all) |f| try f(sink.ctx, got.text);
    return .{ .text = got.text, .stop = got.stop };
}

const Got = struct { ok: bool = true, stop: bool = false, text: []const u8 };

fn work(c: *Chat, k: *coder.Coder, a: Allocator, prompt: []const u8, q: *Quiet) !Got {
    if (c.eng != .remote) return .{ .ok = false, .text = "helpers need a running server" };
    var r = c.eng.remote.*;
    r.ahead = null;
    r.conv_id = ""; // its own (these pointed into the other's buffers)
    r.resumed_conv_id = null;
    r.err_msg = "";
    var cv: convo.Convo = .init(c.gpa);
    defer cv.deinit();
    cv.system = c.convo.system;
    cv.think = c.convo.think;
    try cv.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ prompt, rules }) });
    for (0..max_replies) |_| {
        var rep = r.reply(&cv, q.sink()) catch |e| return .{ .ok = false, .stop = e == error.Interrupted, .text = try std.fmt.allocPrint(a, "The helper stopped: {s}", .{if (e == error.Server) r.err_msg else @errorName(e)}) };
        defer rep.deinit(c.gpa);
        // what it read stands behind its answer here
        k.web = k.web or r.web;
        c.eng.remote.web = c.eng.remote.web or r.web;
        c.disp.counted(rep.stats.tokens);
        if (rep.calls.len == 0) {
            const s = std.mem.trim(u8, rep.text, " \r\n\t");
            if (s.len == 0) return .{ .ok = false, .text = "The helper ended without an answer." };
            return .{ .text = try a.dupe(u8, @import("text.zig").completePrefix(s[0..@min(s.len, max_answer)])) };
        }
        try cv.add(.{ .role = .assistant, .content = rep.text, .reasoning = rep.reasoning, .calls = rep.calls });
        for (rep.calls) |y| {
            var arena = std.heap.ArenaAllocator.init(c.gpa);
            defer arena.deinit();
            q.steps += 1;
            const s = q.sink();
            const ans: coder.Coder.Answer = if (std.mem.eql(u8, y.name, name)) .{ .text = "A helper has no helpers: do it yourself." } else try k.call(arena.allocator(), y, s);
            try cv.add(try c.resultOf(arena.allocator(), y.id, ans));
            if (s.stop(s.ctx)) return .{ .ok = false, .stop = true, .text = "The user stopped the helper." };
            if (ans.stop) return .{ .ok = false, .text = "The helper was stuck on the same call." };
        }
    }
    return .{ .ok = false, .text = "The helper used up its steps without an answer. Give it a smaller piece, or do it here." };
}

/// The helper's steps show only as what goes on now; a question of its is asked as ever.
const Quiet = struct {
    to: turn.Sink,
    line: []const u8, // what goes on between its steps
    a: Allocator,
    steps: usize = 0,

    fn sink(q: *Quiet) turn.Sink {
        return .{
            .ctx = q,
            .thinking = silent,
            .text = silent,
            .stop = stop,
            .progress = progress,
            .tool_start = start,
            .diff = if (q.to.diff != null) diff else null,
            .approve = if (q.to.approve != null) approve else null,
            .questions = if (q.to.questions != null) questions else null,
        };
    }

    fn of(ctx: *anyopaque) *Quiet {
        return @ptrCast(@alignCast(ctx));
    }
    fn silent(ctx: *anyopaque, _: []const u8) anyerror!void {
        const q = of(ctx);
        if (q.to.tool_start) |f| try f(q.to.ctx, q.line);
    }
    fn stop(ctx: *anyopaque) bool {
        const q = of(ctx);
        return q.to.stop(q.to.ctx);
    }
    fn progress(ctx: *anyopaque, done: usize, total: usize) void {
        const q = of(ctx);
        if (q.to.progress) |f| f(q.to.ctx, done, total);
    }
    fn start(ctx: *anyopaque, line: []const u8) anyerror!void {
        const q = of(ctx);
        if (q.to.tool_start) |f| try f(q.to.ctx, try std.fmt.allocPrint(q.a, "Helper: {s}", .{line}));
    }
    fn diff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
        const q = of(ctx);
        return q.to.diff.?(q.to.ctx, what, d);
    }
    fn approve(ctx: *anyopaque, n: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
        const q = of(ctx);
        return q.to.approve.?(q.to.ctx, n, args, conv);
    }
    fn questions(ctx: *anyopaque, a: Allocator, qs: []const panel.Question) anyerror!?[]const []const u8 {
        const q = of(ctx);
        return q.to.questions.?(q.to.ctx, a, qs);
    }
};
