//! Owner-only files and directories for what holds prompts (transcripts, uploads, captures).
//! New ones are 0700/0600, and existing ones are tightened to it here: a hand-made or older
//! 0755 data dir does not stay readable by every user of the computer just because it
//! already existed when a chat (not only `zn serve`) next touches it.
const std = @import("std");

const win = @import("builtin").os.tag == .windows;
pub const file_perm: std.Io.File.Permissions = if (win) .default_file else .fromMode(0o600);
const dir_perm: std.Io.File.Permissions = if (win) .default_dir else .fromMode(0o700);

pub fn dirPath(io: std.Io, d: []const u8) !void {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, d, dir_perm) catch |e| {
        // a link that leads to a folder is a folder (a data folder that was moved and linked)
        if (e != error.NotDir) return e;
        const st = std.Io.Dir.cwd().statFile(io, d, .{}) catch return e;
        if (st.kind != .directory) return e;
    };
    if (!win) std.Io.Dir.cwd().setFilePermissions(io, d, dir_perm, .{}) catch {};
}

/// A file, written 0600; an existing loose one is tightened as it is rewritten.
pub fn write(io: std.Io, p: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data, .flags = .{ .permissions = file_perm } });
    if (!win) std.Io.Dir.cwd().setFilePermissions(io, p, file_perm, .{}) catch {};
}

/// `data` to `p` by a new 0600 temp file and a rename: a rewrite leaves it 0600 too.
pub fn replace(io: std.Io, p: []const u8, data: []const u8) !void {
    var tb: [1100]u8 = undefined;
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const tmp = try std.fmt.bufPrint(&tb, "{s}.{x}.tmp", .{ p, std.mem.readInt(u32, &rnd, .little) });
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true, .permissions = file_perm } }) catch |e| {
        if (e != error.PathAlreadyExists) cwd.deleteFile(io, tmp) catch {};
        return e;
    };
    cwd.rename(tmp, cwd, p, io) catch |e| {
        cwd.deleteFile(io, tmp) catch {};
        return e;
    };
}

test "private: new dirs 0700, new files 0600, and existing loose ones tightened" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const old = try std.fmt.allocPrint(std.testing.allocator, "{s}/old", .{base});
    defer std.testing.allocator.free(old);
    try tmp.dir.createDirPath(io, "old"); // made with the default mode
    const sub = try std.fmt.allocPrint(std.testing.allocator, "{s}/new/deep", .{old});
    defer std.testing.allocator.free(sub);
    try dirPath(io, sub);
    const st_old = try tmp.dir.statFile(io, "old", .{});
    const st_new = try tmp.dir.statFile(io, "old/new/deep", .{});
    const st_mid = try tmp.dir.statFile(io, "old/new", .{});
    try std.testing.expect(st_old.permissions.toMode() & 0o777 != 0o700);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st_new.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st_mid.permissions.toMode() & 0o777);
    const f = try std.fmt.allocPrint(std.testing.allocator, "{s}/f", .{sub});
    defer std.testing.allocator.free(f);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f, .data = "x", .flags = .{ .permissions = .fromMode(0o644) } });
    try replace(io, f, "yy");
    const st = try tmp.dir.statFile(io, "old/new/deep/f", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    // a pre-existing loose dir and file are tightened when next touched, not left readable
    try dirPath(io, old);
    const st_old2 = try tmp.dir.statFile(io, "old", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st_old2.permissions.toMode() & 0o777);
    try std.Io.Dir.cwd().setFilePermissions(io, f, .fromMode(0o644), .{});
    try write(io, f, "z");
    const st2 = try tmp.dir.statFile(io, "old/new/deep/f", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st2.permissions.toMode() & 0o777);
}

test "private: a link to a folder will do for one, a link to a file will not" {
    if (win) return error.SkipZigTest; // links
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDirPath(io, "real");
    try t.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    try t.dir.symLink(io, "real", "linked", .{ .is_directory = true });
    try t.dir.symLink(io, "f", "bad", .{});
    var b: [256]u8 = undefined;
    try dirPath(io, try std.fmt.bufPrint(&b, ".zig-cache/tmp/{s}/linked", .{t.sub_path}));
    try std.testing.expectError(error.NotDir, dirPath(io, try std.fmt.bufPrint(&b, ".zig-cache/tmp/{s}/bad", .{t.sub_path})));
}
