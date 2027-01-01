//! One task with no server running (a chat has chat/begin.zig): start one via launch.ensureServer
//! (main's detached, lock-guarded launcher), keeping chat's progress line and the
//! friendly failure text. launch already prints `zn: starting Zinc … ready
//! in N s` plus the log tail on failure; autostart forwards that to `out`
//! and, on failure, appends startupFailure for the real model dir.
const std = @import("std");
const running = @import("running.zig");
const launch = @import("launch.zig");
const friendly = @import("../../setup/friendly.zig");
const serve_stop_test = @import("serve_stop_test.zig");

pub const Opts = struct {
    /// Test seam passed through to launch.ensureServer (fake binary/port).
    exe_override: ?[]const u8 = null,
    timeout_s: u64 = launch.start_timeout_s,
    poll_ms: u64 = 250,
    why: ?*[]const u8 = null, // it did not come up: launch.zig's
    force: bool = false, // /model qwen force, where a chat has one (launch.zig)
};

/// Ensure a server answers on t.port. Returns true when one is up (already
/// was, or launch started it). On failure `err_out` gets startupFailure for
/// the real model `dir` after launch's log tail.
pub fn ensureServer(io: std.Io, a: std.mem.Allocator, home: []const u8, t: running.Target, dir: []const u8, out: *std.Io.Writer, err_out: *std.Io.Writer, o: Opts) !bool {
    if (o.exe_override == null and !friendly.modelPresent(io, dir)) { // (a server would only say the same)
        if (running.probe(a, t.port) != null) return true;
        try friendly.explain(err_out, error.FileNotFound, "", dir);
        try err_out.flush();
        return false;
    }
    const serve_args = try a.alloc([]const u8, 2);
    serve_args[0] = "--model";
    serve_args[1] = dir;
    // Straight to `out`: live progress, and no fixed buffer to overflow
    // (a WriteFailed mid-launch would skip killing a timed-out server).
    var why: []const u8 = "";
    const ok = try launch.ensureServerOpts(io, a, home, t.port, serve_args, out, .{
        .exe_override = o.exe_override,
        .own = true,
        .timeout_s = o.timeout_s,
        .poll_ms = o.poll_ms,
        .why = &why,
        .force = o.force,
    });
    try out.flush();
    if (ok) return true;
    if (why.len == 0) why = "no reason was reported by its server";
    if (o.why) |p| p.* = why;
    try friendly.startupFailure(err_out, io, a, dir, t.port, error.ServerDidNotStart, why);
    try err_out.flush();
    return false;
}

// Item 7: ephemeral port, kill only our own child by its PID (recorded by the
// fake server in the log dir), reap it, skip when python3 is missing.
const fake_serve_py =
    "import sys,time,json,os\n" ++
    "from http.server import BaseHTTPRequestHandler,HTTPServer\n" ++
    "port=int(sys.argv[sys.argv.index('--port')+1]) if '--port' in sys.argv else 0\n" ++
    "pidfile=[a for a in sys.argv if a.endswith('/fake.pid')]\n" ++
    "open(pidfile[0],'w').write(str(os.getpid())) if pidfile else None\n" ++
    "print('zn: loading model 50%',flush=True)\n" ++
    "class H(BaseHTTPRequestHandler):\n" ++
    " def do_GET(self):\n" ++
    "  b=json.dumps({'status':'ok','engine':'zinc','model':'fake','model_loaded':True,'tensors':0,'pid':0,'uptime_s':0}).encode()\n" ++
    "  self.send_response(200);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(b)));self.end_headers();self.wfile.write(b)\n" ++
    " def log_message(self,*a): pass\n" ++
    "HTTPServer(('127.0.0.1',port),H).serve_forever()\n";

test "auto-start with a fake server: ephemeral port, own PID reaped, skip without python3" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no fork/kill
    const io = std.testing.io;
    std.Io.Dir.cwd().access(io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, "models");
    try tmp.dir.writeFile(io, .{ .sub_path = "models/config.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_serve.py", .data = fake_serve_py });
    const data = try std.fmt.allocPrint(a, "{s}/.zinc", .{root});
    const home = root;
    const port = try serve_stop_test.freePort();
    const pid_path = try std.fmt.allocPrint(a, "{s}/fake.pid", .{root});
    const wrapper = try std.fmt.allocPrint(a, "#!/bin/sh\nexec python3 \"{s}/fake_serve.py\" \"$@\" \"{s}\"\n", .{ root, pid_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_zn", .data = wrapper });
    {
        const f = try std.fmt.allocPrint(a, "{s}/fake_zn", .{root});
        const zf = try a.allocSentinel(u8, f.len, 0);
        @memcpy(zf, f);
        _ = std.c.chmod(zf.ptr, 0o755);
    }
    const bin = try std.fmt.allocPrint(a, "{s}/fake_zn", .{root});
    const t: running.Target = .{ .data = data, .unit = "/nonexistent", .port = port };
    var child_pid: std.c.pid_t = 0;
    defer if (child_pid > 0) {
        _ = std.c.kill(child_pid, std.c.SIG.TERM);
        // launch's ensureServer reaped its immediate child (the wrapper's
        // exec'd python is that child); reap here if it is still ours.
        var status: c_int = 0;
        _ = std.c.waitpid(child_pid, &status, 0);
    };
    var outw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer outw.deinit();
    var errw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer errw.deinit();
    const ok = try ensureServer(io, a, home, t, try std.fmt.allocPrint(a, "{s}/models", .{root}), &outw.writer, &errw.writer, .{ .exe_override = bin, .timeout_s = 20, .poll_ms = 100 });
    try std.testing.expect(ok);
    try std.testing.expect(std.mem.indexOf(u8, outw.written(), "ready in") != null);
    // the fake recorded its own pid; that is the only pid we may signal
    const pid_text = tmp.dir.readFileAlloc(io, "fake.pid", a, .limited(64)) catch "";
    child_pid = std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, pid_text, " \t\r\n"), 10) catch 0;
    try std.testing.expect(child_pid > 0);
    _ = std.c.kill(child_pid, std.c.SIG.TERM);
    var status: c_int = 0;
    _ = std.c.waitpid(child_pid, &status, 0);
    child_pid = 0;
    // a second call finds it already running would need the server alive;
    // instead: after reap, probe is null
    try std.testing.expect(running.probe(a, port) == null);
}

test "auto-start failure names the missing model dir, not the data dir" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const home = root;
    try tmp.dir.createDirPath(io, ".zinc");
    const model_dir = try std.fmt.allocPrint(a, "{s}/no-model-here", .{root});
    const port = try serve_stop_test.freePort();
    const t: running.Target = .{ .data = try std.fmt.allocPrint(a, "{s}/.zinc", .{root}), .unit = "/nonexistent", .port = port };
    var outw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer outw.deinit();
    var errw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer errw.deinit();
    const ok = try ensureServer(io, a, home, t, model_dir, &outw.writer, &errw.writer, .{ .exe_override = "/bin/false", .timeout_s = 10, .poll_ms = 100 });
    try std.testing.expect(!ok);
    const said = try std.mem.concat(a, u8, &.{ outw.written(), errw.written() });
    try std.testing.expect(std.mem.indexOf(u8, said, "no-model-here") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "zn setup") != null);
}

test "auto-start failure says why: the exit code and the server log's last line, guard numbers included" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, ".zinc");
    try tmp.dir.createDirPath(io, "models");
    try tmp.dir.writeFile(io, .{ .sub_path = "models/config.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_zn", .data = "#!/bin/sh\necho 'zn serve: --ram 2.0 GB is below the 4.1 GB the engine needs to run'\nexit 7\n" });
    {
        const f = try std.fmt.allocPrint(a, "{s}/fake_zn", .{root});
        const zf = try a.allocSentinel(u8, f.len, 0);
        @memcpy(zf, f);
        _ = std.c.chmod(zf.ptr, 0o755);
    }
    const bin = try std.fmt.allocPrint(a, "{s}/fake_zn", .{root});
    const port = try serve_stop_test.freePort();
    var outw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer outw.deinit();
    var errw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer errw.deinit();
    var why: []const u8 = "";
    const ok = try ensureServer(io, a, root, .{ .data = try std.fmt.allocPrint(a, "{s}/.zinc", .{root}), .unit = "/nonexistent", .port = port }, try std.fmt.allocPrint(a, "{s}/models", .{root}), &outw.writer, &errw.writer, .{ .exe_override = bin, .timeout_s = 10, .poll_ms = 100, .why = &why });
    try std.testing.expect(!ok);
    try std.testing.expect(std.mem.indexOf(u8, why, "exited 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, "--ram 2.0 GB is below the 4.1 GB") != null);
    const said = try std.mem.concat(a, u8, &.{ outw.written(), errw.written() });
    try std.testing.expect(std.mem.indexOf(u8, said, "exited 7") != null and std.mem.indexOf(u8, said, "serve.log") != null);
}

test "auto-start: a port that another program has is told at once, and nothing is started" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (as above)
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const libc = @import("../../../operating_systems/pc.zig").c;
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    var sa: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expect(libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(fd, 16) == 0);
    var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
    try std.testing.expectEqual(0, libc.getsockname(fd, @ptrCast(&sa), &len));
    const T = struct {
        var over: std.atomic.Value(bool) = .init(false);
        fn hangsUp(x: libc.fd_t) void { // (some other program: it says nothing that is Zinc's)
            while (!over.load(.acquire)) {
                const c = libc.accept(x, null, null);
                if (c < 0) return;
                _ = libc.close(c);
            }
        }
    };
    T.over.store(false, .release);
    const port = std.mem.bigToNative(u16, sa.port);
    const th = try std.Thread.spawn(.{}, T.hangsUp, .{fd});
    defer @import("../../../operating_systems/pc.zig").closeListener(fd, port, th);
    defer T.over.store(true, .release);
    var outw: std.Io.Writer.Allocating = .init(a);
    var errw: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    try std.testing.expect(!try ensureServer(io, a, root, .{ .data = try std.fmt.allocPrint(a, "{s}/.zinc", .{root}), .unit = "/nonexistent", .port = port }, root, &outw.writer, &errw.writer, .{ .exe_override = "/bin/false", .timeout_s = 10, .poll_ms = 100, .why = &why }));
    try std.testing.expect(std.mem.indexOf(u8, why, "is taken by") != null and std.mem.indexOf(u8, why, "ZINC_PORT=") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zinc/serve.log", .{}));
}
