//! An editor's lines against `zn acp` over pipes, with the scripted model of
//! coder_test.zig (through mcp_server's test home): greeting, prompts, a file
//! change asked about and answered, a cancel, and a loaded session.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const fake = @import("../terminal_chat/coding/coder_test.zig");
const serve = @import("serve.zig");
const wire = @import("wire.zig");
const work = @import("work.zig");
const Home = @import("../mcp_server/test.zig").Home;
const cs = @import("../../server/chat_history/conv_store.zig");
const testing = std.testing;
const io = testing.io;
const win = @import("builtin").os.tag == .windows;
const Value = std.json.Value;
const has = fake.has;
const calls = fake.calls;
const says = fake.says;

pub const props = "{\"total_slots\":2,\"default_generation_settings\":{\"n_ctx\":65536}}";

const Rig = struct {
    h: Home,
    in: [2]libc.fd_t,
    out: [2]libc.fd_t,
    t: std.Thread,
    got: std.ArrayList(u8) = .empty,
    last_line: []const u8 = "", // the last line next() read, as written
    gone: bool = false, // the client's write end is closed (clientGone)
    log: std.Io.Writer.Discarding = .init(&.{}),

    fn init(g: *Rig, replies: []const []const u8) !void {
        g.log = .init(&.{});
        try g.h.init(replies);
        g.got = .empty;
        try testing.expect(libc.pipe(&g.in) == 0 and libc.pipe(&g.out) == 0);
        const env: work.Env = .{ .gpa = testing.allocator, .io = io, .home = g.h.home, .log = &g.log.writer, .server = .{ .port = g.h.s.port } };
        g.t = try std.Thread.spawn(.{}, run, .{ env, g.in[0], g.out[1] });
    }

    fn run(env: work.Env, in: libc.fd_t, out: libc.fd_t) void {
        const all = serve.serve(testing.allocator, env, in, out) catch |x| std.debug.panic("{s}", .{@errorName(x)});
        if (!all) @panic("a prompt did not stop");
    }

    fn clientGone(g: *Rig) void {
        if (g.gone) return;
        g.gone = true;
        _ = libc.close(g.in[1]); // the client goes: so does the agent
    }

    fn deinit(g: *Rig) void {
        g.clientGone();
        g.t.join();
        for ([_]libc.fd_t{ g.in[0], g.out[0], g.out[1] }) |fd| _ = libc.close(fd);
        g.h.deinit();
    }

    fn send(g: *Rig, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(g.h.ar.allocator(), fmt ++ "\n", args);
        var off: usize = 0;
        while (off < s.len) {
            const n = libc.write(g.in[1], s[off..].ptr, s.len - off);
            try testing.expect(n > 0);
            off += @intCast(n);
        }
    }

    /// The next message, whatever it is.
    fn next(g: *Rig) !std.json.ObjectMap {
        const a = g.h.ar.allocator();
        while (true) {
            while (std.mem.indexOfScalar(u8, g.got.items, '\n')) |at| {
                const line = try a.dupe(u8, g.got.items[0..at]);
                g.last_line = line;
                g.got.replaceRangeAssumeCapacity(0, at + 1, &.{});
                const v = std.json.parseFromSliceLeaky(Value, a, line, .{}) catch {
                    std.debug.print("not protocol: {s}\n", .{line});
                    return error.TestUnexpectedResult;
                };
                return v.object;
            }
            var p = [1]libc.pollfd{.{ .fd = g.out[0], .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, 30_000) <= 0) return error.Timeout;
            var b: [8192]u8 = undefined;
            const n = libc.read(g.out[0], &b, b.len);
            if (n <= 0) return error.Ended;
            try g.got.appendSlice(a, b[0..@intCast(n)]);
        }
    }

    /// Until the answer to `id`, skipping (and keeping count of) what came before it.
    fn untilResult(g: *Rig, id: i64, saw: ?*std.ArrayList([]const u8)) !std.json.ObjectMap {
        while (true) {
            const m = try g.next();
            if (m.get("id")) |v| if (v == .integer and v.integer == id) {
                if (m.get("error")) |e| {
                    std.debug.print("error answer: {f}\n", .{std.json.fmt(Value{ .object = e.object }, .{})});
                    return error.TestUnexpectedResult;
                }
                return m;
            };
            if (saw) |list| {
                if (method(m, "session/update")) |update| {
                    const kind = update.get("update").?.object.get("sessionUpdate") orelse continue;
                    if (kind == .string) try list.append(g.h.ar.allocator(), kind.string);
                }
            }
        }
    }

    /// Until the agent asks about a tool (or a question of its own).
    fn untilPermission(g: *Rig) !std.json.ObjectMap {
        while (true) {
            const m = try g.next();
            if (method(m, "session/request_permission") != null) return m;
            if (m.get("error")) |e| {
                std.debug.print("error answer: {f}\n", .{std.json.fmt(Value{ .object = e.object }, .{})});
                return error.TestUnexpectedResult;
            }
        }
    }

    fn answer(g: *Rig, req: std.json.ObjectMap, option: []const u8) !void {
        try g.send("{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"{s}\"}}}}}}", .{ std.json.fmt(req.get("id").?, .{}), option });
    }

    fn method(m: std.json.ObjectMap, want: []const u8) ?std.json.ObjectMap {
        const v = m.get("method") orelse return null;
        if (v != .string or !std.mem.eql(u8, v.string, want)) return null;
        const p = m.get("params") orelse return null;
        return if (p == .object) p.object else null;
    }

    fn initNew(g: *Rig) ![]const u8 {
        try g.send("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":1,\"clientInfo\":{{\"name\":\"test\",\"version\":\"1\"}}}}}}", .{});
        const hello = try g.untilResult(1, null);
        const result = hello.get("result").?.object;
        try testing.expectEqual(@as(i64, 1), result.get("protocolVersion").?.integer);
        const caps = result.get("agentCapabilities").?.object;
        try testing.expect(caps.get("loadSession").?.bool);
        const pcaps = caps.get("promptCapabilities").?.object;
        try testing.expect(!pcaps.get("image").?.bool and !pcaps.get("audio").?.bool and pcaps.get("embeddedContext").?.bool);
        const mcaps = caps.get("mcpCapabilities").?.object;
        try testing.expect(!mcaps.get("http").?.bool and !mcaps.get("sse").?.bool);
        try testing.expectEqualStrings("zinc", result.get("agentInfo").?.object.get("name").?.string);
        try testing.expectEqualStrings("Zinc", result.get("agentInfo").?.object.get("title").?.string);
        try testing.expect(result.get("agentInfo").?.object.get("version").?.string.len > 0);
        try testing.expectEqual(@as(usize, 0), result.get("authMethods").?.array.items.len);
        try g.send("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"mcpServers\":[]}}}}", .{g.h.p});
        const made = try g.untilResult(2, null);
        return made.get("result").?.object.get("sessionId").?.string;
    }

    fn prompt(g: *Rig, id: i64, session: []const u8, text: []const u8) !void {
        try g.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{ id, session, text });
    }

    fn errCode(g: *Rig, id: i64) !i64 {
        while (true) {
            const m = try g.next();
            if (m.get("id")) |v| if (v == .integer and v.integer == id) {
                const e = (m.get("error") orelse return error.TestUnexpectedResult).object;
                return e.get("code").?.integer;
            };
        }
    }

    fn file(g: *Rig, name: []const u8) ?[]const u8 {
        return g.h.tmp.dir.readFileAlloc(io, name, g.h.ar.allocator(), .limited(1 << 20)) catch null;
    }
};

test "acp: initialize, a new session and a plain prompt" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, says("Hello from zinc.") });
    defer g.deinit();
    const sid = try g.initNew();
    try testing.expect(cs.validId(sid));
    try testing.expect(g.h.there(try std.fmt.allocPrint(g.h.ar.allocator(), "home/.zinc/conversations/{s}.jsonl", .{sid})));
    var kinds: std.ArrayList([]const u8) = .empty;
    var agent_text: std.ArrayList(u8) = .empty;
    try g.prompt(3, sid, "Say hello");
    const done = blk: {
        while (true) {
            const m = try g.next();
            if (m.get("id")) |v| if (v == .integer and v.integer == 3) break :blk m;
            const update = Rig.method(m, "session/update") orelse continue;
            try testing.expectEqualStrings(sid, update.get("sessionId").?.string);
            const up = update.get("update").?.object;
            const kind = up.get("sessionUpdate").?.string;
            try kinds.append(g.h.ar.allocator(), kind);
            // a chunk's content is one text block: not a list, not a wrapped content item
            if (std.mem.eql(u8, kind, "user_message_chunk") or std.mem.eql(u8, kind, "agent_message_chunk") or std.mem.eql(u8, kind, "agent_thought_chunk")) {
                const block = up.get("content").?.object;
                try testing.expectEqualStrings("text", block.get("type").?.string);
                if (std.mem.eql(u8, kind, "user_message_chunk")) {
                    try testing.expectEqualStrings("Say hello", block.get("text").?.string);
                    try testing.expect(std.mem.indexOf(u8, g.last_line, "\"content\":{\"type\":\"text\",\"text\":\"Say hello\"}") != null);
                }
                if (std.mem.eql(u8, kind, "agent_message_chunk")) try agent_text.appendSlice(g.h.ar.allocator(), block.get("text").?.string);
            }
        }
    };
    try testing.expectEqualStrings("end_turn", done.get("result").?.object.get("stopReason").?.string);
    try testing.expectEqualStrings("Hello from zinc.", agent_text.items);
    try testing.expect(kinds.items.len >= 2);
    try testing.expectEqualStrings("user_message_chunk", kinds.items[0]);
    try testing.expectEqualStrings("agent_message_chunk", kinds.items[1]);
    try has(g.h.s.seen.items[g.h.s.seen.items.len - 1], "Say hello");
}

test "acp: in Manual the editor is asked before a change, and only its answer lets it through" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}), says("Made it."), props, comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"two\\\"}" }}), says("Left it.") });
    defer g.deinit();
    try g.h.tmp.dir.createDirPath(io, "home/.zinc");
    try g.h.put("home/.zinc/settings.json", "{\"tools\":{\"mode\":\"manual\",\"enabled\":true}}");
    const sid = try g.initNew();
    try g.prompt(3, sid, "make a.txt");
    const ask = try g.untilPermission();
    const params = ask.get("params").?.object;
    try testing.expectEqualStrings(sid, params.get("sessionId").?.string);
    const call = params.get("toolCall").?.object;
    try has(call.get("title").?.string, "a.txt");
    const options = params.get("options").?.array.items;
    try testing.expectEqual(@as(usize, 3), options.len);
    for (options, [_][]const u8{ "allow_once", "allow_always", "reject_once" }) |o, want|
        try testing.expectEqualStrings(want, o.object.get("kind").?.string);
    const content = call.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("diff", content.get("type").?.string);
    try testing.expect(std.mem.endsWith(u8, content.get("path").?.string, "a.txt"));
    try has(content.get("newText").?.string, "one");
    try testing.expect(content.get("oldText").? == .null); // a new file: the field is there, null
    try testing.expect(call.get("toolCallId").?.string.len > 0);
    try testing.expectEqualStrings("pending", call.get("status").?.string);
    try g.answer(ask, "allow_once");
    var kinds: std.ArrayList([]const u8) = .empty;
    const done = try g.untilResult(3, &kinds);
    try testing.expectEqualStrings("end_turn", done.get("result").?.object.get("stopReason").?.string);
    try testing.expectEqualStrings("one", std.mem.trimEnd(u8, g.file("home/p/a.txt").?, "\n"));
    // a no: the file is not made, and the failed step is told
    try g.prompt(4, sid, "make b.txt");
    const ask2 = try g.untilPermission();
    try g.answer(ask2, "reject_once");
    _ = try g.untilResult(4, null);
    try testing.expect(g.file("home/p/b.txt") == null);
    var saw_no = false;
    for (g.h.s.seen.items) |body| if (std.mem.indexOf(u8, body, "The user said no") != null) {
        saw_no = true;
    };
    try testing.expect(saw_no);
}

test "acp: bad lines and bad sessions are refused plainly, and it goes on" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.h.ar.allocator();
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"mcpServers\":[]}}}}", .{g.h.p});
    try testing.expectEqual(@as(i64, -32600), try g.errCode(1));
    try g.send("hello", .{});
    const bad = try g.next();
    try testing.expectEqual(@as(i64, -32700), bad.get("error").?.object.get("code").?.integer);
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":1}}}}", .{});
    _ = try g.untilResult(2, null);
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{{\"cwd\":\"relative\",\"mcpServers\":[]}}}}", .{});
    try testing.expectEqual(@as(i64, -32602), try g.errCode(3));
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"mcpServers\":[{{\"name\":\"x\"}}]}}}}", .{g.h.p});
    const refused = try g.errCode(4);
    try testing.expectEqual(@as(i64, -32602), refused);
    try g.send(
        \\{{"jsonrpc":"2.0","id":8,"method":"session/new","params":{{"cwd":"{s}","mcpServers":"none"}}}}
    , .{g.h.p});
    try testing.expectEqual(@as(i64, -32602), try g.errCode(8));
    try g.send(
        \\{{"jsonrpc":"2.0","id":9,"method":"session/new","params":{{"cwd":"{s}","mcpServers":[{{"name":"x","url":"http://127.0.0.1/mcp"}}]}}}}
    , .{g.h.p});
    try testing.expectEqual(@as(i64, -32602), try g.errCode(9));
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"nope123\",\"prompt\":[{{\"type\":\"text\",\"text\":\"x\"}}]}}}}", .{});
    try testing.expectEqual(@as(i64, -32602), try g.errCode(5));
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/whatever\",\"params\":{{}}}}", .{});
    try testing.expectEqual(@as(i64, -32601), try g.errCode(6));
    _ = a;
    const sid = blk2: {
        try g.send("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"mcpServers\":[]}}}}", .{g.h.p});
        const made = try g.untilResult(7, null);
        break :blk2 made.get("result").?.object.get("sessionId").?.string;
    };
    try testing.expect(cs.validId(sid));
}

test "acp: cancel stops a prompt and the same session goes on" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, "hang", props, says("Fine.") });
    defer g.deinit();
    const sid = try g.initNew();
    try g.prompt(10, sid, "take long");
    try std.Io.sleep(io, .fromMilliseconds(150), .awake);
    try g.send("{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{{\"sessionId\":\"{s}\"}}}}", .{sid});
    const done = try g.untilResult(10, null);
    try testing.expectEqualStrings("cancelled", done.get("result").?.object.get("stopReason").?.string);
    try g.prompt(11, sid, "are you there");
    const again = try g.untilResult(11, null);
    try testing.expectEqualStrings("end_turn", again.get("result").?.object.get("stopReason").?.string);
}

test "acp: a file link reaches the model, and session/load replays the saved chat" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, says("Seen it."), props, says("Again.") });
    defer g.deinit();
    try g.h.put("home/p/see.txt", "the bug is here\n");
    const sid = try g.initNew();
    const a = g.h.ar.allocator();
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"What is wrong?\"}},{{\"type\":\"resource_link\",\"uri\":\"file://{s}/see.txt\",\"name\":\"see.txt\"}}]}}}}", .{ sid, g.h.p });
    _ = a;
    _ = try g.untilResult(3, null);
    var saw_file = false;
    for (g.h.s.seen.items) |body| if (std.mem.indexOf(u8, body, "the bug is here") != null) {
        saw_file = true;
    };
    try testing.expect(saw_file);
    try g.send("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}}}", .{ sid, g.h.p });
    var saw_user = false;
    var saw_agent = false;
    loaded: while (true) {
        const m = try g.next();
        if (m.get("id")) |v| if (v == .integer and v.integer == 4) break :loaded;
        if (Rig.method(m, "session/update")) |update| {
            const up = update.get("update").?.object;
            const kind = up.get("sessionUpdate").?.string;
            const body = if (up.get("content")) |c| if (c == .object) c.object.get("text").?.string else "" else "";
            if (std.mem.eql(u8, kind, "user_message_chunk") and std.mem.indexOf(u8, body, "What is wrong?") != null) {
                saw_user = true;
                try testing.expect(up.get("content").? == .object);
            }
            if (std.mem.eql(u8, kind, "agent_message_chunk") and std.mem.eql(u8, body, "Seen it.")) {
                saw_agent = true;
                try testing.expect(up.get("content").? == .object);
            }
        }
    }
    try testing.expect(saw_user and saw_agent);
    try g.prompt(5, sid, "and now?");
    const done = try g.untilResult(5, null);
    try testing.expectEqualStrings("end_turn", done.get("result").?.object.get("stopReason").?.string);
}

test "acp: the model's own question reaches the editor as a permission" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, comptime calls(&.{.{ "ask_user", "{\\\"questions\\\":[{\\\"question\\\":\\\"Which colour?\\\",\\\"options\\\":[{\\\"label\\\":\\\"Blue\\\"},{\\\"label\\\":\\\"Red\\\"}]}]}" }}), says("You picked.") });
    defer g.deinit();
    const sid = try g.initNew();
    try g.prompt(3, sid, "ask me");
    const ask = try g.untilPermission();
    const call = ask.get("params").?.object.get("toolCall").?.object;
    try has(call.get("title").?.string, "Which colour?");
    const options = ask.get("params").?.object.get("options").?.array.items;
    try testing.expectEqual(@as(usize, 2), options.len);
    try testing.expectEqualStrings("Blue", options[0].object.get("name").?.string);
    try g.answer(ask, options[0].object.get("optionId").?.string);
    const done = try g.untilResult(3, null);
    try testing.expectEqualStrings("end_turn", done.get("result").?.object.get("stopReason").?.string);
    var saw_answer = false;
    for (g.h.s.seen.items) |body| if (std.mem.indexOf(u8, body, "Which colour? Blue") != null) {
        saw_answer = true;
    };
    try testing.expect(saw_answer);
}

test "acp: an unsupported protocol version is answered with ours (1), a missing one is refused" {
    if (win) return error.SkipZigTest;
    { // missing: not a version at all, then 999: answered with 1
        var g: Rig = undefined;
        try g.init(&.{});
        defer g.deinit();
        try g.send(
            \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"clientInfo":{{"name":"t","version":"1"}}}}}}
        , .{});
        try testing.expectEqual(@as(i64, -32602), try g.errCode(1));
        try g.send(
            \\{{"jsonrpc":"2.0","id":2,"method":"initialize","params":{{"protocolVersion":999,"clientInfo":{{"name":"t","version":"1"}}}}}}
        , .{});
        const hello = try g.untilResult(2, null);
        const result = hello.get("result").?.object;
        try testing.expectEqual(@as(i64, 1), result.get("protocolVersion").?.integer);
        try testing.expectEqual(@as(usize, 0), result.get("authMethods").?.array.items.len);
    }
    { // a string where an integer belongs is unsupported too, and gets the same answer
        var g: Rig = undefined;
        try g.init(&.{});
        defer g.deinit();
        try g.send(
            \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"protocolVersion":"1"}}}}
        , .{});
        const hello = try g.untilResult(1, null);
        try testing.expectEqual(@as(i64, 1), hello.get("result").?.object.get("protocolVersion").?.integer);
    }
}

test "acp: cancel during a permission question answers the prompt cancelled, whatever the client then sends" {
    if (win) return error.SkipZigTest;
    const Mode = enum { no_answer, cancelled_answer, late_allow };
    for ([_]Mode{ .no_answer, .cancelled_answer, .late_allow }) |mode| {
        var g: Rig = undefined;
        try g.init(&.{ props, comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}), says("Made it.") });
        defer g.deinit();
        try g.h.tmp.dir.createDirPath(io, "home/.zinc");
        try g.h.put("home/.zinc/settings.json", "{\"tools\":{\"mode\":\"manual\",\"enabled\":true}}");
        const sid = try g.initNew();
        try g.prompt(3, sid, "make a.txt");
        const ask = try g.untilPermission();
        const call = ask.get("params").?.object.get("toolCall").?.object;
        const content = call.get("content").?.array.items[0].object;
        try testing.expectEqualStrings("diff", content.get("type").?.string);
        try testing.expect(content.get("oldText").? == .null); // a.txt is new: oldText null, present
        try g.send(
            \\{{"jsonrpc":"2.0","method":"session/cancel","params":{{"sessionId":"{s}"}}}}
        , .{sid});
        switch (mode) {
            .no_answer => {},
            .cancelled_answer => try g.send(
                \\{{"jsonrpc":"2.0","id":{f},"result":{{"outcome":{{"outcome":"cancelled"}}}}}}
            , .{std.json.fmt(ask.get("id").?, .{})}),
            .late_allow => try g.answer(ask, "allow_once"),
        }
        const done = try g.untilResult(3, null);
        try testing.expectEqualStrings("cancelled", done.get("result").?.object.get("stopReason").?.string);
        try testing.expect(g.file("home/p/a.txt") == null);
    }
}

test "acp: two sessions work in turn, a second prompt is refused while one runs, and updates name their session" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, says("One."), props, says("Two."), props, "hang" });
    defer g.deinit();
    const sid1 = try g.initNew();
    try g.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"session/new","params":{{"cwd":"{s}","mcpServers":[]}}}}
    , .{g.h.p});
    const sid2 = (try g.untilResult(3, null)).get("result").?.object.get("sessionId").?.string;
    try testing.expect(!std.mem.eql(u8, sid1, sid2));
    try g.prompt(4, sid1, "first");
    var routed = true;
    while (true) {
        const m = try g.next();
        if (m.get("id")) |v| if (v == .integer and v.integer == 4) break;
        const update = Rig.method(m, "session/update") orelse continue;
        if (!std.mem.eql(u8, update.get("sessionId").?.string, sid1)) routed = false;
    }
    try testing.expect(routed);
    try g.prompt(5, sid2, "second");
    _ = try g.untilResult(5, null);
    try g.prompt(6, sid1, "take long");
    try std.Io.sleep(io, .fromMilliseconds(150), .awake);
    try g.prompt(7, sid2, "too soon");
    try testing.expectEqual(@as(i64, -32000), try g.errCode(7));
    try g.send(
        \\{{"jsonrpc":"2.0","method":"session/cancel","params":{{"sessionId":"{s}"}}}}
    , .{sid1});
    const done = try g.untilResult(6, null);
    try testing.expectEqualStrings("cancelled", done.get("result").?.object.get("stopReason").?.string);
}

test "acp: closing stdin mid-turn stops the prompt and the server ends" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ props, "hang" });
    const sid = try g.initNew();
    try g.prompt(3, sid, "take long");
    try std.Io.sleep(io, .fromMilliseconds(150), .awake);
    g.clientGone();
    g.deinit(); // joins the server thread: Rig.run panics unless the prompt stopped
}

test "acp: a message over the limit is refused once and the next one is answered" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.h.ar.allocator();
    const big = try a.alloc(u8, wire.max_message + 1);
    @memset(big, 'x');
    try g.send("{s}", .{big});
    const bad = try g.next();
    try testing.expectEqual(@as(i64, -32600), bad.get("error").?.object.get("code").?.integer);
    try testing.expect(bad.get("id").? == .null);
    try g.send(
        \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"protocolVersion":1}}}}
    , .{});
    _ = try g.untilResult(1, null);
}
