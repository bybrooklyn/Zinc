//! Zinc's own model behind the chat, with a server that is a script: made-up numbers, no model.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const libc = @import("../../../operating_systems/pc.zig").c;
const Two = @import("who_test.zig").Two;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const says = rig.says;
const begin = @import("begin.zig");

/// `zn serve`: it loads for half a second, then answers "I am Qwen."; or it does not start.
const script =
    \\#!/usr/bin/python3
    \\import json, os, sys, time
    \\from http.server import BaseHTTPRequestHandler, HTTPServer
    \\d = os.path.dirname(os.path.abspath(sys.argv[0])); T = 13 << 30
    \\open(d + '/pid', 'w').write(str(os.getpid()))
    \\if os.path.exists(d + '/fails'): print('zn: not started, so that your Mac does not have to swap: 3.7 GB of memory is free'); sys.exit(1)
    \\if os.path.exists(d + '/kills'): print('zn: copying weights to GPU', flush=True); os.kill(os.getpid(), 9)
    \\if os.path.exists(d + '/needs_force') and '--force' not in sys.argv: print('zn: not started, so that your Mac does not have to swap: 3.7 GB of memory is free'); sys.exit(1)
    \\with open(os.environ['ZINC_LOADING'], 'w') as f:
    \\    for i in range(int(open(d + '/steps').read())):
    \\        f.seek(0); f.write(('0 %d %d .' % (min(i * T // 10, T), T)).ljust(63) + '\n'); f.flush(); time.sleep(0.05)
    \\class H(BaseHTTPRequestHandler):
    \\    def out(s, b, kind='application/json'):
    \\        s.send_response(200); s.send_header('Content-Type', kind); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
    \\    def do_GET(s): s.out(json.dumps({'model_path': '/m', 'total_slots': 2, 'default_generation_settings': {'n_ctx': 70000, 'card_ctx': 0}} if s.path == '/props' else {'engine': 'zinc', 'model': 'qwen4-35b-a3b'}).encode())
    \\    def do_POST(s):
    \\        s.rfile.read(int(s.headers['Content-Length']))
    \\        s.out(b'data: {"choices":[{"index":0,"delta":{"content":"I am Qwen."},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n', 'text/event-stream')
    \\    def log_message(s, *a): pass
    \\HTTPServer(('127.0.0.1', int(sys.argv[sys.argv.index('--port') + 1])), H).serve_forever()
    \\
;

const Rig = struct {
    s: Two,
    tmp: t.TmpDir,

    fn init(r: *Rig, theirs: []const @import("../../other_ai_providers/connection/fake.zig").Answer) !void {
        std.Io.Dir.cwd().access(io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
        try r.s.init(&.{}, theirs);
        errdefer r.s.deinit();
        const a = r.s.g.ar.allocator();
        r.tmp = t.tmpDir(.{});
        errdefer r.tmp.cleanup();
        try r.tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "steps", .data = "10" });
        begin.exe = try std.fs.path.join(a, &.{ try r.tmp.dir.realPathFileAlloc(io, ".", a), "zn" });
        begin.free_now = 20 << 30;
        const port = try @import("../../commands/server/serve_stop_test.zig").freePort();
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ r.s.w.data, "config.json" }), .data = try std.fmt.allocPrint(a, "{{\"port\":{d}}}", .{port}) });
        r.s.w.zinc = false; // no server runs, but the model is there
        r.s.w.installed = true;
        r.s.w.home = .{};
        r.s.g.r.port = 0;
    }
    fn deinit(r: *Rig) void {
        begin.now.store(null, .release);
        begin.exe = null;
        begin.free_now = null;
        const p = r.pid();
        if (p > 0) _ = libc.kill(p, .KILL);
        r.tmp.cleanup();
        r.s.deinit();
    }
    fn pid(r: *Rig) libc.pid_t {
        var b: [32]u8 = undefined;
        return std.fmt.parseInt(libc.pid_t, r.tmp.dir.readFile(io, "pid", &b) catch return 0, 10) catch 0;
    }
    /// Until it stands, or will not. A minute at most: at load 35 the ten seconds it had were too few.
    fn wait() !*begin.Begin {
        const g = begin.now.load(.acquire) orelse return error.NotBegun;
        for (0..6000) |_| {
            if (g.state.load(.acquire) != .loads) return g;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        return error.TestTimedOut;
    }
    fn alive(p: libc.pid_t) bool {
        for (0..100) |_| {
            if (libc.kill(p, @fromBackingInt(0)) != 0) return false;
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return false;
        }
        return true;
    }
};

test "begin: the chat stands at once, its messages wait, and it answers as soon as it is there" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const c = &r.s.g.c;
    const t0 = std.Io.Clock.awake.now(io);
    try begin.first(c, .ask); // with nobody else to answer there is nothing to ask
    try t.expect(t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 200);
    try t.expectEqualStrings("", r.s.asked.items);
    try t.expect(begin.holds(c));
    const g = try Rig.wait();
    try t.expect(g.state.load(.acquire) == .up and g.load.total.load(.monotonic) == 13 << 30 and g.load.done.load(.monotonic) > 5 << 30);
    try t.expectEqual(begin.End.stands, try begin.over(c));
    try t.expect(!begin.holds(c) and r.s.g.r.n_ctx == 70000);
    try t.expectEqualStrings("Qwen4-35B-A3B", c.info.model);
    try c.send("who are you?");
    try has(r.s.g.out.written(), "I am Qwen.");
    begin.leave(); // it stands: the chat's end does not end it
    try t.expect(libc.kill(r.pid(), @fromBackingInt(0)) == 0);
}

test "begin: asked once, with the memory; always is kept, no lets the last model answer" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const s = &r.s;
    const c = &s.g.c;
    try s.connect();
    s.press = &.{"3"};
    try begin.first(c, .ask);
    try has(s.asked.items, "Start Qwen4 when you type zn chat?");
    try has(s.asked.items, "of memory, and 20 GB is free now.");
    try has(s.asked.items, "3. No, Big One answers");
    try t.expect(begin.now.load(.acquire) == null and std.mem.eql(u8, c.info.model, "Big One") and s.w.s.d.main == null);
    s.w.answers(&s.g.r, null);
    s.g.r.port = 0;
    s.press = &.{"1"};
    try begin.first(c, .ask);
    try t.expect((try Rig.wait()).always and c.own_always);
    const kept = @import("../../../server/api/settings/settings_api.zig").load(s.g.ar.allocator(), io, std.fs.path.dirname(s.w.data).?);
    try t.expectEqualStrings("always", kept.chat.own);
    begin.now.store(null, .release);
    s.asked.clearRetainingCapacity();
    try begin.first(c, .ask);
    try t.expectEqualStrings("", s.asked.items); // never again
    _ = try Rig.wait();
}

test "begin: too little memory is said without a question, and who answers" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const s = &r.s;
    try s.connect();
    begin.free_now = 1 << 30;
    try begin.first(&s.g.c, .ask);
    try t.expectEqualStrings("", s.asked.items);
    try has(s.g.out.written(), "1.0 GB of memory is free and Qwen4 needs ");
    try has(s.g.out.written(), "Big One answers here until then; /model qwen force starts it again, without the memory check.");
    try t.expect(begin.now.load(.acquire) == null and r.pid() == 0);
    // picked later: the same, and with room it starts behind the chat
    try t.expect(try s.g.c.line("/model zinc"));
    try t.expect(begin.now.load(.acquire) == null and r.pid() == 0);
}

test "begin: one that does not start says why; the last model is offered, or the message comes back" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const s = &r.s;
    try s.connect();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "fails", .data = "" });
    for ([_][]const u8{ "2", "1" }, [_]begin.End{ .back, .stands }) |key, want| {
        try begin.first(&s.g.c, .now);
        try t.expect((try Rig.wait()).state.load(.acquire) == .failed);
        s.press = &.{key};
        try t.expectEqual(want, try begin.over(&s.g.c));
    }
    for ([_][]const u8{ "did not start: exited 1; last line of its log: not started, so that your Mac does not have to swap: 3.7 GB of memory is free.", "Big One answer?", "Your message goes back into the line, and /model qwen force starts it again, skipping the soft guards." }) |x| try has(s.asked.items, x);
    try t.expectEqualStrings("Big One", s.g.c.info.model);
}

test "begin: a chat that ends while it loads ends it, unless it is to start each time" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const c = &r.s.g.c;
    try r.tmp.dir.writeFile(io, .{ .sub_path = "steps", .data = "400" });
    for ([_]bool{ true, false }) |always| {
        c.own_always = always;
        try begin.first(c, .now);
        const g = begin.now.load(.acquire).?;
        for (0..6000) |_| if (g.load.done.load(.monotonic) == 0) try std.Io.sleep(io, .fromMilliseconds(10), .awake) else break;
        const p = r.pid();
        try t.expect(p > 0 and p == g.load.pid.load(.acquire));
        begin.leave();
        try t.expectEqual(always, Rig.alive(p));
        g.always = false;
        begin.leave();
        try t.expect(!Rig.alive(p));
        begin.now.store(null, .release);
    }
}

test "own_start: a reason is said with its numbers; no reason is never only zn doctor" {
    const own_start = @import("own_start.zig");
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("Qwen4 35B did not start: exited 7; last line of its log: --ram 2.0 GB is below the 4.1 GB the engine needs.", try own_start.sentence(a, "Qwen4 35B", "exited 7; last line of its log: --ram 2.0 GB is below the 4.1 GB the engine needs"));
    const none = try own_start.sentence(a, "Qwen4 35B", "");
    try t.expectEqualStrings("Qwen4 35B did not start: no reason was reported. Its server log (serve.log) has the last lines.", none);
    try t.expect(std.mem.indexOf(u8, none, "zn doctor") == null);
}

test "begin: /model qwen force skips the memory check here and at the server, and it stands" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const s = &r.s;
    try s.connect();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "needs_force", .data = "" });
    begin.free_now = 1 << 30; // the chat's estimate refuses, and so does the server without --force
    try t.expect(try s.g.c.line("/model zinc"));
    try has(s.g.out.written(), "1.0 GB of memory is free and Qwen4 needs ");
    try has(s.g.out.written(), "/model qwen force tries again, skipping the memory check.");
    try t.expect(begin.now.load(.acquire) == null and r.pid() == 0);
    try t.expect(try s.g.c.line("/model qwen force"));
    try t.expect(begin.now.load(.acquire) != null);
    try t.expectEqual(.up, (try Rig.wait()).state.load(.acquire));
    try t.expectEqual(begin.End.stands, try begin.over(&s.g.c));
    try s.g.c.send("who are you?");
    try has(s.g.out.written(), "I am Qwen.");
}

test "begin: a server killed while loading says SIGKILL with its log's last line, and names force" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const s = &r.s;
    try s.connect();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "kills", .data = "" });
    try t.expect(try s.g.c.line("/model zinc"));
    try t.expectEqual(.failed, (try Rig.wait()).state.load(.acquire));
    try t.expectEqual(begin.End.stands, try begin.over(&s.g.c)); // Big One is still there
    try has(s.g.out.written(), "killed by SIGKILL while it loaded (most likely because memory ran out)");
    try has(s.g.out.written(), "last line of its log: copying weights to GPU");
    try has(s.g.out.written(), "/model qwen force tries again, skipping the soft memory guards.");
}

test "begin: picked in a running chat it loads behind it, and takes over once it stands; not when another was picked since" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{.{ .path = "/chat/completions", .body = comptime says("I am big."), .stays = true }});
    defer r.deinit();
    const s = &r.s;
    const c = &s.g.c;
    try s.connect();
    try t.expect(try c.line("/model big"));
    try t.expect(try c.line("/model zinc"));
    try has(s.g.out.written(), "is loading. Big One answers until it stands.");
    try t.expect(!begin.holds(c));
    try c.send("who are you?");
    try has(s.g.out.written(), "I am big.");
    _ = try Rig.wait();
    try t.expectEqual(begin.End.stands, try begin.over(c));
    try has(s.g.out.written(), "Qwen4-35B-A3B answers now, on this computer.");
    try c.send("and now?");
    try has(s.g.out.written(), "I am Qwen.");
}
