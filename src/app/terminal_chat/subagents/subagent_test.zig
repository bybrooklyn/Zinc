//! Subagents against scripted servers: what one is sent out with, what comes back, also when it was cut
//! off, one that goes on, whose model it is, and two that change the same file.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const linux = @import("builtin").os.tag == .linux;
const rig = @import("../coding/coder_test.zig");
const who_test = @import("../who_answers/who_test.zig");
const Two = who_test.Two;
const subagent = @import("subagent.zig");
const conn = @import("../../other_ai_providers/connection/conn.zig");
const Answer = @import("../../other_ai_providers/connection/fake.zig").Answer;
const has = rig.has;
const says = rig.says;
const calls = rig.calls;
const t = std.testing;
const io = t.io;

fn task(comptime title: []const u8, comptime prompt: []const u8, comptime more: []const u8) [2][]const u8 {
    return .{ "task", "{\\\"title\\\":\\\"" ++ title ++ "\\\",\\\"prompt\\\":\\\"" ++ prompt ++ "\\\"" ++ more ++ "}" };
}

fn hasnt(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) return;
    std.debug.print("\"{s}\" in: {s}\n", .{ part, s });
    return error.TestUnexpectedResult;
}

const libc = @import("../../../operating_systems/pc.zig").c;

const read = calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});

test "subagent: it has the user's request behind its task, and its number is with the report" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime calls(&.{task("look", "Goal: which line.", "")}), comptime says("Line 2, a.txt:2."), comptime calls(&.{task("more", "And line 1?", ",\\\"go_on\\\":1")}), read, comptime says("Line 1 is one."), comptime says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    var paste = "a long log".*;
    try g.c.pasted.note(t.allocator, &.{&paste});
    try g.c.send("find the bad line in " ++ paste);
    const s = g.s.seen.items;
    try has(s[1], "Goal: which line.\\n\\n[For the background, what the user asked for in the chat; yours is only the task above: \\\"find the bad line in [pasted text]\\\"]\\n\\nYou are a subagent for this one task.");
    try has(s[1], "each finding under a short heading, worst first, in at most two sentences");
    try has(s[1], "Add a chart when there are counts or numbers to compare.");
    try has(s[2], "Line 2, a.txt:2.\\n[Subagent 1.]");
    // the same one goes on: it has its first task and its report still
    for ([_][]const u8{ "Goal: which line.", "Line 2, a.txt:2.", "And line 1?\\n\\nThen report as before" }) |x| try has(s[3], x);
    try has(s[5], "Line 1 is one.\\n[Subagent 1.]");
    try has(g.out.written(), "Ran 1 subagent");
}

test "subagent: one that is cut off gives what it has, after one more try, and the same one can finish" {
    if (win) return error.SkipZigTest;
    const found = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"The lock is never let go, a.txt:1.\"}}]}\n\n";
    // (six tries of a request, then one more after a pause, which has six again)
    const down: [12]Answer = @splat(.{ .status = "529 Overloaded", .body = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}" });
    var s: Two = undefined;
    try s.init(&.{}, &([_]Answer{ .{ .body = comptime calls(&.{task("audit", "Read it.", "")}) }, .{ .body = found ++ read } } ++ down ++ [_]Answer{
        .{ .body = comptime calls(&.{task("audit", "Finish it.", ",\\\"go_on\\\":1")}) },
        .{ .body = comptime says("All read: one fault.") },
        .{ .body = comptime says("Good.") },
    }));
    defer s.deinit();
    try s.connect();
    const was = .{ conn.pause_ms, subagent.pause_ms };
    defer conn.pause_ms, subagent.pause_ms = was;
    conn.pause_ms = 1;
    subagent.pause_ms = 60;
    try s.g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("audit it");
    const f = s.f.seen.items;
    try t.expectEqual(@as(usize, 17), f.len);
    const back = f[14].body; // what the chat's model got of it
    try has(back, "It was cut off before its report: the provider is overloaded. To let it finish call task with go_on 1, not a new one: it still knows all that it read.");
    try has(back, "Until then: Read a.txt, 1 line");
    try has(back, "What it wrote on the way:\\nThe lock is never let go, a.txt:1.");
    try has(f[15].body, "The lock is never let go");
    try has(f[15].body, "Finish it.");
    try has(f[16].body, "All read: one fault.");
    try t.expect(s.g.c.disp.crew.all.items[0].is == .failed and s.g.c.disp.crew.all.items[1].is == .done);
}

test "subagent: one that is not there cannot go on, and a new chat has none" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    const on = comptime calls(&.{task("more", "Go on.", ",\\\"go_on\\\":1")});
    try g.init(&.{ on, comptime says("no"), comptime calls(&.{task("a", "b", "")}), comptime says("c"), comptime says("d"), on, comptime says("no") });
    defer g.deinit();
    try g.c.send("x");
    try has(g.s.seen.items[1], "Subagent 1 cannot go on: it is of another chat, or too long ago.");
    try g.c.send("y");
    try t.expectEqual(@as(usize, 1), g.c.mates.all.items.len);
    try t.expect(try g.c.line("/clear"));
    try t.expectEqual(@as(usize, 0), g.c.mates.all.items.len);
    try g.c.send("z");
    try has(g.s.seen.items[6], "Subagent 1 cannot go on");
}

test "subagent: its pages come back as links, not as numbers of a list that only it has seen" {
    if (win) return error.SkipZigTest;
    const end = "event: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"w1\",\"name\":\"fetch_url\",\"summary\":\"Reading apple.com\"}\n\n" ++
        "event: zinc\ndata: {\"type\":\"tool_end\",\"id\":\"w1\",\"name\":\"fetch_url\",\"ok\":true,\"summary\":\"Read apple.com\",\"preview\":\"\",\"ms\":1,\"sources\":[{\"n\":7,\"title\":\"App Review Guidelines\",\"url\":\"https://apple.com/review\"}]}\n\n";
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime calls(&.{task("rules", "Read the rules.", "")}), end ++ comptime says("Torture is barred [7], and so is x[7]."), comptime says("ok"), comptime calls(&.{task("rules", "Read the rules.", "")}), end ++ comptime says("Barred, says Apple."), comptime says("ok") });
    defer g.deinit();
    try g.c.send("what do they allow?");
    try has(g.s.seen.items[2], "Torture is barred ([App Review Guidelines](https://apple.com/review)), and so is x[7].\\n[Subagent 1.]");
    // one that does not say where it is from
    try g.c.send("sure?");
    try has(g.s.seen.items[5], "Barred, says Apple.\\n[Pages it read: [App Review Guidelines](https://apple.com/review)]\\n[Subagent 2.]");
}

test "subagent: two that change one file: neither writes over what the other did, and the chat hears of both" {
    if (win) return error.SkipZigTest;
    const write = struct {
        fn f(comptime text: []const u8) []const u8 {
            return calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"" ++ text ++ "\\\"}" }});
        }
    }.f;
    var g: rig.Rig = undefined;
    // one after the other by the script: the second had read the file before the first wrote it
    try g.init(&.{
        comptime calls(&.{task("one", "Change it.", "")}),
        read,
        comptime says("read"),
        comptime calls(&.{ task("two", "Change it.", ""), task("one", "Now.", ",\\\"go_on\\\":1") }),
        read,
        comptime write("mine\\\\n"),
        comptime says("done"),
        comptime write("theirs\\\\n"),
        comptime says("tried"),
        comptime says("both"),
    });
    defer g.deinit();
    g.k.mode = .auto;
    g.r.slots = 1; // (one at a time: the script's order holds)
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("go");
    const s = g.s.seen.items;
    // the first of the two: read, wrote; the other one's view is from before
    try t.expectEqualStrings("mine\n", try g.file("a.txt"));
    var told = false;
    for (s) |x| told = told or std.mem.indexOf(u8, x, "a.txt changed since you read it: read it again.") != null;
    try t.expect(told);
    try has(s[s.len - 1], "[It changed a.txt]");
    // the chat itself has read none of it
    try has((try g.k.project.write(g.ar.allocator(), "a.txt", "chat\n")).text, "a.txt exists, and is not yours");
}

test "subagent: the model of the chat, the one set in /model, and another one only when the user names it" {
    if (win) return error.SkipZigTest;
    const go = struct {
        fn f(comptime more: []const u8) Answer {
            return .{ .body = calls(&.{task("t", "p", more)}) };
        }
    }.f;
    const small = comptime go(",\\\"model\\\":\\\"small\\\"");
    const ok: Answer = .{ .body = comptime says("ok") };
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .path = "/models", .status = "404 Not Found", .stays = true }, comptime go(""), ok, ok, small, ok, ok, small, ok, ok, comptime go(""), ok, ok, comptime go(",\\\"model\\\":\\\"gpt\\\""), ok });
    defer s.deinit();
    try s.connect();
    try s.w.s.know("at-x", .{ .id = "small", .name = "Small One", .ctx = 100_000, .price = .{ .in = 1, .out = 5 } });
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    const sent = struct { // (without what /model asks)
        fn f(x: *Two, n: usize) []const u8 {
            var i: usize = 0;
            for (x.f.seen.items) |y| if (y.body.len > 0) {
                if (i == n) return y.body;
                i += 1;
            };
            return "";
        }
    }.f;
    try s.g.c.send("go");
    try has(sent(&s, 0), "only when the user asks for a certain model");
    try has(sent(&s, 1), "\"model\":\"big\"");
    // the model would like another one, and nobody asked for that
    try s.g.c.send("go on");
    try has(sent(&s, 4), "\"model\":\"big\"");
    try has(sent(&s, 5), "It did not run on Small One: the user has not asked for that model.");
    try s.g.c.send("let the small one do it");
    try has(sent(&s, 7), "\"model\":\"small\"");
    try has(s.g.out.written(), "Ran 1 subagent");
    try t.expectEqualStrings("big", s.w.s.d.used[0].model.id); // (the one that was used last is another question)
    // set in /model: "Subagents" is the last row, there it is the second below the chat's own
    s.press = &.{ "\x1b[A\r", "small\r", "\x1b" };
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "Subagents");
    try has(s.asked.items, "the same as the chat");
    try has(s.asked.items, "Which model for subagents?");
    try has(s.asked.items, "while a provider's model has the chat.");
    try has(s.asked.items, "Subagents");
    try has(s.asked.items, "Small One");
    try s.g.c.send("again");
    try has(sent(&s, 10), "\"model\":\"small\"");
    try s.g.c.send("and with gpt");
    try has(sent(&s, 13), "No connected model is called \\\"gpt\\\".");
    // Qwen4 has the chat: that choice was not made for it
    s.w.answers(&s.g.r, null);
    try t.expect(try s.w.subagents() == .same);
}

test "subagent: what each one cost stands on its line, and is in the chat's sum" {
    if (win) return error.SkipZigTest;
    const used = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10000,\"completion_tokens\":1000}}\n\n";
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = comptime calls(&.{task("look", "p", "")}) }, .{ .body = used ++ comptime says("ok") }, .{ .body = comptime says("ok") } });
    defer s.deinit();
    try s.connect();
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("go");
    try t.expectApproxEqAbs(@as(f64, 0.2), s.g.c.disp.crew.all.items[0].dollars, 0.001); // 10K in at 10, 1K out at 100
    try t.expect(s.w.spent() >= 0.2);
    try has(s.f.seen.items[2].body, "[Subagent 1, $0.20.]");
    const st = s.g.c.convo.msgs.items[2].step.?;
    try t.expectEqualStrings("Subagent: look, 0 steps, $0.20", st.sum);
}

/// A search engine that answers once `file` is there: another one has to work while it is waited for.
const Slow = struct {
    fd: libc.fd_t,
    port: u16,
    dir: std.Io.Dir,
    saw: bool = false,
    gate: []const u8 = "b.txt", // a search whose query holds "fastq" does not wait for it

    fn init(dir: std.Io.Dir) !Slow {
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try t.expect(libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(fd, 8) == 0);
        var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
        try t.expect(libc.getsockname(fd, @ptrCast(&sa), &len) == 0);
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port), .dir = dir };
    }

    fn serve(s: *Slow) void {
        while (true) {
            const c = libc.accept(s.fd, null, null);
            if (c < 0) return;
            // one slow search must not hold a fast one behind it
            (std.Thread.spawn(.{}, Slow.handle, .{ s, c }) catch {
                Slow.handle(s, c);
                continue;
            }).detach();
        }
    }

    fn handle(s: *Slow, c: libc.fd_t) void {
        defer _ = libc.close(c);
        var b: [8192]u8 = undefined;
        const n = libc.read(c, &b, b.len);
        if (n <= 0) return;
        if (std.mem.indexOf(u8, b[0..@intCast(n)], "fastq") == null) for (0..300) |_| {
            s.dir.access(io, s.gate, .{}) catch {
                @import("../../other_ai_providers/connection/fake.zig").nap(10);
                continue;
            };
            s.saw = true;
            break;
        };
        const body = "{\"results\":[{\"url\":\"https://zig.example/io\",\"title\":\"Zig IO\",\"content\":\"all of zig io\"}]}";
        const r = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        _ = libc.write(c, r, r.len);
    }
};

test "subagent: while one waits for the web the others work" {
    if (win) return error.SkipZigTest;
    const look = comptime calls(&.{.{ "web_search", "{\\\"query\\\":\\\"zig io\\\"}" }});
    const write = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" }});
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = comptime calls(&.{ task("one", "p", ""), task("two", "p", "") }) }, .{ .body = look }, .{ .body = write }, .{ .body = comptime says("ok") }, .{ .body = comptime says("ok") }, .{ .body = comptime says("ok") } });
    defer s.deinit();
    try s.connect();
    var slow: Slow = try .init(s.g.tmp.dir);
    const th = try std.Thread.spawn(.{}, Slow.serve, .{&slow});
    defer @import("../../../operating_systems/pc.zig").closeListener(slow.fd, slow.port, th);
    const ga = s.g.ar.allocator();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(ga, "{s}/search.json", .{s.w.data}), .data = try std.fmt.allocPrint(ga, "{{\"backend\":\"searxng\",\"url\":\"http://127.0.0.1:{d}\"}}", .{slow.port}) });
    s.g.k.mode = .auto;
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("go");
    try t.expect(slow.saw);
    try t.expectEqualStrings("x", try s.g.file("b.txt"));
    var got = false;
    for (s.f.seen.items) |x| got = got or std.mem.indexOf(u8, x.body, "[1] Zig IO") != null;
    try t.expect(got);
    try has(s.f.seen.items[5].body, "[It changed b.txt]");
}

test "subagent: a command that takes long holds nobody up, and /undo knows whose file is whose" {
    if (!linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(t.allocator, io) != null) return error.SkipZigTest;
    // it ends once the other one has written its file; held up, that one could not
    const wait = comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"for i in $(seq 200); do [ -e b.txt ] && break; sleep 0.05; done; ls b.txt; echo x > c.txt\\\"}" }});
    const write = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" }});
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime calls(&.{ task("one", "p", ""), task("two", "p", "") }), wait, write, comptime says("ok"), comptime says("ok"), comptime says("both") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.r.slots = 3;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = t.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try t.expect(std.mem.indexOf(u8, try all(a, &g), "ls: cannot access") == null);
    try t.expectEqualStrings("x", try g.file("b.txt"));
    var n: [2]usize = @splat(0);
    for (g.k.project.undo.steps.items) |st| for (st.changes) |c| {
        n[0] += @intFromBool(std.mem.eql(u8, c.path, "b.txt"));
        n[1] += @intFromBool(std.mem.eql(u8, c.path, "c.txt"));
    };
    try t.expectEqualSlices(usize, &.{ 1, 1 }, &n);
    try t.expect(!g.k.project.writing and g.k.sink == null and !g.k.helper);
}

test "subagent: the first report comes while the second still runs, the model acts on it, and the turn waits for the rest" {
    if (win) return error.SkipZigTest;
    // one's search waits for go.txt, which only the chat writes; the other's answers at once
    // (Slow: a query with "fastq"). After the fast report, with a still-running word for the
    // slow one, the chat writes go.txt on that answer (it acts while the other runs); the slow
    // report then arrives as its own message, and only then does the turn finish.
    const slow_look = comptime calls(&.{.{ "web_search", "{\\\"query\\\":\\\"slowq zig io\\\"}" }});
    const fast_look = comptime calls(&.{.{ "web_search", "{\\\"query\\\":\\\"fastq zig io\\\"}" }});
    const go = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"go.txt\\\",\\\"content\\\":\\\"y\\\"}" }});
    var s: Two = undefined;
    try s.init(&.{}, &.{ .{ .body = comptime calls(&.{ task("slow", "p", ""), task("writer", "p", "") }) }, .{ .body = slow_look }, .{ .body = fast_look }, .{ .body = comptime says("writer report done") }, .{ .body = go }, .{ .body = comptime says("slow report done") }, .{ .body = comptime says("both reports in") }, .{ .body = comptime says("both reports in") } });
    defer s.deinit();
    try s.connect();
    var slow: Slow = try .init(s.g.tmp.dir);
    slow.gate = "go.txt";
    const th = try std.Thread.spawn(.{}, Slow.serve, .{&slow});
    defer @import("../../../operating_systems/pc.zig").closeListener(slow.fd, slow.port, th);
    const ga = s.g.ar.allocator();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(ga, "{s}/search.json", .{s.w.data}), .data = try std.fmt.allocPrint(ga, "{{\"backend\":\"searxng\",\"url\":\"http://127.0.0.1:{d}\"}}", .{slow.port}) });
    s.g.k.mode = .auto;
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    try s.g.c.send("go");
    const seen = s.f.seen.items;
    try t.expectEqual(@as(usize, 8), seen.len); // (one more request after the wait: the turn did not end)
    // the request that writes go.txt: the fast report in it, the slow one still running, no aside yet
    try has(seen[4].body, "writer report done");
    try has(seen[4].body, "is still running. Go on with what you have");
    try t.expect(std.mem.indexOf(u8, seen[4].body, "[Subagent report:") == null);
    // at the end: the slow report arrived as its own message, behind what the chat did on the first
    const last = seen[seen.len - 1].body;
    try has(last, "[Subagent report:");
    try t.expect((std.mem.indexOf(u8, last, "writer report done") orelse return error.TestUnexpectedResult) < (std.mem.indexOf(u8, last, "[Subagent report:") orelse return error.TestUnexpectedResult));
    try has(s.g.out.written(), "both reports in");
    try t.expectEqualStrings("y", try s.g.file("go.txt"));
    try t.expectEqual(@as(usize, 0), s.g.c.teams.items.len);
    try t.expect(!s.g.k.project.writing and s.g.k.sink == null and !s.g.k.helper);
}

test "subagent: commands that write run one after the other" {
    if (!linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(t.allocator, io) != null) return error.SkipZigTest;
    const both = comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"[ -e busy ] && echo TWO-AT-ONCE | rev; touch busy; sleep 0.3; rm busy\\\"}" }});
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime calls(&.{ task("one", "p", ""), task("two", "p", "") }), both, both, comptime says("ok"), comptime says("ok"), comptime says("both") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.r.slots = 3;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    try g.c.send("go");
    try t.expectEqual(@as(usize, 6), g.s.seen.items.len);
    try hasnt(try all(a, &g), "ECNO-TA-OWT");
    try t.expect(!g.k.project.writing);
}

test "subagent: while one waits for the user's answer the others work" {
    if (win) return error.SkipZigTest;
    const write = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" }});
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime calls(&.{ task("one", "p", ""), task("two", "p", "") }), write, read, comptime says("ok"), comptime says("ok"), comptime says("both") });
    defer g.deinit();
    g.r.slots = 3;
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const Late = struct { // a yes once the other one has gone on with what it read
        g: *rig.Rig,
        saw: bool = false,
        fn f(ctx: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            for (0..300) |_| {
                if (x.g.s.seen.items.len >= 4) x.saw = true;
                if (x.saw) break;
                @import("../../other_ai_providers/connection/fake.zig").nap(10);
            }
            return "y";
        }
    };
    var late: Late = .{ .g = &g };
    g.c.disp.ask = .{ .ctx = &late, .f = Late.f };
    try g.c.send("go");
    try t.expect(late.saw);
    try t.expectEqualStrings("x", try g.file("b.txt"));
}

/// Every request the server got.
fn all(a: std.mem.Allocator, g: *rig.Rig) ![]const u8 {
    return std.mem.join(a, "\n", g.s.seen.items);
}

test "subagent: in a chat in the home folder no login of a project below goes out, from the chat or from a subagent" {
    if (!linux) return error.SkipZigTest;
    const near = @import("../permissions/near.zig");
    const Ground = @import("../permissions/ground.zig").Ground;
    const C = struct {
        extern "c" fn setenv(n: [*:0]const u8, v: [*:0]const u8, o: c_int) c_int;
    };
    const ways = .{
        .{ "run_command", "{\\\"command\\\":\\\"cd utils && cat x.txt\\\"}" },
        .{ "run_command", "{\\\"command\\\":\\\"cat utils/x.txt\\\"}" },
        .{ "read_file", "{\\\"path\\\":\\\"~/utils/x.txt\\\"}" },
    };
    inline for (ways) |way| for ([_]bool{ false, true }) |sub| {
        const get = comptime calls(&.{way});
        const direct = [_]Answer{ .{ .body = get }, .{ .body = comptime says("ok") } };
        const by = [_]Answer{ .{ .body = comptime calls(&.{task("look", "Read it.", "")}) }, .{ .body = get }, .{ .body = comptime says("done") }, .{ .body = comptime says("ok") } };
        var s: Two = undefined;
        try s.init(&.{}, if (sub) &by else &direct);
        defer s.deinit();
        try s.connect();
        const a = s.g.ar.allocator();
        try s.g.tmp.dir.createDirPath(io, "utils/.git");
        try s.g.tmp.dir.writeFile(io, .{ .sub_path = "utils/.env", .data = "API_KEY=correct-horse-9\n" });
        try s.g.tmp.dir.writeFile(io, .{ .sub_path = "utils/x.txt", .data = "debug: token is correct-horse-9 today\n" });
        const home = s.g.k.project.root;
        const was = try a.dupeSentinel(u8, @import("../../../config.zig").homeDir(), 0);
        _ = C.setenv("HOME", try a.dupeSentinel(u8, home, 0), 1);
        defer _ = C.setenv("HOME", was, 1);
        const stand = try near.look(a, io, home, home);
        try t.expect(stand.ground);
        var gr: Ground = .init(t.allocator, home, stand);
        defer gr.deinit();
        s.g.k.home = home;
        s.g.k.mode = .auto;
        s.g.k.cache = try std.fmt.allocPrint(a, "{s}-cache", .{home});
        defer std.Io.Dir.cwd().deleteTree(io, s.g.k.cache.?) catch {};
        s.g.k.ground = &gr;
        defer s.g.k.ground = null;
        try s.w.use(&s.g.r, "at-x/big");
        try s.g.c.changed();
        @constCast(s.w.now.load(.acquire).?).away = true;
        try s.g.c.send("look at utils");
        const f = s.f.seen.items;
        errdefer std.debug.print("{s} {s}, subagent: {}\n", .{ way[0], way[1], sub });
        try has(f[if (sub) 2 else 1].body, "debug: token is"); // (it was read)
        for (f) |x| try hasnt(x.body, "correct-horse-9");
    };
}
