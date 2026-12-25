//! One-line explanations of common failures, each with the exact fix. Shared by
//! `zn chat` (auto-start, local load, remote replies), `zn serve` (startup) and
//! the API error bodies (message text only; shapes stay OpenAI/Anthropic standard).
const std = @import("std");
const builtin = @import("builtin");

pub const Gib = 1 << 30;

pub fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / Gib;
}

/// Free RAM in bytes, or null when it cannot be read (no advice then).
pub fn freeRam(io: std.Io) ?u64 {
    var buf: [4096]u8 = undefined;
    const raw = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return null;
    const at = std.mem.indexOf(u8, raw, "MemAvailable:") orelse return null;
    var it = std.mem.tokenizeAny(u8, raw[at + 13 ..], " \t\n");
    const kb = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    return kb * 1024;
}

/// The one-line explanation of `err` (with `detail`, e.g. engine.diag.last, when useful).
/// `dir` is the user's model path: the FileNotFound line goes out unmirrored (never into
/// a telemetry ring); the other lines carry no user text and keep `out` as passed.
pub fn explain(out: *std.Io.Writer, err: anyerror, detail: []const u8, dir: []const u8) !void {
    switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir => {
            // dir is user text (a model path): bypass the ring for this line
            const ours = for ([_][]const u8{ "/models/raw", "/models/zir" }) |e| {
                if (std.mem.endsWith(u8, dir, e)) break true;
            } else false;
            if (ours) try out.writeAll("There is no model yet.\n") else try @import("telemetry.zig").unmirroredPrint(out, "There is no model in {s}{s}\n", .{ dir, detail });
            try out.writeAll("  zn setup    get it, step by step\n  zn pull     only download it (42 GB)\n  zn doctor   check this computer\n");
        },
        error.OutOfMemory => {
            try out.print("not enough memory{s}: free RAM (close other apps), or try `zinc --lite` / `--ram 8` for a smaller footprint; `zn doctor` shows what this machine can hold\n", .{detail});
        },
        error.BindFailed, error.AddressInUse => {
            try out.print("the port is already in use{s}: another `zn serve` (or another program) has it; `zn status` names it, `zn stop` stops ours, or pick another port with --port\n", .{detail});
        },
        error.AccessDenied, error.PermissionDenied => {
            try out.print("permission denied{s}: check the model directory's read permissions (or run from a directory you can read)\n", .{detail});
        },
        error.Interrupted => {
            try out.print("interrupted{s}; nothing was loaded yet\n", .{detail});
        },
        else => {
            const why = if (err == error.ServerDidNotStart) "the server did not start" else @errorName(err);
            const sep = if (detail.len > 0 and detail[0] != ' ' and detail[0] != ':') ": " else "";
            try out.print("could not start: {s}{s}{s}; run `zn doctor` for what to fix\n", .{ why, sep, detail });
        },
    }
}

/// Does `dir` look like a checkpoint/ZIR package (config.json present, or manifest.json)?
pub fn modelPresent(io: std.Io, dir: []const u8) bool {
    for ([_][]const u8{ "/config.json", "/manifest.json" }) |suf| {
        var buf: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}{s}", .{ dir, suf }) catch continue;
        std.Io.Dir.cwd().access(io, p, .{}) catch continue;
        return true;
    }
    return false;
}

fn fileBytes(path: [:0]const u8, a: std.mem.Allocator) ?[]u8 {
    // procfs files stat as size 0: readFileAlloc would return empty, so stream them
    return @import("fsinfo.zig").readAll(std.Io.Threaded.global_single_threaded.io(), a, path, 64 << 20);
}

/// The inode of the listening socket on `port` in /proc/net/tcp text (":1F90" hex port,
/// state 0A; inode is whitespace field 10: sl, local, rem, st, tx:rx, tr, retrnsmt, uid, timeout, inode).
pub fn listenInode(tcp: []const u8, port: u16) ?[]const u8 {
    var hex: [8]u8 = undefined;
    const ph = std.fmt.bufPrint(&hex, ":{X:0>4}", .{port}) catch return null;
    var lines = std.mem.splitScalar(u8, tcp, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, ph) == null) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = it.next();
        _ = it.next();
        _ = it.next();
        const st = it.next() orelse continue;
        if (!std.mem.eql(u8, st, "0A")) continue;
        _ = it.next();
        _ = it.next();
        _ = it.next();
        _ = it.next();
        _ = it.next();
        return it.next();
    }
    return null;
}

/// Who listens on `port`: "pid N (exe)" for the listening socket's owner, else null.
/// Linux: /proc/net/tcp's inode, then a scan of /proc/<pid>/fd for `socket:[inode]` links.
pub fn portOwner(a: std.mem.Allocator, port: u16) ?[]const u8 {
    // v4 and v6 tables: a dual-stack listener on :: shows only in tcp6
    for ([_][:0]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |f| {
        const tcp = fileBytes(f, a) orelse continue;
        const inode = listenInode(tcp, port) orelse continue;
        // a root or other-user owner cannot be read: the port is still taken
        return ownerName(a, inode) orelse "another user's process";
    }
    return null;
}

fn ownerName(a: std.mem.Allocator, inode: []const u8) ?[]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var want_buf: [128]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "socket:[{s}]", .{inode}) catch return null;
    var root = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer root.close(io);
    var iter = root.iterate();
    while (iter.next(io) catch null) |e| {
        const pid = std.fmt.parseInt(i32, e.name, 10) catch continue;
        var db: [64]u8 = undefined;
        const dirp = std.fmt.bufPrint(&db, "/proc/{d}/fd", .{pid}) catch continue;
        var dir = std.Io.Dir.cwd().openDir(io, dirp, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var fit = dir.iterate();
        while (fit.next(io) catch null) |f| {
            var tb: [256]u8 = undefined;
            const tp = std.fmt.bufPrint(&tb, "{s}/{s}", .{ dirp, f.name }) catch continue;
            const z = a.dupe(u8, tp) catch continue;
            const zs = a.allocSentinel(u8, z.len, 0) catch continue;
            @memcpy(zs, z);
            var link: [256]u8 = undefined;
            const n = @import("../sys/pc.zig").c.readlink(zs.ptr, &link, link.len);
            if (n < 0) continue;
            if (std.mem.eql(u8, link[0..@intCast(n)], want)) {
                var pb: [64]u8 = undefined;
                const cp = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
                const cmd = fileBytes(cp, a) orelse return std.fmt.allocPrint(a, "pid {d}", .{pid}) catch return null;
                const first = std.mem.sliceTo(cmd, 0);
                const exe = if (std.mem.lastIndexOfScalar(u8, first, '/')) |s| first[s + 1 ..] else first;
                return std.fmt.allocPrint(a, "pid {d} ({s})", .{ pid, exe }) catch return null;
            }
        }
    }
    return null;
}

/// "Qwen4 did not start: ..." as a sentence, from a server's last word (launch.zig).
pub fn notStarted(a: std.mem.Allocator, who: []const u8, why: []const u8) ![]const u8 {
    const s = std.mem.trimEnd(u8, why, ". \n");
    const no = "not started, "; // (mac_start.zig's)
    if (s.len == 0) return std.fmt.allocPrint(a, "{s} did not start. zn doctor looks for the reason.", .{who});
    return if (std.mem.startsWith(u8, s, no)) std.fmt.allocPrint(a, "{s} did not start, {s}.", .{ who, s[no.len..] }) else std.fmt.allocPrint(a, "{s} did not start: {s}.", .{ who, s });
}

test "why Zinc's model did not start is one sentence" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][2][]const u8{ .{ "", "Q did not start. zn doctor looks for the reason." }, .{ "no room.", "Q did not start: no room." }, .{ "not started, so that your Mac does not swap", "Q did not start, so that your Mac does not swap." } }) |x|
        try std.testing.expectEqualStrings(x[1], try notStarted(ar.allocator(), "Q", x[0]));
}

/// What to type when something else listens where Zinc's server belongs; null: the port is free.
pub fn portTaken(a: std.mem.Allocator, port: u16) ?[]const u8 {
    const who = portOwner(a, port) orelse blk: {
        if (builtin.os.tag == .linux) return null;
        const fd = @import("hclient.zig").connect(port, 2) orelse return null; // (no /proc there)
        _ = @import("../sys/pc.zig").c.close(fd);
        break :blk "another program";
    };
    return takenBy(a, port, who) catch null;
}

fn takenBy(a: std.mem.Allocator, port: u16, who: []const u8) ![]const u8 {
    for ([_][]const u8{ "(zn)", "(zinc)" }) |x| if (std.mem.endsWith(u8, who, x))
        return std.fmt.allocPrint(a, "Zinc's server is there already and does not answer ({s}). zn stop ends it, then try again", .{who[0 .. who.len - x.len - 1]});
    const other: u16 = if (port < 65535) port + 1 else port - 1;
    return std.fmt.allocPrint(a, "port {d} is taken by {s}. Close that, or give Zinc another port: {s}{d}{s} (\"port\" in ~/.zinc/config.json keeps it)", .{
        port,                                                                who,
        if (builtin.os.tag == .windows) "$env:ZINC_PORT=" else "ZINC_PORT=", other,
        if (builtin.os.tag == .windows) "; zinc" else " zinc",
    });
}

test "a port that is taken: what to type, and that it is our own server" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const s = try takenBy(ar.allocator(), 8080, "pid 7 (python3)");
    try std.testing.expect(std.mem.startsWith(u8, s, "port 8080 is taken by pid 7 (python3). Close that, or give Zinc another port: ") and std.mem.indexOf(u8, s, "ZINC_PORT=8081") != null);
    try std.testing.expectEqualStrings("Zinc's server is there already and does not answer (pid 7). zn stop ends it, then try again", try takenBy(ar.allocator(), 8080, "pid 7 (zn)"));
}

/// One line for a failed auto-start: why, and the fix (model/port/RAM named specifically).
pub fn startupFailure(out: *std.Io.Writer, io: std.Io, a: std.mem.Allocator, dir: []const u8, port: u16, err: anyerror, detail: []const u8) !void {
    if (!modelPresent(io, dir)) {
        try explain(out, error.FileNotFound, "", dir);
    } else if (portTaken(a, port)) |s| {
        try out.print("zinc: {s}\n", .{s});
    } else if (err == error.ServerDidNotStart) {
        try out.print("zinc: {s}\n", .{try notStarted(a, "Zinc's server", detail)});
    } else if (err == error.OutOfMemory) {
        try out.print("zinc: could not start (not enough RAM){s}: close other apps or try `zinc --lite`; `zn doctor` shows what fits\n", .{detail});
    } else {
        try explain(out, err, detail, dir);
    }
}

test "listenInode finds the LISTEN socket's inode, skips other states" {
    const tcp =
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ++
        "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 424242 1 0000 100 0 0 10 0\n" ++
        "   1: 0100007F:1F90 0100007F:9C40 01 00000000:00000000 00:00000000 00:00000000  1000        0 999999 1 0000 100 0 0 10 0\n";
    try std.testing.expectEqualStrings("424242", listenInode(tcp, 8080).?);
    try std.testing.expect(listenInode(tcp, 9090) == null);
}

test "a failed autostart reads as a sentence, and a tcp6 LISTEN line is found" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try explain(&aw.writer, error.ServerDidNotStart, "error: boom", "/m");
    try std.testing.expectEqualStrings("could not start: the server did not start: error: boom; run `zn doctor` for what to fix\n", aw.written());
    const tcp6 = "   0: 00000000000000000000000000000000:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 777 1 0000 100 0 0 10 0\n";
    try std.testing.expectEqualStrings("777", listenInode(tcp6, 8080).?);
}

test "explain names the fix for missing model, OOM and bind failures" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try explain(&aw.writer, error.FileNotFound, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "zn setup") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.OutOfMemory, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "--lite") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.BindFailed, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "already in use") != null);
}

test "portOwner names this process for a socket it listens on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // Windows: portOwner reads /proc
    const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    defer _ = std.c.close(fd);
    var addr: std.c.sockaddr.in = .{ .family = std.c.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), std.c.listen(fd, 4));
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getsockname(fd, @ptrCast(&addr), &len));
    const port = std.mem.bigToNative(u16, addr.port);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const who = portOwner(arena.allocator(), port) orelse return error.TestUnexpectedResult;
    var buf: [64]u8 = undefined;
    const mine = try std.fmt.bufPrint(&buf, "pid {d}", .{std.c.getpid()});
    try std.testing.expect(std.mem.startsWith(u8, who, mine));
}

test "explain names the fix for permission, interrupt and other failures" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try explain(&aw.writer, error.AccessDenied, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "permission denied") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.IsDir, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "There is no model in /m") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "zn setup") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.Interrupted, ": (x)", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "interrupted: (x); nothing was loaded yet") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.AddressInUse, "", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "already in use") != null);
    aw.clearRetainingCapacity();
    try explain(&aw.writer, error.SomeNewError, ": detail", "/m");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "could not start: SomeNewError: detail; run `zn doctor`") != null);
}

test "listenInode handles short ports, lowercase hex and early lines" {
    const tcp =
        "  sl  local_address rem_address   st\n" ++
        "   0: 0100007F:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 777 1\n" ++
        "   1: 0100007F:1f90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 888 1\n";
    try std.testing.expectEqualStrings("777", listenInode(tcp, 80).?); // zero-padded to 4 hex digits
    try std.testing.expect(listenInode(tcp, 8080) == null); // /proc hex is uppercase
    try std.testing.expect(listenInode("only one short line\n", 8080) == null);
    try std.testing.expect(listenInode("0100007F:1F90 junk\n", 8080) == null); // no state field
}

test "freeRam parses MemAvailable and refuses garbage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const free = freeRam(std.testing.io) orelse return error.SkipZigTest;
    const gibibytes = gib(free);
    try std.testing.expect(gibibytes >= 0 and gibibytes < 1e6);
    try std.testing.expectEqual(@as(f64, 1), gib(Gib));
    try std.testing.expectEqual(@as(f64, 0), gib(0));
    try std.testing.expectEqual(@as(f64, 2.5), gib(2 * Gib + Gib / 2));
}

test "modelPresent accepts either marker file, and only those" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try std.testing.expect(!modelPresent(io, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "manifest.json", .data = "{}" });
    try std.testing.expect(modelPresent(io, root));
}

test "startupFailure: OOM advice needs a model present" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = "{}" });
    // port 9: nothing listens there (port 0 would substring-match every listener's remote :0000)
    try startupFailure(&aw.writer, std.testing.io, arena.allocator(), root, 9, error.OutOfMemory, " (12 GiB wanted)");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "not enough RAM") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "(12 GiB wanted)") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "zinc --lite") != null);
}

test "startupFailure: missing model is named before anything else" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try startupFailure(&aw.writer, std.testing.io, arena.allocator(), "/nonexistent-zn-dir-xyz", 8080, error.FileNotFound, "");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "zn setup") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "/nonexistent-zn-dir-xyz") != null);
}
