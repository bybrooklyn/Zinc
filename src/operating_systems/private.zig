//! Owner-only files and directories for what holds prompts (transcripts, uploads, captures).
//! A directory that exists keeps its mode (the user may have set it); a new one is 0700.
const std = @import("std");

const win = @import("builtin").os.tag == .windows;
pub const file_perm: std.Io.File.Permissions = if (win) .default_file else .fromMode(0o600);
const dir_perm: std.Io.File.Permissions = if (win) .default_dir else .fromMode(0o700);

pub fn dirPath(io: std.Io, d: []const u8) !void {
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, d, dir_perm);
}

/// A new file, 0600 (an existing one keeps its mode: use `replace` to tighten it).
pub fn write(io: std.Io, p: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data, .flags = .{ .permissions = file_perm } });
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

test "private: new dirs 0700, new files 0600, a rewrite tightens, an existing dir is left" {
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
    try write(io, f, "z");
}
