//! Several tools at the same time.
const std = @import("std");
const libc = @import("../operating_systems/pc.zig").c;
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const builtins = @import("builtins.zig");
const files_test = @import("files/files_test.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
const prefetch = @import("web/prefetch.zig");
const webtools = @import("web/webtools.zig");
const loop_test = @import("loop_test.zig");
pub const testing = loop_test.testing;
const Script = loop_test.Script;
const Events = loop_test.Events;
const setup = loop_test.setup;
const fakeSearch = loop_test.fakeSearch;
const call_rf = loop_test.call_rf;
const StreamSlow = loop_test.StreamSlow;
const slow_call = loop_test.slow_call;

const Slow = struct {
    /// Tracks the most calls running at once (the overlap the harness did not have).
    running: std.atomic.Value(i64) = .init(0),
    peak: std.atomic.Value(i64) = .init(0),
    delay_ms: u64 = 0,
    serial_max: std.atomic.Value(i64) = .init(0),
    /// Deterministic overlap: a call blocks until `barrier_n` calls are in, then all
    /// proceed. A serial round can never reach it, so it waits out one bounded timeout
    /// (150 ms, once) and reports not-met — no wall-clock assertion anywhere.
    barrier_n: i64 = 0,
    in_barrier: std.atomic.Value(i64) = .init(0),
    barrier_met: std.atomic.Value(bool) = .init(false),

    fn bump(s: *Slow, ser: bool) void {
        const n = s.running.fetchAdd(1, .acq_rel) + 1;
        if (ser) {
            var cur = s.serial_max.load(.acquire);
            while (cur < n) {
                if (s.serial_max.cmpxchgStrong(cur, n, .acq_rel, .monotonic)) |c| {
                    cur = c;
                } else break;
            }
        } else while (true) {
            const cur = s.peak.load(.acquire);
            if (n <= cur or s.peak.cmpxchgStrong(cur, n, .acq_rel, .monotonic) == null) break;
        }
    }
    pub fn call(_: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
        return .{ .text = try std.fmt.allocPrint(c.arena, "slow {s}", .{tool.str(args, "path") orelse "?"}), .summary = "Slow" };
    }
    fn work(s: *Slow, ser: bool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
        s.bump(ser);
        defer _ = s.running.fetchSub(1, .acq_rel);
        if (s.barrier_n > 0) {
            // Count only calls in at once: arrive, wait for the full house, leave.
            // Serially the count never reaches barrier_n, each call times out alone.
            const inside = s.in_barrier.fetchAdd(1, .acq_rel) + 1;
            defer _ = s.in_barrier.fetchSub(1, .acq_rel);
            if (inside >= s.barrier_n) s.barrier_met.store(true, .release);
            var waited_ms: u64 = 0;
            while (s.in_barrier.load(.acquire) < s.barrier_n and waited_ms < 150) : (waited_ms += 2) {
                std.atomic.spinLoopHint();
                var ts: libc.timespec = .{ .sec = 0, .nsec = 2 * 1_000_000 };
                _ = libc.nanosleep(&ts, null);
            }
            if (s.in_barrier.load(.acquire) >= s.barrier_n) s.barrier_met.store(true, .release);
        } else if (s.delay_ms > 0) {
            const ts: libc.timespec = .{ .sec = @intCast(s.delay_ms / 1000), .nsec = @intCast((s.delay_ms % 1000) * 1_000_000) };
            _ = libc.nanosleep(&ts, null);
        }
        return call(undefined, c, args);
    }
};

fn tcalls(a: std.mem.Allocator, name: []const u8, paths: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (paths) |p| try out.print(a, "<tool_call>\n<function={s}>\n<parameter=path>\n{s}\n</parameter>\n</function>\n</tool_call>", .{ name, p });
    return out.items;
}

test "parallel round: 3 calls meet at a barrier, order kept, run_code stays serial (deterministic)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    var slow: Slow = .{};
    const slowTool = struct {
        slow: *Slow,
        ser: bool,
        fn f(t: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
            const s: *Slow = @ptrCast(@alignCast(t.ctx.?));
            _ = serTag(t);
            return s.work(serTag(t), c, args);
        }
        fn serTag(t: *const tool.Tool) bool {
            return std.mem.eql(u8, t.name, "run_code");
        }
    };
    _ = slowTool;
    try reg.add(.{ .name = "fetch_url", .description = "f", .schema = "{}", .verb = "Reading", .subject = "path", .free = true, .ctx = &slow, .call = struct {
        fn f(t: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
            const s: *Slow = @ptrCast(@alignCast(t.ctx.?));
            return s.work(false, c, args);
        }
    }.f });
    try reg.add(.{ .name = "run_code", .description = "c", .schema = "{}", .verb = "Running", .serial = true, .ctx = &slow, .call = struct {
        fn f(t: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
            const s: *Slow = @ptrCast(@alignCast(t.ctx.?));
            return s.work(true, c, args);
        }
    }.f });
    const tenv: tool.Env = .{};
    const round = try tcalls(a, "fetch_url", &.{ "a", "b", "c" });
    const run2 = try tcalls(a, "run_code", &.{ "x", "y" });
    const run3 = try std.fmt.allocPrint(a, "{s}{s}done", .{ round, run2 });
    // Deterministic overlap: each call blocks until 3 are in at once. Serially that
    // never happens (one bounded wait per call, then it proceeds); in parallel all
    // 3 meet. No assertion below reads a clock.
    slow.barrier_n = 3;
    // serial: the barrier is never met, peak stays 1
    var s1: Script = .{ .tok = &tok, .replies = &.{ round, "done" } };
    var e1: Events = .{ .a = a };
    slow.running.store(0, .release);
    slow.peak.store(0, .release);
    slow.in_barrier.store(0, .release);
    slow.barrier_met.store(false, .release);
    var o1 = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s1, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &e1, .f = Events.f });
    defer o1.deinit();
    try testing.expectEqual(@as(usize, 3), o1.steps.len);
    try testing.expectEqualStrings("slow a", o1.steps[0].text);
    try testing.expectEqualStrings("slow b", o1.steps[1].text);
    try testing.expectEqualStrings("slow c", o1.steps[2].text);
    try testing.expectEqual(@as(i64, 1), slow.peak.load(.acquire));
    try testing.expect(!slow.barrier_met.load(.acquire));
    // parallel (harness): all 3 are in at once, so the barrier is met; order kept
    var s2: Script = .{ .tok = &tok, .replies = &.{ round, "done" } };
    var e2: Events = .{ .a = a };
    slow.running.store(0, .release);
    slow.peak.store(0, .release);
    slow.serial_max.store(0, .release);
    slow.in_barrier.store(0, .release);
    slow.barrier_met.store(false, .release);
    var o2 = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s2, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &e2, .f = Events.f });
    defer o2.deinit();
    try testing.expectEqual(@as(usize, 3), o2.steps.len);
    try testing.expectEqualStrings("slow a", o2.steps[0].text);
    try testing.expectEqualStrings("slow b", o2.steps[1].text);
    try testing.expectEqualStrings("slow c", o2.steps[2].text);
    try testing.expect(slow.barrier_met.load(.acquire));
    try testing.expectEqual(@as(i64, 3), slow.peak.load(.acquire));
    // run_code in a parallel round: serial calls never overlap, even beside fetchers;
    // give them their own short delay so any overlap would show in serial_max
    slow.barrier_n = 0;
    slow.delay_ms = 30;
    slow.in_barrier.store(0, .release);
    slow.barrier_met.store(false, .release);
    var s3: Script = .{ .tok = &tok, .replies = &.{ run3, "done" } };
    var e3: Events = .{ .a = a };
    slow.running.store(0, .release);
    slow.serial_max.store(0, .release);
    var o3 = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s3, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &e3, .f = Events.f });
    defer o3.deinit();
    try testing.expectEqual(@as(usize, 5), o3.steps.len);
    try testing.expectEqualStrings("slow x", o3.steps[3].text);
    try testing.expectEqualStrings("slow y", o3.steps[4].text);
    try testing.expectEqual(@as(i64, 1), slow.serial_max.load(.acquire));
}

test "run_code through the loop: real code in the sandbox, its files, no host files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (builtins.sandbox.check(a, testing.io) != null) return error.SkipZigTest;
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try files_test.tmpStore(a, &tmp);
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try builtins.addAll(&reg);
    const tenv: tool.Env = .{ .io = testing.io, .store = &store };
    const py = "<tool_call>\n<function=run_code>\n<parameter=language>\npython\n</parameter>\n<parameter=code>\nopen('sq.txt','w').write(str(sum(i*i for i in range(10))))\nprint('sum', 285)\n</parameter>\n</function>\n</tool_call>";
    const sh = "<tool_call>\n<function=run_code>\n<parameter=language>\nbash\n</parameter>\n<parameter=code>\ncat sq.txt; cat /etc/passwd ~/.ssh/id_rsa\n</parameter>\n</function>\n</tool_call>";
    var script: Script = .{ .tok = &tok, .replies = &.{ py, sh, "done" } };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "c1" }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expect(o.steps[0].ok and std.mem.indexOf(u8, o.steps[0].text, "stdout:\nsum 285\n") != null);
    try testing.expectEqualStrings("/zinc/files/w/c1/sq.txt", o.steps[0].files[0].url);
    // the workspace persists between calls; the host's files do not exist inside
    try testing.expect(!o.steps[1].ok);
    try testing.expect(std.mem.indexOf(u8, o.steps[1].text, "stdout:\n285") != null);
    try testing.expect(std.mem.indexOf(u8, o.steps[1].text, "root:") == null);
    try testing.expectEqualStrings("done", o.content);
}

// Speculative search (search while thinking): a scripted generator that streams a
// quoted query in reasoning, then calls web_search. The real webSearch runs against
// the fake engine; its request count is the fake's, via the prefetch search_fn.
const SearchScript = struct {
    tok: *const @import("../engine/tokenizer/bpe.zig").Tokenizer,
    replies: []const []const u8,
    i: usize = 0,
    pub fn step(ctx: *anyopaque, a: std.mem.Allocator, _: []const u32, _: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
        const s: *SearchScript = @ptrCast(@alignCast(ctx));
        const idx = @min(s.i, s.replies.len - 1);
        const text = s.replies[idx];
        s.i += 1;
        // stream reasoning in two chunks, so the cue+quote can straddle a chunk;
        // the tool call itself is never reasoning, so it is not split.
        const call_at = std.mem.indexOf(u8, text, "<tool_call>") orelse text.len;
        const split = if (call_at > 0) std.mem.indexOf(u8, text[0..call_at], "\x00") else null;
        if (split) |at| {
            try sink.send(.{ .reasoning = text[0..at] });
            try sink.send(.{ .reasoning = text[at + 1 .. call_at] });
        } else if (call_at > 0) try sink.send(.{ .reasoning = text[0..call_at] });
        var calls: std.ArrayList([]const u8) = .empty;
        var rest = text;
        while (std.mem.indexOf(u8, rest, "<tool_call>")) |at| {
            const end = std.mem.indexOf(u8, rest, "</tool_call>").?;
            try calls.append(a, rest[at + "<tool_call>".len .. end]);
            rest = rest[end + "</tool_call>".len ..];
        }
        const ids = try s.tok.encode(a, text);
        return .{ .ids = ids, .calls = calls.items };
    }
};

fn searchCall(a: std.mem.Allocator, q: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<tool_call>\n<function=web_search>\n<parameter=query>\n{s}\n</parameter>\n</function>\n</tool_call>", .{q});
}

test "search while thinking: a matching call uses the prefetch, a different one searches, off stays off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "web_search", .description = "s", .schema = webtools.search_schema, .verb = "Searching", .subject = "query", .untrusted = true, .free = true, .call = webtools.webSearch });
    const mk = struct {
        fn tenv(p: *prefetch.Prefetch, off: bool) tool.Env {
            return .{ .io = std.testing.io, .web = .{ .allow_private = true, .pace_ms = 0, .timeout_ms = 3000 }, .search_off = off, .prefetch = p };
        }
    }.tenv;
    // matching: reasoning says search for "zig release notes", the call asks that
    {
        var p: prefetch.Prefetch = .{ .search_fn = fakeSearch };
        const tenv = mk(&p, false);
        var s: SearchScript = .{ .tok = &tok, .replies = &.{ try std.fmt.allocPrint(a, "I should search for \x00\"zig release notes\" first.\n{s}", .{try searchCall(a, "zig release notes")}), "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = SearchScript.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        defer p.join();
        try testing.expectEqual(@as(usize, 1), p.fired);
        try testing.expect(o.steps.len == 1 and o.steps[0].ok);
        try testing.expect(std.mem.indexOf(u8, o.steps[0].text, "example.org/a") != null);
    }
    // non-matching: the call asks something else; the prefetch is discarded (fired once, spent)
    {
        var p: prefetch.Prefetch = .{ .search_fn = fakeSearch };
        const tenv = mk(&p, false);
        var s: SearchScript = .{ .tok = &tok, .replies = &.{ try std.fmt.allocPrint(a, "Let me search for \x00\"zig release notes\" first.\n{s}", .{try searchCall(a, "python packed arrays")}), "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = SearchScript.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        defer p.join();
        try testing.expectEqual(@as(usize, 1), p.fired); // fired once for the thought query
        try testing.expect(o.steps.len == 1); // the real call still ran (chain, no network in test)
    }
    // a thought with a key in it sends nothing: only the call does, which asks first
    {
        var p: prefetch.Prefetch = .{ .search_fn = fakeSearch };
        const tenv = mk(&p, false);
        var s: SearchScript = .{ .tok = &tok, .replies = &.{ "I should search for \x00\"docs for sk4f9a8b7c6d5e4f3a2b1c0d\".", "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = SearchScript.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        defer p.join();
        try testing.expectEqual(@as(usize, 0), p.fired);
    }
    // off switch: search_off means the detector never fires
    {
        var p: prefetch.Prefetch = .{ .search_fn = fakeSearch };
        const tenv = mk(&p, true);
        var s: SearchScript = .{ .tok = &tok, .replies = &.{ "I should search for \x00\"zig release notes\"。", "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = SearchScript.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        try testing.expectEqual(@as(usize, 0), p.fired);
    }
    // unwired (no Env.prefetch): nothing fires; the real call still searches
    {
        var p: prefetch.Prefetch = .{ .search_fn = fakeSearch };
        const tenv: tool.Env = .{ .io = std.testing.io, .web = .{ .allow_private = true, .pace_ms = 0, .timeout_ms = 3000 } };
        var s: SearchScript = .{ .tok = &tok, .replies = &.{ try std.fmt.allocPrint(a, "I should search for \x00\"zig release notes\" first.\n{s}", .{try searchCall(a, "zig release notes")}), "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = SearchScript.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = true }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        defer p.join();
        try testing.expectEqual(@as(usize, 0), p.fired);
    }
}

test "description arg: ignored by the tool, carried on the step and the events" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const with_desc = "<tool_call>\n<function=read_file>\n<parameter=path>\na\n</parameter>\n<parameter=description>\nRead the notes file\n</parameter>\n</function>\n</tool_call>";
    var script: Script = .{ .tok = &tok, .replies = &.{ with_desc, call_rf, "done" } };
    var ev: Events = .{ .a = a };
    const tenv: tool.Env = .{};
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expectEqualStrings("Read the notes file", o.steps[0].description);
    try testing.expectEqualStrings("", o.steps[1].description); // without it still runs
    try testing.expect(std.mem.indexOf(u8, ev.log.items, "\"description\":\"Read the notes file\"") != null);
    const stored = try std.json.Stringify.valueAlloc(a, o.steps, .{});
    try testing.expect(std.mem.indexOf(u8, stored, "\"description\":\"Read the notes file\"") != null);
}

const OrderRec = struct {
    a: std.mem.Allocator,
    seq: std.ArrayList(u8) = .empty,
    pub fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const o: *OrderRec = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .zinc => |z| {
                if (std.mem.indexOf(u8, z, "\"tool_start\"") != null) try o.seq.append(o.a, 'S');
                if (std.mem.indexOf(u8, z, "\"tool_end\"") != null) try o.seq.append(o.a, 'E');
            },
            .step => try o.seq.append(o.a, 'P'),
            else => {},
        }
    }
};

test "serial step events interleave: each .step right after its call, before the next runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    try reg.add(.{ .name = "other", .description = "o", .schema = "{}", .call = StreamSlow.callSlow });
    const other_call = "<tool_call>\n<function=other>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    var script: Script = .{ .tok = &tok, .replies = &.{ slow_call ++ other_call, "done" } };
    var ord: OrderRec = .{ .a = a };
    defer ord.seq.deinit(a);
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ord, .f = OrderRec.f });
    defer o.deinit();
    // S E P S E P: each step event right after its tool_end, before the next call
    try testing.expectEqualStrings("SEPSEP", ord.seq.items);
}

test "what a search cost is told before its end, alone or beside others, and nothing where it cost nothing" {
    const Paid = struct {
        fn call(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
            return .{ .text = try c.arena.dupe(u8, "hits"), .summary = "Found", .dollars = 0.001, .by = "serper" };
        }
    };
    for ([_]bool{ false, true }) |par| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tok = try fixture.tokenizer(testing.allocator);
        defer tok.deinit();
        var reg: tool.Registry = .{ .gpa = testing.allocator };
        defer reg.deinit();
        try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = Paid.call });
        try reg.add(.{ .name = "other", .description = "o", .schema = "{}", .call = StreamSlow.callSlow });
        const tenv: tool.Env = .{ .max_result = 1 << 20 };
        var script: Script = .{ .tok = &tok, .replies = &.{ slow_call ++ "<tool_call>\n<function=other>\n</function>\n</tool_call>", "done" } };
        var ev: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = par }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
        defer o.deinit();
        const paid = std.mem.indexOf(u8, ev.log.items, "{\"type\":\"paid\",\"by\":\"serper\",\"dollars\":0.001,\"trouble\":\"\"}\n{\"type\":\"tool_end\"");
        try testing.expect(paid != null and std.mem.count(u8, ev.log.items, "\"paid\"") == 1);
    }
}

test "runRound carries harness_warm into the parallel ctx" {
    const WarmSeen = struct {
        fn call(_: *const tool.Tool, c: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
            return .{ .text = try c.arena.dupe(u8, if (c.harness_warm) "warm" else "cold"), .summary = "s" };
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "warm_code", .description = "w", .schema = "{}", .call = WarmSeen.call });
    try reg.add(.{ .name = "slow", .description = "s", .schema = "{}", .call = StreamSlow.callSlow });
    const tenv: tool.Env = .{ .max_result = 1 << 20 };
    const warm_call = "<tool_call>\n<function=warm_code>\n</function>\n</tool_call>";
    const other_call = "<tool_call>\n<function=slow>\n</function>\n</tool_call>";
    var script: Script = .{ .tok = &tok, .replies = &.{ warm_call ++ other_call, "done" } };
    var ev: Events = .{ .a = a };
    var o: loop.Outcome = .{ .arena = .init(testing.allocator), .harness_warm = true };
    defer o.deinit();
    try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = true }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &ev, .f = Events.f });
    try testing.expectEqual(@as(usize, 2), o.steps.len);
    try testing.expectEqualStrings("warm", o.steps[0].text);
}
