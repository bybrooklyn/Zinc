//! What the model writes, watched for its calls.
const std = @import("std");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const url_out = @import("../permissions/url_out.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
pub const prefetch = @import("../web/prefetch.zig");
const loop = @import("../loop.zig");
pub const Event = loop.Event;
pub const Sink = loop.Sink;
const StepOut = loop.StepOut;
pub const Seg = loop.Seg;

/// Collects the text the generator streams, and passes it on. Reasoning also feeds
/// the speculative-search detector (prefetch.zig): one background search per turn.
pub const Tee = struct {
    a: std.mem.Allocator,
    out: Sink,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    content_parts: std.ArrayList(std.ArrayList(u8)) = .empty,
    reasoning_parts: std.ArrayList(std.ArrayList(u8)) = .empty,
    round: usize = 0,

    /// Detector state: the reasoning tail (a cue and its quote can straddle chunks)
    /// and the env it needs to fire. Null: nothing armed.
    watch: ?*Watch = null,

    fn ensure(t: *Tee) !void {
        while (t.content_parts.items.len <= t.round) {
            try t.content_parts.append(t.a, .empty);
            try t.reasoning_parts.append(t.a, .empty);
        }
    }

    pub fn parts(t: *Tee, lists: std.ArrayList(std.ArrayList(u8))) ![]const []const u8 {
        const out = try t.a.alloc([]const u8, lists.items.len);
        for (lists.items, out) |l, *o| o.* = l.items;
        return out;
    }

    pub const Watch = struct {
        p: *prefetch.Prefetch,
        io: std.Io,
        cfg: @import("../web/engines.zig").Config = .{},
        o: @import("../web/web.zig").Options = .{},
        recent: std.ArrayList(u8) = .empty,
        fn feed(w: *Watch, a: std.mem.Allocator, s: []const u8) void {
            w.recent.appendSlice(a, s) catch return;
            if (w.recent.items.len > 4096) w.recent.replaceRange(a, 0, w.recent.items.len - 1024, &.{}) catch {};
            var buf: [prefetch.max_query]u8 = undefined;
            if (prefetch.detect(&buf, w.recent.items)) |q| if (!url_out.wordsCarry(q, &.{})) {
                _ = w.p.fire(w.io, w.cfg, w.o, q); // (one with a key in it waits for the call, which asks)
            };
        }
    };

    pub fn f(ctx: *anyopaque, ev: Event) anyerror!void {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .content => |s| {
                try t.ensure();
                try t.content.appendSlice(t.a, s);
                try t.content_parts.items[t.round].appendSlice(t.a, s);
            },
            .reasoning => |s| {
                try t.ensure();
                try t.reasoning.appendSlice(t.a, s);
                try t.reasoning_parts.items[t.round].appendSlice(t.a, s);
                if (t.watch) |w| w.feed(t.a, s);
            },
            .round_start => |k| {
                t.round = k;
                try t.ensure();
            },
            .round_end => |k| {
                t.round = k;
                try t.ensure();
            },
            else => {},
        }
        try t.out.send(ev);
    }

    pub fn tick(ctx: *anyopaque) anyerror!void {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        if (t.out.tick) |k| try k(t.out.ctx);
    }

    pub fn stopped(ctx: *anyopaque) bool {
        const t: *Tee = @ptrCast(@alignCast(ctx));
        return t.out.isStopped();
    }

    pub fn sink(t: *Tee) Sink {
        return .{ .ctx = t, .f = f, .tick = tick, .can_ask = t.out.can_ask, .answer_now = t.out.answer_now, .stopped = if (t.out.stopped != null) &stopped else null };
    }
};

/// One call's result, as the model reads it.
pub fn toolTurn(a: std.mem.Allocator, segs: *std.ArrayList(Seg), text: []const u8) !void {
    try segs.appendSlice(a, &.{ .{ .text = "<|im_start|>tool\n", .special = true }, .{ .text = text, .special = false }, .{ .text = "\n<|im_end|>\n", .special = true } });
}

/// `segs` and the opening of the answer to them, as ids.
pub fn answerTurn(a: std.mem.Allocator, tok: *const bpe.Tokenizer, thinking: bool, segs: *std.ArrayList(Seg)) ![]const u32 {
    try segs.append(a, .{ .text = if (thinking) "<|im_start|>assistant\n<think>" else "<|im_start|>assistant\n<think></think>", .special = true });
    return tok.encodeSegments(a, segs.items);
}

/// The ids end in an open <think> (an empty answer after the last tool turns, or a reply
/// cut in its thinking): </think> closes it, as the chat template writes a stored reply
/// (thinking off: the prompt has "<think></think>" already).
pub fn closeThink(a: std.mem.Allocator, tok: *const bpe.Tokenizer, thinking: bool, ids: []const u32) ![]const u32 {
    if (!thinking) return ids;
    const e = tok.special_to_id.get("</think>") orelse return ids;
    return std.mem.concat(a, u32, &.{ ids, &.{e} });
}

/// Where a reply's ids stop when none of its calls run: before its first <tool_call>
/// after the reasoning (none: all of them).
pub fn beforeCalls(tok: *const bpe.Tokenizer, r: StepOut) usize {
    const open = tok.special_to_id.get("<tool_call>") orelse return r.ids.len;
    return std.mem.indexOfScalarPos(u32, r.ids, @min(r.reasoning, r.ids.len), open) orelse r.ids.len;
}

/// Where they stop when its calls ran: before a <tool_call> the cut left unclosed.
pub fn beforeOpenCall(tok: *const bpe.Tokenizer, r: StepOut) usize {
    const open = tok.special_to_id.get("<tool_call>") orelse return r.ids.len;
    const close = tok.special_to_id.get("</tool_call>") orelse return r.ids.len;
    const from = @min(r.reasoning, r.ids.len);
    var at: ?usize = null;
    for (r.ids[from..], from..) |id, k| {
        if (id == open) at = k else if (id == close) at = null;
    }
    return at orelse r.ids.len;
}

/// Why a call is not run: answer now (an answer follows), the step limit or a stop (the
/// turn ends).
pub const Cut = enum {
    answer_now,
    limit,
    stop,
    repeat,
    doom,
    pub fn summary(c: Cut) []const u8 {
        return switch (c) {
            .answer_now => "Cancelled by the user",
            .limit => "Not run (step limit)",
            .stop => if (shutdown.requested()) "Not run: Zinc was shut down" else "Stopped by the user",
            .repeat => "Not run (repeated call)",
            .doom => "Not run (repeated failure)",
        };
    }
    pub fn text(c: Cut) []const u8 {
        return switch (c) {
            .answer_now => "Cancelled by the user (answer now): the call was not run. Answer with what you have.",
            .limit => "Not run: the step limit was reached before this call ran.",
            .stop => if (shutdown.requested()) "Zinc was shut down: the call was not run." else "Stopped by the user: the call was not run.",
            .repeat => "Not run: the same call came earlier in this reply; its result is above.",
            .doom => "Not run: the same call failed three times in a row, so the turn stopped.",
        };
    }
};
