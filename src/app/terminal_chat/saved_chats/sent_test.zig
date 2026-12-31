//! A chat that is closed and goes on sends the bytes that it would have sent had it stayed open
//! (sent.zig), to Zinc's own server and in all three formats of the providers.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const rig = @import("../coding/coder_test.zig");
const calls = rig.calls;
const says = rig.says;
const has = rig.has;
const Two = @import("../who_answers/who_test.zig").Two;
const fake = @import("../../other_ai_providers/connection/fake.zig");
const table = @import("../../other_ai_providers/models/table.zig");
const Chat = @import("../repl.zig").Chat;
const Remote = @import("../who_answers/remote.zig").Remote;
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Pen = @import("../../../operating_systems/pen.zig").Pen;
const saved = @import("saved.zig");
const sent = @import("sent.zig");
const trim = @import("trim.zig");

/// A folder of conversations, and what another program would find in it.
const Kept = struct {
    tmp: t.TmpDir,
    st: Store,
    pen: Pen, // as in the program: another thread writes

    fn init(k: *Kept, g: *rig.Rig) !void {
        k.tmp = t.tmpDir(.{});
        k.pen = .{ .gpa = t.allocator, .io = io };
        k.st = .{ .io = io, .dir = try k.tmp.dir.realPathFileAlloc(io, ".", g.ar.allocator()), .sync = false, .pen = &k.pen };
        g.c.store = &k.st;
        g.k.mode = .auto;
    }
    fn deinit(k: *Kept) void {
        k.pen.end();
        k.tmp.cleanup();
    }
    fn name(_: *Kept, a: std.mem.Allocator, id: []const u8, ext: []const u8) ![]const u8 {
        return std.mem.concat(a, u8, &.{ id, ext });
    }
    /// The files as they are now: what is left of a chat that is killed here.
    fn copy(k: *Kept, to: *Kept, a: std.mem.Allocator) !void {
        k.st.rest();
        to.tmp = t.tmpDir(.{});
        to.pen = .{ .gpa = t.allocator, .io = io };
        to.st = .{ .io = io, .dir = try to.tmp.dir.realPathFileAlloc(io, ".", a), .sync = false, .pen = &to.pen };
        var d = try k.tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| if (e.kind == .file) try to.tmp.dir.writeFile(io, .{ .sub_path = e.name, .data = try d.readFileAlloc(io, e.name, a, .limited(16 << 20)) });
    }
};

/// Another program that goes on with the chat `id`.
const Next = struct {
    r: Remote,
    out: std.Io.Writer.Allocating,
    c: Chat,

    fn init(n: *Next, g: *rig.Rig, st: *Store, id: []const u8) !void {
        n.r = .{ .gpa = t.allocator, .port = g.r.port, .n_ctx = g.r.n_ctx, .vision = g.r.vision, .who = g.r.who };
        n.out = .init(t.allocator);
        n.c = Chat.init(t.allocator, io, .{ .remote = &n.r }, &n.out.writer, false);
        n.c.useProject(&g.k, "RULES");
        n.c.store = st;
        n.c.disp.ask = g.c.disp.ask; // (the same person sits there)
        try saved.resumeFrom(&n.c, id);
        try n.c.setSystemText("");
    }
    fn deinit(n: *Next) void {
        n.c.deinit();
        n.out.deinit();
    }
};

fn thinks(comptime why: []const u8, comptime rest: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"" ++ why ++ "\"},\"finish_reason\":null}]}\n\n" ++ rest;
}
fn talks(comptime s: []const u8, comptime rest: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" ++ s ++ "\"},\"finish_reason\":null}]}\n\n" ++ rest;
}
const counts = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"cache_n\":30000,\"predicted_n\":10}}\n\n";
const long = "The parent class breaks it, not our patch. Let me look at the whole log first, and at the other three files, before I say more about it than that. Now I read them.";

fn pages(g: *rig.Rig) !void {
    var b: std.ArrayList(u8) = .empty;
    for (0..900) |i| try b.print(g.ar.allocator(), "{d}: a line \"of\" this file, caf\u{e9} and all\n", .{i});
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt" }) |n| try g.tmp.dir.writeFile(io, .{ .sub_path = n, .data = b.items });
}

fn read(comptime f: []const u8) []const u8 {
    return comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"" ++ f ++ "\\\"}" }});
}

const work = [_][]const u8{
    thinks("Four files, I think.", talks(long, read("a.txt"))),
    calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"e.txt\\\",\\\"content\\\":\\\"1\\\\n\\\\t\\\\\\\"2\\\\\\\"\\\"}" } }),
    read("c.txt"),
    counts ++ thinks("Enough.", says("All four say the same.")),
    talks("One more.", read("d.txt")),
    counts ++ says("Yes."),
};
const and_two = work ++ [_][]const u8{ says("live"), says("back") };
const and_cut = work ++ [_][]const u8{ says("They are the same four files, and all of them say one thing. Nothing is left."), says("Good.") };

test "sent: closed and opened again, a chat sends what it would have sent, to the byte" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&and_two);
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    g.r.n_ctx = 262144;
    g.r.sources = 3; // pages it has read
    const c = &g.c;
    for ([_][]const u8{ "/think high", "/temp 0.3", "/seed 7", "/max 4000" }) |x| _ = try c.line(x);
    g.k.mode = .manual; // (it only reads until the chat is closed)
    g.answers = &.{"y"};
    try c.pasted.note(t.allocator, &.{"a pasted log"});
    try c.send("look at them: a pasted log");
    try t.expect(try trim.run(c, 1000)); // old output is out from here on
    c.convo.msgs.items[1].near = "only for this model";
    try c.send("sure?");
    const before = g.s.seen.items[5];
    var dead: Kept = undefined;
    try k.copy(&dead, a);
    defer dead.deinit();
    const at = c.eng.remote.last.context;
    _ = try c.line("!echo hi"); // (the chat may end right after)
    try c.send("and now?");
    k.st.rest();
    try k.tmp.dir.access(io, try k.name(a, c.conv_id.?, ".sent"), .{});
    const st = try k.tmp.dir.statFile(io, try k.name(a, c.conv_id.?, ".sent"), .{});
    try t.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    var n: Next = undefined;
    g.k.mode = .auto; // as a new chat begins
    try n.init(&g, &dead.st, c.conv_id.?);
    defer n.deinit();
    try t.expect(g.k.mode == .manual);
    try t.expectEqual(at, n.r.last.context); // as the server counted it
    try t.expectEqualStrings("", n.c.returns);
    _ = try n.c.line("!echo hi");
    try n.c.send("and now?");
    try t.expectEqualStrings(g.s.seen.items[6], g.s.seen.items[7]);
    // and all of the request before stands at its start
    const from = std.mem.indexOf(u8, before, "\"messages\"").?;
    const upto = std.mem.trimEnd(u8, before[0..std.mem.lastIndexOfScalar(u8, before, ']').?], " \n").len;
    const now = g.s.seen.items[7];
    try t.expectEqualStrings(before[from..upto], now[std.mem.indexOf(u8, now, "\"messages\"").?..][0 .. upto - from]);
    try has(now, "was taken out to keep the chat fast");
    try has(now, "\"zinc_next_source\":4,");
}

// ---- the providers ----

const theirs = struct {
    const chat = [_][]const u8{
        thinks("Hm.", talks(long, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"b\",\"extra_content\":{\"google\":{\"thought_signature\":\"S+/=\"}},\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n")),
        thinks("So.", says("It is one.")),
        says("Yes."),
        says("Yes."),
    };
    fn block(comptime n: []const u8, comptime start: []const u8, comptime deltas: []const []const u8) []const u8 {
        comptime var s: []const u8 = "data: {\"type\":\"content_block_start\",\"index\":" ++ n ++ ",\"content_block\":" ++ start ++ "}\n\n";
        inline for (deltas) |d| s = s ++ "data: {\"type\":\"content_block_delta\",\"index\":" ++ n ++ ",\"delta\":" ++ d ++ "}\n\n";
        return s;
    }
    const open = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":100}}}\n\n";
    const stop = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":42}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
    fn thought(comptime sign: []const u8) []const u8 {
        return comptime block("0", "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}", &.{ "{\"type\":\"thinking_delta\",\"thinking\":\"Hm.\\n\"}", "{\"type\":\"signature_delta\",\"signature\":\"" ++ sign ++ "\"}" });
    }
    const messages = [_][]const u8{
        open ++ thought("Eq+/=") ++ block("1", "{\"type\":\"text\",\"text\":\"\"}", &.{"{\"type\":\"text_delta\",\"text\":\"" ++ long ++ "\"}"}) ++ block("2", "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read_file\",\"input\":{}}", &.{"{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\": \\\"a.txt\\\"}\"}"}) ++ stop,
        open ++ thought("Zz+/=") ++ block("1", "{\"type\":\"text\",\"text\":\"\"}", &.{"{\"type\":\"text_delta\",\"text\":\"It is one.\"}"}) ++ stop,
        open ++ block("0", "{\"type\":\"text\",\"text\":\"Yes.\"}", &.{}) ++ stop,
        open ++ block("0", "{\"type\":\"text\",\"text\":\"Yes.\"}", &.{}) ++ stop,
    };
    fn item(comptime s: []const u8) []const u8 {
        return "data: {\"type\":\"response.output_item.done\",\"item\":" ++ s ++ "}\n\n";
    }
    fn said(comptime s: []const u8) []const u8 {
        return "data: {\"type\":\"response.output_text.delta\",\"delta\":\"" ++ s ++ "\"}\n\n" ++ comptime item("{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ s ++ "\"}]}");
    }
    const over = "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":2100,\"output_tokens\":42}}}\n\n";
    const responses = [_][]const u8{
        item("{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"gAAA+/=\"}") ++ said(long) ++ item("{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_9\",\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}") ++ over,
        item("{\"type\":\"reasoning\",\"id\":\"rs_2\",\"summary\":[],\"encrypted_content\":\"gBBB\"}") ++ said("It is one.") ++ over,
        said("Yes.") ++ over,
        said("Yes.") ++ over,
    };
};

test "sent: a provider's model gets its own words back after a resume, thinking, seals and ids too" {
    if (win) return error.SkipZigTest;
    inline for (.{ table.Format.chat, table.Format.messages, table.Format.responses }) |f| {
        const list = @field(theirs, @tagName(f));
        var answers: [list.len]fake.Answer = undefined;
        for (list, &answers) |x, *y| y.* = .{ .body = x };
        var s: Two = undefined;
        try s.init(&.{}, &answers);
        defer s.deinit();
        const g = &s.g;
        var k: Kept = undefined;
        try k.init(g);
        defer k.deinit();
        const a = g.ar.allocator();
        try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
        try s.w.s.connect(.{ .id = "at-x", .name = "Friend", .url = s.f.url("/v1"), .key = .none, .format = f });
        _ = try s.w.s.use("at-x", .{ .id = "big", .name = "Big One", .ctx = 100_000, .efforts = &.{ .low, .high }, .adaptive = true, .price = .{ .in = 10, .out = 100 } });
        const c = &g.c;
        try t.expect(try c.line("/model big"));
        _ = try c.line("/think low");
        try c.send("what is in a.txt?");
        var dead: Kept = undefined;
        try k.copy(&dead, a);
        defer dead.deinit();
        try c.send("sure?");

        var n: Next = undefined;
        try n.init(g, &dead.st, c.conv_id.?);
        defer n.deinit();
        s.w.answers(&n.r, s.w.now.load(.acquire));
        // another version of Zinc, other rules in the project: to this model nothing changes
        n.c.coder_text = "OTHER RULES";
        try n.c.changed();
        try n.c.send("sure?");
        const seen = s.f.seen.items;
        try t.expectEqual(@as(usize, 4), seen.len);
        try t.expectEqualStrings(seen[2].body, seen[3].body);
        const key = if (f == .responses) "\"input\":[" else "\"messages\":[";
        try has(seen[3].body, "RULES");
        try t.expect(std.mem.indexOf(u8, seen[3].body, "OTHER RULES") == null and std.mem.indexOf(u8, n.c.convo.system, "OTHER RULES") != null);
        const last = seen[1].body[std.mem.indexOf(u8, seen[1].body, key).?..];
        const now = seen[3].body[std.mem.indexOf(u8, seen[3].body, key).?..];
        try t.expectEqualStrings(last[0 .. last.len - 2], now[0 .. last.len - 2]); // all that was read
        try has(now, "a.txt, 1 line:");
        try has(now, switch (f) {
            .chat => "S+/=",
            .messages => "\"signature\":\"Zz+/=\"",
            .responses => "gBBB",
        });
    }
}

test "sent: a chat killed in the middle of a task has all of its steps as they were" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ work[0], work[1], "gone", "gone", "gone", says("live"), says("back") });
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    const Dies = struct { // as the second step is over
        k: *Kept,
        dead: *Kept,
        a: std.mem.Allocator,
        n: usize = 0,
        fn f(ctx: *anyopaque) ?@import("../typing/editor.zig").Line {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.n += 1;
            if (x.n == 2) x.k.copy(x.dead, x.a) catch unreachable;
            return null;
        }
    };
    var dead: Kept = undefined;
    var d: Dies = .{ .k = &k, .dead = &dead, .a = a };
    g.c.steer = .{ .ctx = &d, .f = Dies.f };
    try t.expectError(error.ReplyFailed, g.c.send("look at them"));
    defer dead.deinit();
    g.c.steer = null;
    try dead.tmp.dir.access(io, try k.name(a, g.c.conv_id.?, ".live"), .{});
    var n: Next = undefined;
    try n.init(&g, &dead.st, g.c.conv_id.?);
    defer n.deinit();
    const m = n.c.convo.msgs.items;
    try t.expectEqual(@as(usize, 6), m.len);
    try t.expectEqual(@as(usize, 5), n.c.recovered);
    try t.expectEqualStrings("Four files, I think.", m[1].reasoning);
    try t.expectEqualStrings("The parent class breaks it, not our patch.", m[1].brief.?);
    try t.expect(m[3].calls.len == 2 and m[5].step != null);
    try t.expectEqualStrings("", n.c.returns);
}

test "sent: a message that came into a running task is kept as soon as the model has it" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ work[0], says("done") });
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    try pages(&g);
    const Dies = struct { // while the answer to that message is on its way
        g: *rig.Rig,
        k: *Kept,
        dead: *Kept,
        typed: bool = false,
        copied: bool = false,
        fn f(ctx: *anyopaque) ?@import("../typing/editor.zig").Line {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            defer x.typed = true;
            return if (x.typed) null else .{ .shown = t.allocator.dupe(u8, "and be quick") catch return null };
        }
        fn poll(ctx: *anyopaque) bool {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            const l = x.g.c.convo.last().?;
            if (!x.copied and std.mem.startsWith(u8, l.content, "and be quick")) {
                x.k.copy(x.dead, x.g.ar.allocator()) catch unreachable;
                x.copied = true;
            }
            return false;
        }
    };
    var dead: Kept = undefined;
    var d: Dies = .{ .g = &g, .k = &k, .dead = &dead };
    g.c.steer = .{ .ctx = &d, .f = Dies.f };
    g.c.disp.poll = .{ .ctx = &d, .f = Dies.poll };
    try g.c.send("look at them");
    g.c.steer = null;
    g.c.disp.poll = null;
    try t.expect(d.copied);
    defer dead.deinit();
    var n: Next = undefined;
    try n.init(&g, &dead.st, g.c.conv_id.?);
    defer n.deinit();
    try t.expect(std.mem.startsWith(u8, n.c.convo.last().?.content, "and be quick"));
}

test "sent: without it, or where it does not fit the stored chat, the steps come as lines, and the user hears it" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&work);
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    const c = &g.c;
    try c.send("look at them");
    try c.send("sure?");
    const id = c.conv_id.?;
    const file = try k.name(a, id, ".sent");
    const short = "has only a summary now";
    const line = "- read d.txt";
    { // it fits: nothing is stored anew
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        const size = (try d.tmp.dir.statFile(io, try k.name(a, id, ".jsonl"), .{})).size;
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        try n.c.persist();
        d.st.rest();
        try t.expectEqual(size, (try d.tmp.dir.statFile(io, try k.name(a, id, ".jsonl"), .{})).size);
        try t.expectEqualStrings(try c.convo.toJson(a), try n.c.convo.toJson(a));
    }
    { // the web page changed the last answer
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        var v = try d.st.load(a, id);
        const last = &v.msgs.items[v.msgs.items.len - 1];
        try last.object.put(a, "content", .{ .string = "No." });
        try d.st.putMsg(a, id, last.*);
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        const m = n.c.convo.msgs.items;
        try t.expect(m[1].calls.len == 1 and m[1].brief != null); // up to there it is whole
        try t.expect(m[m.len - 1].calls.len == 0 and std.mem.startsWith(u8, m[m.len - 1].brief.?, "No."));
        try has(m[m.len - 1].brief.?, line);
        try has(n.c.returns, short);
        try has(n.out.written(), short);
        // from now on that is what it sends: nothing is lost a second time
        try n.c.persist();
        n.c.leave.finish(&n.c);
        var o: Next = undefined;
        try o.init(&g, &d.st, id);
        defer o.deinit();
        try t.expectEqualStrings(try n.c.convo.toJson(a), try o.c.convo.toJson(a));
        try t.expectEqualStrings("", o.c.returns);
    }
    { // a chat of an older version
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        try d.tmp.dir.deleteFile(io, file);
        const size = (try d.tmp.dir.statFile(io, try k.name(a, id, ".jsonl"), .{})).size;
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        try t.expectEqual(@as(usize, 4), n.c.convo.msgs.items.len);
        try has(n.c.returns, short);
        try n.c.persist();
        d.st.rest();
        try t.expectEqual(size, (try d.tmp.dir.statFile(io, try k.name(a, id, ".jsonl"), .{})).size); // nothing to store
    }
    { // a model that takes less
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        g.r.n_ctx = 8192;
        defer g.r.n_ctx = 0;
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        try has(n.c.returns, short);
        try t.expect(n.r.last.context < 8192);
    }
    const whole = try k.tmp.dir.readFileAlloc(io, file, a, .limited(16 << 20));
    { // killed before the count was written: that of an earlier step is not this chat's
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        try d.tmp.dir.writeFile(io, .{ .sub_path = file, .data = whole[0..std.mem.lastIndexOf(u8, whole, "{\"zinc_state\"").?] });
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        try t.expectEqualStrings(try c.convo.toJson(a), try n.c.convo.toJson(a));
        try t.expect(n.r.last.context != c.eng.remote.last.context and n.r.last.context > 20_000); // by its length
    }
    // cut anywhere, it is as much of the chat as fits, and the rest is the store's
    var at: usize = 0;
    while (at < whole.len) : (at += 7919) {
        var d: Kept = undefined;
        try k.copy(&d, a);
        defer d.deinit();
        try d.tmp.dir.writeFile(io, .{ .sub_path = file, .data = whole[0..at] });
        var n: Next = undefined;
        try n.init(&g, &d.st, id);
        defer n.deinit();
        const m = n.c.convo.msgs.items;
        try t.expectEqual(@as(usize, 4), saved.rowOf(m, m.len));
        try t.expectEqualStrings("sure?", m[n.c.lastExchange().?].content);
        for (m, 0..) |x, i| if (x.calls.len > 0) for (0..x.calls.len) |j| try t.expect(m[i + 1 + j].role == .tool);
    }
}

test "sent: what is taken back is out of it, for the next resume, too" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&work);
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    const c = &g.c;
    try c.send("look at them");
    const one = try c.convo.toJson(a);
    try c.send("sure?");
    const id = try a.dupe(u8, c.conv_id.?);
    c.leave.finish(c);
    var n: Next = undefined;
    try n.init(&g, &k.st, id);
    defer n.deinit();
    _ = try n.c.run(.undo);
    try t.expectEqualStrings(one, try n.c.convo.toJson(a));
    n.c.leave.finish(&n.c);
    var o: Next = undefined;
    try o.init(&g, &k.st, id);
    defer o.deinit();
    try t.expectEqualStrings(one, try o.c.convo.toJson(a));
    try t.expectEqualStrings("/redo still brings back \"sure?\".", o.c.returns);
}

test "sent: /undo after a resume finds the chat from before /compact whole" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&and_cut);
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    const c = &g.c;
    try c.send("look at them");
    const one = try c.convo.toJson(a);
    try c.send("sure?");
    const id = try a.dupe(u8, c.conv_id.?);
    _ = try c.run(.{ .compact = "" });
    try c.send("go on");
    try t.expect(!std.mem.eql(u8, id, c.conv_id.?));
    c.leave.finish(c);
    var n: Next = undefined;
    try n.init(&g, &k.st, c.conv_id.?);
    defer n.deinit();
    _ = try n.c.run(.undo); // "go on"
    _ = try n.c.run(.undo); // back over the cut: "sure?" goes
    try t.expectEqualStrings(one, try n.c.convo.toJson(a));
}

test "sent: a chat that is too large does without; a deleted one takes it along; the oldest go" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&work);
    defer g.deinit();
    var k: Kept = undefined;
    try k.init(&g);
    defer k.deinit();
    const a = g.ar.allocator();
    try pages(&g);
    const c = &g.c;
    try c.send("look at them");
    const file = try k.name(a, c.conv_id.?, ".sent");
    k.st.rest();
    try k.tmp.dir.access(io, file, .{});
    const was = sent.most;
    sent.most = 1000;
    defer sent.most = was;
    try c.send("sure?");
    k.st.rest();
    try t.expectError(error.FileNotFound, k.tmp.dir.access(io, file, .{}));
    try k.tmp.dir.writeFile(io, .{ .sub_path = file, .data = "x" });
    try k.st.delete(a, c.conv_id.?);
    try t.expectError(error.FileNotFound, k.tmp.dir.access(io, file, .{}));

    for ([_][]const u8{ "c1", "c2", "c3" }) |x| for ([_][]const u8{ ".jsonl", ".sent" }) |e| {
        try k.tmp.dir.writeFile(io, .{ .sub_path = try k.name(a, x, e), .data = "0123456789" });
        fake.nap(5);
    };
    try k.tmp.dir.writeFile(io, .{ .sub_path = "c4.sent", .data = "its conversation is gone" });
    const all = sent.most_all;
    sent.most_all = 25;
    defer sent.most_all = all;
    try sent.sweep(t.allocator, io, k.st.dir);
    for ([_][]const u8{ "c1.sent", "c4.sent" }) |x| try t.expectError(error.FileNotFound, k.tmp.dir.access(io, x, .{}));
    for ([_][]const u8{ "c1.jsonl", "c2.sent", "c3.sent" }) |x| try k.tmp.dir.access(io, x, .{});
}

test "sent: a long chat at a provider says once what the next message costs" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{});
    defer s.deinit();
    try s.connect();
    try t.expect(try s.g.c.line("/model big"));
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    const far: *@import("../../other_ai_providers/connection/conn.zig").Conn = @constCast(s.w.now.load(.acquire).?);
    c.eng.remote.last.context = 230_000;
    try t.expectEqualStrings("", try sent.news(c, a, .{ .whole = true }, 3_600_000)); // it is on this computer
    far.entry.url = "https://x.example/v1";
    try t.expectEqualStrings("This chat is long: the next message has 225K tokens read again, for about $2.30. /compact makes the ones after it cheaper.", try sent.news(c, a, .{ .whole = true }, 3_600_000));
    try t.expectEqualStrings("", try sent.news(c, a, .{ .whole = true }, 60_000)); // still in its cache
    c.eng.remote.last.context = 117_000;
    try t.expectEqualStrings("", try sent.news(c, a, .{ .whole = true }, 3_600_000));
}

test "sent: over a restart an effort goes along, and a login stays as it was sent: open where it was not known yet, held back where it was, also when it is out of .env" {
    if (win) return error.SkipZigTest;
    var answers: [12]fake.Answer = @splat(.{ .body = theirs.messages[2] }); // "Yes.", in Claude's format
    var s: Two = undefined;
    try s.init(&.{}, &answers);
    defer s.deinit();
    const g = &s.g;
    var k: Kept = undefined;
    try k.init(g);
    defer k.deinit();
    const a = g.ar.allocator();
    try s.w.s.connect(.{ .id = "at-x", .name = "Friend", .url = s.f.url("/v1"), .key = .none, .format = .messages });
    _ = try s.w.s.use("at-x", .{ .id = "big", .name = "Big One", .ctx = 100_000, .efforts = &.{ .low, .high }, .adaptive = true });
    const env = struct {
        fn f(x: *rig.Rig, text: []const u8) !void {
            try x.tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = text });
        }
    }.f;
    const c = &g.c;
    try t.expect(try c.line("/model big"));
    @constCast(s.w.now.load(.acquire).?).away = true; // (the test's provider is on this computer)
    try env(g, "A_KEY=lion-lion-lion-88\n");
    try c.send("one: zebra-zebra-77 and lion-lion-lion-88"); // the first is not known yet
    try env(g, "A_KEY=lion-lion-lion-88\nB_KEY=zebra-zebra-77\n");
    try c.send("two: zebra-zebra-77");
    try c.send("three");
    c.convo.msgs.items[4].effort = "low"; // (Convo.meet)
    sent.sync(c);
    k.st.rest();
    const file = try k.tmp.dir.readFileAlloc(io, try k.name(a, c.conv_id.?, ".sent"), a, .limited(1 << 20));
    try has(file, "\"zinc_effort\":\"low\"");
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, file, "zebra-zebra-77")); // in the user's own words, and nowhere else
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, file, "lion-lion-lion-88"));

    var dead: [3]Kept = undefined;
    for (&dead) |*d| try k.copy(d, a);
    defer for (&dead) |*d| d.deinit();
    try c.send("four");
    const live = s.f.seen.items[3].body;
    try has(live, "one: zebra-zebra-77 and [held back: a login]"); // it is out already, and stays as it was
    try has(live, "two: [held back: a login]");
    // the project as it was; one login out of it; both, and a new one in
    for (&dead, [_][]const u8{ "A_KEY=lion-lion-lion-88\nB_KEY=zebra-zebra-77\n", "B_KEY=zebra-zebra-77\n", "C_KEY=other-other-99\n" }, 0..) |*d, e, i| {
        try env(g, e);
        var n: Next = undefined;
        try n.init(g, &d.st, c.conv_id.?);
        defer n.deinit();
        try t.expectEqualStrings("low", n.c.convo.msgs.items[4].effort);
        try n.c.send("four");
        const now = s.f.seen.items[4 + 2 * i].body;
        try t.expectEqualStrings(live, now);
        // what comes after is held back whenever it was known once
        try n.c.send("five: zebra-zebra-77, lion-lion-lion-88");
        const next = s.f.seen.items[5 + 2 * i].body;
        try has(next, "five: [held back: a login], [held back: a login]");
        try t.expectEqualStrings(now[0 .. now.len - 2], next[0 .. now.len - 2]);
    }
}

test "sent: what a model was told of itself stays through a resume, also after /think and /model" {
    if (win) return error.SkipZigTest;
    for ([_]bool{ false, true }) |far| {
        var s: Two = undefined;
        const y: fake.Answer = .{ .body = comptime says("Yes.") };
        try s.init(&.{ says("Yes."), says("Yes."), says("Yes."), says("Yes.") }, &.{ y, y, y, y });
        defer s.deinit();
        const g = &s.g;
        var k: Kept = undefined;
        try k.init(g);
        defer k.deinit();
        try s.connect();
        const c = &g.c;
        _ = try c.line("/think low");
        try c.send("one");
        if (far) try t.expect(try c.line("/model at-x/big"));
        _ = try c.line("/think high");
        try c.send("two");
        var dead: Kept = undefined;
        try k.copy(&dead, g.ar.allocator());
        defer dead.deinit();
        try c.send("three");
        var n: Next = undefined;
        try n.init(g, &dead.st, c.conv_id.?);
        defer n.deinit();
        if (far) s.w.answers(&n.r, s.w.now.load(.acquire));
        try n.c.changed();
        try n.c.send("three");
        if (far) {
            const l = s.f.seen.items;
            try t.expectEqualStrings(l[l.len - 2].body, l[l.len - 1].body);
            continue;
        }
        const l = g.s.seen.items;
        try t.expectEqualStrings(l[l.len - 2], l[l.len - 1]);
        try has(l[l.len - 1], "RULES\\n\\nYou run on Qwen4, on this computer, and your thinking is set to low");
        try has(l[l.len - 1], "two\\n\\n[From here on you run on Qwen4, on this computer, and your thinking is set to high");
        try has(l[l.len - 1], "three\"");
    }
}
