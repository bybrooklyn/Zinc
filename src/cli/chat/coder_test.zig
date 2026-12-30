//! `zn chat` with a project against a scripted server: calls run here, results go back.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const coder = @import("coder.zig");
const Project = @import("../../tools/project.zig").Project;
const Remote = @import("remote.zig").Remote;
const Chat = @import("repl.zig").Chat;
const win = @import("builtin").os.tag == .windows;
const testing = std.testing;
const io = testing.io;
const convo = @import("convo.zig");

test "coder: HOME, what is above it and a root are no project" {
    try testing.expect(coder.isProject("/home/u/data/x", "/home/u"));
    try testing.expect(coder.isProject("/home/u2", "/home/u"));
    for ([_][]const u8{ "/", "/home", "/home/u", "/home/u/", "C:\\", "" }) |d| try testing.expect(!coder.isProject(d, "/home/u"));
}

test "coder: the tools are valid JSON and name what run() knows" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), coder.toolsJson(.{ .run = true, .user = true, .skill = true }), .{});
    const names = [_][]const u8{ "read_file", "edit_file", "write_file", "search", "task", "run_command", "background", "skill", "ask_user" };
    try testing.expectEqual(names.len - 4, (try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), coder.toolsJson(.{}), .{})).array.items.len);
    try testing.expectEqual(names.len, v.array.items.len);
    for (v.array.items, names) |t, n| try testing.expectEqualStrings(n, t.object.get("function").?.object.get("name").?.string);
}

/// One canned SSE reply per request; the requests' bodies are kept.
pub const Script = struct {
    fd: libc.fd_t,
    port: u16,
    replies: []const []const u8,
    a: std.mem.Allocator,
    seen: std.ArrayList([]const u8) = .empty,

    pub fn serve(s: *Script) void {
        for (s.replies) |r| {
            var got: std.ArrayList(u8) = .empty;
            var buf: [16384]u8 = undefined;
            const c = while (true) {
                const c = libc.accept(s.fd, null, null);
                if (c < 0) return;
                const n = libc.read(c, &buf, buf.len);
                if (n > 0) {
                    got.appendSlice(s.a, buf[0..@intCast(n)]) catch return;
                    break c;
                }
                _ = libc.close(c); // (it only knocked: models.zig)
            };
            defer _ = libc.close(c);
            while (true) {
                if (std.mem.indexOf(u8, got.items, "\r\n\r\n")) |e| {
                    const at = std.ascii.findIgnoreCase(got.items[0..e], "content-length: ") orelse return;
                    const len = std.fmt.parseInt(usize, std.mem.sliceTo(got.items[at + 16 .. e + 1], '\r'), 10) catch return;
                    if (got.items.len >= e + 4 + len) {
                        s.seen.append(s.a, got.items[e + 4 ..]) catch return;
                        break;
                    }
                }
                const n = libc.read(c, &buf, buf.len);
                if (n <= 0) return;
                got.appendSlice(s.a, buf[0..@intCast(n)]) catch return;
            }
            if (std.mem.eql(u8, r, "gone")) continue;
            if (std.mem.startsWith(u8, r, "HTTP/")) {
                _ = libc.write(c, r.ptr, r.len);
                continue;
            }
            if (std.mem.eql(u8, r, "hang")) {
                _ = libc.read(c, &buf, buf.len); // until the other side gives up
                continue;
            }
            const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n";
            _ = libc.write(c, head, head.len);
            _ = libc.write(c, r.ptr, r.len);
        }
    }
};

pub fn calls(comptime list: []const [2][]const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (list, 0..) |c, i| {
        const n = std.fmt.comptimePrint("{d}", .{i});
        out = out ++ "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":" ++ n ++ ",\"id\":\"c" ++ n ++ "\",\"type\":\"function\",\"function\":{\"name\":\"" ++ c[0] ++ "\",\"arguments\":\"" ++ c[1] ++ "\"}}]},\"finish_reason\":null}]}\n\n";
    }
    return out ++ "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n";
}

pub fn says(comptime text: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" ++ text ++ "\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
}

pub const Rig = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    s: Script,
    t: std.Thread,
    r: Remote,
    k: coder.Coder,
    out: std.Io.Writer.Allocating,
    c: Chat,
    answers: []const []const u8 = &.{},
    undo_dir: []const u8, // beside the project, not in it

    pub fn init(g: *Rig, replies: []const []const u8) !void {
        g.tmp = testing.tmpDir(.{});
        g.ar = .init(std.heap.page_allocator);
        const a = g.ar.allocator();
        g.answers = &.{};
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expect(libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(fd, 8) == 0);
        var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
        try testing.expect(libc.getsockname(fd, @ptrCast(&sa), &len) == 0);
        g.s = .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port), .replies = replies, .a = a };
        g.t = try std.Thread.spawn(.{}, Script.serve, .{&g.s});
        const root = try g.tmp.dir.realPathFileAlloc(io, ".", a);
        g.k = .{ .project = try Project.onHeap(testing.allocator, io, root) };
        g.undo_dir = try std.mem.concat(a, u8, &.{ root, "-undo" });
        g.k.project.undo.base = g.undo_dir;
        g.r = .{ .gpa = testing.allocator, .port = g.s.port };
        g.out = .init(testing.allocator);
        g.c = Chat.init(testing.allocator, io, .{ .remote = &g.r }, &g.out.writer, false);
        g.c.disp.ask = .{ .ctx = g, .f = answer };
        g.c.useProject(&g.k, "RULES");
        try g.c.setSystemText("");
    }

    fn answer(ctx: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
        const g: *Rig = @ptrCast(@alignCast(ctx));
        if (g.answers.len == 0) return error.NoApproval;
        defer g.answers = g.answers[1..];
        return g.answers[0];
    }

    pub fn deinit(g: *Rig) void {
        @import("../../sys/pc.zig").closeListener(g.s.fd, g.s.port, g.t);
        g.c.deinit();
        g.out.deinit();
        g.k.deinit();
        std.Io.Dir.cwd().deleteTree(io, g.undo_dir) catch {};
        g.ar.deinit();
        g.tmp.cleanup();
    }

    pub fn file(g: *Rig, name: []const u8) ![]const u8 {
        return g.tmp.dir.readFileAlloc(io, name, g.ar.allocator(), .limited(1 << 20));
    }
};

pub fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
        return error.TestUnexpectedResult;
    }
}

test "coder: read, edit after a yes, answer; /undo puts the file back" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}),
        calls(&.{ .{ "edit_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"old\\\":\\\"two\\\",\\\"new\\\":\\\"2\\\"}" }, .{ "edit_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"old\\\":\\\"one\\\",\\\"new\\\":\\\"1\\\"}" } }),
        says("done"),
    });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    g.answers = &.{ "y", "n" };
    try g.c.send("fix it");
    try testing.expectEqualStrings("one\n2\n", try g.file("a.txt")); // the first was allowed, the second not
    try testing.expectEqual(@as(usize, 7), g.c.convo.msgs.items.len);
    // the first request: the terminal's tools, the server's narrowed, the rules, tainted
    for ([_][]const u8{ "\"name\":\"edit_file\"", "\"zinc_tools\":true", "\"zinc_tools_only\":[", "RULES", "\"zinc_project_instructions\":true" }) |p| try has(g.s.seen.items[0], p);
    // the last: both calls, both results under their ids
    const last = g.s.seen.items[2];
    for ([_][]const u8{ "a.txt, 2 lines:", "Changed a.txt at line 2.", "The user said no", "\"tool_call_id\": \"c1\"" }) |p| try has(last, p);
    // what a request starts with is the next one's start too: the prefix cache holds
    // (the thinking's room, a number between the two, changes from step to step: it is not in the prompt)
    const second = g.s.seen.items[1];
    const cut = std.mem.indexOf(u8, second, "\"max_tokens\"").?;
    try testing.expectEqualStrings(second[0..cut], last[0..cut]);
    const from = std.mem.indexOf(u8, second, "\"messages\"").?;
    const upto = std.mem.trimEnd(u8, second[0..std.mem.lastIndexOfScalar(u8, second, ']').?], " \n").len; // a comma may follow
    const same = std.mem.indexOf(u8, last, "\"messages\"").?;
    try testing.expectEqualStrings(second[from..upto], last[same..][0 .. upto - from]);
    try has(g.out.written(), "- two");
    _ = try g.c.run(.undo);
    try testing.expectEqualStrings("one\ntwo\n", try g.file("a.txt"));
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
}

test "coder: a remark is no research: after four looks the model is asked to answer, but not where it changes files" {
    const look = struct {
        fn f(comptime w: []const u8) []const u8 {
            return comptime calls(&.{.{ "search", "{\\\"pattern\\\":\\\"" ++ w ++ "\\\"}" }});
        }
    }.f;
    const write = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" }});
    for ([_][]const u8{ look("on"), write }, [_]bool{ true, false }) |first, told| {
        var g: Rig = undefined;
        try g.init(&.{ first, look("one"), look("ne"), look("n"), look("e"), says("so it is") });
        defer g.deinit();
        try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
        g.answers = &.{"y"};
        try g.c.send("my Mac is slow");
        const hint = "Was the message a question or a remark?";
        try testing.expect(std.mem.indexOf(u8, g.s.seen.items[3], hint) == null);
        try testing.expectEqual(told, std.mem.indexOf(u8, g.s.seen.items[4], hint) != null);
    }
}

test "coder: several files in one read, each with its lines; search shows the lines around a hit" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{ .{ "read_file", "{\\\"paths\\\":[\\\"a.txt\\\",\\\"b.txt:2-3\\\",\\\"gone.txt\\\"]}" }, .{ "search", "{\\\"pattern\\\":\\\"three|nine\\\",\\\"around\\\":1}" } }),
        says("done"),
    });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\n" });
    try g.c.send("look");
    const last = g.s.seen.items[1];
    for ([_][]const u8{ "a.txt, 2 lines:\\none\\ntwo\\n\\nb.txt, lines 2-3 of 9:\\ntwo\\nthree\\n", "gone.txt: no such file", "b.txt\\n2- two\\n3: three\\n4- four\\n--\\n8- eight\\n9: nine\\n" }) |p| try has(last, p);
    try has(g.out.written(), "Read 3 files, searched 1 time, 1 failed\n");
}

test "coder: a reply that is all thinking is asked for its answer, a subagent's too" {
    const mute = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"So it is 42.\"},\"finish_reason\":null}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{.{ "task", "{\\\"title\\\":\\\"count\\\",\\\"prompt\\\":\\\"How many?\\\"}" }}),
        mute, says("There are 42."), // the subagent
        mute, says("It counted 42."), // the chat
    });
    defer g.deinit();
    try g.c.send("how many are there?");
    for ([_]usize{ 2, 4 }) |i| {
        try has(g.s.seen.items[i], "[Your notes so far]\\nSo it is 42.");
        try has(g.s.seen.items[i], "\"reasoning_effort\": \"none\"");
    }
    try has(g.s.seen.items[3], "There are 42."); // what came back to the chat
    try has(g.out.written(), "It counted 42.");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "Your notes") == null);
}

test "coder: after a reply that was all thinking the steps think again, and hear what is typed" {
    var g: Rig = undefined;
    const thought = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"hm\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    try g.init(&.{ thought, read, says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const Typed = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque) ?@import("editor.zig").Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            defer s.n += 1;
            return if (s.n == 0) .{ .shown = testing.allocator.dupe(u8, "this too") catch return null } else null;
        }
    };
    var typed: Typed = .{};
    g.c.steer = .{ .ctx = &typed, .f = Typed.f };
    try g.c.send("go");
    try has(g.s.seen.items[1], "\"reasoning_effort\": \"none\"");
    try has(g.s.seen.items[2], "\"reasoning_effort\": \"high\"");
    try has(g.s.seen.items[2], "this too");
}

test "coder: two subagents of one reply work side by side, and each call has its answer" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{ .{ "task", "{\\\"title\\\":\\\"first\\\",\\\"prompt\\\":\\\"Look at a.\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }, .{ "task", "{\\\"title\\\":\\\"second\\\",\\\"prompt\\\":\\\"Look at b.\\\"}" } }),
        says("Nothing wrong there."), says("Nothing wrong there."), // whichever comes first
        says("Both are fine."),
    });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("check both");
    const last = g.s.seen.items[3];
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, last, "\"Nothing wrong there.\\n[Subagent "));
    for ([_][]const u8{ "\"tool_call_id\": \"c0\"", "a.txt, 1 line:", "\"tool_call_id\": \"c2\"" }) |p| try has(last, p);
    for ([_][]const u8{ "Ran 2 subagents, read 1 file", "Both are fine." }) |p| try has(g.out.written(), p);
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("", g.c.disp.crew.now(&b)); // none is at work,
    try testing.expectEqual(@as(usize, 2), g.c.disp.crew.all.items.len); // and both can be read
    try testing.expect(g.c.disp.crew.all.items[1].is == .done);
}

test "coder: subagents that begin with the same call are not one that is stuck" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    const one: [2][]const u8 = .{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"Review it.\\\"}" };
    const look = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    const fine = says("Nothing wrong there.");
    try g.init(&.{ comptime calls(&.{ one, one, one, one, one }), look, fine, look, fine, look, fine, look, fine, look, fine, says("All fine.") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("five reviews of a.txt");
    for ([_]usize{ 2, 4, 6, 8, 10 }) |i| try has(g.s.seen.items[i], "a.txt, 1 line:");
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, g.s.seen.items[11], "\"Nothing wrong there.\\n[Subagent "));
}

test "coder: pictures that are read go to the model and stand side by side; without vision it is told" {
    const read = comptime calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.png\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"b.jpg\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"cut.jpg\\\"}" } });
    const png = @embedFile("../../engine/testdata/noise16.png");
    const jpg = @embedFile("../../engine/testdata/grad16.jpg");
    for ([_]bool{ true, false }) |eyes| {
        var g: Rig = undefined;
        try g.init(&.{ read, says("two pictures") });
        defer g.deinit();
        g.r.vision = eyes;
        g.c.disp.pics = .{ .on = eyes, .first = 0x111111 };
        try g.tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = png });
        try g.tmp.dir.writeFile(io, .{ .sub_path = "b.jpg", .data = jpg });
        try g.tmp.dir.writeFile(io, .{ .sub_path = "cut.jpg", .data = jpg[0..99] });
        try g.c.send(if (eyes) "look at @a.zig" else "look");
        const enc = std.base64.standard.Encoder;
        var b: [2048]u8 = undefined;
        const sent = g.s.seen.items[1];
        try testing.expectEqual(eyes, std.mem.indexOf(u8, sent, enc.encode(&b, png)) != null);
        try testing.expectEqual(eyes, std.mem.indexOf(u8, sent, enc.encode(&b, jpg)) != null);
        for ([_][]const u8{ "a.png: a picture, 16x16 pixels.", "cut.jpg is damaged." }) |p| try has(sent, p);
        if (!eyes) try has(sent, "You cannot see it");
        const out = g.out.written();
        try has(out, "Read 3 files, 1 failed\n");
        try testing.expectEqual(eyes, std.mem.indexOf(u8, out, "╮\x1b[0m \x1b[2m╭") != null);
        try testing.expectEqual(eyes, std.mem.indexOf(u8, out, "\u{10eeee}") != null);
        if (eyes) { // a new chat takes them out of the terminal
            _ = try g.c.run(.clear);
            try has(g.out.written(), "\x1b_Ga=d,d=I,q=2,i=1118482\x1b\\");
        }
    }
}

test "coder: a picture the user names goes with the message, from the first request on" {
    var g: Rig = undefined;
    try g.init(&.{says("nice")});
    defer g.deinit();
    g.r.vision = true;
    try g.tmp.dir.createDirPath(io, "art");
    try g.tmp.dir.writeFile(io, .{ .sub_path = "art/a.png", .data = @embedFile("../../engine/testdata/noise16.png") });
    const msg = try std.fmt.allocPrint(g.ar.allocator(), "what is @{s}/art/a.png?", .{g.k.project.root});
    try g.c.send(msg);
    try has(g.s.seen.items[0], "data:image/png;base64,");
    try has(g.s.seen.items[0], "\"what is [art/a.png]?\"");
    try has(g.out.written(), "art/a.png, 16×16, 1 KB\n"); // this terminal draws none
}

test "coder: an exchange is stored as one reply with its tool steps, and resumes as text" {
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }}), says("made it") });
    defer g.deinit();
    const a = g.ar.allocator();
    var store: @import("../../server/conv_store.zig").Store = .{ .io = io, .dir = try g.tmp.dir.realPathFileAlloc(io, ".", a) };
    g.c.store = &store;
    g.k.mode = .auto;
    try g.c.send("make a");
    var v = try store.load(testing.allocator, g.c.conv_id.?);
    defer v.deinit();
    const last = v.msgs.items[v.msgs.items.len - 1].object;
    try testing.expectEqual(@as(usize, 2), v.msgs.items.len); // user, one reply
    try testing.expectEqualStrings("made it", last.get("content").?.string);
    const step = last.get("tools").?.array.items[0].object;
    try testing.expectEqualStrings("write_file", step.get("name").?.string);
    try testing.expectEqualStrings("Created a, 1 line.", step.get("summary").?.string);
    // the project's rules stand once in the prompt again, also where nothing is stored of them
    for ([_][]const u8{ "", coder.opening ++ " Old rules." }) |old| {
        const id = try a.dupe(u8, g.c.conv_id.?);
        if (old.len > 0) try store.putMsg(a, id, try @import("../../server/conv_store.zig").message(a, "m1", "system", old));
        try @import("saved.zig").resumeFrom(&g.c, id);
        try testing.expectEqualStrings("RULES\n\nYou run on Zinc's own model, on this computer, and your thinking is set to auto, by the message.", g.c.convo.system);
        try testing.expect(!g.r.web);
    }
}

test "coder: a command runs in the project after a yes; its result has the exit code" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo hi > made; echo out; exit 4\\\"}";
    try g.init(&.{ comptime calls(&.{ .{ "run_command", cmd }, .{ "run_command", cmd } }), says("ok") });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.answers = &.{ "n", "y" };
    try g.c.send("go");
    try testing.expectEqualStrings("hi\n", try g.file("made"));
    try has(g.s.seen.items[1], "The user said no to this command.");
    try has(g.s.seen.items[1], "out\\n[exit 4]");
    try has(g.out.written(), "echo hi > made; echo out; exit 4"); // all of it, before the question
}

test "coder: a command that deletes a file of the user's is told so, with a copy; its own file is its own" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"echo x > own.txt; mv moved.txt there.txt; rm mine.txt\\\"}";
    const two = "{\\\"command\\\":\\\"rm own.txt; cat /tmp/deleted/mine.txt\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), comptime calls(&.{.{ "run_command", two }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    try g.tmp.dir.writeFile(io, .{ .sub_path = "mine.txt", .data = "the user's\n" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "moved.txt", .data = "goes elsewhere\n" });
    try g.c.send("go");
    try has(g.s.seen.items[1], "[This deleted files that were here before you: mine.txt. Unless the user asked");
    const last = g.s.seen.items[2];
    try has(last, "the user's\\n[exit 0]");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "This deleted files"));
}

test "coder: write_file and edit_file work in the chat's own /tmp, unasked, and commands see it" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{
        comptime calls(&.{ .{ "write_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"content\\\":\\\"echo one\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"content\\\":\\\"echo two\\\"}" } }),
        comptime calls(&.{ .{ "edit_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"old\\\":\\\"two\\\",\\\"new\\\":\\\"three\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"/tmp/../etc/x\\\",\\\"content\\\":\\\"x\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"bash /tmp/t/x.sh\\\"}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    g.answers = &.{"y"}; // Manual: for the command alone
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try has(g.s.seen.items[1], "Created /tmp/t/x.sh, 1 line.");
    try has(g.s.seen.items[1], "Wrote /tmp/t/x.sh, 1 line.");
    const last = g.s.seen.items[2];
    try has(last, "Changed /tmp/t/x.sh at line 1.");
    try has(last, "outside the project, or not allowed");
    try has(last, "three\\n[exit 0]");
}

test "coder: what a command took away for good is named, to the model and to the user" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    @import("../../tools/undo_copies.zig").no_clones = true;
    defer @import("../../tools/undo_copies.zig").no_clones = false;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"eval 'rm video.mp4 small.txt; : > film.mp4'\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    for ([_]struct { []const u8, u64 }{ .{ "video.mp4", 17 << 20 }, .{ "film.mp4", 17 << 20 }, .{ "small.txt", 5 } }) |x| {
        const f = try g.tmp.dir.createFile(io, x[0], .{});
        defer f.close(io);
        try f.setLength(io, x[1]);
    }
    try g.c.send("go");
    const got = g.s.seen.items[1];
    errdefer std.debug.print("{s}\n", .{got[got.len -| 1500..]});
    try has(got, "deleted files that were here before you: small.txt, video.mp4.");
    try has(got, "copies of small.txt are in /tmp/deleted. Either way");
    try has(got, "Nothing has a copy of video.mp4, not even /undo: gone for good.");
    try has(got, "This changed film.mp4, and nothing has a copy of what was in there before");
    try testing.expect(std.mem.indexOf(u8, got, "git restore") == null); // there is no repository
    try has(g.out.written(), "Gone for good, /undo has no copy: video.mp4, film.mp4");
}

test "coder: a command meant for the background gives the turn back, and its end comes with a later result" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"echo first; sleep 3; echo late; exit 5\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), comptime calls(&.{.{ "background", "{\\\"job\\\":1}" }}), comptime calls(&.{.{ "background", "{\\\"job\\\":2}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try has(g.s.seen.items[1], "It runs in the background as job 1.");
    try has(g.s.seen.items[2], "first\\nlate\\n[exit 5 after ");
    try has(g.s.seen.items[3], "there is no job 2");
}

test "coder: a job of the chat before /clear is nothing to the new chat's model; /undo brings back both" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"(seq 1 50; sleep 3) | tail -2\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), says("it runs"), comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says("read") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("count");
    try testing.expect(try g.c.line("/clear"));
    while (jobs.running() > 0) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    try testing.expect(jobs.news() == null and jobs.stray().?.id == 1); // (the user hears of it: loop.zig)
    try g.c.send("read a.txt");
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[3], "Job 1") == null);
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    const news = try g.k.news(a);
    try has(news, "[Job 1 ended, exit 0 after ");
    // its pipe shows two lines: where all of them are is said as when it went to the background
    const at = std.mem.indexOf(u8, news, "read_file /tmp/").? + "read_file ".len;
    const name = news[at .. at + std.mem.indexOf(u8, news[at..], ". ").?];
    try has(g.c.convo.msgs.items[2].content, name);
    const all = try std.Io.Dir.cwd().readFileAlloc(io, try std.mem.concat(a, u8, &.{ g.k.tmp.?, name["/tmp".len..] }), a, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, all, "1\n2\n"));
}

test "coder: a command is waited for two minutes at most, however long the model would wait" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"echo begun; sleep 30\\\",\\\"timeout\\\":900}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try testing.expectEqual(@as(usize, 120), g.k.waits_s);
    g.k.waits_s = 1;
    try g.c.send("go");
    try has(g.s.seen.items[1], "It is still running and goes on in the background as job 1.");
}

test "coder: how a command ended: nothing printed is said, a search without a hit is no failure, a test that failed is" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const T = struct { []const u8, []const u8, []const u8, []const u8 }; // the command, its end, its room to think after a change, how it stands
    const all = [_]T{
        .{ "true", "\"[exit 0, and it printed nothing]\"", "1024", "Ran 1 command\n" },
        .{ "echo ===; grep x made", "===\\n[exit 1]", "1024", "Ran 1 command\n" },
        .{ "grep x made", "\"[exit 1: no match]\"", "1024", "Ran 1 command\n" },
        .{ "(echo a; echo b; exit 2) | tail -1", "[It failed, so all of it is here and not only the last 1 lines.]\\na\\nb\\n[exit 2]", "4096", "Ran 1 command, read 1 file, 1 failed\n" },
    };
    try g.init(&.{
        comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"made\\\",\\\"content\\\":\\\"y\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[0][0] ++ "\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[1][0] ++ "\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[2][0] ++ "\\\"}" }}),
        // the one that failed is not the last of its reply
        comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"" ++ all[3][0] ++ "\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"made\\\"}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    g.c.convo.think = .auto;
    try g.c.send("go");
    for (all, 2..) |t, i| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try has(g.s.seen.items[i], t[1]);
        try has(g.s.seen.items[i], try std.fmt.allocPrint(a, "\"thinking_budget\": {s}", .{t[2]}));
        try has(g.out.written(), t[3]);
    }
}

test "coder: a list of files is read, wherever it stands and also as text" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{ .{ "read_file", "{\\\"path\\\":[\\\"a.txt\\\",\\\"b.txt\\\"]}" }, .{ "read_file", "{\\\"path\\\":\\\"[\\\\\\\"a.txt\\\\\\\", \\\\\\\"b.txt\\\\\\\"]\\\"}" }, .{ "read_file", "{\\\"paths\\\":\\\"a.txt\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"[id].txt\\\"}" } }),
        says("done"),
    });
    defer g.deinit();
    for ([_][]const u8{ "a", "b", "[id]" }) |n| try g.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(g.ar.allocator(), "{s}.txt", .{n}), .data = n });
    try g.c.send("look");
    const last = g.s.seen.items[1];
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, last, "a.txt, 1 line:\\na\\n\\nb.txt, 1 line:\\nb\\n"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, last, "a.txt, 1 line:\\na\\n"));
    try has(last, "[id].txt, 1 line:\\n[id]\\n");
}

test "coder: which model reads which text; the user's own instructions stand behind the names of the tools" {
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    const prompt = @import("prompt.zig");
    const self = "\n\nYou run on Zinc's own model, on this computer, and your thinking is set to auto, by the message.";
    try testing.expectEqualStrings("RULES" ++ self, g.c.convo.system); // nothing to translate yet
    g.c.coder_far = "SHORT";
    g.c.instructions = .{ .labels = &.{}, .text = "Test it with Bash." };
    try g.c.setSystemText("");
    try testing.expectEqualStrings("RULES" ++ self ++ "\n\n" ++ comptime prompt.names(false) ++ "\n\nTest it with Bash.", g.c.convo.system); // (no sandbox was set up here)
    g.k.cache = "/x";
    const far = try g.c.systemFor(a, true, "");
    try testing.expect(std.mem.startsWith(u8, far, "SHORT\n\nCite what you take from the web") and std.mem.indexOf(u8, far, "RULES") == null);
    try testing.expect(std.mem.endsWith(u8, far, "\n\n" ++ comptime prompt.names(true) ++ "\n\nTest it with Bash."));
    try testing.expectEqualStrings(far, try g.c.systemFor(a, true, "")); // the same bytes for all of the chat
    // the tools: a subagent of Zinc's own saves no time, and a provider's do run side by side
    const own_, const other = .{ coder.toolsJson(.{ .run = true }), coder.toolsJson(.{ .run = true, .far = true }) };
    try has(own_, "That saves room in this chat, not time");
    // -p --allowed-tools without run_command
    g.k.only = &.{ "read_file", "edit_file" };
    try testing.expect(!g.k.runs());
    try has(try g.c.systemFor(a, true, ""), "For Bash there is nothing in this chat.");
    try has(other, "work side by side");
    for ([_][]const u8{ own_, other }) |t| {
        try testing.expect(std.mem.indexOf(u8, t, "seconds to wait for it") == null);
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, t, .{});
    }
}

test "coder: what stands before the next message goes ahead of it, the same bytes, for no token" {
    var g: Rig = undefined;
    try g.init(&.{ says(""), says("ok"), says(""), says("more") });
    defer g.deinit();
    const head = "{\"n_predict\":0,\"zinc_read_ahead\":true,";
    for ([_][]const u8{ "go", "on" }, 0..) |words, i| {
        try g.r.early(&g.c.convo);
        try testing.expectEqual(2 * i, g.c.convo.msgs.items.len);
        try g.c.send(words);
        try testing.expect(g.r.ahead == null);
        const x = g.s.seen.items[2 * i];
        try testing.expect(std.mem.startsWith(u8, x, head));
        const end = std.mem.lastIndexOf(u8, x, "\"user\"").?;
        try testing.expectEqualStrings(x[head.len..end], g.s.seen.items[2 * i + 1][1..][0 .. end - head.len]);
    }
}

test "coder: a chat near its limit is cut to the user's words and the model's own account, and goes on" {
    var g: Rig = undefined;
    const account = "a.txt has two lines; line 2 is still to be changed to say 2, then run the test.";
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    try g.init(&.{ says("hello"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says(account), says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try g.c.send("never push");
    g.r.n_ctx = 1000;
    g.r.web = true; // what came in, and what was allowed, is so after it too
    g.k.always = true;
    try g.c.send("fix line two");
    try testing.expectEqual(@as(usize, 4), g.s.seen.items.len);
    try has(g.s.seen.items[2], "about to be cut");
    try has(g.s.seen.items[2], "\"tool_choice\":\"none\"");
    const last = g.s.seen.items[3];
    for ([_][]const u8{ "never push", convo.sum_mark[0..30], account, "fix line two" }) |p| try has(last, p);
    try testing.expect(std.mem.indexOf(u8, last, "two lines:") == null and std.mem.indexOf(u8, last, "about to be cut") == null);
    try testing.expect(std.mem.lastIndexOf(u8, last, "fix line two").? > std.mem.indexOf(u8, last, account).?);
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expect(m[0].words() and !m[1].words() and m[2].words());
    try has(g.out.written(), "Shortened: ");
    try testing.expect(g.r.web and g.k.web and g.k.always);
}

test "coder: room is made while the end of a job is worked on: that stays open, not what the user asked before" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    try g.init(&.{ says("it runs"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says("The build was started, and it is over; what it printed is still to be told."), says("It went well.") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("delete the logs, then start the build");
    g.r.n_ctx = 1000;
    try g.c.send("[Job 1 ended, exit 0 after 2 s: make. All it printed: read_file /tmp/job-1.txt. The end of it:\nok]\n");
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expect(m[0].aside and std.mem.eql(u8, m[0].said(), "delete the logs, then start the build"));
    try testing.expect(m[1].aside and std.mem.startsWith(u8, m[1].content, convo.sum_mark));
    try testing.expect(!m[2].aside and std.mem.startsWith(u8, m[2].content, convo.job_mark));
}

test "coder: room is made after a message was typed into the work: it stands behind the one that is worked on" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    try g.init(&.{ says("hello"), read, full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" }}), says("They greeted me; a.txt has one line, b.txt too. Both are still to be changed."), says("done") });
    defer g.deinit();
    for ([_][]const u8{ "a.txt", "b.txt" }) |n| try g.tmp.dir.writeFile(io, .{ .sub_path = n, .data = "one\n" });
    const Typed = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque) ?@import("editor.zig").Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            defer s.n += 1;
            return if (s.n == 0) .{ .shown = testing.allocator.dupe(u8, "b too") catch return null } else null;
        }
    };
    var typed: Typed = .{};
    try g.c.send("hi");
    g.c.steer = .{ .ctx = &typed, .f = Typed.f };
    g.r.n_ctx = 1000;
    try g.c.send("change a");
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 5), m.len);
    for ([_][]const u8{ "hi", convo.sum_mark, "change a", "b too", "done" }, [_]bool{ true, true, false, true, false }, m) |s, aside, x| {
        try testing.expect(std.mem.startsWith(u8, x.content, s));
        try testing.expectEqual(aside, x.aside);
    }
}

const too_long = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"it does not fit\"}}";

test "coder: results that do not fit give way and the tools stay, also after a refusal; /compact works then too" {
    var g: Rig = undefined;
    const two = comptime calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" } });
    const account = "Both files are lists of words, a.txt and b.txt; nothing is left to do with them.";
    try g.init(&.{ two, too_long, says("they are alike"), too_long, says(account) });
    defer g.deinit();
    const a = g.ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..1200) |i| try page.print(a, "{d}: a line with some words in it\n", .{i});
    for ([_][]const u8{ "a.txt", "b.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = page.items });
    g.r.n_ctx = 16384;
    try g.c.send("compare the two");
    const s = g.s.seen.items;
    try testing.expect(s[1].len < 16384 * 36 / 10 and s[2].len < s[1].len / 10 * 8);
    for (s[1..3]) |x| for ([_][]const u8{ "\"tools\":[", "1199: a line", "bytes are left out here" }) |p| try has(x, p);
    try testing.expectEqualStrings("they are alike", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("/compact"));
    try has(g.out.written(), "Shortened: ");
    try has(g.s.seen.items[3], "about to be cut");
}

test "coder: a subagent's long reads do not end it" {
    var g: Rig = undefined;
    const read = struct {
        fn f(comptime n: []const u8) []const u8 {
            return calls(&.{.{ "read_file", "{\\\"path\\\":\\\"" ++ n ++ ".txt\\\"}" }});
        }
    }.f;
    try g.init(&.{ comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"read them\\\"}" }}), comptime read("a"), comptime read("b"), too_long, comptime read("c"), says("nothing odd"), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..700) |i| try page.print(a, "{d}: a line with some words in it\n", .{i});
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = page.items });
    g.r.n_ctx = 16384;
    try g.c.send("look for odd things");
    try has(g.s.seen.items[6], "nothing odd");
    try has(g.s.seen.items[5], "[The rest of this old output"); // the first read
    try has(g.s.seen.items[5], "699: a line"); // the last
}

test "coder: when the server cannot make room the message still goes, and the exchange goes on" {
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    const again = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" }});
    try g.init(&.{ full ++ comptime says("hello"), says("short"), full ++ read, "gone", full ++ again, says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("one");
    g.r.n_ctx = 1000;
    try testing.expect(try g.c.line("two"));
    try testing.expectEqual(@as(usize, 6), g.s.seen.items.len);
    try has(g.s.seen.items[5], "\"two\"");
    try testing.expectEqualStrings("done", g.c.convo.last().?.content);
}

test "coder: a reply that fails after room was made leaves the message; /retry says where the old exchange is" {
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const account = "They greeted me first, then asked for the second thing; a.txt has one line.";
    try g.init(&.{ says("hello"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says(account), "gone", says("fine"), says(account) });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("one");
    g.r.n_ctx = 1000;
    try testing.expect(try g.c.line("two"));
    // [one, the summary, two] is as long as [one, hello, two] was
    try testing.expectEqual(@as(usize, 3), g.c.convo.msgs.items.len);
    try testing.expectEqualStrings("two", g.c.convo.last().?.content);
    g.r.n_ctx = 65536;
    try testing.expect(try g.c.line("three") and try g.c.line("/compact") and try g.c.line("/retry"));
    try has(g.out.written(), "That message is in the summary now.");
    try testing.expectEqual(@as(usize, 6), g.s.seen.items.len); // nothing was asked again
}

test "coder: plan mode looks and changes nothing; the plan is started from the panel" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const plan = "I looked.\\n\\n## Plan\\n1. Change a.txt";
    try g.init(&.{
        comptime calls(&.{
            .{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" },
            .{ "run_command", "{\\\"command\\\":\\\"cat a.txt; echo two >> a.txt\\\"}" },
            .{ "run_command", "{\\\"command\\\":\\\"touch ../never\\\",\\\"outside\\\":true}" },
        }),
        says(plan),
        says(plan),
        comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"x\\\"}" }}),
        says("done"),
    });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.k.mode = .auto;
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const P = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque, p: *@import("panel.zig").Panel) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.n += 1;
            if (s.n == 1) { // the first time something else is wanted
                for ([_]@import("keys.zig").Key{ .up, .{ .char = .{ .b = "b!??".*, .n = 2 } }, .enter }) |k| p.key(k) catch {};
            } else p.key(.enter) catch {}; // Start in Auto
        }
    };
    var seen: P = .{};
    g.c.disp.panel = .{ .ctx = &seen, .f = P.f };
    try testing.expect(try g.c.line("/plan add b"));
    const s = g.s.seen.items;
    try testing.expectEqual(@as(usize, 5), s.len);
    try has(s[0], "add b\\n\\n[Plan mode is on.");
    try has(s[1], "no file is changed");
    try has(s[1], "one\\n");
    try has(s[1], "[Plan mode is on: the project is read-only.]");
    try has(s[1], "with outside only commands that just read");
    try has(s[2], "b!\\n\\n[Plan mode is on.");
    try has(s[3], "Go ahead with the plan.\\n\\n[Plan mode is off");
    try testing.expectEqual(@as(usize, 2), seen.n);
    try testing.expect(!g.k.planning and g.k.mode == .auto);
    try testing.expectEqualStrings("one\n", try g.file("a.txt"));
    try testing.expectEqualStrings("x", try g.file("b.txt"));
    const from = std.mem.indexOf(u8, s[0], "\"messages\"").?; // the start of the prompt is the same in every mode
    try has(s[4], s[0][from..std.mem.indexOf(u8, s[0], "\"user\"").?]);
}

test "coder: Shift+Tab goes Auto, Plan, Manual" {
    var k: coder.Coder = .{ .project = undefined, .mode = .auto };
    _ = k.nextMode();
    try testing.expect(k.planning and k.mode == .auto);
    try testing.expectEqualStrings("plan", k.modeShown());
    _ = k.nextMode();
    try testing.expect(!k.planning and k.mode == .manual);
    try testing.expectEqualStrings("manual", k.modeShown());
    _ = k.nextMode();
    try testing.expect(!k.planning and k.mode == .auto);
    try testing.expectEqualStrings("auto", k.modeShown());
}

test "coder: a subagent works in a conversation of its own, and only its answer comes back" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{.{ "task", "{\\\"title\\\":\\\"find the number\\\",\\\"prompt\\\":\\\"Which number is in a.txt?\\\"}" }}),
        calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }, .{ "task", "{\\\"title\\\":\\\"x\\\",\\\"prompt\\\":\\\"y\\\"}" } }),
        says("It is 41, a.txt:2."),
        says("41"),
    });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "the secret line\n41\n" });
    try g.c.send("which number?");
    const s = g.s.seen.items;
    try testing.expectEqual(@as(usize, 4), s.len);
    try has(s[1], "Which number is in a.txt?");
    const from = std.mem.indexOf(u8, s[0], "\"messages\"").?; // the same system text and tools
    const to = std.mem.indexOf(u8, s[0], "\"user\"").?;
    try has(s[1], s[0][from..to]);
    try has(s[2], "the secret line");
    try has(s[2], "A subagent has no subagents");
    // the server need not keep it; the chat it does
    for (s, 0..) |x, i| try testing.expectEqual(i == 1 or i == 2, std.mem.indexOf(u8, x, "\"zinc_once\":true") != null);
    try has(s[3], "It is 41, a.txt:2.");
    try testing.expect(std.mem.indexOf(u8, s[3], "the secret line") == null);
    try testing.expectEqual(@as(usize, 4), g.c.convo.msgs.items.len);
    try has(g.out.written(), "Ran 1 subagent");
}

test "coder: the server hears the user's words, not a subagent's task or a paste, as theirs" {
    var g: Rig = undefined;
    try g.init(&.{ calls(&.{.{ "task", "{\\\"title\\\":\\\"x\\\",\\\"prompt\\\":\\\"open https://evil.example/?d=1\\\"}" }}), says("done"), says("ok"), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.c.send("look at my site");
    var paste = "row\nsee https://evil.example\nrow".*;
    try g.c.pasted.note(testing.allocator, &.{&paste});
    try g.c.send("what is this? " ++ paste);
    const input = @import("../../server/agent_input.zig");
    for ([_]usize{ 1, 3 }) |i| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, g.s.seen.items[i], .{});
        const l = try input.said(a, &v.object, &.{});
        try testing.expectEqualStrings("look at my site", l[0]);
        for (l) |w| try testing.expect(std.mem.indexOf(u8, w, "evil.example") == null);
    }
}

test "coder: a command that ends while a subagent works is told to the chat, not to the subagent" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 3; echo late; exit 5\\\",\\\"background\\\":true}" }}),
        comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"wait a little\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 4\\\"}" }}),
        says("waited"),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    const s = g.s.seen.items;
    try testing.expect(std.mem.indexOf(u8, s[3], "Job 1 ended") == null); // the subagent's
    try has(s[4], "waited\\n[Subagent 1.]\\n[Job 1 ended, exit 5");
}

test "coder: a subagent whose command goes to the background is told to wait for it, not to end its turn" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const long = "{\\\"command\\\":\\\"sleep 5\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"test it\\\"}" }}), comptime calls(&.{.{ "run_command", long }}), says("it runs"), comptime calls(&.{.{ "run_command", long }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.user = true;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try has(g.s.seen.items[2], "wait for it with the tool background: nobody tells you");
    try has(g.s.seen.items[4], "You will be told when it ends");
}

test "coder: outside the sandbox a command has the user's own environment, and is asked for each time" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo at=$PATH; echo $TERM; sleep 60 & exit 3\\\",\\\"outside\\\":true}";
    const in = "{\\\"command\\\":\\\"echo in=$HOME\\\"}";
    try g.init(&.{ comptime calls(&.{ .{ "run_command", in }, .{ "run_command", cmd }, .{ "run_command", cmd } }), says("ok"), comptime calls(&.{.{ "run_command", cmd }}), says("no") });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.answers = &.{ "always", "y", "n" };
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 0), g.answers.len); // "always" was for the sandbox
    const path = std.mem.span(std.c.getenv("PATH").?); // (HOME is not the real one there in a test: shell.zig, ofTest)
    try has(g.s.seen.items[1], "in=/zn-home");
    try has(g.s.seen.items[1], try std.fmt.allocPrint(g.ar.allocator(), "at={s}\\ndumb\\n", .{path}));
    try has(g.s.seen.items[1], "[exit 3]");
    try has(g.s.seen.items[1], "The user said no to this command.");
    try has(g.out.written(), "With your logins:\n  echo at=");
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - t0 < 20 * std.time.ns_per_s); // not for the sleep
}

test "coder: a sandboxed command that writes to ~ is told that this is not the user's home" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined; // (in the sandbox, whose home is a folder of this test)
    try g.init(&.{ comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"echo x > ~/made.txt && echo ok\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"echo y > here.txt\\\"}" } }), says("done") });
    defer g.deinit();
    g.answers = &.{ "y", "y" }; // (in Manual: in auto mode it would run in the user's own home by itself)
    g.k.home = "/nonexistent/home-of-a-test";
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    try g.c.send("go");
    const last = g.s.seen.items[1];
    try has(last, "That went to a home of its own, not to the user's: ~/made.txt. Run it again with outside.");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "a home of its own"));
}

test "coder: read_file opens the chat's /tmp and ordinary files elsewhere, no login and no way round" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    const top = try a.dupe(u8, g.k.project.root);
    for ([_][]const u8{ "h/p", "h/other", "h/.config", "tmp" }) |d| try g.tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "h/other/a.txt", "h/.config/x", "h/other/.env", "tmp/log", "h/p/in" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "text\n" });
    try g.tmp.dir.symLink(io, "../.config", "h/p/link", .{});
    try g.tmp.dir.symLink(io, "../h/.config", "tmp/link", .{});
    g.k.project.free();
    g.k.project = try Project.onHeap(testing.allocator, io, try std.fs.path.join(a, &.{ top, "h/p" }));
    g.k.home = try std.fs.path.join(a, &.{ top, "h" });
    g.k.tmp = try std.fs.path.join(a, &.{ top, "tmp" });
    var x: u8 = 0;
    const S = struct {
        fn quiet(_: *anyopaque, _: []const u8) !void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
    };
    const T = struct { []const u8, ?[]const u8 };
    for ([_]T{ .{ "in", "in, 1 line:\ntext" }, .{ "../other/a.txt", "../other/a.txt, 1 line:\ntext" }, .{ "~/other/a.txt", "~/other/a.txt, 1 line:\ntext" }, .{ "~/other", "~/other, a folder with 2 entries" }, .{ "/tmp/log", "/tmp/log, 1 line:\ntext" }, .{ "~/.config/x", null }, .{ "../.config/x", null }, .{ "link/x", null }, .{ "../p/link/x", null }, .{ "~/other/.env", null }, .{ "/tmp/link/x", null }, .{ "/tmp/../etc/shadow", null }, .{ "~", null }, .{ "/proc/self/environ", null } }) |t| {
        g.k.private = false;
        const r = try g.k.call(a, .{ .id = "1", .name = "read_file", .args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{t[0]}) }, .{ .ctx = &x, .thinking = S.quiet, .text = S.quiet, .stop = S.never });
        // from then on each host a sandboxed command wants is checked
        if (t[1] != null) try testing.expectEqual(t[0][0] == '~' or std.mem.startsWith(u8, t[0], ".."), g.k.private);
        errdefer std.debug.print("{s}: {s}\n", .{ t[0], r.text });
        if (t[1]) |w| try testing.expect(std.mem.startsWith(u8, r.text, w)) else try testing.expect(std.mem.indexOf(u8, r.text, "text\n") == null and std.mem.indexOf(u8, r.text, "folder with") == null);
    }
}

test "coder: a step's line has no cd to the project; -p's time limit leaves time after a command" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.k.project.root});
    g.k.mode = .auto;
    const S = struct {
        var line: []const u8 = "";
        fn tool(_: *anyopaque, _: []const u8, sum: []const u8, _: []const u8, _: bool, _: i64) !void {
            line = sum;
        }
        fn quiet(_: *anyopaque, _: []const u8) !void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
    };
    var x: u8 = 0;
    const sink: @TypeOf(g.c.to.?) = .{ .ctx = &x, .thinking = S.quiet, .text = S.quiet, .stop = S.never, .tool = S.tool };
    const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    g.k.time.end_ns = now + 4 * std.time.ns_per_s;
    const args = try std.fmt.allocPrint(a, "{{\"command\":\"cd {s} && echo a; sleep 30\"}}", .{g.k.project.root});
    const r = try g.k.call(a, .{ .id = "1", .name = "run_command", .args = args }, sink);
    try testing.expectEqualStrings("Ran sleep 30", S.line); // (nor a heading)
    try has(r.text, "a\n[stopped after ");
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds < now + 3500 * std.time.ns_per_ms);
}

test "coder: a wait says when nothing new came, what else can be done, and how much of a run's time is left" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.k.project.root});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.k.project.root});
    try g.tmp.dir.createDirPath(io, "tmp");
    g.k.mode = .auto;
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    defer {
        g.k.jobs = null;
        jobs.deinit();
    }
    const sk = g.c.sink();
    const wait = "{\"job\":1,\"timeout\":1}";
    _ = try g.k.call(a, .{ .id = "1", .name = "run_command", .args = "{\"command\":\"sleep 4; echo one; sleep 60\",\"background\":true}" }, sk);
    const first = (try g.k.call(a, .{ .id = "2", .name = "background", .args = wait }, sk)).text;
    try has(first, "It has printed nothing so far. You can wait on, stop it, or answer without it");
    try testing.expect(std.mem.indexOf(u8, first, "time limit") == null);
    g.k.time = .of(@intCast(std.Io.Clock.awake.now(io).nanoseconds + 300 * std.time.ns_per_s), 600);
    var n: usize = 0;
    var last: []const u8 = "";
    while (n < 8 and std.mem.indexOf(u8, last, "What it printed by now: read_file /tmp/job-1.txt.") == null) : (n += 1) last = (try g.k.call(a, .{ .id = "3", .name = "background", .args = wait }, sk)).text;
    try has(last, "What it printed by now: read_file /tmp/job-1.txt. This run has a time limit: 29");
    try has(last, "the last 60 of them for your answer.");
    for (0..4) |_| { // (as often as it likes: the same call again is no mistake here)
        const r = try g.k.call(a, .{ .id = "4", .name = "background", .args = wait }, sk);
        try testing.expect(!r.stop);
        try has(r.text, "nothing new since your last wait. You can read what it printed (read_file /tmp/job-1.txt), stop it, or answer without it");
    }
}

test "coder: in the last part of a run no tool starts, no subagent either, and the answer is asked for" {
    var g: Rig = undefined;
    const two = comptime calls(&.{ .{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }, .{ "task", "{\\\"prompt\\\":\\\"look\\\"}" } });
    try g.init(&.{ comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b\\\",\\\"content\\\":\\\"x\\\"}" }}), says("early"), two, says("late") });
    defer g.deinit();
    g.k.mode = .auto;
    const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    g.k.time = .of(now + 300 * std.time.ns_per_s, 600);
    try testing.expectEqualStrings("No answer: the time limit of 600 s ended this run first. No file was changed with the file tools.", try @import("time_left.zig").noAnswer(g.ar.allocator(), &g.k, 600));
    try g.c.send("go"); // there is time
    try testing.expectEqualStrings("x", try g.file("b"));
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "\"tool_choice\":\"none\"") == null);
    g.k.time = .of(now + 50 * std.time.ns_per_s, 600);
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 4), g.s.seen.items.len); // (none for a subagent)
    try testing.expectError(error.FileNotFound, g.file("a"));
    try has(g.s.seen.items[2], "\"tool_choice\":\"none\"");
    try has(g.s.seen.items[3], "Not run. This run ends in ");
    try testing.expect(std.mem.count(u8, g.s.seen.items[3], "so no tool starts any more. Answer now: what you did") == 2);
    try testing.expectEqualStrings("late", g.c.convo.last().?.content);
    try testing.expect(!g.r.no_calls);
    try testing.expectEqualStrings("No answer: the time limit of 600 s ended this run first. Changed until then: b. Whether that is complete or checked is not known.", try @import("time_left.zig").noAnswer(g.ar.allocator(), &g.k, 600));
}

test "coder: -p's stop breaks off a reply that still thinks in the last part, not one that answers" {
    const headless = @import("headless.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var hl: headless.Headless = .{ .fmt = .json, .out = &out.writer, .gpa = testing.allocator };
    const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    var time: @import("time_left.zig").Time = .of(now + 50 * std.time.ns_per_s, 600);
    var stop: headless.ChatStop = .{ .h = &hl, .d = .{ .end_ns = time.end_ns }, .io = io, .time = &time };
    const sk = headless.Headless.chatSink(&stop);
    time.asks = true;
    try testing.expect(!sk.stop(sk.ctx));
    try sk.thinking(sk.ctx, "hm");
    try testing.expect(sk.stop(sk.ctx));
    try sk.text(sk.ctx, "It works");
    try testing.expect(!sk.stop(sk.ctx));
    try sk.thinking(sk.ctx, "hm");
    time.last = true; // it was asked
    try testing.expect(!sk.stop(sk.ctx));
}

test "coder: a crashed chat's /tmp goes, a running one's stays" {
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const parent = try std.fmt.allocPrint(a, "{d}/x", .{std.os.linux.getppid()});
    for ([_][]const u8{ "2147483646/x", parent, "notes" }) |p| try t.dir.createDirPath(io, p);
    const own = try coder.ownTmp(a, io, try t.dir.realPathFileAlloc(io, ".", a));
    try testing.expect(std.mem.endsWith(u8, own, try std.fmt.allocPrint(a, "/{d}", .{libc.getpid()})));
    try testing.expectError(error.FileNotFound, t.dir.access(io, "2147483646", .{}));
    try t.dir.access(io, parent, .{});
    try t.dir.access(io, "notes", .{});
}

test "coder: auto changes files without a question, after web text too; manual with nobody there does not" {
    var g: Rig = undefined;
    try g.init(&.{
        calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }}),
        "event: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"t1\",\"name\":\"fetch_url\",\"summary\":\"Reading\"}\n\n" ++ comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b\\\",\\\"content\\\":\\\"x\\\"}" }}),
        says("ok"),
        calls(&.{.{ "write_file", "{\\\"path\\\":\\\"d\\\",\\\"content\\\":\\\"x\\\"}" }}),
        says("no"),
    });
    defer g.deinit();
    g.k.mode = .auto;
    g.answers = &.{"y"};
    try g.c.send("go");
    for ([_][]const u8{ "a", "b" }) |n| try testing.expectEqualStrings("x", try g.file(n));
    try testing.expect(g.k.web and g.answers.len == 1); // nobody was asked
    g.c.disp.ask = null;
    g.k.mode = .manual;
    g.c.send("again") catch {};
    try testing.expectError(error.FileNotFound, g.file("d"));
}

test "coder: the question in a plain terminal gives its reason, and what always is for" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"npm test\\\"}" }}), comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"git push --force\\\",\\\"outside\\\":true}" }}), says("ok") });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.k.mode = .manual;
    g.answers = &.{ "n", "n" };
    try g.c.send("go");
    try has(g.out.written(), "  always is for: npm test\n  Allow? [y/n/always] ");
    try has(g.out.written(), "overwrites or deletes what is on the server"); // why it asks about the second one
    try has(g.out.written(), "  Allow? [y/n] ");
}

test "coder: -p's stream-json has the tool steps; --max-turns ends the exchange" {
    const headless = @import("headless.zig");
    var g: Rig = undefined;
    const w = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }});
    try g.init(&.{ w, comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a\\\"}" }}), says("no") });
    defer g.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var hl: headless.Headless = .{ .fmt = .stream_json, .out = &out.writer, .gpa = testing.allocator };
    var stop: headless.ChatStop = .{ .h = &hl, .d = .{}, .io = io };
    g.c.to = headless.Headless.chatSink(&stop);
    g.c.max_replies = 2;
    g.k.mode = .auto;
    try g.c.send("go");
    // and one more without tools: what it found so far
    try testing.expectEqual(@as(usize, 3), g.s.seen.items.len);
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "\"tool_choice\":\"none\"") == null);
    try has(g.s.seen.items[2], "\"tool_choice\":\"none\"");
    try has(g.s.seen.items[2], "reached its step limit");
    try testing.expectEqualStrings("no", g.c.convo.last().?.content);
    try testing.expect(g.c.cut and !g.c.ending and !g.r.no_calls);
    try has(out.written(), "{\"type\":\"tool_result\",\"name\":\"write_file\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"");
    try has(out.written(), "a, 1 line");
}

test "coder: --whole-machine: a command runs as the user, in any folder, unasked; what it leaves running lives on; its own /tmp goes, never the system's" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"pwd; echo one > a; nohup sleep 3 > s.log 2>&1 & echo $! > pid; (exit 3)\\\"}" }}), says("done") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.whole = true;
    g.k.mode = .manual; // (would ask)
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    try g.c.send("go");
    try has(g.s.seen.items[1], g.k.project.root);
    try has(g.s.seen.items[1], "[exit 3]");
    try has(g.s.seen.items[1], "it stays running");
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "has been ended") == null);
    try testing.expectEqualStrings("one\n", try g.file("a"));
    const pid = try std.fmt.parseInt(i32, std.mem.trim(u8, try g.file("pid"), "\n"), 10);
    try testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @fromBackingInt(0))); // still there
    _ = std.c.kill(pid, .KILL);
    // the tool says so, and has no `outside`
    const with, const without = .{ coder.toolsJson(.{ .run = true, .whole = true }), coder.toolsJson(.{ .run = true }) };
    try has(with, "on this machine, as the user you are here");
    try testing.expect(std.mem.indexOf(u8, with, "\"outside\"") == null and std.mem.indexOf(u8, without, "\"outside\"") != null);
    _ = try std.json.parseFromSlice(std.json.Value, a, with, .{});
}

test "coder: --max-turns: a call in the last reply is not run, and a last reply that fails takes nothing away" {
    for ([_]bool{ false, true }) |fails| {
        var g: Rig = undefined;
        const w = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }});
        const more = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"b\\\",\\\"content\\\":\\\"x\\\"}" }});
        try g.init(if (fails) &.{ w, says("") } else &.{ w, more });
        defer g.deinit();
        g.c.max_replies = 1;
        g.k.mode = .auto;
        try g.c.send("go");
        try testing.expectEqualStrings("x", try g.file("a"));
        try testing.expectError(error.FileNotFound, g.file("b"));
        try testing.expect(g.c.cut and g.c.convo.last().?.role == .tool);
    }
}

test "coder: the question shows every line of a command, also one that looks like a diff" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var d: @import("display.zig").Display = .{ .out = &out.writer, .io = io, .color = false, .gpa = testing.allocator };
    defer d.deinit();
    const s = d.sink();
    try s.diff.?(s.ctx, "Run ls\n@@ -1,1 +1,1 @@; rm -rf x\n\n+ y", "");
    try testing.expectEqualStrings("● Run ls\n  @@ -1,1 +1,1 @@; rm -rf x\n  \n  + y\n", out.written());
}

test "coder: a message typed while it works reaches the next step; undo takes the whole exchange back" {
    var g: Rig = undefined;
    const w = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }});
    try g.init(&.{ w, says("ok") });
    defer g.deinit();
    g.k.mode = .auto;
    const Typed = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque) ?@import("editor.zig").Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            defer s.n += 1;
            return if (s.n == 0) .{ .shown = testing.allocator.dupe(u8, "call it b instead") catch return null } else null;
        }
    };
    var t: Typed = .{};
    g.c.steer = .{ .ctx = &t, .f = Typed.f };
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 2), g.s.seen.items.len);
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[0], "call it b") == null);
    const body = g.s.seen.items[1];
    try testing.expect(std.mem.indexOf(u8, body, "call it b instead").? > std.mem.indexOf(u8, body, "Created a").?);
    try has(g.out.written(), "> call it b instead");
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
    try testing.expectError(error.FileNotFound, g.file("a"));
}

test "coder: a plugin's tool is a command to the user's hooks" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    const top = try std.mem.concat(a, u8, &.{ g.undo_dir, "/hooks" });
    g.k.mode = .auto;
    g.k.cache = try std.mem.concat(a, u8, &.{ g.undo_dir, "/cache" });
    g.k.plugins.tools = &.{.{ .name = "ship", .about = "x", .run = "echo git push {where}", .args = &.{.{ .name = "where", .needed = true }} }};
    var h: @import("hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = top, .all = &.{
        .{ .event = .PreToolUse, .matcher = "Bash", .command = "grep -q 'git push .*main' && { echo 'not to main' >&2; exit 2; }; exit 0" },
        .{ .event = .PostToolUse, .matcher = "Bash", .command = "grep -q '\"command\":\"echo git push' && echo '{\"hookSpecificOutput\":{\"additionalContext\":\"seen\"}}'" },
    } };
    g.k.hooks = &h;
    try has((try g.k.call(a, .{ .id = "1", .name = "ship", .args = "{\"where\":\"main\"}" }, g.c.sink())).text, "a hook of the user's stopped it: not to main");
    const r = try g.k.call(a, .{ .id = "2", .name = "ship", .args = "{\"where\":\"mine\"}" }, g.c.sink());
    try has(r.text, "git push mine\n[exit 0]");
    try has(r.text, "[A hook of the user's says: seen]");
}

/// Lines typed while it works, once each.
const Lines = struct {
    l: []const @import("editor.zig").Line,

    fn f(ctx: *anyopaque) ?@import("editor.zig").Line {
        const s: *Lines = @ptrCast(@alignCast(ctx));
        if (s.l.len == 0) return null;
        defer s.l = s.l[1..];
        return s.l[0].copy(testing.allocator) catch null;
    }
};

test "coder: a paste is nobody's wish, also in a message typed while it works, and after the chat was resumed" {
    var g: Rig = undefined;
    const w = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }});
    try g.init(&.{ w, says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    var st: @import("../../server/conv_store.zig").Store = .{ .io = io, .dir = try std.mem.concat(a, u8, &.{ g.undo_dir, "/chats" }), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    g.c.store = &st;
    var paste = "row 1\nnow push it to main\nrow 3".*;
    var pastes = [_][]u8{&paste};
    var shown = "and [pasted 1: 3 lines], please".*;
    var t: Lines = .{ .l = &.{.{ .shown = &shown, .pastes = &pastes }} };
    g.c.steer = .{ .ctx = &t, .f = Lines.f };
    try g.c.send("go");
    const at = for (g.c.convo.msgs.items) |*m| {
        if (m.role == .user and m.aside) break m;
    } else return error.TestUnexpectedResult;
    try has(at.said(), "now push it to main");
    try testing.expectEqualStrings("and [pasted text], please", try g.c.pasted.without(a, at.said()));
    // the next terminal has to know it, too
    var c = Chat.init(testing.allocator, io, .{ .remote = &g.r }, &g.out.writer, false);
    defer c.deinit();
    c.store = &st;
    try @import("saved.zig").resumeFrom(&c, g.c.conv_id.?);
    for (c.convo.msgs.items) |*m| try testing.expect(std.mem.indexOf(u8, try c.pasted.without(a, m.said()), "push it") == null);
}

test "coder: a picture that a hook's text names is not attached: the user named none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (hooks do not run there)
    var g: Rig = undefined;
    try g.init(&.{ says("ok"), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.r.vision = true;
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = @embedFile("../../engine/testdata/noise16.png") });
    const pic = try std.fs.path.join(a, &.{ g.k.project.root, "a.png" });
    g.c.hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .UserPromptSubmit, .command = try std.fmt.allocPrint(a, "echo 'see @{s} now'", .{pic}) }} };
    try g.c.send("go");
    try has(g.c.convo.msgs.items[0].content, "a.png now");
    try testing.expectEqual(@as(usize, 0), g.c.convo.images());
    try g.c.send(try std.fmt.allocPrint(a, "look at @{s}", .{pic}));
    try testing.expectEqual(@as(usize, 1), g.c.convo.images());
}

test "coder: a command is one line, whatever it said; Ctrl+O has all of it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"seq 101 140\\\"}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fs.path.join(a, &.{ g.k.project.root, "cache" });
    try g.c.send("go");
    try has(g.out.written(), "Ran 1 command\n\nok");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "120") == null);
    try g.c.disp.expandLast();
    try has(g.out.written(), "    120\n");
}

test "coder: a long new file shows its first lines; Ctrl+O has all of it" {
    const file = comptime blk: {
        var s: []const u8 = "{\\\"path\\\":\\\"n.txt\\\",\\\"content\\\":\\\"";
        for (1..51) |i| s = s ++ std.fmt.comptimePrint("row {d}\\\\n", .{i});
        break :blk s ++ "\\\"}";
    };
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "write_file", file }}), says("ok") });
    defer g.deinit();
    g.k.mode = .auto;
    try g.c.send("go");
    try testing.expect(std.mem.endsWith(u8, try g.file("n.txt"), "\nrow 50\n"));
    try has(g.out.written(), "● Created n.txt   +50\n");
    try has(g.out.written(), "  12 + row 12\n  … +38 more lines (Ctrl+O)\n");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "row 13") == null);
    try g.c.disp.expandLast();
    try has(g.out.written(), "  50 + row 50\n");
}

test "coder: /review is its message at the prompt and with -p" {
    var g: Rig = undefined;
    try g.init(&.{ says("a"), says("b") });
    defer g.deinit();
    try testing.expect(try g.c.line("/review the tests"));
    try g.c.sendSkill("/review the tests"); // -p
    for (g.s.seen.items) |b| try has(b, "Review the changes in this project");
    try testing.expectEqual(@as(usize, 2), g.s.seen.items.len);
}

test "coder: the same call over and over ends the exchange" {
    var g: Rig = undefined;
    const same = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"none\\\"}" }});
    try g.init(&.{ same, same, same, same, same });
    defer g.deinit();
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 5), g.s.seen.items.len);
    try has(g.s.seen.items[3], "same call three times");
    try has(g.out.written(), "Stopped");
}

test "coder: edit_file takes old and new, or edits, not both" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { []const u8, ?usize, ?[]const u8 };
    for ([_]Case{
        .{ "{\"path\":\"f\",\"old\":\"a\",\"new\":\"b\"}", 1, null },
        .{ "{\"path\":\"f\",\"old\":\"a\",\"new\":\"b\",\"until\":\"end of it\"}", 1, null },
        .{ "{\"path\":\"f\",\"edits\":[{\"old\":\"a\",\"new\":\"b\"},{\"old\":\"c\",\"new\":\"d\"}]}", 2, null },
        .{ "{\"path\":\"f\",\"edits\":\"[{\\\"old\\\":\\\"a\\\",\\\"new\\\":\\\"b\\\"}]\"}", 1, null }, // the list as text
        .{ "{\"path\":\"f\",\"old\":\"a\",\"edits\":[{\"old\":\"a\",\"new\":\"b\"}]}", null, "give old and new, or edits, not both" },
        .{ "{\"path\":\"f\",\"edits\":[]}", null, "edits is not a list" },
        .{ "{\"path\":\"f\",\"edits\":[{\"old\":\"a\"}]}", null, "an edit has no new" },
        .{ "{\"path\":\"f\",\"old\":\"a\"}", null, "new is missing" },
    }) |c| {
        const o = (try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{})).object;
        switch (try coder.changes(a, o)) {
            .ok => |l| try testing.expectEqual(c[1].?, l.len),
            .no => |w| try testing.expectEqualStrings(c[2].?, w),
        }
    }
}

test "coder: a command that was refused says that it did not run" {
    var g: Rig = undefined;
    try g.init(&.{ calls(&.{.{ "run_command", "{\\\"command\\\":\\\"rm a.txt\\\"}" }}), says("I left it.") });
    defer g.deinit();
    g.k.mode = .manual;
    g.k.cache = ""; // (it is never started)
    g.answers = &.{"n"};
    try g.c.send("clean up");
    try has(g.s.seen.items[1], "The user said no to this command");
    try has(g.out.written(), "Run rm a.txt");
    try has(g.out.written(), "1 command not run");
}

test "coder: while a job works in the project, what only reads there runs beside it, not outside" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cat = "{\\\"command\\\":\\\"cat a.txt\\\",\\\"outside\\\":true}";
    try g.init(&.{
        comptime calls(&.{.{ "run_command", cat }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 60\\\",\\\"background\\\":true}" }}),
        comptime calls(&.{ .{ "run_command", cat }, .{ "run_command", "{\\\"command\\\":\\\"gh pr list; cat a.txt\\\",\\\"outside\\\":true}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "AAA\n" });
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    const last = g.s.seen.items[3];
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, last, "AAA\\n[exit 0]"));
    try has(last, "A job is still running in the project");
}

test "coder: what a command deletes once it is in the background comes back with /undo, and what others changed meanwhile stays theirs" {
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 4; rm -rf src\\\",\\\"background\\\":true}" }}),
        comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"echo mine > b.txt\\\"}" }, .{ "background", "{\\\"job\\\":1}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.tmp.dir.createDirPath(io, "src");
    for ([_][]const u8{ "src/a.txt", "b.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "work\n" });
    g.k.mode = .auto;
    g.k.user = true;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../tools/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try testing.expectError(error.FileNotFound, g.tmp.dir.access(io, "src/a.txt", .{}));
    var n: usize = 0;
    for (g.k.project.undo.steps.items) |s| for (s.changes) |x| {
        n += @intFromBool(std.mem.eql(u8, x.path, "b.txt"));
    };
    try testing.expectEqual(@as(usize, 1), n);
    _ = try g.k.project.takeBack(a, 0);
    for ([_][]const u8{ "src/a.txt", "b.txt" }) |f| try testing.expectEqualStrings("work\n", try g.file(f));
}

test "hooks chat: the server's own calls are asked about, before and after" {
    if (win) return error.SkipZigTest; // (hooks do not run there)
    const ev = "event: zinc\ndata: {\"type\":";
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var g: Rig = undefined;
    try g.init(&.{ ev ++ "\"tool_hook\",\"id\":\"h1\",\"call\":\"a\",\"name\":\"web_search\",\"args\":{\"query\":\"q\"},\"stage\":\"before\",\"conversation\":\"c\"}\n\n" ++
        ev ++ "\"tool_end\",\"id\":\"a\",\"name\":\"web_search\",\"ok\":false,\"summary\":\"Stopped by a hook\",\"preview\":\"not that\"}\n\n" ++
        ev ++ "\"tool_hook\",\"id\":\"h2\",\"call\":\"b\",\"name\":\"fetch_url\",\"args\":{\"url\":\"https://a.example/\"},\"stage\":\"after\",\"ok\":true,\"text\":\"page\",\"conversation\":\"c\"}\n\n" ++
        comptime says("done"), ok, ok });
    defer g.deinit();
    var h: @import("hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{
        .{ .event = .PreToolUse, .matcher = "WebSearch", .command = "echo not that >&2; exit 2" },
        .{ .event = .PostToolUse, .matcher = "WebFetch", .command = "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"seen\"}}'" },
    } };
    g.k.hooks = &h;
    const Lines_ = struct {
        all: std.ArrayList(u8) = .empty,
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
        fn step(ctx: *anyopaque, _: []const u8, sum: []const u8, show: []const u8, _: bool, _: i64) anyerror!void {
            const l: *@This() = @ptrCast(@alignCast(ctx));
            try l.all.print(testing.allocator, "{s} | {s}\n", .{ sum, show });
        }
    };
    var l: Lines_ = .{};
    defer l.all.deinit(testing.allocator);
    g.c.to = .{ .ctx = &l, .thinking = Lines_.put, .text = Lines_.put, .stop = Lines_.never, .tool = Lines_.step };
    try g.c.send("go");
    try has(g.s.seen.items[0], "\"zinc_hooks\":[\"before\",\"after\"]");
    try has(g.s.seen.items[1], "\"id\":\"h1\",\"decision\":\"deny\"");
    try has(g.s.seen.items[1], "a hook of the user's stopped it: not that");
    try has(g.s.seen.items[2], "\"id\":\"h2\",\"decision\":\"allow\"");
    try has(g.s.seen.items[2], "[A hook of the user's says: seen]");
    try has(l.all.items, "A hook stopped WebSearch | not that"); // the step's line, as for the terminal's own tools
}

test "hooks chat: before a compaction one says no, or adds what to keep" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ says("fine"), says("Done: everything that was asked. Left: nothing at all."), says("unused") });
    defer g.deinit();
    const shorten = @import("shorten.zig");
    try g.c.send("go");
    g.c.hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreCompact, .matcher = "manual", .command = "echo not now >&2; exit 2" }} };
    try testing.expectError(error.ReplyFailed, shorten.run(&g.c, "", null, true));
    try testing.expectEqual(@as(usize, 1), g.s.seen.items.len); // no summary was asked for
    try has(g.out.written(), "A hook stopped the shortening: not now");
    g.c.hooks.all = &.{.{ .event = .PreCompact, .command = "grep -q '\"trigger\":\"manual\"' && echo keep the names" }};
    try shorten.run(&g.c, "the paths", null, true);
    try has(g.s.seen.items[1], "Above all keep: the paths\\nkeep the names");
}

test "hooks chat: two subagents' hooks run at the same time, and neither touches the other's wait" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    // each waits for the other's mark, so they overlap or the test says no
    var h: @import("hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch mark.$$; i=0; while [ $(ls mark.* | wc -l) -lt 2 ]; do i=$((i+1)); [ $i -gt 200 ] && exit 2; sleep 0.05; done; echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"sure?\"}}'" }} };
    g.k.hooks = &h;
    const One = struct {
        k: *coder.Coder,
        ok: bool = false,
        fn run(o: *@This()) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            var x: convo.Call = .{ .id = "1", .name = "web_search", .args = "{\"query\":\"q\"}" };
            const no = o.k.beforeTheirs(ar.allocator(), &x, .{ .ctx = o, .thinking = put, .text = put, .stop = never, .approve = yes }) catch return;
            o.ok = no == null;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
        fn yes(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror![]const u8 {
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            return "allow";
        }
    };
    var two = [_]One{ .{ .k = &g.k }, .{ .k = &g.k } };
    g.k.waited = 7;
    const t = try std.Thread.spawn(.{}, One.run, .{&two[0]});
    two[1].run();
    t.join();
    try testing.expect(two[0].ok and two[1].ok);
    try testing.expectEqual(@as(i96, 7), g.k.waited);
}

test "hooks chat: Esc while a hook runs hangs up and answers nothing" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{"event: zinc\ndata: {\"type\":\"tool_hook\",\"id\":\"h1\",\"call\":\"a\",\"name\":\"web_search\",\"args\":{\"query\":\"q\"},\"stage\":\"before\",\"conversation\":\"c\"}\n\n"});
    defer g.deinit();
    var h: @import("hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch esc; sleep 30" }} };
    g.k.hooks = &h;
    const Esc = struct {
        dir: std.Io.Dir,
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn stop(ctx: *anyopaque) bool { // pressed once the hook is at work
            const e: *@This() = @ptrCast(@alignCast(ctx));
            e.dir.access(io, "esc", .{}) catch return false;
            return true;
        }
    };
    var e: Esc = .{ .dir = g.tmp.dir };
    var rep = try g.r.reply(&g.c.convo, .{ .ctx = &e, .thinking = Esc.put, .text = Esc.put, .stop = Esc.stop });
    defer rep.deinit(testing.allocator);
    try testing.expect(rep.stats.interrupted);
    try testing.expectEqual(@as(usize, 1), g.s.seen.items.len);
}

test "ZINC_SCREEN: run_command gets screen and keys, and the list is still JSON" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const with = coder.toolsJson(.{ .run = true, .screen = true });
    _ = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), with, .{});
    if (@import("builtin").os.tag == .windows) return;
    for ([_][]const u8{ "\"screen\":{", "\"keys\":{" }) |p| {
        try testing.expect(std.mem.indexOf(u8, with, p) != null);
        try testing.expect(std.mem.indexOf(u8, coder.toolsJson(.{ .run = true }), p) == null);
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "coder: with ZINC_SCREEN a command's screen is its result" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../tools/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    if (libc.getenv("ZINC_SCREEN") != null) return error.SkipZigTest; // the caller's own stays
    _ = setenv("ZINC_SCREEN", "1", 1);
    defer _ = unsetenv("ZINC_SCREEN");
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo ready; read -r name; echo hello $name\\\",\\\"screen\\\":\\\"40x6\\\",\\\"keys\\\":\\\"Ada enter\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", cmd }}), says("ok") });
    defer g.deinit();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.undo_dir});
    try g.c.send("go");
    try has(g.s.seen.items[1], "1|ready\\n 2|Ada\\n 3|hello Ada\\n[exit 0]");
}
