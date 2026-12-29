//! What happens in a chat as numbered events, for more screens than the one it runs in. A
//! reader has its own place: it can be slow, or go away and ask for what came after the last
//! number it saw. The model's part is told in the events of Anthropic's Messages API, the rest
//! in events of our own (`zinc.*`). No network here, and no chat uses it yet.
const std = @import("std");
const turn = @import("turn.zig");
const convo = @import("convo.zig");
const Picture = @import("../../agent_tools/files/picture.zig").Picture;
const Question = @import("screen/panel.zig").Question;
const Allocator = std.mem.Allocator;

/// `data` is one JSON object, its "type" the same as `kind`.
pub const Event = struct { seq: u64, kind: []const u8, data: []const u8 };

pub const Log = struct {
    gpa: Allocator,
    io: std.Io,
    max: usize = 8 << 20, // bytes kept; the oldest go first
    mu: std.Io.Mutex = .init,
    more: std.Io.Condition = .init,
    list: std.ArrayList(Event) = .empty,
    from: usize = 0, // the first in `list` that is still there
    bytes: usize = 0,
    last: u64 = 0, // the newest number; the first is 1
    shut: bool = false,

    pub fn deinit(l: *Log) void {
        for (l.list.items[l.from..]) |e| l.gpa.free(e.data);
        l.list.deinit(l.gpa);
    }

    /// One more, `v` its fields besides the type (a struct). Its number.
    pub fn add(l: *Log, comptime kind: []const u8, v: anytype) !u64 {
        var w: std.Io.Writer.Allocating = .init(l.gpa);
        defer w.deinit();
        try w.writer.writeAll("{\"type\":\"" ++ kind ++ "\"");
        inline for (@typeInfo(@TypeOf(v)).@"struct".field_names) |f| {
            try w.writer.writeAll(",\"" ++ f ++ "\":");
            try std.json.Stringify.value(@field(v, f), .{}, &w.writer);
        }
        try w.writer.writeAll("}");
        const data = try w.toOwnedSlice();
        errdefer l.gpa.free(data);
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        try l.list.append(l.gpa, .{ .seq = l.last + 1, .kind = kind, .data = data });
        l.last += 1;
        l.bytes += data.len;
        while (l.bytes > l.max and l.list.items.len - l.from > 1) : (l.from += 1) {
            l.bytes -= l.list.items[l.from].data.len;
            l.gpa.free(l.list.items[l.from].data);
        }
        if (l.from > 1024 and l.from * 2 > l.list.items.len) {
            l.list.replaceRangeAssumeCapacity(0, l.from, &.{});
            l.from = 0;
        }
        l.more.broadcast(l.io);
        return l.last;
    }

    /// The session is over: readers get the rest, then null.
    pub fn close(l: *Log) void {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        l.shut = true;
        l.more.broadcast(l.io);
    }
};

/// One screen's place in a log.
pub const Reader = struct {
    log: *Log,
    after: u64 = 0, // the last number it has

    /// The next one, a copy on `a`. Null: there is none now (`wait`: there will be none).
    /// error.Missed: it is gone already, or was never here: the screen needs the whole chat anew.
    pub fn next(r: *Reader, a: Allocator, wait: bool) error{ Missed, OutOfMemory }!?Event {
        const l = r.log;
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        if (r.after > l.last) return error.Missed; // (numbers of another session)
        while (r.after == l.last) {
            if (l.shut or !wait) return null;
            l.more.waitUncancelable(l.io, &l.mu);
        }
        const all = l.list.items[l.from..];
        if (all[0].seq > r.after + 1) return error.Missed;
        const e = all[r.after + 1 - all[0].seq];
        const data = try a.dupe(u8, e.data);
        r.after = e.seq;
        return .{ .seq = e.seq, .kind = e.kind, .data = data };
    }
};

/// Between a chat and where it shows: writes down what goes through.
pub const Tee = struct {
    log: *Log,
    to: turn.Sink,
    block: enum { none, thinking, text } = .none,
    index: usize = 0, // of the block in its message
    asked: u64 = 0, // questions so far: their ids

    pub fn sink(t: *Tee) turn.Sink {
        const s = t.to;
        return .{
            .ctx = t,
            .thinking = thinking,
            .text = text,
            .stop = stop,
            .answer_now = if (s.answer_now != null) answerNow else null,
            .progress = if (s.progress != null) progress else null,
            .writing = if (s.writing != null) writing else null,
            .wrote = if (s.wrote != null) wrote else null,
            .tool_start = toolStart,
            .tool = tool,
            .tool_all = if (s.tool_all != null) toolAll else null,
            .pictures = if (s.pictures != null) pictures else null,
            .diff = diff,
            .approve = if (s.approve != null) approve else null,
            .questions = if (s.questions != null) questions else null,
        };
    }

    fn of(ctx: *anyopaque) *Tee {
        return @ptrCast(@alignCast(ctx));
    }

    /// A reply begins, and (`end`) is there with its calls.
    pub fn begin(t: *Tee, model: []const u8) !void {
        t.block = .none;
        t.index = 0;
        _ = try t.log.add("message_start", .{ .message = .{ .type = "message", .role = "assistant", .model = model, .content = [0]u8{}, .stop_reason = null } });
    }

    pub fn end(t: *Tee, calls: []const convo.Call, tokens: usize, cut: bool) !void {
        try t.enter(.none);
        for (calls) |c| {
            _ = try t.log.add("content_block_start", .{ .index = t.index, .content_block = .{ .type = "tool_use", .id = c.id, .name = c.name, .input = struct {}{} } });
            _ = try t.log.add("content_block_delta", .{ .index = t.index, .delta = .{ .type = "input_json_delta", .partial_json = c.args } });
            _ = try t.log.add("content_block_stop", .{ .index = t.index });
            t.index += 1;
        }
        _ = try t.log.add("message_delta", .{ .delta = .{ .stop_reason = if (cut) "max_tokens" else if (calls.len > 0) "tool_use" else "end_turn" }, .usage = .{ .output_tokens = tokens } });
        _ = try t.log.add("message_stop", .{});
    }

    fn enter(t: *Tee, b: @FieldType(Tee, "block")) !void {
        if (t.block == b) return;
        if (t.block != .none) {
            _ = try t.log.add("content_block_stop", .{ .index = t.index });
            t.index += 1;
        }
        t.block = b;
        switch (b) {
            .none => {},
            .thinking => _ = try t.log.add("content_block_start", .{ .index = t.index, .content_block = .{ .type = "thinking", .thinking = "" } }),
            .text => _ = try t.log.add("content_block_start", .{ .index = t.index, .content_block = .{ .type = "text", .text = "" } }),
        }
    }

    fn thinking(ctx: *anyopaque, s: []const u8) anyerror!void {
        const t = of(ctx);
        try t.enter(.thinking);
        _ = try t.log.add("content_block_delta", .{ .index = t.index, .delta = .{ .type = "thinking_delta", .thinking = s } });
        return t.to.thinking(t.to.ctx, s);
    }

    fn text(ctx: *anyopaque, s: []const u8) anyerror!void {
        const t = of(ctx);
        try t.enter(.text);
        _ = try t.log.add("content_block_delta", .{ .index = t.index, .delta = .{ .type = "text_delta", .text = s } });
        return t.to.text(t.to.ctx, s);
    }

    fn stop(ctx: *anyopaque) bool {
        const t = of(ctx);
        return t.to.stop(t.to.ctx);
    }

    fn answerNow(ctx: *anyopaque) bool {
        const t = of(ctx);
        return t.to.answer_now.?(t.to.ctx);
    }

    fn progress(ctx: *anyopaque, n: usize, all: usize) void {
        const t = of(ctx);
        t.to.progress.?(t.to.ctx, n, all);
    }

    fn wrote(ctx: *anyopaque, tokens: usize) void {
        const t = of(ctx);
        t.to.wrote.?(t.to.ctx, tokens);
    }

    fn writing(ctx: *anyopaque, name: []const u8, what: []const u8, lines: usize, tokens: usize) void {
        const t = of(ctx);
        t.to.writing.?(t.to.ctx, name, what, lines, tokens);
    }

    fn toolStart(ctx: *anyopaque, line: []const u8) anyerror!void {
        const t = of(ctx);
        _ = try t.log.add("zinc.tool_start", .{ .line = line });
        if (t.to.tool_start) |f| try f(t.to.ctx, line);
    }

    fn tool(ctx: *anyopaque, call: []const u8, sum: []const u8, show: []const u8, ok: bool, ms: i64) anyerror!void {
        const t = of(ctx);
        _ = try t.log.add("zinc.tool_end", .{ .call = call, .line = sum, .show = show, .ok = ok, .ms = ms });
        if (t.to.tool) |f| try f(t.to.ctx, call, sum, show, ok, ms);
    }

    fn toolAll(ctx: *anyopaque, s: []const u8) anyerror!void {
        const t = of(ctx);
        return t.to.tool_all.?(t.to.ctx, s);
    }

    fn pictures(ctx: *anyopaque, l: []const Picture) anyerror!void {
        const t = of(ctx);
        return t.to.pictures.?(t.to.ctx, l);
    }

    fn diff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
        const t = of(ctx);
        _ = try t.log.add("zinc.diff", .{ .what = what, .diff = d });
        if (t.to.diff) |f| try f(t.to.ctx, what, d);
    }

    fn approve(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
        const t = of(ctx);
        t.asked += 1;
        const id = t.asked;
        _ = try t.log.add("zinc.ask", .{ .id = id, .kind = "permission", .tool = name, .about = args });
        const a = try t.to.approve.?(t.to.ctx, name, args, conv);
        _ = try t.log.add("zinc.answered", .{ .id = id, .answer = a });
        return a;
    }

    fn questions(ctx: *anyopaque, a: Allocator, qs: []const Question) anyerror!?[]const []const u8 {
        const t = of(ctx);
        t.asked += 1;
        const id = t.asked;
        const texts = try a.alloc([]const u8, qs.len);
        for (qs, texts) |q, *x| x.* = q.text;
        _ = try t.log.add("zinc.ask", .{ .id = id, .kind = "questions", .questions = texts });
        const got = try t.to.questions.?(t.to.ctx, a, qs);
        _ = try t.log.add("zinc.answered", .{ .id = id, .answers = got });
        return got;
    }
};

test "events: a screen that comes back gets what it missed; one that is too late is told so" {
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    var l: Log = .{ .gpa = a, .io = std.testing.io, .max = 400 };
    defer l.deinit();
    var r: Reader = .{ .log = &l };
    try std.testing.expect(try r.next(ar.allocator(), false) == null);
    for (0..3) |i| try std.testing.expectEqual(i + 1, try l.add("zinc.job", .{ .n = i, .line = "a \"b\"" }));
    const one = (try r.next(ar.allocator(), false)).?;
    try std.testing.expect(one.seq == 1 and std.mem.eql(u8, one.kind, "zinc.job"));
    try std.testing.expectEqualStrings("{\"type\":\"zinc.job\",\"n\":0,\"line\":\"a \\\"b\\\"\"}", one.data);
    var back: Reader = .{ .log = &l, .after = 2 };
    try std.testing.expectEqual(@as(u64, 3), (try back.next(ar.allocator(), false)).?.seq);
    for (0..5000) |i| _ = try l.add("zinc.job", .{ .n = i, .line = "" });
    try std.testing.expect(l.bytes <= 400 and l.list.items.len < 3000);
    try std.testing.expectError(error.Missed, r.next(ar.allocator(), false));
    r.after = l.last - 1;
    try std.testing.expectEqual(l.last, (try r.next(ar.allocator(), false)).?.seq);
    r.after = l.last + 7; // another session's
    try std.testing.expectError(error.Missed, r.next(ar.allocator(), false));
}

test "events: a whole exchange, read by another thread while it runs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("coding/coder_test.zig");
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}), rig.says("It is there.") });
    defer g.deinit();
    g.answers = &.{"y"};
    var l: Log = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer l.deinit();
    var t: Tee = .{ .log = &l, .to = g.c.disp.sink() };
    const T = struct {
        fn read(log: *Log, a: Allocator, out: *std.ArrayList(u8)) void {
            var r: Reader = .{ .log = log };
            while (r.next(a, true) catch null) |e| out.print(a, "{s} ", .{e.kind}) catch {};
        }
    };
    var kinds: std.ArrayList(u8) = .empty;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const th = try std.Thread.spawn(.{}, T.read, .{ &l, ar.allocator(), &kinds });
    g.c.to = t.sink();
    g.c.tee = &t;
    const went = g.c.send("make a.txt");
    l.close();
    th.join();
    try went;
    try std.testing.expectEqualStrings("message_start content_block_start content_block_delta content_block_stop message_delta message_stop " ++
        "zinc.diff zinc.ask zinc.answered zinc.tool_end " ++
        "message_start content_block_start content_block_delta content_block_stop message_delta message_stop ", kinds.items);
}
