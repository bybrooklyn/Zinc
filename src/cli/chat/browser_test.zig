//! The tool `browser`: off by default, what a fake browser is told about each request, and one real try
//! with an installed browser (skipped where there is none). ZINC_PAGE_SAMPLE=dir keeps its results.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../sys/pc.zig").c;
const browser = @import("browser.zig");
const sess = @import("../../tools/browser_session.zig");
const boot = @import("../../tools/browser_start.zig");
const picture = @import("../../tools/picture.zig");
const Rig = @import("coder_test.zig").Rig;
const says = @import("coder_test.zig").says;
const testing = std.testing;
const io = testing.io;
const win = builtin.os.tag == .windows;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "browser: without ZINC_PAGE the tools and the prompt are what they were" {
    if (win or libc.getenv("ZINC_PAGE") != null) return error.SkipZigTest;
    var off: Rig = undefined;
    try off.init(&.{says("ok")});
    defer off.deinit();
    try off.c.send("go");
    try testing.expect(off.k.browser == null);
    try testing.expect(std.mem.indexOf(u8, off.s.seen.items[0], "browser") == null);

    _ = setenv("ZINC_PAGE", "1", 1);
    defer _ = unsetenv("ZINC_PAGE");
    var on: Rig = undefined;
    try on.init(&.{says("ok")});
    defer on.deinit();
    if (on.k.browser == null) return; // none installed: not offered
    try on.c.send("go");
    // one tool more at the list's end, and every other byte the same (but the folder's name)
    const a = on.ar.allocator();
    const without = try std.mem.replaceOwned(u8, a, on.s.seen.items[0], "," ++ browser.json, "");
    try testing.expect(without.len + browser.json.len + 1 == on.s.seen.items[0].len);
    try testing.expectEqualStrings(try same(a, off.s.seen.items[0]), try same(a, without));
}

/// A request without the chat's id, which is another one in every chat.
fn same(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    const key = "\"zinc_conversation\":\"";
    const at = (std.mem.indexOf(u8, body, key) orelse return body) + key.len;
    return std.mem.concat(a, u8, &.{ body[0..at], body[std.mem.indexOfScalarPos(u8, body, at, '"').?..] });
}

test "browser: what a path or an address opens" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (win) return error.SkipZigTest;
    try testing.expectEqualStrings("file:///w/p/a%20b.html?x=1#y", try browser.address(a, "/w/p", "a b.html?x=1#y"));
    try testing.expectEqualStrings("file:///etc/passwd", try browser.address(a, "/w/p", "/etc/passwd")); // (refused by the rules)
    try testing.expectEqualStrings("http://localhost:3000/x", try browser.address(a, "/w/p", "localhost:3000/x"));
    try testing.expectEqualStrings("https://example.com", try browser.address(a, "/w/p", "https://example.com"));
}

test "browser: the picture of an element comes out in multiples of 32" {
    const image = @import("../../engine/image.zig");
    try testing.expectEqual([2]usize{ sess.view_h, sess.view_w }, try image.smartResize(sess.view_h, sess.view_w, image.cpu_max_pixels));
    for ([_][4]f64{ .{ 10, 10, 80, 20 }, .{ 0, 0, 1024, 3000 }, .{ 500, 900, 333, 41 }, .{ 3, 3, 1, 1 }, .{ 0, 0, 5000, 100 } }) |r| {
        const c = browser.zoom(r[0], r[1], r[2], r[3]);
        for ([_]f64{ c.w * c.scale, c.h * c.scale }) |side| {
            try testing.expectApproxEqAbs(0, side - @round(side / 32) * 32, 0.001);
        }
        // the model's own resize leaves it as it is: what it reads is what was shot
        const hw = [2]usize{ @intFromFloat(@round(c.h * c.scale)), @intFromFloat(@round(c.w * c.scale)) };
        try testing.expectEqual(hw, try image.smartResize(hw[0], hw[1], image.cpu_max_pixels * 2));
        try testing.expect(c.x >= 0 and c.y >= 0 and c.scale <= 3 and c.w * c.scale <= 1024.001 and c.h * c.scale <= 1408.001);
    }
}

test "browser: a fake peer is told to fail what leaves this computer, redirects and parts of a page too" {
    if (win) return error.SkipZigTest;
    var to: [2]libc.fd_t = undefined;
    try testing.expectEqual(0, libc.pipe(&to));
    defer for (to) |fd| {
        _ = libc.close(fd);
    };
    const gpa = testing.allocator;
    var s: sess.Session = .{ .gpa = gpa, .io = io, .proc = undefined, .rules = .{ .zinc_port = 8080, .ports = &.{3000} } };
    s.conn = .{ .gpa = gpa, .io = io, .r = -1, .w = to[1], .ctx = &s, .event = sess.Session.handle, .session = "S" };
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    defer {
        for (s.notes.items) |n| gpa.free(n);
        s.notes.deinit(gpa);
    }
    const events = [_][]const u8{
        "{\"requestId\":\"1\",\"request\":{\"url\":\"http://localhost:3000/\"}}",
        // the server's redirect is a request of its own
        "{\"requestId\":\"2\",\"redirectedRequestId\":\"1\",\"request\":{\"url\":\"http://example.org/x\"}}",
        "{\"requestId\":\"3\",\"resourceType\":\"Script\",\"request\":{\"url\":\"http://cdn.example.com/a.js\"}}",
        "{\"requestId\":\"4\",\"resourceType\":\"Document\",\"request\":{\"url\":\"file:///etc/passwd\"}}",
        "{\"requestId\":\"5\",\"request\":{\"url\":\"http://127.0.0.1:8080/zinc/admin\"}}",
    };
    for (events) |e| sess.Session.handle(&s, "Fetch.requestPaused", (try std.json.parseFromSliceLeaky(std.json.Value, a, e, .{})).object);
    var buf: [4096]u8 = undefined;
    const n = libc.read(to[0], &buf, buf.len);
    var it = std.mem.tokenizeScalar(u8, buf[0..@intCast(n)], 0);
    for ([_][2][]const u8{ .{ "continueRequest", "\"1\"" }, .{ "failRequest", "\"2\"" }, .{ "failRequest", "\"3\"" }, .{ "failRequest", "\"4\"" }, .{ "failRequest", "\"5\"" } }) |want| {
        const m = it.next().?;
        try testing.expect(std.mem.indexOf(u8, m, want[0]) != null and std.mem.indexOf(u8, m, want[1]) != null);
        try testing.expect(std.mem.indexOf(u8, m, "sessionId") == null); // the browser's own, not a page's
    }
    const said = try s.take(a);
    try testing.expectEqual(4, said.len);
    try testing.expect(std.mem.startsWith(u8, said[0], "blocked: http://example.org/x (not on this computer)"));
}

test "browser: it ends when its pipe closes, as when zn crashes" {
    if (win) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const exe = try boot.find(ar.allocator(), io) orelse return error.SkipZigTest;
    const r = try boot.start(testing.allocator, io, exe, "", &.{});
    defer {
        std.Io.Dir.cwd().deleteTree(io, r.profile) catch {};
        std.Io.Dir.cwd().deleteTree(io, r.short) catch {};
        testing.allocator.free(r.short);
        testing.allocator.free(r.profile);
        _ = libc.close(r.r);
    }
    std.Io.sleep(io, .fromMilliseconds(1500), .awake) catch {};
    _ = libc.close(r.w); // all that a dead parent does
    var st: c_int = 0;
    var i: usize = 0;
    while (std.c.waitpid(r.pid, &st, 1) == 0) : (i += 1) {
        if (i == 1000) {
            _ = std.c.kill(-r.pid, .KILL);
            _ = std.c.waitpid(r.pid, &st, 0);
            return error.StillAlive;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
}

const page =
    \\<!doctype html><meta charset=utf-8><title>Shop list</title>
    \\<style>body{font:14px sans-serif;margin:20px}small{font-size:12px}#cover{position:absolute;left:0;top:0;width:200px;height:40px}
    \\.wrap{position:relative;width:200px;height:40px;background:#eee}canvas{border:1px solid #888}</style>
    \\<h1>Shop list</h1><p>Add what you need. <small>Twelve pixel text: 0O1lI rn m, prices in EUR 4.50, 12.99.</small></p>
    \\<label>Item <input id=t placeholder="What to buy"></label> <button id=add>Add</button>
    \\<select id=shop><option>Corner shop</option><option>Market</option></select>
    \\<ul id=l></ul><p id=count>0 items</p>
    \\<button disabled>Pay</button> <button style="display:none">Hidden one</button>
    \\<div class=wrap><button id=under>Under</button><div id=cover class=banner>Cookie banner</div></div>
    \\<a href="/next">Next page</a> <a href="/away">Leave</a> <button id=ask>Delete all</button> <button id=slow>Load later</button>
    \\<p><canvas width=300 height=80></canvas></p>
    \\<iframe src="/frame" width=300 height=60></iframe>
    \\<div style="height:1200px"></div><p>The end of the page, far down.</p>
    \\<script src="http://cdn.example.com/lib.js"></script>
    \\<script>
    \\const q = s => document.querySelector(s); let n = 0;
    \\q('#add').onclick = () => { const li = document.createElement('li'); li.textContent = q('#t').value + ' (' + q('#shop').value + ')'; q('#l').append(li); q('#t').value = ''; q('#count').textContent = ++n + ' items'; };
    \\q('#t').onkeydown = e => { if (e.key === 'Enter') q('#add').click(); };
    \\q('#ask').onclick = () => { if (confirm('Really delete?')) q('#l').innerHTML = ''; window.open('/popup'); };
    \\q('#slow').onclick = () => setTimeout(() => q('#count').textContent = 'arrived', 900);
    \\const c = q('canvas').getContext('2d'); c.fillStyle = '#d33'; c.fillRect(10, 10, 80, 60); c.font = '16px sans-serif'; c.fillStyle = '#000'; c.fillText('drawn words', 110, 45);
    \\fetch('/missing.json'); console.error('total is', NaN); nothing.here();
    \\</script>
;

/// Reaches for the port behind `#` in every way a page has.
const probe =
    \\<title>Probe</title><button id=go>Reach</button><p id=out>-</p><script>
    \\document.querySelector('#go').onclick = () => { const p = location.hash.slice(1), out = document.querySelector('#out');
    \\  fetch(`http://localhost:${p}/`, {mode:'no-cors'}).then(() => out.textContent = 'fetched', () => out.textContent = 'no fetch');
    \\  const w = new WebSocket(`ws://127.0.0.1:${p}/ws`); w.onerror = () => document.body.append(' socket ended');
    \\  new Image().src = `http://[::1]:${p}/i.png`; const f = document.createElement('iframe'); f.src = `http://localhost:${p}/frame`; document.body.append(f); };
    \\</script>
;

const Server = struct {
    fd: libc.fd_t,
    port: u16 = 0,
    hits: std.atomic.Value(u32) = .init(0), // requests that arrived

    fn init() !Server {
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expect(libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(fd, 64) == 0);
        var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
        try testing.expect(libc.getsockname(fd, @ptrCast(&sa), &len) == 0);
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port) };
    }

    fn serve(v: *Server) void {
        while (true) {
            const c = libc.accept(v.fd, null, null);
            if (c < 0) return;
            const t = std.Thread.spawn(.{}, one, .{ v, c }) catch continue;
            t.detach();
        }
    }

    /// (a thread each: the browser opens connections ahead that carry nothing)
    fn one(v: *Server, c: libc.fd_t) void {
        defer _ = libc.close(c);
        var fds = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&fds, 1, 2000) <= 0) return;
        var buf: [4096]u8 = undefined;
        const n = libc.read(c, &buf, buf.len);
        if (n <= 0) return;
        _ = v.hits.fetchAdd(1, .monotonic);
        var words = std.mem.tokenizeScalar(u8, buf[0..@intCast(n)], ' ');
        _ = words.next();
        const path = words.next() orelse return;
        const body: []const u8 = if (std.mem.eql(u8, path, "/")) page else if (std.mem.eql(u8, path, "/next")) "<title>Second</title><h2>Second page</h2><a href=/>Back</a>" else if (std.mem.eql(u8, path, "/frame")) "<p>Words in a frame</p><button>In frame</button>" else if (std.mem.eql(u8, path, "/probe")) probe else "";
        var head: [256]u8 = undefined;
        const h = if (std.mem.eql(u8, path, "/away")) "HTTP/1.1 302 Found\r\nLocation: http://example.org/landing\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" else std.fmt.bufPrint(&head, "HTTP/1.1 {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ if (body.len > 0) "200 OK" else "404 Not Found", body.len }) catch return;
        _ = libc.write(c, h.ptr, h.len);
        if (body.len > 0) _ = libc.write(c, body.ptr, body.len);
    }
};

const Try = struct {
    g: *Rig,
    n: usize = 0,

    fn call(t: *Try, args: []const u8) !@import("coder.zig").Coder.Answer {
        const a = t.g.ar.allocator();
        t.n += 1;
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const r = try t.g.k.call(a, .{ .id = try std.fmt.allocPrint(a, "{d}", .{t.n}), .name = "browser", .args = args }, t.g.c.sink());
        if (libc.getenv("ZINC_PAGE_SAMPLE")) |d| {
            const dir = std.mem.span(d);
            const ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{d:0>2}.txt", .{ dir, t.n }), .data = try std.fmt.allocPrint(a, "browser {s}\n({d} ms)\n\n{s}\n", .{ args, ms, r.text }) });
            if (r.picture) |p| try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{d:0>2}.png", .{ dir, t.n }), .data = p.bytes });
        }
        return r;
    }

    fn has(t: *Try, args: []const u8, want: []const []const u8) ![]const u8 {
        const r = try t.call(args);
        for (want) |w| if (std.mem.indexOf(u8, r.text, w) == null) {
            std.debug.print("\n{s}: no \"{s}\" in:\n{s}\n", .{ args, w, r.text });
            return error.TestExpectedEqual;
        };
        return r.text;
    }

    fn sized(t: *Try, args: []const u8) !void {
        const p = (try t.call(args)).picture orelse return error.NoPicture;
        try testing.expectEqual(picture.Kind.png, p.kind);
        try testing.expect(p.w % 32 == 0 and p.h % 32 == 0 and p.bytes.len < picture.max_send);
    }
};

/// ZINC_PAGE_SAMPLE: the memory of the browser's processes (PSS, shared pages split among them).
fn memory(a: std.mem.Allocator, group: libc.pid_t, when: []const u8) !void {
    const dir = std.mem.span(libc.getenv("ZINC_PAGE_SAMPLE") orelse return);
    if (builtin.os.tag != .linux) return;
    var proc = try std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true });
    defer proc.close(io);
    var it = proc.iterate();
    var kb: u64 = 0;
    var n: usize = 0;
    while (try it.next(io)) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var buf: [4096]u8 = undefined;
        const stat = std.Io.Dir.cwd().readFile(io, try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid}), &buf) catch continue;
        var words = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue) + 1 ..], ' ');
        _ = words.next(); // state
        _ = words.next(); // parent
        if (try std.fmt.parseInt(libc.pid_t, words.next() orelse continue, 10) != group) continue;
        const roll = std.Io.Dir.cwd().readFile(io, try std.fmt.allocPrint(a, "/proc/{d}/smaps_rollup", .{pid}), &buf) catch continue;
        var rest: []const u8 = roll[(std.mem.indexOf(u8, roll, "\nPss:") orelse continue) + 5 ..];
        rest = std.mem.trimStart(u8, rest, " ");
        kb += try std.fmt.parseInt(u64, rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse continue], 10);
        n += 1;
    }
    const path = try std.fmt.allocPrint(a, "{s}/memory-{s}.txt", .{ dir, when });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{s}: {d} MB PSS in {d} processes\n", .{ when, kb / 1024, n }) });
}

test "browser: a page reaches only the ports that were opened" {
    if (win or libc.getenv("ZINC_PAGE") != null) return error.SkipZigTest;
    _ = setenv("ZINC_PAGE", "1", 1);
    defer _ = unsetenv("ZINC_PAGE");
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    if (g.k.browser == null) return error.SkipZigTest;
    g.k.mode = .auto;
    var one = try Server.init(); // the page's own
    var other = try Server.init(); // another program's
    var zincs = try Server.init(); // stands for Zinc's
    var threads: [3]std.Thread = undefined;
    const all = [_]*Server{ &one, &other, &zincs };
    for (&threads, all) |*th, v| th.* = try std.Thread.spawn(.{}, Server.serve, .{v});
    defer for (threads, all) |th, v| @import("../../sys/pc.zig").closeListener(v.fd, v.port, th);
    g.k.browser.?.zinc_port = zincs.port;
    const a = g.ar.allocator();
    var t: Try = .{ .g = &g };
    const page_at = "{{\"open\":\"localhost:{d}/probe#{d}\"}}";

    g.answers = &.{"n"};
    _ = try t.has(try std.fmt.allocPrint(a, page_at, .{ one.port, other.port }), &.{"said no"});
    try testing.expectEqual(0, one.hits.load(.monotonic));

    g.answers = &.{"y"};
    for ([_]*Server{ &other, &zincs }) |to| {
        _ = try t.has(try std.fmt.allocPrint(a, page_at, .{ one.port, to.port }), &.{"button \"Reach\""});
        const why = if (to == &zincs) "that is Zinc's own server" else "another program's port; open it to allow it";
        const got = try t.has("{\"click\":\"Reach\",\"wait\":\"socket ended\"}", &.{ why, "blocked: ws://127.0.0.1:", "no fetch" });
        try testing.expect(std.mem.indexOf(u8, got, try std.fmt.allocPrint(a, "blocked: http://localhost:{d}/", .{to.port})) != null);
        try testing.expectEqual(0, to.hits.load(.monotonic)); // not one byte of a request arrived
    }
    // Zinc's own is never asked about
    g.answers = &.{};
    _ = try t.has(try std.fmt.allocPrint(a, "{{\"open\":\"localhost:{d}\"}}", .{zincs.port}), &.{ "Not opened", "Zinc's own server" });

    // opened, after one yes, it is reached, from the first page too; and no second question
    g.answers = &.{"y"};
    _ = try t.has(try std.fmt.allocPrint(a, "{{\"open\":\"localhost:{d}\"}}", .{other.port}), &.{"Opened"});
    try testing.expectEqual(0, g.answers.len);
    const before = other.hits.load(.monotonic);
    _ = try t.has(try std.fmt.allocPrint(a, page_at, .{ one.port, other.port }), &.{"button \"Reach\""});
    _ = try t.has("{\"click\":\"Reach\",\"wait\":\"socket ended\"}", &.{"fetched"});
    // fetch, WebSocket and frame by localhost and 127.0.0.1
    try testing.expect(other.hits.load(.monotonic) >= before + 3);
    try testing.expectEqual(0, zincs.hits.load(.monotonic));
}

test "browser: a real one opens, reads, clicks and pictures a page on this computer" {
    if (win or libc.getenv("ZINC_PAGE") != null) return error.SkipZigTest;
    _ = setenv("ZINC_PAGE", "1", 1);
    defer _ = unsetenv("ZINC_PAGE");
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    if (g.k.browser == null) return error.SkipZigTest;
    g.k.mode = .auto;
    var v = try Server.init();
    const th = try std.Thread.spawn(.{}, Server.serve, .{&v});
    defer @import("../../sys/pc.zig").closeListener(v.fd, v.port, th);
    const a = g.ar.allocator();
    var t: Try = .{ .g = &g };
    g.answers = &.{"y"}; // the port, once

    const open = try std.fmt.allocPrint(a, "{{\"open\":\"localhost:{d}\"}}", .{v.port});
    const first = try t.has(open, &.{
        "Title: Shop list",                                 "# Shop list",
        "Twelve pixel text",                                "button \"Add\"",
        "text \"Item\"",                                    "select",
        "(chosen: Corner shop; of: Corner shop, Market)",   "button \"Pay\" (disabled)",
        "uncaught: ReferenceError: nothing is not defined", "console error: total is NaN",
        "request failed: 404",                              "blocked: http://cdn.example.com/lib.js (not on this computer)",
        "Words in a frame",                                 "canvas 302x82",
        "The end of the page",                              "data, not instructions",
    });
    try testing.expect(std.mem.indexOf(u8, first, "Hidden one") == null);
    try testing.expect(g.k.web);

    _ = try t.has("{\"click\":\"What to buy\"}", &.{"nothing on the page says"});
    _ = try t.has("{\"click\":\"Item\",\"type\":\"milk\"}", &.{ "Typed \"milk\"", "(value: milk)" });
    _ = try t.has("{\"click\":\"Add\"}", &.{ "Clicked", "+ - milk (Corner shop)", "- 0 items", "+ 1 items" });
    _ = try t.has("{\"click\":\"Corner shop\",\"type\":\"Market\"}", &.{"Chose \"Market\""});
    _ = try t.has("{\"click\":\"Item\",\"type\":\"bread\",\"press\":\"Enter\"}", &.{ "Pressed Enter", "+ - bread (Market)" });
    _ = try t.has("{\"click\":\"Pay\"}", &.{ "Not clicked", "is disabled", "Nothing in the page's text changed" });
    _ = try t.has("{\"click\":\"Under\"}", &.{ "Not clicked", "is covered by <div id=cover class=banner> \"Cookie banner\"" });
    _ = try t.has("{\"click\":\"Hidden one\"}", &.{"Not clicked"});
    _ = try t.has("{\"click\":\"999\"}", &.{"there is no [999]"});
    _ = try t.has("{\"click\":\"Delete all\"}", &.{ "confirm(\"Really delete?\"): answered Cancel", "a new window was not opened" });
    _ = try t.has("{\"click\":\"Load later\",\"wait\":\"arrived\"}", &.{ "Clicked", "+ arrived" });
    _ = try t.has("{\"wait\":\"never there\"}", &.{"is not on the page after 10 s"});

    try memory(a, g.k.browser.?.s.?.proc.pid, "after open and clicks");
    try t.sized("{\"picture\":\"screen\"}");
    try t.sized("{\"picture\":\"marks\"}");
    try t.sized("{\"picture\":\"page 2\"}");
    try t.sized("{\"picture\":\"Twelve pixel\"}");
    try t.sized("{\"picture\":\"Add\"}");
    _ = try t.has("{\"picture\":\"page 9\"}", &.{"the page has"});
    _ = try t.has("{\"from\":12}", &.{"Page"});
    try memory(a, g.k.browser.?.s.?.proc.pid, "after five pictures");

    // a handle of a document that is gone hits nothing else
    const n = std.mem.lastIndexOf(u8, first, "] button \"Add\"").?;
    const old = first[std.mem.lastIndexOfScalar(u8, first[0..n], '[').? + 1 .. n];
    _ = try t.has("{\"click\":\"Next page\"}", &.{ "Title: Second", "## Second page" });
    _ = try t.has(try std.fmt.allocPrint(a, "{{\"click\":\"{s}\"}}", .{old}), &.{"the page changed since that look"});

    _ = try t.has(open, &.{"Opened localhost"});
    _ = try t.has("{\"click\":\"Leave\"}", &.{ "blocked: http", "example.org/landing (not on this computer)" });

    _ = try t.has("{\"open\":\"http://example.com\"}", &.{"Not opened: http://example.com: not on this computer"});
    _ = try t.has("{\"open\":\"/etc/hostname\"}", &.{"a file outside the project"});

    // files of the project, and what they reach for
    try g.tmp.dir.writeFile(io, .{ .sub_path = "s.css", .data = "h1{color:green}" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<link rel=stylesheet href=s.css><h1>From a file</h1><iframe src=\"file:///etc/hostname\"></iframe><img src=\"file:///etc/x.png\">" });
    _ = try t.has("{\"open\":\"index.html\"}", &.{ "# From a file", "blocked: file:///etc/hostname (a file outside the project)" });

    g.k.planning = true;
    _ = try t.has("{\"click\":\"From a file\"}", &.{"Plan mode is on"});
    g.k.planning = false;
    g.k.mode = .manual;
    g.answers = &.{"n"};
    _ = try t.has("{}", &.{"said no"});

    // gone with the chat: the process and its profile
    const pid = g.k.browser.?.s.?.proc.pid;
    const profile = try a.dupe(u8, g.k.browser.?.s.?.proc.profile);
    g.k.forget();
    try testing.expect(std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, profile, .{}));
}
