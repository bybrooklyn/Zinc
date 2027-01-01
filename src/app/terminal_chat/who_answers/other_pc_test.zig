//! Zinc's own model on another computer, as a user goes through it: a stand-in for ssh
//! (over_ssh/fake_pc.zig) and a server on this one.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const libc = @import("../../../operating_systems/pc.zig").c;
const Two = @import("who_test.zig").Two;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const says = rig.says;
const Answer = @import("../../other_ai_providers/connection/fake.zig").Answer;
const Pc = @import("../../remote_ssh/fake_pc.zig").Pc;
const other_pc = @import("other_pc.zig");

const health: Answer = .{ .path = "/health", .body = "{\"engine\":\"zinc\",\"model\":\"qwen4-35b-a3b\"}", .stays = true };

const Rig = struct {
    s: Two,
    pc: Pc,

    fn init(r: *Rig, answers: []const Answer) !void {
        try r.s.init(&.{}, answers);
        errdefer r.s.deinit();
        const a = r.s.g.ar.allocator();
        // no server of somebody else's
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ r.s.w.data, "config.json" }), .data = "{\"port\":1}" });
        try r.pc.init(a, r.s.f.port);
    }
    fn deinit(r: *Rig) void {
        other_pc.close(&r.s.w);
        r.pc.deinit();
        r.s.deinit();
    }
    fn heard(r: *Rig, part: []const u8) usize {
        var n: usize = 0;
        for (r.s.f.seen.items) |x| n += @intFromBool(std.mem.indexOf(u8, x.head, part) != null);
        return n;
    }
    fn lacks(s: []const u8, part: []const u8) !void {
        if (std.mem.indexOf(u8, s, part) == null) return;
        std.debug.print("\"{s}\" in: {s}\n", .{ part, s });
        return error.TestUnexpectedResult;
    }
};

test "other pc: connected in one step, it answers in the chat, and what is this computer's stays here" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{ health, .{ .path = "/v1/chat/completions", .body = comptime says("Hello from there.") } });
    defer r.deinit();
    const s = &r.s;
    const c = &s.g.c;
    try t.expect(try c.line("/providers me@pc"));
    try has(s.g.out.written(), "Qwen4-35B-A3B answers now, on pc.");
    try t.expectEqualStrings("", s.asked.items); // no question, no list
    try c.send("hi");
    try has(s.g.out.written(), "Hello from there.");
    const body = s.f.seen.items[s.f.seen.items.len - 1].body;
    try has(body, "\"zinc_tools_only\":[\"web_search\",\"fetch_url\"]"); // no MCP server of that computer
    try has(body, "on another computer of the user's (your tools work on this one)");
    try t.expect(s.g.r.n_ctx == 70000 and s.g.r.slots == 2);
    try t.expectEqual(@as(usize, 1), s.f.seen.items.len); // what it is like was not asked over the line
    // the settings are read and kept here
    try t.expect(try c.line("/config"));
    try has(s.asked.items, "Settings");
    try t.expectEqual(@as(usize, 0), r.heard("/zinc/settings"));
    try t.expect(try c.line("/mcp"));
    try has(s.g.out.written(), "that one is on pc.");
    s.asked.clearRetainingCapacity();
    try t.expect(try c.line("/model"));
    try has(s.asked.items, "›    Qwen4-35B-A3B");
    try has(s.asked.items, "answering now");
    // it is there the next time, with the port it had
    const again: @import("../../other_ai_providers/models/store.zig").Store = .load(s.g.ar.allocator(), io, s.w.s.file);
    try t.expect(std.mem.eql(u8, again.d.ssh, "me@pc") and again.d.ssh_port == s.f.port and again.d.main == null);
    // and gone when it is removed
    const pid = r.pc.pid();
    s.asked.clearRetainingCapacity();
    s.press = &.{ "\x1b[B\r", "3\r" };
    try t.expect(try c.line("/providers"));
    try has(s.asked.items, "Your other PC");
    try has(s.asked.items, "ready · pc");
    try has(s.asked.items, "pc is removed. Nobody answers now: /model picks one.");
    try t.expect(libc.kill(pid, @fromBackingInt(0)) != 0 and s.w.tunnel == null and s.w.s.d.ssh.len == 0 and s.g.r.port == 0);
}

test "other pc: a server that does not run is started after a question, and not without" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{health});
    defer r.deinit();
    const s = &r.s;
    try r.pc.put("state", "stopped");
    s.press = &.{ "\x01qwen4\r", "\x1b[200~ssh me@pc\x1b[201~\r", "2\r" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "Which computer has Qwen4?");
    try has(s.asked.items, "does not run on pc. Start it there?");
    try t.expect(s.w.s.d.ssh.len > 0 and s.g.r.port == 0);
    try Rig.lacks(s.g.out.written(), "answers now");
    try t.expectError(error.ReplyFailed, s.g.c.send("hi")); // and it is said what is missing
    try has(s.g.out.written(), "does not run on pc. /model zinc tries again.");
    s.press = &.{"1\r"};
    try t.expect(try s.g.c.line("/model zinc"));
    try has(s.g.out.written(), "Qwen4-35B-A3B answers now, on pc.");
}

test "other pc: a way that breaks is opened again, and the message waits for it" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    const no: Answer = .{ .path = "/v1/chat/completions", .mute = true };
    try r.init(&.{ health, .{ .path = "/v1/chat/completions", .body = comptime says("One.") }, .{ .path = "/v1/chat/completions", .body = comptime says("Two.") }, no, no, no, no, .{ .path = "/v1/chat/completions", .body = comptime says("Three.") } });
    defer r.deinit();
    const s = &r.s;
    s.g.r.patience_ms = 20_000;
    try t.expect(try s.g.c.line("/providers me@pc"));
    try s.g.c.send("one");
    const port = s.g.r.port;
    _ = libc.kill(r.pc.pid(), .KILL);
    try s.g.c.send("two");
    try has(s.g.out.written(), "Two.");
    try t.expect(s.g.r.port == port and r.heard("/v1/chat/completions") == 2);
    try s.g.c.send("three"); // the server starts again: ssh takes the call, and nobody is there for a while
    try has(s.g.out.written(), "Three.");
}

test "other pc: what is wrong stands over the list, and nothing has changed" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{health});
    defer r.deinit();
    const s = &r.s;
    try r.pc.put("says", "me@pc: Permission denied (publickey,password).");
    s.press = &.{ "\x01qwen4\r", "\x1b[200~-oProxyCommand=x\x1b[201~\r", "\x1b[200~me@pc\x1b[201~\r" };
    try t.expect(try s.g.c.line("/providers"));
    try has(s.asked.items, "That is not a name ssh can use.");
    try has(s.asked.items, "type to search\n  pc lets nobody in without a key or a password, and Zinc takes no password.");
    try has(s.asked.items, "pc lets nobody in without a key or a password, and Zinc takes no password.");
    try has(s.asked.items, "ssh-copy-id");
    try t.expect(s.w.s.d.ssh.len == 0 and s.w.tunnel == null and r.pc.times() == 1);
    try t.expect(s.w.zinc and s.g.r.port != 0); // who answered before still does
}

test "other pc: at the start of a chat; one that is out of reach does not keep it from beginning" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{health});
    defer r.deinit();
    const s = &r.s;
    const a = s.g.ar.allocator();
    s.w.s.d.ssh = "me@pc";
    try t.expectEqual(.up, try other_pc.begin(&s.w, null, true));
    try t.expect(s.w.tunnel.?.here != s.f.port and s.w.s.d.ssh_port == s.f.port);
    other_pc.close(&s.w);
    try r.pc.put("says", "ssh: connect to host pc port 22: No route to host");
    try t.expectEqual(.lost, try other_pc.begin(&s.w, null, true));
    try t.expect(s.w.tunnel == null);
    s.g.r.port = 0;
    try has(try @import("who.zig").banner(a, &s.g.r), "pc does not answer. Is it on, and can this computer reach it from here? /model zinc tries again.");
}

test "other pc: over a slow line the chat begins before it is there, and the first message waits for it" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{ health, .{ .path = "/v1/chat/completions", .body = comptime says("Late, but here.") } });
    defer r.deinit();
    const s = &r.s;
    const a = s.g.ar.allocator();
    s.w.s.d.ssh = "me@pc";
    try r.pc.put("slow", "1.5");
    other_pc.early_ms = 100;
    defer other_pc.early_ms = 4000;
    try t.expectEqual(.left, try other_pc.begin(&s.w, null, false));
    s.g.r.port = 0;
    try has(try @import("who.zig").banner(a, &s.g.r), "Zinc is still connecting to pc. Your first message waits for it.");
    try s.g.c.send("hi");
    try has(s.g.out.written(), "Late, but here.");
    try t.expect(s.g.r.n_ctx == 70000 and r.pc.times() == 2); // (the port it guessed, and the right one)
    // what is large does not go twice: nothing is read ahead then
    try s.g.c.convo.add(.{ .role = .user, .content = try a.dupe(u8, &@as([1_100_000]u8, @splat('x'))) });
    try s.g.r.early(&s.g.c.convo);
    try t.expect(s.g.r.ahead == null);
}
