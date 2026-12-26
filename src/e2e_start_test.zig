//! `zinc` with no server there, as a user starts it: who starts one, and what is said when it
//! cannot be. The real program and the tiny model, HOME in a temp folder.
const std = @import("std");
const zinc = @import("zinc");
const zn_exe = @import("zn_exe").zn_exe;
const e2e = @import("e2e_test.zig");
const libc = zinc.libc;
const t = std.testing;
const win = @import("builtin").os.tag == .windows;

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const Box = struct {
    ar: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    port: u16,
    env: std.process.Environ.Map,
    exe: []const u8, // (the program stands in the project's folder)

    fn init(b: *Box, model: bool) !void {
        b.ar = .init(t.allocator);
        const a = b.ar.allocator();
        b.tmp = t.tmpDir(.{});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        b.root = try a.dupe(u8, buf[0..try b.tmp.dir.realPath(t.io, &buf)]);
        try b.tmp.dir.createDirPath(t.io, "home/.zinc/models");
        try b.tmp.dir.createDirPath(t.io, "project");
        if (model) try b.tmp.dir.rename(std.fs.path.basename(try e2e.modelDir(t.io, a, b.root)), b.tmp.dir, "home/.zinc/models/raw", t.io);
        b.port = try e2e.freePort();
        b.exe = try std.Io.Dir.cwd().realPathFileAlloc(t.io, zn_exe, a);
        b.env = .init(a);
        try b.env.put("HOME", try std.fmt.allocPrint(a, "{s}/home", .{b.root}));
        try b.env.put("PATH", "/usr/bin:/bin");
        try b.env.put("TERM", "xterm-256color");
        try b.env.put("ZINC_PORT", try std.fmt.allocPrint(a, "{d}", .{b.port}));
        // (a card that is hidden from the tests stays hidden)
        for ([_][:0]const u8{ "CUDA_VISIBLE_DEVICES", "VK_DRIVER_FILES", "VK_ICD_FILENAMES", "ZINC_GPU" }) |k| if (std.c.getenv(k)) |v| try b.env.put(k, std.mem.span(v));
    }

    /// The server outlives who started it: it is ended here.
    fn deinit(b: *Box) void {
        var none: std.Io.Writer.Allocating = .init(b.ar.allocator());
        if (b.up()) _ = zinc.ctl.stop(t.io, b.ar.allocator(), .{ .port = b.port, .data = "/nonexistent", .unit = "/nonexistent/zn.service" }, 30, &none.writer) catch 0;
        b.tmp.cleanup();
        b.ar.deinit();
    }

    fn up(b: *Box) bool {
        return zinc.running.probe(b.ar.allocator(), b.port) != null;
    }

    fn run(b: *Box, args: []const []const u8) !struct { code: u8, out: []const u8, err: []const u8 } {
        const a = b.ar.allocator();
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ b.exe, "chat" }, args });
        const r = try std.process.run(a, t.io, .{ .argv = argv, .environ_map = &b.env, .cwd = .{ .path = try std.fmt.allocPrint(a, "{s}/project", .{b.root}) }, .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } } });
        return .{ .code = if (r.term == .exited) r.term.exited else 255, .out = r.stdout, .err = r.stderr };
    }

    fn listen(b: *Box) !std.c.fd_t {
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, b.port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0 or std.c.listen(fd, 16) != 0) return error.BindFailed;
        return fd;
    }
};

fn has(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) != null) return;
    std.debug.print("not there: {s}\nin:\n{s}\n", .{ needle, hay });
    return error.TestExpectedText;
}

test "start: serve reads ZINC_TRUNK_FILE, and does not come up without the file it names" {
    var b: Box = undefined;
    try b.init(true);
    defer b.deinit();
    const a = b.ar.allocator();
    const home = try std.fmt.allocPrint(a, "{s}/home", .{b.root});
    const file = try std.fmt.allocPrint(a, "{s}/t.zt", .{home});
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = "home/t.zt", .data = "not a trunk file" });
    try b.env.put("ZINC_TRUNK_FILE", file);
    const r = try std.process.run(a, t.io, .{ .argv = &.{ b.exe, "serve", "--model", try std.fmt.allocPrint(a, "{s}/.zinc/models/raw", .{home}), "--port", try std.fmt.allocPrint(a, "{d}", .{b.port}), "--gpu", "off", "--threads", "1" }, .environ_map = &b.env, .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } } });
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout, r.stderr });
    try t.expect(r.term == .exited and r.term.exited != 0);
    try has(try std.mem.concat(a, u8, &.{ r.stdout, r.stderr }), "cannot use the trunk file");
}

test "start: zinc -p with no server starts one, which stays for the next" {
    if (win) return error.SkipZigTest; // (the server is ended with a signal)
    var b: Box = undefined;
    try b.init(true);
    defer b.deinit();
    const r = try b.run(&.{ "-p", "hello", "--timeout", "20" });
    errdefer std.debug.print("code {d}\n{s}\n{s}\n", .{ r.code, r.out, r.err });
    try has(r.err, "starting Zinc's server");
    try t.expect(b.up());
    // (a chat of the project, with Zinc's tools, is kept by the program; one of the server's own is not)
    try b.tmp.dir.access(t.io, "home/.zinc/conversations", .{});
}

test "start: a port that somebody else has is said before the model is loaded, with what to type" {
    if (win) return error.SkipZigTest; // (as above)
    var b: Box = undefined;
    try b.init(true);
    defer b.deinit();
    const fd = try b.listen();
    defer _ = libc.close(fd);
    const r = try b.run(&.{ "-p", "hello" });
    errdefer std.debug.print("code {d}\n{s}\n{s}\n", .{ r.code, r.out, r.err });
    try t.expectEqual(@as(u8, 2), r.code);
    try has(r.err, "is taken by");
    try has(r.err, "ZINC_PORT=");
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "is taken by")); // said once
    try t.expectError(error.FileNotFound, b.tmp.dir.access(t.io, "home/.zinc/serve.log", .{}));
}

/// `zinc` in a terminal of 100 columns; `out` grows with what it writes there.
const Term = struct {
    m: std.c.fd_t,
    child: std.process.Child,
    out: std.ArrayList(u8) = .empty,

    fn open(b: *Box, args: []const []const u8) !Term {
        const a = b.ar.allocator();
        const m = posix_openpt(@bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }));
        if (m < 0) return error.SkipZigTest;
        if (grantpt(m) != 0 or unlockpt(m) != 0) return error.SkipZigTest;
        const s = std.c.open(ptsname(m) orelse return error.SkipZigTest, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        if (s < 0) return error.SkipZigTest;
        defer _ = std.c.close(s);
        const ws: std.posix.winsize = .{ .row = 30, .col = 100, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(s, @bitCast(@as(c_uint, if (@hasDecl(std.c.T, "IOCSWINSZ")) std.c.T.IOCSWINSZ else 0x80087467)), &ws);
        const f: std.Io.File = .{ .handle = s, .flags = .{ .nonblocking = false } };
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ b.exe, "chat" }, args });
        return .{ .m = m, .child = try std.process.spawn(t.io, .{ .argv = argv, .environ_map = &b.env, .cwd = .{ .path = try std.fmt.allocPrint(a, "{s}/project", .{b.root}) }, .stdin = .{ .file = f }, .stdout = .{ .file = f }, .stderr = .{ .file = f } }) };
    }
    fn close(x: *Term, a: std.mem.Allocator) void {
        x.child.kill(t.io);
        _ = std.c.close(x.m);
        x.out.deinit(a);
    }
    fn waits(x: *Term, a: std.mem.Allocator, what: []const u8, secs: i64) !void {
        const end = std.Io.Clock.awake.now(t.io).toSeconds() + secs; // (what moves on the screen comes in many pieces)
        while (std.Io.Clock.awake.now(t.io).toSeconds() < end) {
            var p = [_]std.posix.pollfd{.{ .fd = x.m, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&p, 50) catch 0) == 0) continue;
            var buf: [4096]u8 = undefined;
            const n = std.c.read(x.m, &buf, buf.len);
            if (n <= 0) break;
            try x.out.appendSlice(a, buf[0..@intCast(n)]);
            if (std.mem.indexOf(u8, x.out.items, what) != null) return;
        }
        std.debug.print("never there: {s}\nin:\n{s}\n", .{ what, x.out.items });
        return error.TestExpectedText;
    }
};

test "start: a chat opens when the server cannot start, and says why" {
    if (win) return error.SkipZigTest; // (as above)
    var b: Box = undefined;
    try b.init(true);
    defer b.deinit();
    const fd = try b.listen();
    defer _ = libc.close(fd);
    const a = b.ar.allocator();
    var x = try Term.open(&b, &.{});
    defer x.close(a);
    try x.waits(a, "/model", 30); // (behind the reason: the port, or before that too little memory. One word: the screen moves the cursor between them)
}
