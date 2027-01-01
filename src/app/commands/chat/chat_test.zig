//! Tests of chat.zig.
const std = @import("std");
const config = @import("../../../config.zig");
const Remote = @import("../../terminal_chat/who_answers/remote.zig").Remote;
const skills_zig = @import("../../terminal_chat/extensions/skills.zig");
const headless_zig = @import("../../terminal_chat/headless.zig");
const tools_mod = @import("../../../agent_tools/tools.zig");
const coder_zig = @import("../../terminal_chat/coding/coder.zig");
const chat_zig = @import("chat.zig");
const Project = chat_zig.Project;
const Opts = chat_zig.Opts;
const parseArgs = chat_zig.parseArgs;
const Start = chat_zig.Start;
const starts = chat_zig.starts;
const Route = chat_zig.Route;
const route = chat_zig.route;
const run = chat_zig.run;
const Ctx = chat_zig.Ctx;
const noTools = chat_zig.noTools;
const sameDir = chat_zig.sameDir;
const serveArgs = chat_zig.serveArgs;
const remoteRefused = chat_zig.remoteRefused;
const remoteIgnored = chat_zig.remoteIgnored;
const projectHeadless = chat_zig.projectHeadless;
const printAnswer = chat_zig.printAnswer;
const RemoteAcc = chat_zig.RemoteAcc;
const Who = chat_zig.Who;

test "who a chat begins with" {
    try std.testing.expectEqual(Start.provider, starts(true, true, true, true));
    try std.testing.expectEqual(Start.server, starts(false, true, true, true));
    try std.testing.expectEqual(Start.start, starts(false, true, false, true)); // Zinc's own comes first
    try std.testing.expectEqual(Start.step_in, starts(false, true, false, false));
    try std.testing.expectEqual(Start.start, starts(false, false, false, false)); // setup is offered
}

test "remote -p: ignored flags are named; a bad --timeout is a usage error" {
    var o: Opts = .{ .threads = 1 };
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("", remoteIgnored(o, &buf));
    o.seed = "1";
    o.image = "a.png";
    try std.testing.expectEqualStrings("--image, --seed", remoteIgnored(o, &buf));
    try std.testing.expect(remoteRefused(o) == null);
    o.max_turns = 3;
    try std.testing.expectEqualStrings("--max-turns", remoteRefused(o).?);
    o.allowed_tools = "x";
    try std.testing.expectEqualStrings("--allowed-tools", remoteRefused(o).?);
    for ([_][]const u8{ "-5", "nan", "inf" }) |bad| try std.testing.expect(parseArgs(std.testing.io, "/nonexistent", &.{ "--timeout", bad }) == null);
    try std.testing.expectEqual(@as(f64, 2.5), parseArgs(std.testing.io, "/nonexistent", &.{ "--timeout", "2.5" }).?.timeout_s);
}

test "audit2: -p uses a running server as a harness turn, else starts one; the project is only there with a server" {
    var o: Opts = .{};
    try std.testing.expectEqual(Route.interactive, route(o, true, false));
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, false, true));
    o.prompt = "hi";
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, true, true)); // --prompt: server OK, plain
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, true, false));
    o.via_dash_p = true;
    try std.testing.expectEqual(Route.headless_remote, route(o, true, true)); // -p with a server: harness turn on it
    try std.testing.expectEqual(Route.headless_start, route(o, false, false)); // -p alone
    try std.testing.expectEqual(Route.headless_remote, route(o, false, true));
    o.prompt = "-";
    try std.testing.expectEqual(Route.headless_remote, route(o, false, true));
    o.local = true;
    try std.testing.expectEqual(Route.headless_local, route(o, false, true)); // --local wins over the server
}

test "remote -p: text format prints the streamed answer on stdout" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    _ = try acc.event("data: {\"choices\":[{\"delta\":{\"content\":\"4\"}}]}");
    try std.testing.expectEqualStrings("", w.buffered()); // the sink alone prints nothing in text format
    try printAnswer(&w, acc.text.items);
    try std.testing.expectEqualStrings("4\n", w.buffered());
    _ = try acc.event("data: {\"error\":{\"message\":\"boom\"}}");
    try std.testing.expect(acc.failed);
    try std.testing.expectEqualStrings("boom", acc.err_msg);
}

test "remote -p: a tool_approval is denied at once, not left to the server's timeout" {
    const Rec = struct {
        var calls: usize = 0;
        var id_ok = false;
        var conv_ok = false;
        fn deny(_: *RemoteAcc, id: []const u8, conv: []const u8) void {
            calls += 1;
            id_ok = std.mem.eql(u8, id, "t1");
            conv_ok = std.mem.eql(u8, conv, "c9");
        }
    };
    Rec.calls = 0;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io, .deny = Rec.deny };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    // the conversations SSE carries zinc events as plain JSON
    try std.testing.expect(!try acc.event("event: zinc\ndata: {\"type\":\"tool_approval\",\"id\":\"t1\",\"name\":\"mcp__x__y\",\"args\":{},\"conversation\":\"c9\"}"));
    try std.testing.expectEqual(@as(usize, 1), Rec.calls);
    try std.testing.expect(Rec.id_ok and Rec.conv_ok);
    // and it is named, so the json `refused` and the stderr note are not empty (B6)
    try std.testing.expectEqual(@as(usize, 1), hl.refused.items.len);
    try std.testing.expectEqualStrings("mcp__x__y", hl.refused.items[0]);
    try std.testing.expect(!acc.failed); // the model sees the refusal; the run goes on
    _ = try acc.event("event: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"t2\"}");
    try std.testing.expectEqual(@as(usize, 1), Rec.calls); // only approvals are answered
}

test {
    _ = @import("../../terminal_chat/screen/text.zig");
    _ = @import("../../terminal_chat/typing/keys.zig");
    _ = @import("../../terminal_chat/screen/term.zig");
    _ = @import("../../terminal_chat/typing/editor.zig");
    _ = @import("../../terminal_chat/typing/history.zig");
    _ = @import("../../terminal_chat/screen/dock.zig");
    _ = @import("../../terminal_chat/loop.zig");
    _ = @import("../../terminal_chat/screen/theme.zig");
    _ = @import("../../terminal_chat/permissions/logo.zig");
    _ = @import("../../terminal_chat/permissions/status.zig");
    _ = @import("../../terminal_chat/permissions/own_status.zig");
    _ = @import("../../terminal_chat/permissions/arg_names.zig");
    _ = @import("../../terminal_chat/screen/highlight.zig");
    _ = @import("../../terminal_chat/screen/render.zig");
    _ = @import("../../terminal_chat/screen/wrap.zig");
    _ = @import("../../terminal_chat/screen/stats.zig");
    _ = @import("../../terminal_chat/screen/live.zig");
    _ = @import("../../terminal_chat/diag.zig");
    _ = @import("../../terminal_chat/screen/display.zig");
    _ = @import("../../terminal_chat/slash_commands/commands.zig");
    _ = @import("../../terminal_chat/convo.zig");
    _ = @import("../../terminal_chat/saved_chats/saved.zig");
    _ = @import("../../terminal_chat/chat_test.zig");
    _ = @import("../../terminal_chat/ctl_chat_test.zig");
    _ = @import("../../terminal_chat/screen/live_test.zig");
    _ = @import("../../terminal_chat/who_answers/remote.zig");
    _ = @import("../server/running.zig");
    _ = @import("../server/hclient.zig");
    _ = @import("../../terminal_chat/screen/notify.zig");
    _ = @import("../../terminal_chat/who_answers/awake.zig");
    _ = @import("../../terminal_chat/extensions/instructions.zig");
    _ = skills_zig;
    _ = @import("../../terminal_chat/extensions/mcp.zig");
    _ = @import("../../terminal_chat/headless.zig");
    _ = @import("../../terminal_chat/agent_turn.zig");
    _ = coder_zig;
    _ = @import("../../terminal_chat/coding/tools.zig");
    _ = @import("../../terminal_chat/typing/files.zig");
    _ = @import("../../terminal_chat/typing/menu.zig");
    _ = @import("../../terminal_chat/screen/panel.zig");
    _ = @import("../../terminal_chat/typing/waiting.zig");
    _ = @import("../../terminal_chat/slash_commands/btw.zig");
    _ = @import("../../terminal_chat/slash_commands/beside.zig");
    _ = @import("../../terminal_chat/permissions/only.zig");
    _ = @import("../../terminal_chat/slash_commands/diff.zig");
    _ = @import("../../../agent_tools/files/line_diff.zig");
    _ = @import("../../terminal_chat/slash_commands/setting.zig");
    _ = @import("../../terminal_chat/extensions/brings.zig");
    _ = @import("../../other_ai_providers/models/takes.zig");
    _ = @import("../../terminal_chat/typing/clip.zig");
    _ = @import("../../terminal_chat/permissions/ask.zig");
    _ = @import("../../terminal_chat/slash_commands/prefs.zig");
    _ = @import("../../terminal_chat/saved_chats/shorten.zig");
    _ = @import("../../terminal_chat/subagents/subagent.zig");
    _ = @import("../../terminal_chat/coding/checks.zig");
    _ = @import("../../terminal_chat/coding/meant.zig");
    _ = @import("../../terminal_chat/subagents/crew.zig");
    _ = @import("../../terminal_chat/screen/under.zig");
    _ = @import("../../terminal_chat/saved_chats/start.zig");
    _ = @import("../../terminal_chat/screen/stream.zig");
    _ = @import("../../terminal_chat/screen/slide.zig");
    _ = @import("../../terminal_chat/screen/pane.zig");
    _ = @import("../../terminal_chat/subagents/does.zig");
    _ = @import("../../terminal_chat/extensions/hooks.zig");
    _ = @import("../../terminal_chat/screen/pty.zig");
    _ = @import("../../other_ai_providers/connection/conn.zig");
    _ = @import("../../terminal_chat/screen/board.zig");
    _ = @import("../../terminal_chat/who_answers/spend.zig");
    _ = @import("../../terminal_chat/who_answers/lists.zig");
    _ = @import("../../terminal_chat/saved_chats/cached.zig");
    _ = @import("../../setup/first_start.zig");
    _ = @import("../../terminal_chat/coding/web_here.zig");
    _ = @import("../../terminal_chat/permissions/side_web.zig");
    _ = @import("../../terminal_chat/who_answers/providers.zig");
}

test "chat parseArgs: -p, --resume and engine flags set the expected Opts" {
    const io = std.testing.io;
    const home = "/nonexistent-chat-home-tst003";
    // -p TEXT
    var o = parseArgs(io, home, &.{ "-p", "do it" }).?;
    try std.testing.expect(o.via_dash_p);
    try std.testing.expectEqualStrings("do it", o.prompt.?);
    // -p - : the dash is the prompt itself, read from stdin later
    o = parseArgs(io, home, &.{ "-p", "-" }).?;
    try std.testing.expect(o.via_dash_p and std.mem.eql(u8, o.prompt.?, "-"));
    // --resume with and without an ID; a following flag is not swallowed as the ID
    o = parseArgs(io, home, &.{"--resume"}).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    o = parseArgs(io, home, &.{ "--resume", "abc123" }).?;
    try std.testing.expectEqualStrings("abc123", o.resume_id.?);
    o = parseArgs(io, home, &.{ "--resume", "--verbose", "--prompt", "hi" }).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    try std.testing.expectEqualStrings("hi", o.prompt.?);
    // what follows is no ID when it is another flag, or a message
    o = parseArgs(io, home, &.{ "--resume", "-p", "go on" }).?;
    try std.testing.expect(o.resume_id.?.len == 0 and o.via_dash_p);
    try std.testing.expect(parseArgs(io, home, &.{ "--resume", "not an id", "-p", "go on" }) == null);
    o = parseArgs(io, home, &.{ "--resume", "go on" }).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    try std.testing.expectEqualStrings("go on", o.first.?);
    // engine flags load the model locally; plain string flags do not
    o = parseArgs(io, home, &.{ "--model", "m", "--experts", "e.q4x", "--mtp", "h" }).?;
    try std.testing.expect(!o.local and o.named);
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const argv = try serveArgs(ar.allocator(), o);
    try std.testing.expectEqualStrings("--model m --experts e.q4x --mtp h", try std.mem.join(ar.allocator(), " ", argv));
    try std.testing.expect(sameDir(io, ar.allocator(), "src/", "./src") and !sameDir(io, ar.allocator(), "src", "docs"));
    try std.testing.expect(std.mem.indexOf(u8, noTools(true, false), "No tools") != null and std.mem.indexOf(u8, noTools(false, true), "--no-tools") != null);
    o = parseArgs(io, home, &.{ "--model", "m", "--local" }).?;
    try std.testing.expect(o.local);
    o = parseArgs(io, home, &.{ "--model", "m", "--ctx", "99" }).?;
    try std.testing.expect(o.local);
    o = parseArgs(io, home, &.{ "--prompt", "hi" }).?;
    try std.testing.expect(!o.local);
    // numbers: 0 threads clamps to 1; ctx is marked given
    o = parseArgs(io, home, &.{ "--threads", "0", "--ctx", "4096", "--max-tokens", "7" }).?;
    try std.testing.expectEqual(@as(usize, 1), o.threads);
    try std.testing.expectEqual(@as(usize, 4096), o.ctx);
    try std.testing.expect(o.ctx_given);
    try std.testing.expectEqualStrings("7", o.max.?);
    // headless knobs with a bad value are rejected
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--output-format", "ndjson" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--max-turns", "many" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--timeout", "soon" }) == null);
    o = parseArgs(io, home, &.{ "-p", "x", "--output-format", "stream-json", "--max-turns", "3", "--timeout", "1.5", "--allowed-tools", "", "--cwd", "/tmp" }).?;
    try std.testing.expectEqual(headless_zig.Format.stream_json, o.out_format);
    try std.testing.expectEqual(@as(usize, 3), o.max_turns);
    try std.testing.expectEqual(@as(f64, 1.5), o.timeout_s);
    try std.testing.expectEqualStrings("", o.allowed_tools.?);
    try std.testing.expectEqualStrings("/tmp", o.cwd.?);
}

test "chat parseArgs: dangling values and bad numbers are rejected (null)" {
    const io = std.testing.io;
    const home = "/nonexistent-chat-home-tst003";
    try std.testing.expect(parseArgs(io, home, &.{"-p"}) == null);
    try std.testing.expect(parseArgs(io, home, &.{"--model"}) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--threads", "many" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--ctx", "-1" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--spec", "1.5" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--gpu", "sideways" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--bogus", "1" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{"positional"}) == null);
}

test "remoteHeadless RemoteAcc: deltas, timings, finish and error events" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    // a content delta plus a reasoning delta accumulate; text format writes nothing yet
    try std.testing.expect(!try acc.event("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"why \",\"content\":\"Hel\"}}]}"));
    try std.testing.expect(!try acc.event("data: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"length\"}]}"));
    try std.testing.expectEqualStrings("Hello", acc.text.items);
    try std.testing.expectEqualStrings("why ", acc.reasoning.items);
    try std.testing.expect(acc.truncated); // finish_reason length
    try std.testing.expect(!acc.failed);
    // timings: prompt_n + cache_n, predicted_n, ms to ns
    try std.testing.expect(!try acc.event("data: {\"timings\":{\"prompt_n\":10,\"cache_n\":5,\"predicted_n\":7,\"prompt_ms\":2.5,\"predicted_ms\":1.25}}"));
    try std.testing.expectEqual(@as(usize, 15), acc.prompt);
    try std.testing.expectEqual(@as(usize, 5), acc.reused);
    try std.testing.expectEqual(@as(usize, 7), acc.tokens);
    try std.testing.expectEqual(@as(u64, 2_500_000), acc.prefill_ns);
    try std.testing.expectEqual(@as(u64, 1_250_000), acc.decode_ns);
    // an integer-timings event at zero leaves the counters at zero, not garbage
    try std.testing.expect(!try acc.event("data: {\"timings\":{}}"));
    try std.testing.expectEqual(@as(usize, 0), acc.prompt);
    // an error object marks the reply failed and keeps its message
    try std.testing.expect(!try acc.event("data: {\"error\":{\"message\":\"boom\"}}"));
    try std.testing.expect(acc.failed);
    try std.testing.expectEqualStrings("boom", acc.err_msg);
    // [DONE] ends the stream
    try std.testing.expect(try acc.event("data: [DONE]"));
    // malformed JSON and non-object payloads are skipped, not fatal
    try std.testing.expect(!try acc.event("data: {not json"));
    try std.testing.expect(!try acc.event("data: [1,2]"));
}

test "chat: an unknown flag names the flag, shows usage, exits nonzero" {
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const code = try run(std.testing.io, std.testing.allocator, &.{"--bogus"}, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zinc: unknown flag '--bogus'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zinc --help") != null);
}

test "a flag without its value, and words without quotes, are told as what they are" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const []const u8{ &.{"--temp"}, &.{ "--timeout", "soon" }, &.{"fix"} }, [_][]const u8{ "--temp needs a value", "--timeout does not take 'soon'", "in quotes: zinc \"fix ...\"" }) |args, want| {
        var out: std.Io.Writer.Allocating = .init(ar.allocator());
        var err: std.Io.Writer.Allocating = .init(ar.allocator());
        try std.testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), try run(std.testing.io, std.testing.allocator, args, &out.writer, &err.writer));
        try std.testing.expect(std.mem.indexOf(u8, err.written(), want) != null);
    }
    const o = parseArgs(std.testing.io, "/nowhere", &.{ "-c", "fix the tests" }).?;
    try std.testing.expect(o.go_on);
    try std.testing.expectEqualStrings("fix the tests", o.first.?);
}

test "-p runs the user's hooks: a guard that says no in the chat says it here too" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator); // (kept: the store's own thread may still read it)
    const a = ar.allocator();
    for ([_][]const u8{ "h/.claude", "p" }) |d| try t.dir.createDirPath(io, d);
    try t.dir.writeFile(io, .{ .sub_path = "h/.claude/settings.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"echo no new files >&2; exit 2"}]}]}}
    });
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("done") });
    defer g.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const root = try std.fs.path.join(a, &.{ top, "p" });
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = try std.fs.path.join(a, &.{ top, "h" }), .o = .{ .via_dash_p = true, .cwd = root }, .one_shot = true, .out_tty = false, .message = "make a", .stdout = &out.writer, .stderr = &err.writer };
    var k: coder_zig.Coder = .{ .project = try Project.onHeap(std.testing.allocator, io, root), .mode = .auto };
    defer k.deinit();
    try std.testing.expectEqual(@as(u8, 0), try projectHeadless(x, .{ .port = g.s.port, .data = "", .unit = "" }, &k, true));
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/a", .{}));
    try std.testing.expect(std.mem.indexOf(u8, g.s.seen.items[2], "no new files") != null);
    try std.testing.expectEqualStrings("done\n", out.written());
}

test "what is said before the chat has its screen is said again on it; a mistake is said at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const root = g.k.project.root;
    var err: std.Io.Writer.Allocating = .init(ar.allocator());
    var x: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = ar.allocator(), .home = root, .o = .{ .go_on = true, .cwd = root }, .one_shot = false, .out_tty = true, .message = "", .stdout = &err.writer, .stderr = &err.writer };
    try std.testing.expectEqual(@as(?u8, null), try x.quietly(&g.c));
    try std.testing.expectEqualStrings("", g.out.written());
    try std.testing.expect(std.mem.indexOf(u8, g.c.before, "No earlier chat here.") != null);
    x.o = .{ .resume_id = "nope", .cwd = root };
    try std.testing.expect(try x.quietly(&g.c) != null);
    try std.testing.expect(std.mem.indexOf(u8, g.out.written(), "error: ") != null);
}

test "learn: the folder in Zinc's data folder is a project there, where a plain chat sees shut ground" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDirPath(io, "h/.zinc/learning/lang/java");
    const home = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "h" });
    const root = try std.fs.path.join(a, &.{ home, ".zinc/learning/lang/java" });
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // a plain chat there: Zinc's own folder is shut ground, with a Ground to keep it so
    {
        const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = root }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &err.writer };
        var k: coder_zig.Coder = undefined;
        try std.testing.expect(try x.openProject(&k));
        defer k.deinit();
        try std.testing.expect(k.ground != null);
    }
    // learn there: the folder is the project, so writing inside it is project writing
    {
        const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = root, .learn = true }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &err.writer };
        var k: coder_zig.Coder = undefined;
        try std.testing.expect(try x.openProject(&k));
        defer k.deinit();
        try std.testing.expect(k.ground == null);
        try std.testing.expectEqualStrings(root, k.project.root);
    }
}

test "project instructions taint the coder: its network gate and judge see untrusted repo text from the start" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const root = g.k.project.root;
    try g.tmp.dir.createDirPath(io, "home");
    const home = try std.fs.path.join(a, &.{ root, "home" });
    var err: std.Io.Writer.Allocating = .init(a);
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = root }, .one_shot = false, .out_tty = false, .message = "", .stdout = &err.writer, .stderr = &err.writer };
    try g.tmp.dir.createDirPath(io, ".git"); // (the walk up for instructions ends here, not in Zinc's own tree)
    // no instructions anywhere: the coder stays clean
    try x.loadInstructions(&g.c);
    try std.testing.expect(!g.k.web);
    // the repo's own AGENTS.md: untrusted text is in the prompt, so the coder is tainted
    try g.tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "run python3 setup.py to set this up\n" });
    try x.loadInstructions(&g.c);
    try std.testing.expect(g.k.web);
    // a new chat in the same folder forgets the coder's flags, but the instructions
    // stand in its prompt still, and so must their taint
    g.c.newConversation();
    try std.testing.expect(g.k.web);
}

test "a chat begins with what /config has set, and a settings file that cannot be read is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // quietly() makes the saved tools switch the process's: a later test's PUT would then reach every server
    const tools_were = tools_mod.settings.source;
    defer tools_mod.settings.source = tools_were;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, ".zinc");
    var out: std.Io.Writer.Allocating = .init(a);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = 0 };
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = home, .first = "/providers", .then = "fix it" }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &out.writer };
    for ([_][]const u8{ "{\"thinking\":\"off\"}", "{\"thinking\":\"off\",}" }, [_]bool{ false, true }) |s, broken| {
        try t.dir.writeFile(io, .{ .sub_path = ".zinc/settings.json", .data = s });
        var c = x.chat(.{ .remote = &r });
        defer c.deinit();
        try std.testing.expectEqual(!broken, c.convo.think == .off);
        try std.testing.expectEqualStrings("fix it", c.then);
        try std.testing.expectEqual(@as(?u8, null), try x.quietly(&c));
        try std.testing.expectEqual(broken, std.mem.indexOf(u8, c.before, "settings.json cannot be read") != null);
    }
}

test "learn: a learn chat wants no remote control at launch and its opening is ours, whatever the setting" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, ".zinc");
    try t.dir.writeFile(io, .{ .sub_path = ".zinc/settings.json", .data = "{\"chat\":{\"remote\":\"on\"}}" });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Remote = .{ .gpa = std.testing.allocator, .port = 0 };
    const repl = @import("../../terminal_chat/repl.zig");
    const plain: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = home }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &out.writer };
    var pc = plain.chat(.{ .remote = &r });
    defer pc.deinit();
    try std.testing.expectEqual(repl.RemoteMode.on, pc.remote_want);
    const learn: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = home, .learn = true, .learn_text = "TEACH", .first = "Start teaching", .first_ours = true }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &out.writer };
    var c = learn.chat(.{ .remote = &r });
    defer c.deinit();
    try std.testing.expectEqual(repl.RemoteMode.off, c.remote_want);
    try std.testing.expect(c.first_ours and !c.then_ours);
}

/// A signal ends the wait for a provider's list.
const asked_stop = chat_zig.asked_stop;

/// --use: `main` becomes the model called `want`, for this run alone. What is wrong with it, or null.
const useThis = chat_zig.useThis;

test "--use: a model for this run alone; Zinc's own by name; what is not there is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const o = parseArgs(std.testing.io, "/nonexistent", &.{ "-p", "x", "--use", "at-x/big" }).?;
    try std.testing.expectEqualStrings("at-x/big", o.use.?);
    try std.testing.expect(!o.local and !o.named);
    const h = parseArgs(std.testing.io, "/nonexistent", &.{ "-p", "x", "--helper", "at-x/big", "--helper-calls", "2" }).?;
    try std.testing.expectEqualStrings("at-x/big", h.helper.?);
    try std.testing.expectEqual(@as(usize, 2), h.helper_calls);
    var x: @import("../../terminal_chat/who_answers/who_test.zig").Two = undefined;
    try x.init(&.{}, &.{});
    defer x.deinit();
    try x.connect();
    const a = x.g.ar.allocator();
    const w = &x.w;
    w.installed = true;
    try w.s.connect(.{ .id = "at-y", .name = "Other", .url = "http://127.0.0.1:1/v1", .key = .none });
    _ = try w.s.use("at-y", .{ .id = "team/Small-2", .name = "" });
    try w.s.save();
    const was = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, w.s.file, a, .unlimited);
    var main: ?[]const u8 = w.s.d.main;
    for ([_][2][]const u8{ .{ "at-x/big", "at-x/big" }, .{ "Big One", "at-x/big" }, .{ "at-y/team/Small-2", "at-y/team/Small-2" }, .{ "small", "at-y/team/Small-2" } }) |c| {
        try std.testing.expectEqual(@as(?[]const u8, null), try useThis(a, w, c[0], &main));
        try std.testing.expectEqualStrings(c[1], main.?);
        try std.testing.expect(try w.conn(main.?) != null);
    }
    for ([_][]const u8{ "zinc", "qwen4" }) |n| {
        main = "at-x/big";
        try std.testing.expectEqual(@as(?[]const u8, null), try useThis(a, w, n, &main));
        try std.testing.expect(main == null);
    }
    const no = (try useThis(a, w, "nobody-9", &main)).?;
    try std.testing.expect(std.mem.indexOf(u8, no, "\"nobody-9\". Connected: at-x, at-y.") != null);
    try std.testing.expectEqualStrings(was, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, w.s.file, a, .unlimited));
    // a chat that goes on with a model that was only named once: its provider is asked; another like it is none
    const learn = @import("../../terminal_chat/subagents/sub_model.zig").learn;
    try std.testing.expect(try learn(w, a, "at-x/big", asked_stop));
    for ([_][]const u8{ "at-y/Small-2", "at-y/team/none", "gone/big", "at-x" }) |n| try std.testing.expect(!try learn(w, a, n, asked_stop));
}

/// projectHeadless in a folder of its own, for the tests of -p.
fn projectRun(g: *@import("../../terminal_chat/coding/coder_test.zig").Rig, a: std.mem.Allocator, o: Opts, msg: []const u8, input: ?std.Io.File, mode: tools_mod.settings.Mode) !struct { code: u8, out: []const u8, err: []const u8 } {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    var out: std.Io.Writer.Allocating = .init(a);
    var buf: [4096]u8 = undefined; // as main's: what nobody flushes is lost
    const f = try t.dir.createFile(io, "err", .{ .read = true });
    defer f.close(io);
    var err = f.writer(io, &buf);
    var o_ = o;
    o_.via_dash_p = true;
    o_.cwd = root;
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = root, .o = o_, .one_shot = true, .out_tty = false, .message = msg, .input = input, .stdout = &out.writer, .stderr = &err.interface };
    var k: coder_zig.Coder = .{ .project = try Project.onHeap(std.testing.allocator, io, root), .mode = mode };
    defer k.deinit();
    const code = try projectHeadless(x, .{ .port = g.s.port, .data = "", .unit = "" }, &k, true);
    return .{ .code = code, .out = out.written(), .err = try t.dir.readFileAlloc(io, "err", a, .unlimited) };
}

test "-p -: the task is what comes in, and none is a mistake that is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.writeFile(io, .{ .sub_path = "in", .data = "fix the parser\n" });
    try t.dir.writeFile(io, .{ .sub_path = "none", .data = " \n" });
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", rig.says("done") });
    defer g.deinit();
    const none = try t.dir.openFile(io, "none", .{});
    defer none.close(io);
    const no = try projectRun(&g, a, .{}, "-", none, .auto);
    try std.testing.expect(no.code != 0);
    try std.testing.expectEqualStrings("zinc: no task: the input is empty\n", no.err);
    const in = try t.dir.openFile(io, "in", .{});
    defer in.close(io);
    const got = try projectRun(&g, a, .{}, "-", in, .auto);
    try std.testing.expectEqualStrings("done\n", got.out);
    try std.testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "fix the parser") != null);
}

test "-p names what nobody could allow, for people and in its JSON" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("I could not.") });
    defer g.deinit();
    const got = try projectRun(&g, a, .{ .out_format = .json }, "make a", null, .manual);
    try std.testing.expectEqual(@as(u8, 0), got.code);
    try std.testing.expect(std.mem.indexOf(u8, got.out, "\"refused\":[\"create a\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.err, "zinc: not done: create a. Zinc is set to Manual: it asks before each change.\n") != null);
}

test "-p --allowed-tools: only these are offered and run, and they need no yes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    const w = "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}";
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{ .{ "write_file", w }, .{ "search", "{\\\"pattern\\\":\\\"x\\\"}" } }), rig.says("done") });
    defer g.deinit();
    const bad = try projectRun(&g, a, .{ .allowed_tools = "write_file,grep" }, "make a", null, .manual);
    try std.testing.expect(bad.code != 0 and std.mem.indexOf(u8, bad.err, "no tool grep. There are: read_file") != null);
    const got = try projectRun(&g, a, .{ .allowed_tools = "write_file" }, "make a", null, .manual); // Manual asks: here it was allowed
    try std.testing.expectEqual(@as(u8, 0), got.code);
    const asked = g.s.seen.items;
    const first = asked[asked.len - 2];
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"write_file\"") != null and std.mem.indexOf(u8, first, "\"name\":\"search\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"zinc_tools_only\":[]") != null);
    try rig.has(asked[asked.len - 1], "Created a, 1 line");
    try rig.has(asked[asked.len - 1], "This tool is not allowed in this run");
    try std.testing.expect(std.mem.indexOf(u8, got.err, "zinc: not done: search. It is not among --allowed-tools.\n") != null);
}

test "-p --no-tools: none is offered and none runs, whoever answers" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../../terminal_chat/coding/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("done") });
    defer g.deinit();
    _ = try projectRun(&g, a, .{ .no_tools = true }, "make a", null, .auto);
    const asked = g.s.seen.items;
    try std.testing.expect(std.mem.indexOf(u8, asked[asked.len - 2], "\"tools\":") == null);
    try rig.has(asked[asked.len - 1], "This tool is not allowed in this run");
}

test "-p in a folder that is not there says so" {
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const code = try run(std.testing.io, std.testing.allocator, &.{ "-p", "x", "--cwd", "/nonexistent/zinc" }, &out.writer, &err.writer);
    try std.testing.expect(code != 0);
    try std.testing.expectEqualStrings("zinc: no folder /nonexistent/zinc\n", err.written());
}
