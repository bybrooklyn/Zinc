//! Everything the engine would print goes to the caller's log callback, a line at a time:
//! std.debug.print (through std_options_debug_io), the C files (zn_log_hook), raw writes
//! (host.sink) and the loaders' writer.
const std = @import("std");
const types = @import("types.zig");

var fn_: types.LogFn = null;
var user: ?*anyopaque = null;
var mu: std.atomic.Mutex = .unlocked;
var line: [1024]u8 = undefined;
var len: usize = 0;

extern var zn_log_hook: ?*const fn ([*:0]const u8) callconv(.c) void;

var last: [512]u8 = undefined;
var last_len: usize = 0;

/// The last whole line, for the sentence of a failed open.
pub fn lastLine() []const u8 {
    return last[0..last_len];
}

pub fn forget() void {
    last_len = 0;
}

pub fn set(f: types.LogFn, u: ?*anyopaque) void {
    lock();
    defer mu.unlock();
    fn_ = f;
    user = u;
    len = 0;
}

pub fn install() void {
    zn_log_hook = fromC;
}

fn lock() void {
    while (!mu.tryLock()) std.Thread.yield() catch {};
}

fn emit() void {
    if (len == 0) return;
    line[len] = 0;
    last_len = @min(len, last.len);
    @memcpy(last[0..last_len], line[0..last_len]);
    len = 0;
    if (fn_) |f| f(user, @ptrCast(&line));
}

/// Whole lines go out; a part waits for its end (or for a full buffer).
pub fn write(bytes: []const u8) void {
    lock();
    defer mu.unlock();
    for (bytes) |c| switch (c) {
        '\n', '\r' => emit(),
        else => {
            if (len == line.len - 1) emit();
            line[len] = c;
            len += 1;
        },
    };
}

fn fromC(s: [*:0]const u8) callconv(.c) void {
    write(std.mem.span(s));
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    write(w.buffered());
    w.end = 0;
    var n: usize = 0;
    for (data, 0..) |d, i| {
        const times = if (i + 1 == data.len) splat else 1;
        for (0..times) |_| write(d);
        n += d.len * times;
    }
    return n;
}

/// The writer the loaders print to. Unbuffered, so two threads cannot mix halves of a line
/// into a shared buffer.
pub var writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} };

// std.debug.print's way out.
var file_writer: std.Io.File.Writer = .{ .io = undefined, .file = undefined, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
var err_mu: std.atomic.Mutex = .unlocked;
threadlocal var depth: u32 = 0;

fn lockStderr(_: ?*anyopaque, _: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    if (depth == 0) while (!err_mu.tryLock()) std.Thread.yield() catch {};
    depth += 1;
    return .{ .file_writer = &file_writer, .terminal_mode = .no_color };
}

fn tryLockStderr(_: ?*anyopaque, _: ?std.Io.Terminal.Mode) std.Io.Cancelable!?std.Io.LockedStderr {
    if (depth == 0 and !err_mu.tryLock()) return null;
    depth += 1;
    return .{ .file_writer = &file_writer, .terminal_mode = .no_color };
}

fn unlockStderr(_: ?*anyopaque) void {
    depth -= 1;
    if (depth == 0) err_mu.unlock();
}

// std.debug.print holds off cancellation around its write.
fn swapCancelProtection(_: ?*anyopaque, _: std.Io.CancelProtection) std.Io.CancelProtection {
    return .unblocked;
}

const vtable: std.Io.VTable = blk: {
    var v = std.Io.failing.vtable.*;
    v.lockStderr = lockStderr;
    v.tryLockStderr = tryLockStderr;
    v.unlockStderr = unlockStderr;
    v.swapCancelProtection = swapCancelProtection;
    break :blk v;
};

pub const debug_io: std.Io = .{ .userdata = null, .vtable = &vtable };
