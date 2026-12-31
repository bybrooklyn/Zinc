//! While /sudo is on, sudo's ticket holds for our terminal and session (app/terminal_chat/permissions/sudo.zig). So
//! whatever else we start leaves that session before it runs: the sandbox, git, hooks, the browser.
//! It leaves through a program that only root can have changed. One found on PATH could be somebody's,
//! put there by a command of an hour ago, and it would have the ticket for as long as `sudo` takes.
const std = @import("std");
const builtin = @import("builtin");
const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;

pub var active: std.atomic.Value(bool) = .init(false);
pub const name = "__apart"; // `zn __apart PROGRAM ...` (main.zig)
var self_buf: [1024]u8 = undefined;

pub fn on() bool {
    return !win and active.load(.acquire);
}

/// util-linux's, where the system keeps it.
pub fn setsid() ?[:0]const u8 {
    if (builtin.os.tag != .linux) return null;
    for ([_][:0]const u8{ "/usr/bin/setsid", "/bin/setsid", "/run/current-system/sw/bin/setsid" }) |p| if (std.c.access(p.ptr, std.c.X_OK) == 0) return p;
    return null;
}

/// Whether anything can leave here: else there is no /sudo.
pub fn can() bool {
    return !win and (mac or setsid() != null);
}

/// `words` as they are to be started now. `a` keeps the list.
pub fn argv(a: std.mem.Allocator, words: []const []const u8) ![]const []const u8 {
    return if (on()) always(a, words) else words;
}

pub fn always(a: std.mem.Allocator, words: []const []const u8) ![]const []const u8 {
    if (mac) return std.mem.concat(a, []const u8, &.{ &.{ @import("../../operating_systems/os.zig").selfExe(&self_buf) orelse return error.FileNotFound, name }, words });
    return std.mem.concat(a, []const u8, &.{ &.{setsid() orelse return error.FileNotFound}, words });
}

/// (main.zig) Starts `args` in a session of its own, in our place.
pub fn run(args: []const [:0]const u8) u8 {
    if (win or args.len == 0) return 127;
    const impl = struct {
        extern "c" fn setsid() std.c.pid_t;
        extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    };
    _ = impl.setsid();
    const v = std.heap.page_allocator.allocSentinel(?[*:0]const u8, args.len, null) catch return 127;
    for (v, args) |*x, s| x.* = s.ptr;
    _ = impl.execvp(args[0].ptr, v.ptr);
    return 127;
}

test "apart: what is started while the ticket is there leaves our session, through the system's own program" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (!can()) return error.SkipZigTest;
    const words = [_][]const u8{ "sh", "-c", "cut -d' ' -f6 /proc/$$/stat; echo $$" };
    try std.testing.expectEqual(@as(usize, 3), (try argv(a, &words)).len);
    active.store(true, .release);
    defer active.store(false, .release);
    const v = try argv(a, &words);
    try std.testing.expect(v.len == 4 and std.mem.startsWith(u8, v[0], "/"));
    const r = try std.process.run(a, io, .{ .argv = v });
    var it = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    try std.testing.expectEqualStrings(it.next().?, it.next().?); // the first of its own session
}
