//! The runner's environment snapshot: sized to fit however large the environment is, and
//! restored by name lists collected first (unsetenv moves the entries it is walking).
const std = @import("std");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const gpa = std.heap.page_allocator;

pub const Env = struct {
    buf: []u8 = &.{},
    /// "NAME=value" strings inside `buf`, each NUL-terminated.
    ptrs: [][*:0]u8 = &.{},
    /// False when the copy could not be made: restore must then touch nothing.
    ok: bool = false,

    pub fn deinit(e: *Env) void {
        if (e.buf.len > 0) gpa.free(e.buf);
        if (e.ptrs.len > 0) gpa.free(e.ptrs);
        e.* = .{};
    }

    pub fn take(e: *Env) void {
        e.deinit();
        var n: usize = 0;
        var bytes: usize = 0;
        while (std.c.environ[n]) |p| : (n += 1) bytes += std.mem.span(p).len + 1;
        const buf = gpa.alloc(u8, bytes) catch return;
        const ptrs = gpa.alloc([*:0]u8, n) catch {
            gpa.free(buf);
            return;
        };
        var at: usize = 0;
        for (ptrs, 0..) |*slot, i| {
            const str = std.mem.span(std.c.environ[i].?);
            @memcpy(buf[at .. at + str.len], str);
            buf[at + str.len] = 0;
            slot.* = @ptrCast(&buf[at]);
            at += str.len + 1;
        }
        e.* = .{ .buf = buf, .ptrs = ptrs, .ok = true };
    }

    pub fn find(e: *const Env, name: []const u8) ?[]const u8 {
        for (e.ptrs) |p| {
            const str = std.mem.span(p);
            const eq = std.mem.indexOfScalar(u8, str, '=') orelse continue;
            if (std.mem.eql(u8, str[0..eq], name)) return str[eq + 1 ..];
        }
        return null;
    }

    /// Back to the snapshot: drop what was added, reset what changed or went missing.
    pub fn restore(e: *const Env) void {
        if (!e.ok) return;
        var cur: Env = .{};
        defer cur.deinit();
        cur.take();
        if (!cur.ok) return;
        const scratch = gpa.alloc(u8, e.buf.len + cur.buf.len + 1) catch return;
        defer gpa.free(scratch);
        for (cur.ptrs) |p| { // the list is a copy: unsetting cannot skip entries
            const str = std.mem.span(p);
            const eq = std.mem.indexOfScalar(u8, str, '=') orelse continue;
            if (e.find(str[0..eq]) != null) continue;
            @memcpy(scratch[0..eq], str[0..eq]);
            scratch[eq] = 0;
            _ = unsetenv(@ptrCast(scratch.ptr));
        }
        for (e.ptrs) |p| {
            const str = std.mem.span(p);
            const eq = std.mem.indexOfScalar(u8, str, '=') orelse continue;
            @memcpy(scratch[0..eq], str[0..eq]);
            scratch[eq] = 0;
            _ = setenv(@ptrCast(scratch.ptr), @ptrCast(str.ptr + eq + 1), 1); // value is NUL-terminated in place
        }
    }
};

test "a large environment is snapshotted whole and restored exactly" {
    var names: [1500][32]u8 = undefined;
    var val: [200]u8 = undefined;
    @memset(&val, 'v');
    val[val.len - 1] = 0;
    for (&names, 0..) |*n, i| {
        n.* = @splat(0);
        _ = std.fmt.bufPrint(n[0..31], "ZSNAP_T_{d}", .{i}) catch unreachable;
        _ = setenv(@ptrCast(n), @ptrCast(&val), 1);
    }
    var snap: Env = .{};
    defer snap.deinit();
    snap.take();
    try std.testing.expect(snap.ok);
    try std.testing.expect(snap.buf.len > 8192 and snap.ptrs.len > 512);
    try std.testing.expect(snap.find("ZSNAP_T_1499") != null);
    // leak: add 300 vars, change one, remove one
    var extra: [300][32]u8 = undefined;
    for (&extra, 0..) |*n, i| {
        n.* = @splat(0);
        _ = std.fmt.bufPrint(n[0..31], "ZSNAP_X_{d}", .{i}) catch unreachable;
        _ = setenv(@ptrCast(n), "x", 1);
    }
    _ = setenv("ZSNAP_T_7", "changed", 1);
    _ = unsetenv("ZSNAP_T_9");
    snap.restore();
    for (extra) |n| try std.testing.expect(std.c.getenv(@ptrCast(&n)) == null);
    try std.testing.expectEqualStrings(val[0 .. val.len - 1], std.mem.span(std.c.getenv("ZSNAP_T_7").?));
    try std.testing.expect(std.c.getenv("ZSNAP_T_9") != null);
    var back: Env = .{};
    defer back.deinit();
    back.take();
    try std.testing.expectEqual(snap.ptrs.len, back.ptrs.len);
    for (names) |n| _ = unsetenv(@ptrCast(&n));
}

test {
    _ = @import("tiers.zig");
}
