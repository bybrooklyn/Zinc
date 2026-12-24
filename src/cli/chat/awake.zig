//! A Mac goes to sleep when nobody touches it, also in the middle of a task: the reply is lost and
//! nothing is done when the user comes back. While a turn runs, macOS is asked not to. The screen
//! goes dark as ever, a closed lid is sleep as ever, and while a question waits for the user it may
//! sleep. When zinc is gone, however it went, so is the request.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;

pub const Awake = struct {
    wanted: bool = true, // the setting
    held: bool = false,
    id: u32 = 0,
    ask: *const fn (*u32) bool = if (mac) system.ask else nobody,
    give: *const fn (u32) void = if (mac) system.give else nothing,

    pub fn hold(x: *Awake) void {
        if (x.wanted and !x.held) x.held = x.ask(&x.id);
    }

    pub fn let(x: *Awake) void {
        if (x.held) x.give(x.id);
        x.held = false;
    }

    /// While the user is asked. True: it was held, and `hold` is due again after the answer.
    pub fn pause(x: *Awake) bool {
        defer x.let();
        return x.held;
    }
};

fn nobody(_: *u32) bool {
    return false;
}
fn nothing(_: u32) void {}

/// IOKit's power assertions, as `caffeinate -i` makes them. Opened with the first turn: the
/// frameworks are part of every macOS, and the build has no need of them.
const system = struct {
    const c = std.c;
    const Str = *anyopaque;
    const Make = *const fn (?*anyopaque, [*:0]const u8, u32) callconv(.c) ?Str;
    const Create = *const fn (Str, u32, Str, *u32) callconv(.c) c_int;
    const Release = *const fn (u32) callconv(.c) c_int;
    var once: enum { no, yes, never } = .no;
    var create: Create = undefined;
    var release: Release = undefined;
    var kind: Str = undefined;
    var name: Str = undefined;

    fn open() bool {
        if (once != .no) return once == .yes;
        once = .never;
        const f = "/System/Library/Frameworks/";
        const cf = c.dlopen(f ++ "CoreFoundation.framework/CoreFoundation", .{ .LAZY = true }) orelse return false;
        const io = c.dlopen(f ++ "IOKit.framework/IOKit", .{ .LAZY = true }) orelse return false;
        const make: Make = @ptrCast(@alignCast(c.dlsym(cf, "CFStringCreateWithCString") orelse return false));
        create = @ptrCast(@alignCast(c.dlsym(io, "IOPMAssertionCreateWithName") orelse return false));
        release = @ptrCast(@alignCast(c.dlsym(io, "IOPMAssertionRelease") orelse return false));
        const utf8 = 0x0800_0100;
        kind = make(null, "PreventUserIdleSystemSleep", utf8) orelse return false;
        name = make(null, "Zinc is working", utf8) orelse return false; // (`pmset -g assertions` shows it)
        once = .yes;
        return true;
    }

    fn ask(id: *u32) bool {
        const on = 255;
        return open() and create(kind, on, name, id) == 0;
    }

    fn give(id: u32) void {
        _ = release(id);
    }
};

const Fake = struct {
    var asked: usize = 0;
    var given: usize = 0;
    fn ask(id: *u32) bool {
        asked += 1;
        id.* = @intCast(asked);
        return true;
    }
    fn give(id: u32) void {
        std.debug.assert(id == asked);
        given += 1;
    }
};

test "awake: held once while a turn runs, not while a question waits, and not when it is switched off" {
    var x: Awake = .{ .ask = Fake.ask, .give = Fake.give };
    Fake.asked = 0;
    Fake.given = 0;
    x.hold();
    x.hold();
    try std.testing.expect(x.held and Fake.asked == 1);
    const was = x.pause();
    try std.testing.expect(was and !x.held and Fake.given == 1);
    try std.testing.expect(!x.pause()); // (a question of its own, between two turns)
    x.hold();
    x.let();
    x.let();
    try std.testing.expect(Fake.asked == 2 and Fake.given == 2);
    x.wanted = false;
    x.hold();
    try std.testing.expect(!x.held and Fake.asked == 2);
}

test "awake: macOS knows of it for as long as it is held" {
    if (!mac) return error.SkipZigTest;
    const a = std.testing.allocator;
    var line: [64]u8 = undefined;
    const mine = try std.fmt.bufPrint(&line, "pid {d}(", .{std.c.getpid()});
    var x: Awake = .{};
    for ([_]bool{ true, false }) |on| {
        if (on) x.hold() else x.let();
        try std.testing.expectEqual(on, x.held);
        const r = try std.process.run(a, std.testing.io, .{ .argv = &.{ "/usr/bin/pmset", "-g", "assertions" } });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        const at = std.mem.indexOf(u8, r.stdout, mine);
        try std.testing.expectEqual(on, at != null);
        if (at) |i| try std.testing.expect(std.mem.indexOf(u8, r.stdout[i..@min(r.stdout.len, i + 200)], "Zinc is working") != null);
    }
}
