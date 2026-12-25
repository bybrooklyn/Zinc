//! Whose turn it is to add to a file that several programs write. A lock on the file itself, as
//! versions since 1.1.2 take it (flock). On Windows nobody else can read what is locked, and std
//! locks the first byte: there it is one byte far behind the end instead, which nobody reads.
const std = @import("std");
const windows = std.os.windows;
const win = @import("builtin").os.tag == .windows;

const Where = extern struct { internal: usize = 0, high: usize = 0, at: u64 = 1 << 62, event: ?windows.HANDLE = null }; // OVERLAPPED

/// Waits until it is ours. False: this filesystem has no locks.
pub fn take(io: std.Io, f: std.Io.File) bool {
    if (!win) return if (f.lock(io, .exclusive)) true else |_| false;
    var w: Where = .{};
    return LockFileEx(f.handle, 2, 0, 1, 0, &w) != 0; // 2: for one alone
}

pub fn drop(io: std.Io, f: std.Io.File) void {
    if (!win) return f.unlock(io);
    var w: Where = .{};
    _ = UnlockFileEx(f.handle, 0, 1, 0, &w);
}

extern "kernel32" fn LockFileEx(file: windows.HANDLE, flags: u32, zero: u32, len: u32, len_high: u32, where: *Where) callconv(.winapi) c_int;
extern "kernel32" fn UnlockFileEx(file: windows.HANDLE, zero: u32, len: u32, len_high: u32, where: *Where) callconv(.winapi) c_int;
