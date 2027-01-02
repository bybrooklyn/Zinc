//! `/restart` in a real terminal (a pty) with the built program: a fake model server on
//! 127.0.0.1 streams slowly, a background job runs, a message waits, and /restart is typed
//! mid-reply. It must take over at once (the stream stops there, not at its end), exec in
//! the same process, and carry the job, the queued message and the reply across; the
//! terminal is raw while the chat runs and back to normal when it leaves.
const std = @import("std");
const zinc = @import("zinc");
const zn_exe = @import("zn_exe").zn_exe;
const e2e = @import("e2e_test.zig");
const libc = zinc.libc;
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

// A fake Zinc server: /props and /health like the real one, replies scripted by a state
// file. STARTJOB: one run_command call, in the background. Next: a slow stream (300
// chunks, 0.15 s apart). Then: a fast answer for the resumed reply, one for the queued
// message, generic ones after. Read-ahead requests (zinc_read_ahead) are answered empty
// and do not move the state.
const script =
    \\import json, os, sys, time
    \\from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    \\STATE = sys.argv[2]
    \\def get():
    \\    try: return open(STATE).read().strip()
    \\    except: return "0"
    \\def set(s): open(STATE, "w").write(s)
    \\def sse(w, o):
    \\    w.write(("data: " + json.dumps(o) + "\n\n").encode()); w.flush()
    \\def delta(content=None, tc=None, finish=None):
    \\    d = {"role": "assistant"}
    \\    if content is not None: d["content"] = content
    \\    if tc is not None: d["tool_calls"] = tc
    \\    return {"choices": [{"index": 0, "delta": d, "finish_reason": finish}]}
    \\def done(w):
    \\    sse(w, delta(content="", finish="stop")); w.write(b"data: [DONE]\n\n"); w.flush()
    \\class H(BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.0"
    \\    def log_message(self, *a): pass
    \\    def out(self, code, body):
    \\        b = body.encode()
    \\        self.send_response(code); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    \\    def do_GET(self):
    \\        if self.path == "/props":
    \\            self.out(200, json.dumps({"model_path": "/m", "total_slots": 2, "default_generation_settings": {"n_ctx": 70000, "card_ctx": 0, "params": {"temperature": 0.6, "top_p": 0.95, "top_k": 20}}}))
    \\        else:
    \\            self.out(200, json.dumps({"engine": "zinc", "status": "ok"}))
    \\    def do_POST(self):
    \\        n = int(self.headers.get("Content-Length") or 0)
    \\        body = self.rfile.read(n).decode("utf-8", "ignore") if n else ""
    \\        st = get()
    \\        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
    \\        w = self.wfile
    \\        try:
    \\            if "zinc_read_ahead" in body:
    \\                done(w)
    \\            elif st == "0" and "STARTJOB" in body:
    \\                set("1")
    \\                args = json.dumps({"command": "sleep 6; echo JOBOUT", "background": True})
    \\                sse(w, delta(tc=[{"index": 0, "id": "call_1", "type": "function", "function": {"name": "run_command", "arguments": args}}]))
    \\                sse(w, delta(tc=[], finish="tool_calls")); w.write(b"data: [DONE]\n\n"); w.flush()
    \\            elif st == "1":
    \\                set("2")
    \\                for i in range(300):
    \\                    sse(w, delta(content="slowpart%d " % i)); time.sleep(0.15)
    \\                done(w)
    \\            elif st == "2":
    \\                set("3")
    \\                sse(w, delta(content="RESUMEDANSWER done")); done(w)
    \\            elif st == "3" and "QUEUEDTEXT" in body:
    \\                set("4")
    \\                sse(w, delta(content="QUEUEDANSWER")); done(w)
    \\            else:
    \\                sse(w, delta(content="GENERICANSWER")); done(w)
    \\        except (BrokenPipeError, ConnectionResetError):
    \\            pass
    \\ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
    \\
;

/// What the terminal was sent, without its escape sequences: words split by style codes
/// read whole again.
fn cleaned(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] != 0x1b) {
            try out.append(a, bytes[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= bytes.len) break;
        switch (bytes[i]) {
            '[' => {
                i += 1;
                while (i < bytes.len) {
                    const c = bytes[i];
                    i += 1;
                    if (c >= 0x40 and c <= 0x7e) break;
                }
            },
            ']' => {
                i += 1;
                while (i < bytes.len) : (i += 1) {
                    if (bytes[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            },
            '(', ')', '#' => i = @min(i + 2, bytes.len),
            else => i += 1,
        }
    }
    return out.toOwnedSlice(a);
}

test "restart: typed mid-reply in a terminal, it takes over at once and goes on in the same process" {
    if (win) return error.SkipZigTest; // (no pty, no execve over a chat)
    std.Io.Dir.cwd().access(io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    try tmp.dir.createDirPath(io, "home/.zinc");
    try tmp.dir.createDirPath(io, "home/.config");
    try tmp.dir.createDirPath(io, "proj");
    const port = try e2e.freePort();
    const ps = try std.fmt.allocPrint(a, "{d}", .{port});
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zinc/settings.json", .data = "{\"chat\":{\"remote\":\"off\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "server.py", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    // the program as it stands, and the "new" one renamed over it at restart time
    const built = try std.Io.Dir.cwd().realPathFileAlloc(io, zn_exe, a);
    try std.Io.Dir.cwd().copyFile(built, tmp.dir, "zn", io, .{ .permissions = .fromMode(0o755) });
    try std.Io.Dir.cwd().copyFile(built, tmp.dir, "zn.new", io, .{ .permissions = .fromMode(0o755) });
    const exe = try std.fmt.allocPrint(a, "{s}/zn", .{root});
    // the fake server
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try std.fmt.allocPrint(a, "{s}/home", .{root}));
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("TERM", "xterm-256color");
    try env.put("ZINC_PORT", ps);
    try env.put("ZINC_NO_LITE", "1");
    try env.put("XDG_CONFIG_HOME", try std.fmt.allocPrint(a, "{s}/home/.config", .{root}));
    try zinc.child.mark(&env); // it dies with the test runner
    const slog = try tmp.dir.createFile(io, "server.log", .{});
    defer slog.close(io);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/python3", try std.fmt.allocPrint(a, "{s}/server.py", .{root}), ps, try std.fmt.allocPrint(a, "{s}/state", .{root}) },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = slog },
        .stderr = .{ .file = slog },
    });
    defer server.kill(io);
    for (0..300) |_| {
        if (zinc.running.probe(a, port) != null) break;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    } else return error.ServerDidNotStart;
    // the chat's terminal
    const m = posix_openpt(@bitCast(libc.O{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }));
    if (m < 0) return error.SkipZigTest;
    defer _ = libc.close(m);
    if (grantpt(m) != 0 or unlockpt(m) != 0) return error.SkipZigTest;
    const s = std.c.open(ptsname(m) orelse return error.SkipZigTest, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
    if (s < 0) return error.SkipZigTest;
    defer _ = libc.close(s);
    const ws: std.posix.winsize = .{ .row = 40, .col = 120, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(s, @bitCast(@as(c_uint, if (@hasDecl(std.c.T, "IOCSWINSZ")) std.c.T.IOCSWINSZ else 0x80087467)), &ws);
    const saved = try zinc.shutdown.tcget(s); // the terminal as it was, to be restored at the end
    const f: std.Io.File = .{ .handle = s, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "chat", "--whole-machine" }, // (--whole-machine: commands need no sandbox namespaces here)
        .environ_map = &env,
        .cwd = .{ .path = try std.fmt.allocPrint(a, "{s}/proj", .{root}) },
        .stdin = .{ .file = f },
        .stdout = .{ .file = f },
        .stderr = .{ .file = f },
    });
    var done_child = false;
    defer if (!done_child) child.kill(io);
    const pid = child.id.?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const Reader = struct {
        fn run(x: *@This()) void {
            var b: [4096]u8 = undefined;
            while (true) {
                var p = [_]std.posix.pollfd{.{ .fd = x.m, .events = std.posix.POLL.IN, .revents = 0 }};
                if ((std.posix.poll(&p, 100) catch 0) == 0) {
                    if (x.over.load(.acquire)) return;
                    continue;
                }
                const n = std.c.read(x.m, &b, b.len);
                if (n <= 0) return;
                x.mu.lockUncancelable(io);
                x.out.appendSlice(x.gpa, b[0..@intCast(n)]) catch {};
                x.mu.unlock(io);
            }
        }
        m: std.c.fd_t,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        mu: *std.Io.Mutex,
        over: *std.atomic.Value(bool),
    };
    var mu: std.Io.Mutex = .init;
    var over: std.atomic.Value(bool) = .init(false);
    var rd: Reader = .{ .m = m, .gpa = a, .out = &out, .mu = &mu, .over = &over };
    const rth = try std.Thread.spawn(.{}, Reader.run, .{&rd});
    defer {
        over.store(true, .release);
        rth.join();
    }
    const sees = struct {
        fn go(x: *std.ArrayList(u8), m_: *std.Io.Mutex, needle: []const u8) !bool {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            m_.lockUncancelable(io);
            defer m_.unlock(io);
            const text = try cleaned(arena.allocator(), x.items);
            return std.mem.indexOf(u8, text, needle) != null;
        }
    }.go;
    const waits = struct {
        fn go(x: *std.ArrayList(u8), m_: *std.Io.Mutex, needle: []const u8, secs: i64) !void {
            const end = std.Io.Clock.awake.now(io).toSeconds() + secs;
            while (std.Io.Clock.awake.now(io).toSeconds() < end) {
                if (try sees(x, m_, needle)) return;
                try std.Io.sleep(io, .fromMilliseconds(100), .awake);
            }
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            m_.lockUncancelable(io);
            defer m_.unlock(io);
            std.debug.print("never there: {s}\nin:\n{s}\n", .{ needle, try cleaned(arena.allocator(), x.items) });
            return error.TestExpectedText;
        }
    }.go;
    const say = struct {
        fn go(fd: std.c.fd_t, text: []const u8) void {
            _ = std.c.write(fd, text.ptr, text.len);
        }
    }.go;
    errdefer {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        std.debug.print("chat said:\n{s}\n", .{cleaned(arena.allocator(), out.items) catch "?"});
    }
    try waits(&out, &mu, "Ask for a change", 30);
    say(m, "/yolo\r");
    try std.Io.sleep(io, .fromMilliseconds(500), .awake);
    say(m, "STARTJOB please\r");
    try waits(&out, &mu, "slowpart3", 30); // (the slow stream is running; the job with it)
    say(m, "QUEUEDTEXT hello\r"); // (waits behind the reply)
    try std.Io.sleep(io, .fromMilliseconds(400), .awake);
    try tmp.dir.rename("zn.new", tmp.dir, "zn", io); // (the new program is on disk now)
    const took = std.Io.Clock.awake.now(io);
    say(m, "/restart\r");
    try waits(&out, &mu, "RESUMEDANSWER", 30); // (taken over and resumed, not waited out)
    try t.expect(took.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 20_000);
    try t.expect(libc.kill(pid, @fromBackingInt(0)) == 0); // (the same process, exec'd over itself)
    try waits(&out, &mu, "QUEUEDANSWER", 30); // (what waited was kept, and answered)
    try waits(&out, &mu, "JOBOUT", 30); // (the background job's end, told after the restart)
    say(m, "/jobs\r");
    try waits(&out, &mu, "job 1", 15); // (still tracked)
    const raw = try zinc.shutdown.tcget(m);
    try t.expect(!raw.lflag.ICANON and !raw.lflag.ECHO); // (the terminal is the chat's again)
    say(m, "/exit\r");
    const term = try child.wait(io);
    done_child = true;
    try t.expect(term == .exited and term.exited == 0);
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    const back = try zinc.shutdown.tcget(m);
    try t.expectEqual(saved.iflag, back.iflag);
    try t.expectEqual(saved.oflag, back.oflag);
    try t.expectEqual(saved.cflag, back.cflag);
    try t.expectEqual(saved.lflag, back.lflag);
    try t.expectEqualSlices(u8, &saved.cc, &back.cc);
}
