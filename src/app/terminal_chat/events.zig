//! What happens in a chat as numbered events, for more screens than the one it runs in. A
//! reader has its own place: it can be slow, or go away and ask for what came after the last
//! number it saw. The model's part is told in the events of Anthropic's Messages API, the rest
//! in events of our own (`zinc.*`). No network here, and no chat uses it yet.
const std = @import("std");
const turn = @import("turn.zig");
const asks = @import("permissions/asks.zig");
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

    /// Events a restart handed over, numbers and all: a screen that stayed open
    /// goes on where it was.
    pub fn restore(l: *Log, kept: []const Event, last: u64) !void {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        for (kept) |e| {
            // (`kind` is not owned here, as in `add`: the caller's stands for the chat)
            try l.list.append(l.gpa, .{ .seq = e.seq, .kind = e.kind, .data = try l.gpa.dupe(u8, e.data) });
            l.bytes += e.data.len;
        }
        l.last = @max(l.last, last);
        for (kept) |e| l.last = @max(l.last, e.seq);
    }

    pub const Kept = struct { seq: u64, events: []Event };

    /// What is still kept, copied on `a`, with the newest number: a screen that joins late
    /// (or was told it missed some) starts from this and then asks for what comes after `seq`.
    pub fn snapshot(l: *Log, a: Allocator) !Kept {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        const kept = l.list.items[l.from..];
        const events = try a.alloc(Event, kept.len);
        for (kept, events) |e, *copy| copy.* = .{ .seq = e.seq, .kind = e.kind, .data = try a.dupe(u8, e.data) };
        return .{ .seq = l.last, .events = events };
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
    cols: usize = 80, // the terminal's width, for the permission question (asks.zig)
    block: enum { none, thinking, text } = .none,
    index: usize = 0, // of the block in its message
    asked: u64 = 0, // questions so far: their ids
    last_what: []u8 = &.{}, // the last diff shown, with the question that follows it (cleared then)
    last_diff: []u8 = &.{},
    stopped: std.atomic.Value(bool) = .init(false), // a stop already logged, until one is not (stop is polled)

    pub fn sink(t: *Tee) turn.Sink {
        const s = t.to;
        return .{
            .ctx = t,
            .thinking = thinking,
            .text = text,
            .stop = stop,
            .again = if (s.again != null) again else null,
            .answer_now = if (s.answer_now != null) answerNow else null,
            .progress = if (s.progress != null) progress else null,
            .writing = if (s.writing != null) writing else null,
            .wrote = if (s.wrote != null) wrote else null,
            .waits = if (s.waits != null) waits else null,
            .tool_start = toolStart,
            .tool = tool,
            .tool_all = if (s.tool_all != null) toolAll else null,
            .pictures = if (s.pictures != null) pictures else null,
            .diff = diff,
            .approve = if (s.approve != null) approve else null,
            .denied = if (s.denied != null) denied else null,
            .ran = if (s.ran != null) ran else null,
            .apart = if (s.apart != null) apart else null,
            .peek = s.peek,
            .questions = if (s.questions != null) questions else null,
        };
    }

    fn of(ctx: *anyopaque) *Tee {
        return @ptrCast(@alignCast(ctx));
    }

    pub fn deinit(t: *Tee) void {
        t.clearShown();
    }

    fn clearShown(t: *Tee) void {
        t.log.gpa.free(t.last_what);
        t.log.gpa.free(t.last_diff);
        t.last_what = &.{};
        t.last_diff = &.{};
    }

    /// The user's own line, as typed.
    pub fn user(t: *Tee, line: []const u8) !void {
        _ = try t.log.add("zinc.user", .{ .line = line });
    }

    /// A note the chat prints.
    pub fn note(t: *Tee, line: []const u8) !void {
        _ = try t.log.add("zinc.note", .{ .line = line });
    }

    /// An error the chat prints.
    pub fn fail(t: *Tee, line: []const u8) !void {
        _ = try t.log.add("zinc.error", .{ .line = line });
    }

    /// A reply begins, and (`end`) is there with its calls.
    pub fn begin(t: *Tee, model: []const u8) !void {
        t.block = .none;
        t.index = 0;
        t.stopped.store(false, .release);
        t.clearShown();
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
        const s = t.to.stop(t.to.ctx);
        if (s and !t.stopped.swap(true, .acq_rel)) _ = t.log.add("zinc.stop", .{}) catch {};
        if (!s) t.stopped.store(false, .release);
        return s;
    }

    fn again(ctx: *anyopaque, why: []const u8) anyerror!void {
        const t = of(ctx);
        return t.to.again.?(t.to.ctx, why);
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

    fn waits(ctx: *anyopaque, who: []const u8) void {
        const t = of(ctx);
        t.to.waits.?(t.to.ctx, who);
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
        t.clearShown();
        t.last_what = try t.log.gpa.dupe(u8, what);
        t.last_diff = try t.log.gpa.dupe(u8, d);
        _ = try t.log.add("zinc.diff", .{ .what = what, .diff = d });
        if (t.to.diff) |f| try f(t.to.ctx, what, d);
    }

    fn approve(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
        const t = of(ctx);
        t.asked += 1;
        const id = t.asked;
        // the question as the panel shows it (asks.zig, as display.zig builds it): a diff with
        // no diff text of its own stands in it as `about`, an unempty one above it, in `diff`
        var ar: std.heap.ArenaAllocator = .init(t.log.gpa);
        defer ar.deinit();
        const x = try asks.of(ar.allocator(), name, args, std.mem.eql(u8, conv, turn.ours), if (t.last_diff.len == 0) t.last_what else "", t.cols);
        _ = try t.log.add("zinc.ask", .{ .id = id, .kind = "permission", .tool = name, .about = args, .question = x.q, .diff = .{ .what = t.last_what, .diff = t.last_diff } });
        const secret = x.q.secret;
        t.clearShown();
        const a = try t.to.approve.?(t.to.ctx, name, args, conv);
        _ = try t.log.add("zinc.answered", .{ .id = id, .answer = if (secret) "" else a });
        return a;
    }

    fn questions(ctx: *anyopaque, a: Allocator, qs: []const Question) anyerror!?[]const []const u8 {
        const t = of(ctx);
        t.asked += 1;
        const id = t.asked;
        _ = try t.log.add("zinc.ask", .{ .id = id, .kind = "questions", .questions = qs });
        t.clearShown();
        const got = try t.to.questions.?(t.to.ctx, a, qs);
        // what was typed for a secret question is not logged; the caller still gets it
        var logged: ?[]const []const u8 = got;
        if (got) |g| {
            const copy = try a.alloc([]const u8, g.len);
            for (g, 0..) |ans, i| copy[i] = if (i < qs.len and qs[i].secret) "" else ans;
            logged = copy;
        }
        _ = try t.log.add("zinc.answered", .{ .id = id, .answers = logged });
        return got;
    }

    fn denied(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
        const t = of(ctx);
        return t.to.denied.?(t.to.ctx, what, why);
    }

    fn ran(ctx: *anyopaque, what: []const u8, how: []const u8, code: ?i32) anyerror!void {
        const t = of(ctx);
        return t.to.ran.?(t.to.ctx, what, how, code);
    }

    fn apart(ctx: *anyopaque, wait: bool) void {
        const t = of(ctx);
        t.to.apart.?(t.to.ctx, wait);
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
    const went = g.c.line("make a.txt");
    l.close();
    th.join();
    _ = try went;
    try std.testing.expectEqualStrings("zinc.user message_start content_block_start content_block_delta content_block_stop message_delta message_stop " ++
        "zinc.diff zinc.ask zinc.answered zinc.tool_end " ++
        "message_start content_block_start content_block_delta content_block_stop message_delta message_stop zinc.note ", kinds.items);
}

test "events: an ask logs the panel question whole, a secret answer is not logged, and nothing the sink had is dropped" {
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const Fake = struct {
        stop_now: bool = false,
        again_why: []const u8 = "",
        waits_who: []const u8 = "",
        diff_what: []const u8 = "",
        diff_text: []const u8 = "",
        approve_tool: []const u8 = "",
        approve_args: []const u8 = "",
        denied_what: []const u8 = "",
        denied_why: []const u8 = "",
        ran_what: []const u8 = "",
        ran_how: []const u8 = "",
        ran_code: ?i32 = null,
        apart_wait: ?bool = null,
        answers: []const []const u8 = &.{},

        fn cast(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn onStop(ctx: *anyopaque) bool {
            return cast(ctx).stop_now;
        }
        fn onAgain(ctx: *anyopaque, why: []const u8) anyerror!void {
            cast(ctx).again_why = why;
        }
        fn onWaits(ctx: *anyopaque, who: []const u8) void {
            cast(ctx).waits_who = who;
        }
        fn onDiff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
            const f = cast(ctx);
            f.diff_what = what;
            f.diff_text = d;
        }
        fn onApprove(ctx: *anyopaque, name: []const u8, args: []const u8, _: []const u8) anyerror![]const u8 {
            const f = cast(ctx);
            f.approve_tool = name;
            f.approve_args = args;
            return "allow";
        }
        fn onDenied(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
            const f = cast(ctx);
            f.denied_what = what;
            f.denied_why = why;
        }
        fn onRan(ctx: *anyopaque, what: []const u8, how: []const u8, code: ?i32) anyerror!void {
            const f = cast(ctx);
            f.ran_what = what;
            f.ran_how = how;
            f.ran_code = code;
        }
        fn onApart(ctx: *anyopaque, wait: bool) void {
            cast(ctx).apart_wait = wait;
        }
        fn onQuestions(ctx: *anyopaque, _: Allocator, _: []const Question) anyerror!?[]const []const u8 {
            return cast(ctx).answers;
        }
    };
    var fake: Fake = .{};
    var pk: @import("../../agent_tools/shell/shell.zig").Peek = .{};
    const wrapped: turn.Sink = .{ .ctx = &fake, .thinking = Fake.put, .text = Fake.put, .stop = Fake.onStop, .again = Fake.onAgain, .waits = Fake.onWaits, .diff = Fake.onDiff, .approve = Fake.onApprove, .denied = Fake.onDenied, .ran = Fake.onRan, .apart = Fake.onApart, .peek = &pk, .questions = Fake.onQuestions };
    var l: Log = .{ .gpa = a, .io = std.testing.io };
    defer l.deinit();
    var t: Tee = .{ .log = &l, .to = wrapped };
    const s = t.sink();
    try std.testing.expect(s.again != null and s.waits != null and s.denied != null and s.ran != null and s.apart != null and s.questions != null);
    try std.testing.expect(s.peek.? == &pk);
    // a sink with none of them: the Tee adds none either (its own logging fields aside)
    const Bare = struct {
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    var bare: Bare = .{};
    var l2: Log = .{ .gpa = a, .io = std.testing.io };
    defer l2.deinit();
    var t2: Tee = .{ .log = &l2, .to = .{ .ctx = &bare, .thinking = Bare.put, .text = Bare.put, .stop = Bare.no } };
    const bs = t2.sink();
    try std.testing.expect(bs.again == null and bs.waits == null and bs.denied == null and bs.ran == null and bs.apart == null and bs.approve == null and bs.questions == null and bs.peek == null);

    try t.user("make a.txt");
    try t.note("a note");
    try t.fail("bad");
    fake.stop_now = true;
    try std.testing.expect(s.stop(s.ctx));
    try std.testing.expect(s.stop(s.ctx)); // polled again: no second event
    fake.stop_now = false;
    try std.testing.expect(!s.stop(s.ctx));
    fake.stop_now = true;
    try std.testing.expect(s.stop(s.ctx));

    try s.again.?(s.ctx, "broke off");
    s.waits.?(s.ctx, "the server");
    try s.denied.?(s.ctx, "rm x", "nobody there");
    try s.ran.?(s.ctx, "make", "exit 2", 2);
    s.apart.?(s.ctx, true);
    try std.testing.expectEqualStrings("broke off", fake.again_why);
    try std.testing.expectEqualStrings("the server", fake.waits_who);
    try std.testing.expectEqualStrings("rm x", fake.denied_what);
    try std.testing.expectEqualStrings("nobody there", fake.denied_why);
    try std.testing.expectEqualStrings("make", fake.ran_what);
    try std.testing.expectEqualStrings("exit 2", fake.ran_how);
    try std.testing.expectEqual(@as(?i32, 2), fake.ran_code);
    try std.testing.expectEqual(@as(?bool, true), fake.apart_wait);

    try s.diff.?(s.ctx, "Run rm x", "");
    try std.testing.expectEqualStrings("Run rm x", fake.diff_what);
    const args = "{\"ask\":\"Run this?\",\"why\":\"It deletes.\",\"yes\":\"Do it\",\"no\":\"Leave it\",\"then\":\"Then it is gone.\",\"always\":\"git push\",\"logins\":true,\"cmd\":\"rm x\"}";
    try std.testing.expectEqualStrings("allow", try s.approve.?(s.ctx, "run_command", args, turn.ours));
    try std.testing.expectEqualStrings("run_command", fake.approve_tool);
    try std.testing.expectEqualStrings(args, fake.approve_args);

    const qs = [_]Question{
        .{ .head = "Mode", .text = "Which mode?", .note = "It decides the rest.", .block = "some block", .many = true, .other = "Say something else", .choices = &.{ .{ .label = "Auto", .note = "It just works.", .first = true }, .{ .label = "Manual", .note = "Asks first" } } },
        .{ .text = "The key?", .other = "Paste it here", .secret = true, .choices = &.{} },
    };
    fake.answers = &.{ "Auto, Manual", "sk-secret-123" };
    const got = try s.questions.?(s.ctx, aa, &qs);
    try std.testing.expectEqualStrings("Auto, Manual", got.?[0]);
    try std.testing.expectEqualStrings("sk-secret-123", got.?[1]); // the caller still gets what was typed

    var events: std.ArrayList(Event) = .empty;
    var r: Reader = .{ .log = &l };
    while (try r.next(aa, false)) |e| try events.append(aa, e);
    var kinds: std.ArrayList(u8) = .empty;
    for (events.items) |e| try kinds.print(aa, "{s} ", .{e.kind});
    try std.testing.expectEqualStrings("zinc.user zinc.note zinc.error zinc.stop zinc.stop zinc.diff zinc.ask zinc.answered zinc.ask zinc.answered ", kinds.items);
    for (events.items) |e| try std.testing.expect(std.mem.indexOf(u8, e.data, "sk-secret-123") == null);

    const ask = events.items[6].data; // the permission question, as the panel shows it
    for ([_][]const u8{
        "\"text\":\"Run this?\"",
        "\"note\":\"It deletes.\"",
        "\"label\":\"Do it\"",
        "\"note\":\"Then it is gone.\"",
        "\"label\":\"Run it, and always allow git push\"",
        "\"label\":\"Leave it\"",
        "\"block\":\"rm x\"",
        "\"many\":false",
        "\"other\":\"Say what to do instead\"",
        "\"diff\":{\"what\":\"Run rm x\",\"diff\":\"\"}",
    }) |sub| try std.testing.expect(std.mem.indexOf(u8, ask, sub) != null);

    const asked = events.items[8].data;
    for ([_][]const u8{
        "\"text\":\"Which mode?\"",
        "\"note\":\"It decides the rest.\"",
        "\"block\":\"some block\"",
        "\"label\":\"Auto\"",
        "\"note\":\"It just works.\"",
        "\"label\":\"Manual\"",
        "\"note\":\"Asks first\"",
        "\"many\":true",
        "\"other\":\"Say something else\"",
        "\"secret\":true",
        "\"text\":\"The key?\"",
    }) |sub| try std.testing.expect(std.mem.indexOf(u8, asked, sub) != null);
    try std.testing.expect(std.mem.indexOf(u8, events.items[9].data, "\"answers\":[\"Auto, Manual\",\"\"]") != null);
}
