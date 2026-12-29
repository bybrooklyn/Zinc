//! The programs of the user's own desktop that Zinc starts: the clipboard's, the browser, a notice.
//! A test starts none of them. On 2026-12-24 a unit run with WAYLAND_DISPLAY in its environment put
//! its own text into the clipboard of the person at the computer. A test that is about one of them
//! names a stand-in, which gets the whole command as its arguments.
const std = @import("std");
const builtin = @import("builtin");

/// (tests) The program that is started in place of any of these.
pub var stand_in: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

pub const most = 12; // words of a command, the stand-in's among them

/// `argv` as it may be started; null: this is a test, and nothing is.
pub fn may(buf: *[most][]const u8, argv: []const []const u8) ?[]const []const u8 {
    if (!builtin.is_test) {
        if (argv.len > most) return argv;
        var b: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&b);
        // (one of a project's own programs is not the user's, and while /sudo is on none stays in this session)
        buf[0] = @import("../agent_tools/shell/on_path.zig").sure(std.heap.smp_allocator, argv[0]); // (a few short names)
        @memcpy(buf[1..argv.len], argv[1..]);
        const all = @import("../agent_tools/permissions/apart.zig").argv(fixed.allocator(), buf[0..argv.len]) catch return null;
        if (all.len > most) return null;
        std.mem.copyBackwards([]const u8, buf[0..all.len], all);
        return buf[0..all.len];
    }
    const p = stand_in orelse return null;
    if (argv.len + 1 > most) return null;
    buf[0] = p;
    @memcpy(buf[1..][0..argv.len], argv);
    return buf[0 .. argv.len + 1];
}

const testing = std.testing;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a test touches no clipboard, opens no browser and sends no notice, but for a stand-in of its own" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // (what is asked elsewhere goes through `may` too)
    const io = testing.io;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const clip = @import("../app/terminal_chat/typing/clip.zig");
    const attach = @import("../app/terminal_chat/typing/attach.zig");
    const notify = @import("../app/terminal_chat/screen/notify.zig");
    const oauth = @import("../app/other_ai_providers/sign_in/oauth.zig");
    // as in a session with a desktop, but for one that is not there, should this ever fail
    const names = [_][*:0]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "SSH_CONNECTION", "SSH_TTY", "TMUX" };
    var was: [names.len]?[:0]const u8 = undefined;
    for (names, &was) |n, *w| w.* = if (std.c.getenv(n)) |v| try a.dupeSentinel(u8, std.mem.span(v), 0) else null;
    defer for (names, was) |n, w| {
        if (w) |v| _ = setenv(n, v.ptr, 1) else _ = unsetenv(n);
    };
    for (names) |n| _ = unsetenv(n);
    _ = setenv("WAYLAND_DISPLAY", "zinc-test-no-such-display", 1);

    var out: std.Io.Writer.Allocating = .init(a);
    try clip.copy(a, io, &out.writer, "hello");
    try testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x07", out.written()); // the terminal's way: no program took it
    try testing.expect(attach.clipboard(a, io) == .out_of_reach);
    try testing.expect(!oauth.browse(io, "https://example.org/"));
    if (notify.say(io, a, "Zinc", "done")) |seq| try testing.expect(seq[0] == 0x1b); // no notify-send here: the terminal's way

    var t = testing.tmpDir(.{});
    defer t.cleanup();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.writeFile(io, .{ .sub_path = "stand-in", .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"$@\" >> '{s}/log'\ncase \"$1\" in wl-copy) cat >> '{s}/log';; wl-paste) echo pasted;; esac\n", .{ top, top }), .flags = .{ .permissions = .fromMode(0o755) } });
    stand_in = try std.fs.path.join(a, &.{ top, "stand-in" });
    defer stand_in = null;
    out.clearRetainingCapacity();
    try clip.copy(a, io, &out.writer, "hello\n");
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("pasted\n", attach.clipboard(a, io).text);
    try testing.expectEqualStrings("wl-copy\nhello\nwl-paste --list-types\nwl-paste --no-newline --type text\n", try t.dir.readFileAlloc(io, "log", a, .limited(4096)));
}
