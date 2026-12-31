//! `zn chat` with a project against a scripted server: calls run here, results go back.
pub const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const coder = @import("coder.zig");
pub const Project = @import("../../../agent_tools/files/project.zig").Project;
pub const Remote = @import("../who_answers/remote.zig").Remote;
pub const Chat = @import("../repl.zig").Chat;
pub const win = @import("builtin").os.tag == .windows;
pub const testing = std.testing;
pub const io = testing.io;
pub const convo = @import("../convo.zig");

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

    pub fn answer(ctx: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
        const g: *Rig = @ptrCast(@alignCast(ctx));
        if (g.answers.len == 0) return error.NoApproval;
        defer g.answers = g.answers[1..];
        return g.answers[0];
    }

    pub fn deinit(g: *Rig) void {
        @import("../../../operating_systems/pc.zig").closeListener(g.s.fd, g.s.port, g.t);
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
        fn f(ctx: *anyopaque) ?@import("../typing/editor.zig").Line {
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

test "coder: pictures that are read go to the model and stand side by side; without vision it is told" {
    const read = comptime calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.png\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"b.jpg\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"cut.jpg\\\"}" } });
    const png = @embedFile("../../../engine/vision/testdata/noise16.png");
    const jpg = @embedFile("../../../engine/vision/testdata/grad16.jpg");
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
    try g.tmp.dir.writeFile(io, .{ .sub_path = "art/a.png", .data = @embedFile("../../../engine/vision/testdata/noise16.png") });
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
    var store: @import("../../../server/chat_history/conv_store.zig").Store = .{ .io = io, .dir = try g.tmp.dir.realPathFileAlloc(io, ".", a) };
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
        if (old.len > 0) try store.putMsg(a, id, try @import("../../../server/chat_history/conv_store.zig").message(a, "m1", "system", old));
        try @import("../saved_chats/saved.zig").resumeFrom(&g.c, id);
        try testing.expectEqualStrings("RULES\n\nYou run on Zinc's own model, on this computer, and your thinking is set to auto, by the message.", g.c.convo.system);
        try testing.expect(!g.r.web);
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
    const prompt = @import("../prompt.zig");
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
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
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
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.k.project.root});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.k.project.root});
    try g.tmp.dir.createDirPath(io, "tmp");
    g.k.mode = .auto;
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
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
    try testing.expectEqualStrings("No answer: the time limit of 600 s ended this run first. No file was changed with the file tools.", try @import("../time_left.zig").noAnswer(g.ar.allocator(), &g.k, 600));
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
    try testing.expectEqualStrings("No answer: the time limit of 600 s ended this run first. Changed until then: b. Whether that is complete or checked is not known.", try @import("../time_left.zig").noAnswer(g.ar.allocator(), &g.k, 600));
}

test "coder: -p's stop breaks off a reply that still thinks in the last part, not one that answers" {
    const headless = @import("../headless.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var hl: headless.Headless = .{ .fmt = .json, .out = &out.writer, .gpa = testing.allocator };
    const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    var time: @import("../time_left.zig").Time = .of(now + 50 * std.time.ns_per_s, 600);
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
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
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
    const headless = @import("../headless.zig");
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
    var d: @import("../screen/display.zig").Display = .{ .out = &out.writer, .io = io, .color = false, .gpa = testing.allocator };
    defer d.deinit();
    const s = d.sink();
    try s.diff.?(s.ctx, "Run ls\n@@ -1,1 +1,1 @@; rm -rf x\n\n+ y", "");
    try testing.expectEqualStrings("● Run ls\n  @@ -1,1 +1,1 @@; rm -rf x\n  \n  + y\n", out.written());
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

test {
    _ = @import("coder_commands_test.zig");
    _ = @import("coder_room_test.zig");
    _ = @import("coder_subagents_test.zig");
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
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{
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
    const shorten = @import("../saved_chats/shorten.zig");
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
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch mark.$$; i=0; while [ $(ls mark.* | wc -l) -lt 2 ]; do i=$((i+1)); [ $i -gt 200 ] && exit 2; sleep 0.05; done; echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"sure?\"}}'" }} };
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
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch esc; sleep 30" }} };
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
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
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
