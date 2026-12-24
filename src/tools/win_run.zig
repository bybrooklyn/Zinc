//! A program on Windows with all it starts in one job: what it prints comes through one pipe, no
//! handle of ours goes along but that, and the job's end is the end of all of it. `env` puts it
//! into a process security environment (shell_win.zig). Here are only the calls.
const std = @import("std");
const Allocator = std.mem.Allocator;
const H = *anyopaque;

const StartupEx = extern struct {
    cb: u32 = @sizeOf(@This()),
    reserved: ?*anyopaque = null,
    desktop: ?*anyopaque = null,
    title: ?*anyopaque = null,
    sizes: [7]u32 = @splat(0),
    flags: u32 = 0x100, // STARTF_USESTDHANDLES
    show: u16 = 0,
    more: u16 = 0,
    more_p: ?*anyopaque = null,
    in: ?H = null,
    out: ?H = null,
    err: ?H = null,
    list: ?*anyopaque = null,
};
const Process = extern struct { process: H, thread: H, pid: u32, tid: u32 };
const Security = extern struct { n: u32 = @sizeOf(@This()), d: ?*anyopaque = null, inherit: c_int = 1 };
const Limits = extern struct {
    per_process: i64 = 0,
    per_job: i64 = 0,
    flags: u32 = 0,
    least: usize = 0,
    most: usize = 0,
    processes: u32 = 0,
    affinity: usize = 0,
    priority: u32 = 0,
    class: u32 = 0,
    io: [6]u64 = @splat(0),
    process_memory: usize = 0,
    job_memory: usize = 0,
    peak: [2]usize = @splat(0),
};

const k = struct {
    extern "kernel32" fn CreateJobObjectW(s: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?H;
    extern "kernel32" fn SetInformationJobObject(j: H, class: c_int, p: *const anyopaque, n: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(j: H, p: H) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(j: H, code: u32) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(p: H, code: u32) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(t: H) callconv(.winapi) u32;
    extern "kernel32" fn CreatePipe(r: *H, w: *H, s: *const Security, n: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(h: H, mask: u32, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW(p: [*:0]const u16, access: u32, share: u32, s: ?*const Security, how: u32, flags: u32, t: ?H) callconv(.winapi) H;
    extern "kernel32" fn CloseHandle(h: H) callconv(.winapi) c_int;
    extern "kernel32" fn InitializeProcThreadAttributeList(l: ?*anyopaque, n: u32, f: u32, size: *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(l: *anyopaque, f: u32, a: usize, v: *const anyopaque, n: usize, p: ?*anyopaque, r: ?*usize) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(l: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, line: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: c_int, flags: u32, env: ?*const anyopaque, dir: [*:0]const u16, si: *const StartupEx, pi: *Process) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(h: H, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(h: H, code: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn PeekNamedPipe(h: H, buf: ?*anyopaque, n: u32, read: ?*u32, avail: ?*u32, left: ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(h: H, buf: [*]u8, n: u32, got: *u32, ov: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};
const none: H = @ptrFromInt(std.math.maxInt(usize)); // INVALID_HANDLE_VALUE

pub const Options = struct {
    line: []const u8, // the whole command line
    dir: []const u8,
    vars: ?*const std.process.Environ.Map = null, // null: ours
    env: ?H = null, // a process security environment
    memory: usize = 0, // all of it together; 0: any
    processes: u32 = 0,
    ui: u32 = 0, // JOB_OBJECT_UILIMIT_*
};

pub const Child = struct {
    job: H,
    process: H,
    out: H,

    pub const Got = union(enum) { bytes: usize, nothing, over };

    /// What it printed, at once; `over`: nobody can print there any more.
    pub fn read(c: *Child, buf: []u8) Got {
        var n: u32 = 0;
        if (k.PeekNamedPipe(c.out, null, 0, null, &n, null) == 0) return .over;
        if (n == 0) return .nothing;
        var got: u32 = 0;
        if (k.ReadFile(c.out, buf.ptr, @min(n, @as(u32, @intCast(buf.len))), &got, null) == 0) return .over;
        return .{ .bytes = got };
    }

    pub fn ended(c: *Child, ms: u32) bool {
        return k.WaitForSingleObject(c.process, ms) == 0;
    }

    pub fn code(c: *Child) i32 {
        var n: u32 = 1;
        _ = k.GetExitCodeProcess(c.process, &n);
        return @bitCast(n);
    }

    /// Everything in the job.
    pub fn kill(c: *Child) void {
        _ = k.TerminateJobObject(c.job, 137);
        _ = k.WaitForSingleObject(c.process, 5000);
    }

    pub fn close(c: *Child) void {
        for ([_]H{ c.job, c.process, c.out }) |h| _ = k.CloseHandle(h); // (the job's last handle: what is left in it ends)
    }
};

pub fn start(a: Allocator, o: Options) !Child {
    const job = k.CreateJobObjectW(null, null) orelse return error.SystemResources;
    errdefer _ = k.CloseHandle(job);
    var l: Limits = .{ .flags = 0x2000 | 0x400, .processes = o.processes, .job_memory = o.memory }; // KILL_ON_JOB_CLOSE, DIE_ON_UNHANDLED_EXCEPTION
    if (o.processes > 0) l.flags |= 0x8;
    if (o.memory > 0) l.flags |= 0x200;
    if (k.SetInformationJobObject(job, 9, &l, @sizeOf(Limits)) == 0) return error.SystemResources;
    if (o.ui != 0 and k.SetInformationJobObject(job, 4, &o.ui, 4) == 0) return error.SystemResources;

    const pass: Security = .{};
    var r: H = undefined;
    var w: H = undefined;
    if (k.CreatePipe(&r, &w, &pass, 1 << 16) == 0) return error.SystemResources;
    defer _ = k.CloseHandle(w);
    errdefer _ = k.CloseHandle(r);
    _ = k.SetHandleInformation(r, 1, 0);
    const nul = k.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), 0x8000_0000, 3, &pass, 3, 0, null);
    if (nul == none) return error.SystemResources;
    defer _ = k.CloseHandle(nul);

    // only these two handles, whatever else of ours could be inherited
    const both = [_]H{ nul, w };
    const count: u32 = if (o.env != null) 2 else 1;
    var size: usize = 0;
    _ = k.InitializeProcThreadAttributeList(null, count, 0, &size);
    const list: *anyopaque = @ptrCast((try a.alignedAlloc(u8, .@"16", size)).ptr);
    if (k.InitializeProcThreadAttributeList(list, count, 0, &size) == 0) return error.SystemResources;
    defer k.DeleteProcThreadAttributeList(list);
    if (k.UpdateProcThreadAttribute(list, 0, 0x20002, &both, @sizeOf(@TypeOf(both)), null, null) == 0) return error.SystemResources; // HANDLE_LIST
    const env: H = o.env orelse none;
    if (o.env != null and k.UpdateProcThreadAttribute(list, 0, 0x20000 | 35, @ptrCast(&env), @sizeOf(H), null, null) == 0) return error.SandboxMissing; // SECURITY_ENVIRONMENT
    const si: StartupEx = .{ .in = nul, .out = w, .err = w, .list = list };
    var pi: Process = undefined;
    const line = try std.unicode.utf8ToUtf16LeAllocZ(a, o.line);
    const dir = try std.unicode.utf8ToUtf16LeAllocZ(a, o.dir);
    const vars: ?[]const u16 = if (o.vars) |v| try block(a, v) else null;
    // CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, CREATE_NO_WINDOW
    if (k.CreateProcessW(null, line.ptr, null, null, 1, 0x4 | 0x400 | 0x80000 | 0x0800_0000, if (vars) |v| v.ptr else null, dir.ptr, &si, &pi) == 0)
        return if (k.GetLastError() == 2) error.FileNotFound else error.CannotStart;
    defer _ = k.CloseHandle(pi.thread);
    // nothing of it runs before it is in the job
    if (k.AssignProcessToJobObject(job, pi.process) == 0 or k.ResumeThread(pi.thread) == std.math.maxInt(u32)) {
        _ = k.TerminateProcess(pi.process, 1);
        _ = k.CloseHandle(pi.process);
        return error.CannotStart;
    }
    return .{ .job = job, .process = pi.process, .out = r };
}

/// "NAME=value", each with its end, and an end after all.
fn block(a: Allocator, vars: *const std.process.Environ.Map) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    for (vars.keys(), vars.values()) |n, v| {
        for ([_][]const u8{ n, "=", v }) |s| try out.appendSlice(a, try std.unicode.utf8ToUtf16LeAlloc(a, s));
        try out.append(a, 0);
    }
    if (out.items.len == 0) try out.append(a, 0);
    try out.append(a, 0);
    return out.items;
}

/// Holds a folder (never the one a link leads to) so that nobody can rename or delete it, or a
/// folder over it. Null: it is not there.
pub fn hold(a: Allocator, path: []const u8) !?H {
    const p = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    const h = k.CreateFileW(p.ptr, 1, 3, null, 3, 0x0200_0000 | 0x0020_0000, null); // FILE_LIST_DIRECTORY, others may read and write; BACKUP_SEMANTICS, OPEN_REPARSE_POINT
    return if (h == none) null else h;
}

pub fn letGo(h: H) void {
    _ = k.CloseHandle(h);
}

test "win run: output, exit code, and the end of all it started" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, []const u8, i32 }{ .{ "cmd.exe /c \"echo one& echo two 1>&2& exit 3\"", "one\r\ntwo \r\n", 3 }, .{ "cmd.exe /c ver > nul", "", 0 } }) |t| {
        var c = try start(a, .{ .line = t[0], .dir = "C:\\", .processes = 100, .memory = 1 << 30 });
        defer c.close();
        var out: std.ArrayList(u8) = .empty;
        var b: [256]u8 = undefined;
        while (true) switch (c.read(&b)) {
            .bytes => |n| try out.appendSlice(a, b[0..n]),
            .nothing => _ = c.ended(5),
            .over => break,
        };
        try std.testing.expect(c.ended(5000));
        try std.testing.expectEqualStrings(t[1], out.items);
        try std.testing.expectEqual(t[2], c.code());
    }
    var c = try start(a, .{ .line = "cmd.exe /c \"for /l %i in (1,0,2) do @rem\"", .dir = "C:\\" });
    defer c.close();
    try std.testing.expect(!c.ended(200));
    c.kill();
    try std.testing.expect(c.ended(0));
}
