//! Two chats in one project: each writes down when it worked (~/.zinc/undo/at-*), so that neither
//! takes back what the other did while its own command ran.
const std = @import("std");
const linux = std.os.linux;
const libc = @import("../sys/pc.zig").c;
const listing = @import("listing.zig");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;
const Allocator = std.mem.Allocator;
const tick = listing.tick;

pub const Lane = struct {
    p: i64, // the process
    s: i64, // from
    e: i64 = 0, // to; 0: it runs
    f: ?[]const u8 = null, // only this file, at `s`
};

fn lanePath(u: *const Undo, b: []u8) ![]const u8 {
    return std.fmt.bufPrint(b, "{s}/at-{x}", .{ u.base, std.hash.Wyhash.hash(0, u.root) });
}

pub fn lane(u: *Undo, x: Lane) void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = lanePath(u, &pb) catch return;
    var b: [std.fs.max_path_bytes + 200]u8 = undefined;
    var out: std.Io.Writer = .fixed(&b);
    std.json.Stringify.value(x, .{ .emit_null_optional_fields = false }, &out) catch return;
    out.writeByte('\n') catch return;
    @import("../sys/private.zig").dirPath(u.io, u.base) catch return;
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    @memcpy(z[0..p.len], p);
    z[p.len] = 0;
    const fd = libc.open(&z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(libc.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = libc.close(fd);
    _ = libc.write(fd, out.buffered().ptr, out.buffered().len); // one write: lines do not mix
}

/// A tool of this chat changes `path` now.
pub fn edits(u: *Undo, path: []const u8) void {
    if (comptime @import("builtin").os.tag != .linux) return;
    if (u.base.len > 0) lane(u, .{ .p = libc.getpid(), .s = listing.clock(.REALTIME_COARSE), .f = path });
}

pub fn others(u: *Undo, a: Allocator) ![]const Lane {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const f = std.Io.Dir.cwd().openFile(u.io, try lanePath(u, &pb), .{}) catch return &.{};
    defer f.close(u.io);
    const len = f.length(u.io) catch return &.{};
    const s = try a.alloc(u8, @intCast(@min(len, 128 << 10)));
    const n = f.readPositionalAll(u.io, s, len - s.len) catch return &.{};
    var out: std.ArrayList(Lane) = .empty;
    var it = std.mem.tokenizeScalar(u8, s[0..n], '\n');
    while (it.next()) |l| {
        const x = std.json.parseFromSliceLeaky(Lane, a, l, .{ .ignore_unknown_fields = true }) catch continue;
        if (x.p == libc.getpid()) continue;
        if (x.e > 0) for (out.items) |*y| {
            if (y.p != x.p or y.s != x.s or y.f != null) continue;
            y.e = x.e;
            break;
        } else try out.append(a, x) else try out.append(a, x);
    }
    for (out.items) |*x| if (x.e == 0) {
        x.e = if (x.f != null) x.s else if (undo_zig.alive(@intCast(x.p))) std.math.maxInt(i64) - tick else x.s;
    };
    return out.items;
}

pub const Whose = enum { ours, theirs, unclear };

/// Whose change this is, made at `at` while our command ran since `t0`: of two commands that
/// both ran then, the one that began last.
pub fn whose(lanes: []const Lane, path: []const u8, at: i64, t0: i64) Whose {
    var r: Whose = .ours;
    for (lanes) |x| if (x.f) |f| {
        if (x.s < t0 - tick or !std.mem.eql(u8, f, path)) continue;
        if (at <= x.s + tick) return .theirs;
        r = .unclear; // theirs, and changed once more after that
    } else if (x.s > t0 and at >= x.s - tick and at <= x.e + tick) {
        r = .unclear;
    };
    return r;
}
