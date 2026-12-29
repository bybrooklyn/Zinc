//! /sudo without a sudo: a script stands in for it, writes down how it was called, and starts
//! nothing. The ticket, the prompt and the terminal are played with the whole program elsewhere
//! (docs/29).
const std = @import("std");
const builtin = @import("builtin");
const sudo = @import("sudo.zig");
const door = @import("../../../agent_tools/permissions/sudo_door.zig");
const House = @import("ground_test.zig").House;
const testing = std.testing;
const io = testing.io;
const c = std.c;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Rig = struct {
    h: House,
    dir: []const u8,
    lent: usize = 0, // times the terminal was

    fn init(r: *Rig) !void {
        try r.h.init();
        const a = r.h.ar.allocator();
        r.dir = std.fs.path.dirname(r.h.home).?;
        try r.h.tmp.dir.writeFile(io, .{ .sub_path = "stand-in", .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"$*\" >> '{s}/log'\ncase \"$*\" in *-v|-k) exit 0;; esac\necho \"as $*\"\nexit 3\n", .{r.dir}), .flags = .{ .permissions = .fromMode(0o755) } });
        r.lent = 0;
        r.h.k.sudo.live = try sudo.Live.make(testing.allocator, io, try std.fs.path.join(a, &.{ r.dir, "stand-in" }));
        r.h.k.sudo.on = .chat;
    }

    /// A terminal to lend, and the stand-in as the sudo of this computer (never the real one: sudo.zig).
    fn terminal(r: *Rig) !void {
        const T = struct {
            fn f(ctx: *anyopaque, job: sudo.Job) bool {
                const x: *Rig = @ptrCast(@alignCast(ctx));
                x.lent += 1;
                job.f(job.ctx);
                return true;
            }
        };
        r.h.k.sudo.lend = .{ .ctx = r, .f = T.f };
        _ = setenv("ZINC_TEST_SUDO", try std.fmt.allocPrintSentinel(r.h.ar.allocator(), "{s}/stand-in", .{r.dir}, 0), 1);
    }

    fn deinit(r: *Rig) void {
        _ = unsetenv("ZINC_TEST_SUDO");
        r.h.deinit();
    }

    fn log(r: *Rig) ![]const u8 {
        return r.h.tmp.dir.readFileAlloc(io, "log", r.h.ar.allocator(), .limited(1 << 16)) catch "";
    }

    fn command(r: *Rig, seen: *const sudo.Seen) sudo.Run {
        const known: []const []const []const u8 = if (seen.known) |k| k.items else &.{};
        return .{ .s = &r.h.k.sudo, .c = &r.h.k, .a = r.h.ar.allocator(), .sink = r.h.sink(), .door = undefined, .known = known, .web = seen.web, .alone = !seen.on };
    }

    /// What `sudo` with these words gets back: its exit code, what Zinc says, what the program wrote.
    fn ask(r: *Rig, x: *sudo.Run, argv: []const []const u8) !Got {
        return r.from(x, argv, true, r.h.tmp.dir.handle);
    }

    const Got = struct { u8, []const u8, []const u8 };

    /// `own`: the command itself says it, not a script that it runs.
    fn from(r: *Rig, x: *sudo.Run, argv: []const []const u8, own: bool, dir: c_int) !Got {
        const a = r.h.ar.allocator();
        var pair: [2]c_int = undefined;
        try testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        defer _ = c.close(pair[0]);
        const out = try r.h.tmp.dir.createFile(io, "out", .{ .read = true });
        defer out.close(io);
        var files: [4]c_int = undefined;
        for (files[0..3]) |*f| f.* = c.dup(out.handle);
        files[3] = c.dup(dir);
        try x.decide(.{ .conn = pair[1], .argv = argv, .files = files, .own = own });
        for (0..500) |_| {
            x.look();
            if (x.roots[0] == null) break;
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
        const b = try a.alloc(u8, 2000);
        const n = c.read(pair[0], b.ptr, b.len);
        try testing.expect(n > 0);
        return .{ b[0], b[1..@intCast(n)], try r.h.tmp.dir.readFileAlloc(io, "out", a, .limited(1 << 16)) };
    }
};

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) != null) return;
    std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
    return error.TestUnexpectedResult;
}

test "sudo: what is free runs from the system's folders, the rest asks, and a no holds for the whole command" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const seen: sudo.Seen = .{ .a = r.h.ar.allocator() };
    var x = r.command(&seen);
    const id = try r.ask(&x, &.{"id"});
    try testing.expectEqual(@as(u8, 3), id[0]); // its own exit code
    try has(id[2], "/id\n"); // by its whole path
    try has(try r.log(), "-n -v\n-n /");
    try testing.expectEqual(@as(usize, 0), r.h.asked);
    try testing.expectEqual(@as(u8, 0), (try r.ask(&x, &.{"-v"}))[0]);
    const pw = try r.ask(&x, &.{ "-S", "id" });
    try testing.expectEqual(@as(u8, 1), pw[0]);
    try has(pw[1], "never passes a password on");
    // one that asks: no, and then nothing more is asked in this command
    const no = try r.ask(&x, &.{ "systemctl", "restart", "nginx" });
    try testing.expectEqual(@as(u8, 1), no[0]);
    try has(no[1], "The user said no");
    try has(r.h.why, "Run this as root?");
    try has(r.h.why, "starts or stops a service");
    try has(r.h.diffs.items[0], "sudo systemctl restart nginx");
    _ = try r.ask(&x, &.{ "useradd", "eve" });
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    try testing.expect(std.mem.indexOf(u8, try r.log(), "useradd") == null and std.mem.indexOf(u8, try r.log(), "nginx") == null);
    // the next command asks anew, and a yes starts that one
    var y = r.command(&seen);
    r.h.answers = &.{"allow"};
    _ = try r.ask(&y, &.{ "systemctl", "restart", "nginx" });
    try has(try r.log(), "-n systemctl restart nginx\n");
    try testing.expectEqual(@as(usize, 2), r.h.asked);
}

test "sudo: words that were decided on before the command began are not asked again, web text asks for all" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.h.ar.allocator();
    var known: std.ArrayList([]const []const u8) = .empty;
    const seen: sudo.Seen = .{ .a = a, .known = &known };
    try known.append(a, &.{ "systemctl", "stop", "x" });
    var x = r.command(&seen);
    // a script that says the same first has not been decided on, and its no is not the command's
    _ = try r.from(&x, &.{ "systemctl", "stop", "x" }, false, r.h.tmp.dir.handle);
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    try has(r.h.why, "A program of the command asks for it.");
    try testing.expect(std.mem.indexOf(u8, try r.log(), "stop x") == null);
    r.h.asked = 0;
    x.no = false;
    _ = try r.ask(&x, &.{ "systemctl", "stop", "x" });
    try testing.expectEqual(@as(usize, 0), r.h.asked);
    try has(try r.log(), "-n systemctl stop x\n");
    // and it was one yes: the same once more asks
    _ = try r.ask(&x, &.{ "systemctl", "stop", "x" });
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    r.h.asked = 0;
    x.no = false;
    _ = try r.ask(&x, &.{ "systemctl", "stop", "y" });
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    r.h.k.web = true;
    var y = r.command(&seen);
    _ = try r.ask(&y, &.{"id"});
    try testing.expectEqual(@as(usize, 2), r.h.asked);
    try has(r.h.why, "Text from the web is in this chat");
}

test "sudo: the end takes the ticket back, and a chat that is over, a subagent, a plugin and the background have none" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    if (r.h.k.cache == null) return error.SkipZigTest;
    const cmd = .{ .command = "sudo id", .outside = true };
    r.h.k.helper = true;
    try has(try r.h.do("run_command", cmd), "A subagent has no sudo");
    r.h.k.helper = false;
    r.h.k.by_plugin = true;
    try has(try r.h.do("run_command", cmd), "A plugin's tool has no sudo");
    r.h.k.by_plugin = false;
    try has(try r.h.do("run_command", .{ .command = "sudo id", .outside = true, .background = true }), "leave out background");
    try has(try r.h.do("run_command", .{ .command = "echo x | sudo -S id" }), "never passes a password on");
    r.h.k.planning = true;
    try has(try r.h.do("run_command", cmd), "Plan mode is on");
    r.h.k.planning = false;
    r.h.k.sudo.lit.store(true, .release);
    try testing.expectEqualStrings("auto   sudo", r.h.k.modeShown());
    try testing.expectEqualStrings("", try r.log()); // none of these came near it
    r.h.k.forget(); // /clear
    try testing.expect(r.h.k.sudo.on == null and r.h.k.sudo.live == null);
    try testing.expectEqualStrings("auto", r.h.k.modeShown());
    try testing.expectEqualStrings("-k\n-k\n", try r.log()); // the keeper's, and one to be sure
    try has(try r.h.do("run_command", cmd), "there is none here"); // (no terminal to ask on)
    try testing.expectEqualStrings("-k\n-k\n", try r.log());
    try testing.expectEqual(@as(usize, 0), r.h.asked);
}

test "sudo: the question writes out what does not show, and names the folder when it is not the project's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const seen: sudo.Seen = .{ .a = r.h.ar.allocator() };
    var x = r.command(&seen);
    // (U+009D begins a command to the terminal, which takes the rest of the line with it)
    _ = try r.ask(&x, &.{ "sh", "-c", "echo ok \u{9d}; rm -rf srv" });
    try testing.expect(std.mem.indexOf(u8, r.h.why, "\u{9d}") == null);
    try has(r.h.why, "rm -rf srv");
    try has(r.h.why, "It runs in /");
    try has(r.h.why, std.fs.path.basename(r.dir));
    var y = r.command(&seen);
    var home = try std.Io.Dir.cwd().openDir(io, r.h.home, .{});
    defer home.close(io);
    _ = try r.from(&y, &.{ "sh", "x.sh" }, true, home.handle);
    try testing.expect(std.mem.indexOf(u8, r.h.why, "It runs in") == null);
    var z = r.command(&seen);
    var other = try home.openDir(io, "utils", .{});
    defer other.close(io);
    _ = try r.from(&z, &.{ "sh", "x.sh" }, true, other.handle);
    try has(r.h.why, "It runs in ~/utils. ");
}

test "sudo: with /sudo off a command that says sudo asks, takes the password, runs, and it is off again" {
    if (builtin.os.tag != .linux or builtin.mode != .debug) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    if (r.h.k.cache == null) return error.SkipZigTest;
    r.h.k.forget();
    try r.terminal();
    r.h.answers = &.{"allow"};
    const cmd = .{ .command = "sudo systemctl restart nginx" };
    const was = try r.log();
    try has(try r.h.do("run_command", cmd), "as systemctl restart nginx\n[exit 3]");
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    try testing.expectEqual(@as(usize, 1), r.lent);
    for ([_][]const u8{ "Run this as root?", "\"yes\":\"Yes\"", "asks for your password", "starts or stops a service", "\"cmd\":\"sudo systemctl restart nginx\"" }) |x| try has(r.h.why, x);
    const log = (try r.log())[was.len..];
    try has(log, "-v\n");
    try testing.expect(std.mem.endsWith(u8, log, "systemctl restart nginx\n-k\n-k\n"));
    const s = &r.h.k.sudo;
    try testing.expect(s.on == null and s.live == null and !s.lit.load(.acquire));
    try testing.expectEqualStrings("", s.news()); // the model hears nothing of a mode
    // the next one asks again, also one that would just run while /sudo is on; and a no lends no terminal
    try has(try r.h.do("run_command", .{ .command = "sudo pacman -Syu --noconfirm" }), "The user said no");
    try testing.expectEqual(@as(usize, 2), r.h.asked);
    try testing.expectEqual(@as(usize, 1), r.lent);
    try has(r.h.why, "/sudo turns it on for the chat");
    // who had none before has none now, and nobody is asked
    r.h.k.helper = true;
    try has(try r.h.do("run_command", cmd), "A subagent has no sudo");
    r.h.k.helper = false;
    r.h.k.by_plugin = true;
    try has(try r.h.do("run_command", cmd), "A plugin's tool has no sudo");
    r.h.k.by_plugin = false;
    r.h.k.planning = true;
    try has(try r.h.do("run_command", .{ .command = "sudo id" }), "Plan mode is on");
    r.h.k.planning = false;
    try has(try r.h.do("run_command", .{ .command = "sudo id", .background = true }), "leave out background");
    try has(try r.h.do("run_command", .{ .command = "sudo -S id" }), "never passes a password on");
    var none = r.h.sink();
    none.approve = null; // -p
    const p = try r.h.k.call(r.h.ar.allocator(), .{ .id = "1", .name = "run_command", .args = "{\"command\":\"sudo id\"}" }, none);
    try has(p.text, "Nobody is here to allow this");
    try testing.expectEqual(@as(usize, 2), r.h.asked);
    try testing.expectEqual(log.len, (try r.log()).len - was.len);
}

test "sudo: with /sudo off the yes is for the command, not for what a program of it asks for" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.h.ar.allocator();
    var known: std.ArrayList([]const []const u8) = .empty;
    const seen: sudo.Seen = .{ .a = a, .on = false, .known = &known };
    try known.append(a, &.{ "tee", "x" });
    var x = r.command(&seen);
    _ = try r.ask(&x, &.{ "tee", "x" });
    _ = try r.ask(&x, &.{"id"}); // (its words were not to be seen before; it is of the free ones)
    try testing.expectEqual(@as(usize, 0), r.h.asked);
    _ = try r.from(&x, &.{"id"}, false, r.h.tmp.dir.handle);
    try testing.expectEqual(@as(usize, 1), r.h.asked);
    try has(r.h.why, "A program of the command asks for it.");
}
