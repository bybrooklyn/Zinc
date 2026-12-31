//! How programs are started on Windows. Zig's std looks for a program that has only a name in the
//! folder it stands in first, as Windows always did, and that folder is the project: a `git.exe` or
//! `node.cmd` that came with somebody's repository would run with the user's rights, before
//! anybody was asked. Here a name is looked up on PATH alone, for every program Zinc starts. Those that talk
//! to nobody get no console either: no window pops up, and none of them sets ours up anew.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Allocator = std.mem.Allocator;

var inner: std.Io = undefined;
var table: std.Io.VTable = undefined;

/// `io`, with the look-up on PATH for all that is started through it. Once, at the start.
pub fn guard(io: std.Io) std.Io {
    if (!win) return io;
    inner = io;
    table = io.vtable.*;
    table.processSpawn = spawn;
    return .{ .userdata = io.userdata, .vtable = &table };
}

fn spawn(data: ?*anyopaque, o_: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    var o = o_;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (o.exe == .detect and o.argv.len > 0 and bare(o.argv[0])) {
        const argv = a.dupe([]const u8, o.argv) catch return error.OutOfMemory;
        argv[0] = (find(a, inner, env("PATH"), env("PATHEXT"), o.argv[0]) catch return error.OutOfMemory) orelse return error.FileNotFound;
        o.argv = argv;
    }
    if (o.stdin != .inherit and o.stdout != .inherit and o.stderr != .inherit) o.create_no_window = true;
    return inner.vtable.processSpawn(data, o);
}

fn env(name: [*:0]const u8) []const u8 {
    return std.mem.span(@import("../pc.zig").c.getenv(name) orelse "");
}

/// A name and no path: "git", "notepad.exe".
fn bare(s: []const u8) bool {
    return s.len > 0 and std.mem.indexOfAny(u8, s, "/\\:") == null;
}

/// The program's full path. Entries of PATH that are no full path (".", "bin") do not count.
fn find(a: Allocator, io: std.Io, path: []const u8, exts: []const u8, name: []const u8) !?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path, ';');
    while (dirs.next()) |d_| {
        const d = std.mem.trim(u8, d_, " \"");
        if (d.len < 3 or !std.fs.path.isAbsoluteWindows(d) or (d[1] != ':' and !std.mem.startsWith(u8, d, "\\\\"))) continue;
        const sep = if (d[d.len - 1] == '\\' or d[d.len - 1] == '/') "" else "\\";
        // "tsc" is mostly a script for sh there, and tsc.cmd beside it the one for Windows
        if (std.fs.path.extension(name).len > 0) if (try there(io, try std.mem.concat(a, u8, &.{ d, sep, name }))) |p| return p;
        var e = std.mem.tokenizeScalar(u8, if (exts.len > 0) exts else ".COM;.EXE;.BAT;.CMD", ';');
        while (e.next()) |x| {
            const end = for ([_][]const u8{ ".com", ".exe", ".bat", ".cmd" }) |can| {
                if (std.ascii.eqlIgnoreCase(x, can)) break can;
            } else continue;
            if (try there(io, try std.mem.concat(a, u8, &.{ d, sep, name, end }))) |p| return p;
        }
    }
    return null;
}

fn there(io: std.Io, p: []const u8) !?[]const u8 {
    const st = std.Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch return null;
    return if (st.kind == .directory) null else p; // (the Store's own programs are links of a kind that only Windows follows)
}

test "windows programs: by name on PATH alone, never from the folder one stands in" {
    for ([_][]const u8{ "git", "notepad.exe" }) |s| try std.testing.expect(bare(s));
    for ([_][]const u8{ "", ".\\git", "C:git", "/usr/bin/git", "a/b" }) |s| try std.testing.expect(!bare(s));
    if (!win) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.dir.createDirPath(io, "on path/zinctry.exe");
    try t.dir.createDirPath(io, "project");
    for ([_][]const u8{ "project/zinctry.cmd", "on path/zinctry", "on path/zinctry.cmd", "on path/zincother.exe" }) |f| try t.dir.writeFile(io, .{ .sub_path = f, .data = "@echo off\r\necho %~dp0\r\n" });
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const project = try std.fs.path.join(a, &.{ top, "project" });
    const dir = try std.fs.path.join(a, &.{ top, "on path" });
    const path = try std.mem.concat(a, u8, &.{ ".;project;\"", dir, "\"" });
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ dir, "\\zinctry.cmd" }), (try find(a, io, path, ".COM;.EXE;.CMD;.JS", "zinctry")).?);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ dir, "\\zincother.exe" }), (try find(a, io, path, "", "zincother.exe")).?);
    try std.testing.expect(try find(a, io, path, "", "zincnone") == null);
    // what stands in the project is not started, and the one of the system is
    const g = guard(io);
    try std.testing.expectError(error.FileNotFound, std.process.run(a, g, .{ .argv = &.{"zinctry"}, .cwd = .{ .path = project } }));
    const r = try std.process.run(a, g, .{ .argv = &.{ "cmd", "/c", "echo hi" }, .cwd = .{ .path = project } });
    try std.testing.expectEqualStrings("hi", std.mem.trim(u8, r.stdout, "\r\n "));
}
