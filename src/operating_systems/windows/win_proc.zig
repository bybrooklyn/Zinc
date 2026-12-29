//! Windows child pipes and processes (no poll on pipes, no pidfd).
const std = @import("std");

const H = *anyopaque;
const k = struct {
    extern "kernel32" fn PeekNamedPipe(h: H, buf: ?*anyopaque, n: u32, read: ?*u32, avail: ?*u32, left: ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(h: H, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn LockFileEx(f: H, flags: u32, reserved: u32, low: u32, high: u32, ov: *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetModuleHandleW(name: [*:0]const u16) callconv(.winapi) ?H;
    extern "kernel32" fn GetProcAddress(m: H, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn GetProcessId(h: H) callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?H;
    extern "kernel32" fn CloseHandle(h: H) callconv(.winapi) c_int;
    extern "kernel32" fn GetExitCodeProcess(h: H, code: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn QueryFullProcessImageNameA(h: H, flags: u32, buf: [*]u8, n: *u32) callconv(.winapi) c_int;
};

/// Files that OneDrive and others keep in step look like the files they are. Else they can show as
/// reparse points, which here are taken for links: not listed, not searched, not opened. (Whether a
/// program sees them so by itself, Microsoft's pages say both ways.)
pub fn plainFiles() void {
    const m = k.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("ntdll.dll")) orelse return;
    const f: *const fn (i8) callconv(.winapi) i8 = @ptrCast(k.GetProcAddress(m, "RtlSetProcessPlaceholderCompatibilityMode") orelse return);
    _ = f(1); // PHCM_DISGUISE_PLACEHOLDER
}

/// This file for us alone among those who ask the same way, until it is closed; everybody can read
/// and write it meanwhile. (A lock there shuts the bytes it is on, so it is on one far behind the end.)
/// False: another has it.
pub fn lockApart(f: H) bool {
    var ov: extern struct { internal: [2]usize = .{ 0, 0 }, offset: u64 = 1 << 62, event: ?H = null } = .{};
    return k.LockFileEx(f, 3, 0, 1, 0, &ov) != 0 or k.GetLastError() != 33; // EXCLUSIVE, FAIL_IMMEDIATELY; LOCK_VIOLATION (some drives have no locks)
}

/// Wait up to `ms` until the pipe has bytes or is closed (true), else false.
pub fn waitPipe(h: H, ms: u32) bool {
    var waited: u32 = 0;
    while (true) : (waited += 10) {
        var avail: u32 = 0;
        if (k.PeekNamedPipe(h, null, 0, null, &avail, null) == 0 or avail > 0) return true;
        if (waited >= ms) return false;
        k.Sleep(10);
    }
}

/// Whether the process exits within `ms`.
pub fn waitExit(h: H, ms: u32) bool {
    return k.WaitForSingleObject(h, ms) == 0;
}

/// The exit code once the process has exited (false while it runs or on error).
pub fn exitCode(h: H, code: *u32) bool {
    return k.GetExitCodeProcess(h, code) != 0 and code.* != 259; // STILL_ACTIVE
}

/// Header for a detached child's log, so a spawn failure is visible in it.
pub fn writeLogHeader(io: std.Io, f: *std.Io.File, argv: []const []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = f.writerStreaming(io, &buf);
    w.interface.print("zn-serve: starting", .{}) catch return;
    var hide = false; // the value after --api-key stays out of the log
    for (argv) |a| {
        const shown = if (hide) "***" else if (std.mem.startsWith(u8, a, "--api-key=")) "--api-key=***" else a;
        hide = !hide and std.mem.eql(u8, a, "--api-key");
        w.interface.print(" {s}", .{shown}) catch return;
    }
    w.interface.writeByte('\n') catch return;
    w.interface.flush() catch {};
}

/// A child's pid (std.process.Child.id is its process HANDLE here); a pid stays a pid.
pub fn pidOf(id: anytype) c_int {
    if (@typeInfo(@TypeOf(id)) != .pointer) return id;
    return @intCast(k.GetProcessId(id));
}

/// `pid` runs and its image is zn.exe (or zinc.exe).
pub fn isZn(pid: c_int) bool {
    const h = k.OpenProcess(0x1000, 0, @bitCast(pid)) orelse return false; // QUERY_LIMITED_INFORMATION
    defer _ = k.CloseHandle(h);
    var code: u32 = 0;
    if (k.GetExitCodeProcess(h, &code) == 0 or code != 259) return false; // STILL_ACTIVE
    var buf: [1024]u8 = undefined;
    var n: u32 = buf.len;
    if (k.QueryFullProcessImageNameA(h, 0, &buf, &n) == 0) return false;
    const name = std.fs.path.basenameWindows(buf[0..n]);
    return std.ascii.eqlIgnoreCase(name, "zn.exe") or std.ascii.eqlIgnoreCase(name, "zinc.exe");
}
