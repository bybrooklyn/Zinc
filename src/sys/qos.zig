//! Full speed on Windows while the server works on a reply. A program without a window can be
//! taken for one in the background there, and then runs on the efficient cores at a low clock
//! (EcoQoS). It says that it wants none of that, and gives the choice back when it has nothing to
//! do. On battery Windows decides. Elsewhere there is nothing to say.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;

/// PROCESS_POWER_THROTTLING_STATE: which of the brakes we decide on, and which of those are on.
const State = extern struct { version: u32 = 1, control: u32, state: u32 = 0 };
const execution_speed = 1;

const Os = struct {
    set: *const fn (*const State) bool,
    plugged: *const fn () bool,
};

pub const Speed = struct {
    os: ?Os = if (win) .{ .set = native.set, .plugged = native.plugged } else null,
    asked: bool = false,
    gone: bool = false, // this Windows does not know it (before 10 version 1709)
    looked: ?i96 = null, // when the power line was last looked at

    const every = 10 * std.time.ns_per_s;

    /// There is work: before each piece of it.
    pub fn work(s: *Speed, io: std.Io) void {
        if (s.os == null or s.gone) return;
        s.at(std.Io.Clock.awake.now(io).nanoseconds);
    }

    fn at(s: *Speed, now: i96) void {
        const os = s.os orelse return;
        if (s.gone or (s.looked != null and now - s.looked.? < every)) return;
        s.looked = now;
        const want = os.plugged(); // (the plug can be pulled in the middle of a reply)
        if (want != s.asked) s.say(os, want);
    }

    /// Nothing has gone on for a while.
    pub fn rest(s: *Speed) void {
        s.looked = null;
        if (s.asked) s.say(s.os.?, false);
    }

    fn say(s: *Speed, os: Os, full: bool) void {
        s.asked = full;
        if (os.set(&.{ .control = if (full) execution_speed else 0 })) return;
        s.asked = false;
        s.gone = true;
    }
};

const native = struct {
    const H = *anyopaque;
    extern "kernel32" fn GetModuleHandleW(name: [*:0]const u16) callconv(.winapi) ?H;
    extern "kernel32" fn GetProcAddress(m: H, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) H;
    extern "kernel32" fn GetSystemPowerStatus(s: *[12]u8) callconv(.winapi) c_int;

    fn set(x: *const State) bool {
        const m = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return false;
        const f: *const fn (H, c_int, *const State, u32) callconv(.winapi) c_int = @ptrCast(GetProcAddress(m, "SetProcessInformation") orelse return false);
        return f(GetCurrentProcess(), 4, x, @sizeOf(State)) != 0; // ProcessPowerThrottling
    }

    fn plugged() bool {
        var s: [12]u8 align(4) = undefined;
        return GetSystemPowerStatus(&s) == 0 or s[0] != 0; // 0: on battery; 255: it does not know
    }
};

const testing = std.testing;
const sec = std.time.ns_per_s;

/// A Windows that writes down what it is told.
const Fake = struct {
    var told: [8]State = undefined;
    var n: usize = 0;
    var on_line = true;
    var old = false;

    fn set(x: *const State) bool {
        told[n] = x.*;
        n += 1;
        return !old;
    }
    fn plugged() bool {
        return on_line;
    }
    fn new() Speed {
        n = 0;
        on_line = true;
        old = false;
        return .{ .os = .{ .set = set, .plugged = plugged } };
    }
    /// The brakes it was told about: "1" ours and off, "0" its own again.
    fn expect(want: []const u8) !void {
        try testing.expectEqual(want.len, n);
        for (want, told[0..n]) |w, x| try testing.expectEqual(State{ .control = w - '0' }, x);
    }
};

test "full speed: asked for once in a reply, and given back at rest" {
    var s = Fake.new();
    s.rest(); // nothing was asked for
    for (0..50) |i| s.at(@intCast(i * sec)); // one long reply
    try Fake.expect("1");
    s.rest();
    s.rest();
    try Fake.expect("10");
    s.at(51 * sec); // the next reply, at once
    try Fake.expect("101");
}

test "full speed: on battery Windows decides, also when the plug goes in the middle of a reply" {
    var s = Fake.new();
    Fake.on_line = false;
    for (0..30) |i| s.at(@intCast(i * sec));
    try Fake.expect("");
    Fake.on_line = true;
    for (30..60) |i| s.at(@intCast(i * sec));
    try Fake.expect("1");
    Fake.on_line = false;
    for (60..90) |i| s.at(@intCast(i * sec));
    try Fake.expect("10");
    s.rest();
    try Fake.expect("10");
}

test "full speed: a Windows that does not know it is asked once, and all goes on" {
    var s = Fake.new();
    Fake.old = true;
    for (0..60) |i| s.at(@intCast(i * sec));
    s.rest();
    s.at(100 * sec);
    try Fake.expect("1");
}

test "full speed: this system's own calls go through or are left out" {
    var s: Speed = .{};
    s.work(testing.io);
    if (!win) try testing.expect(!s.asked and s.looked == null);
    if (win) try testing.expect(s.looked != null and (s.gone or s.asked == native.plugged()));
    s.rest();
    try testing.expect(!s.asked);
}
