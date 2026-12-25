//! The name of the user's other computer as they type it, and in plain words why ssh did not get there.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// What is typed -> as ssh takes it: a name, "me@name", with ":22" at its end a port. Null: ssh would
/// take it for something else (an option, a command), or it is no name.
pub fn computer(a: Allocator, typed: []const u8) !?[]const u8 {
    var s = std.mem.trim(u8, typed, " \t\r\n");
    if (std.mem.startsWith(u8, s, "ssh ")) s = std.mem.trim(u8, s[4..], " ");
    if (s.len == 0 or s.len > 120) return null;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-@:", c) == null) return null;
    if (std.mem.count(u8, s, "@") > 1) return null;
    const h = s[if (std.mem.indexOfScalar(u8, s, '@')) |i| i + 1 else 0..];
    if (s[0] == '-' or s[0] == '@' or h.len == 0 or h[0] == '-' or h[0] == ':') return null;
    if (std.mem.count(u8, h, ":") != 1) return try a.dupe(u8, s); // (with more it is an IPv6 address)
    _ = std.fmt.parseInt(u16, h[std.mem.indexOfScalar(u8, h, ':').? + 1 ..], 10) catch return null;
    return try std.mem.concat(a, u8, &.{ "ssh://", s });
}

/// The computer in it, for people: "pc" of "me@pc".
pub fn short(to: []const u8) []const u8 {
    const s = if (std.mem.startsWith(u8, to, "ssh://")) to["ssh://".len..] else to;
    const h = s[if (std.mem.indexOfScalar(u8, s, '@')) |i| i + 1 else 0..];
    return if (std.mem.count(u8, h, ":") == 1) std.mem.sliceTo(h, ':') else h;
}

/// Why ssh did not get there, and what helps. `err`: what it said itself.
pub fn why(a: Allocator, to: []const u8, missing: bool, err: []const u8) ![]const u8 {
    const pc = short(to);
    if (missing) return "There is no ssh on this computer. Zinc needs it to get to another one.";
    const Case = struct { []const []const u8, []const u8 };
    for ([_]Case{
        .{ &.{"IDENTIFICATION HAS CHANGED"}, "ssh says that {pc} is not the computer it was the last time, so it stopped. If you know why (a new system on it, for example), ssh {to} in a terminal says what to do." },
        .{ &.{"Host key verification failed"}, "ssh does not know {pc} yet. Run ssh {to} once in a terminal and answer its question. Then try again." },
        .{ &.{ "Permission denied", "Too many authentication failures", "No supported authentication methods" }, "{pc} lets nobody in without a key or a password, and Zinc takes no password. Is the name right? For a key run ssh-keygen in a terminal, then ssh-copy-id {to}. If it has a passphrase, ssh-add loads it." },
        .{ &.{ "Could not resolve", "Name or service not known", "nodename nor servname" }, "No computer named {pc} was found. Its address works, too." },
        .{ &.{"Connection refused"}, "{pc} is there, but takes no ssh connections. Turn on its ssh server (on a Mac: Remote Login, in the settings under Sharing)." },
        .{ &.{ "timed out", "No route to host", "Network is unreachable", "Host is down", "Network is down" }, "{pc} does not answer. Is it on, and can this computer reach it from here?" },
    }) |c| for (c[0]) |p| if (std.mem.indexOf(u8, err, p) != null) {
        const s = try std.mem.replaceOwned(u8, a, c[1], "{pc}", pc);
        return std.mem.replaceOwned(u8, a, s, "{to}", to);
    };
    var it = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, err, " \r\n"), '\n');
    const last = std.mem.trim(u8, it.first(), " \r");
    if (last.len == 0) return std.fmt.allocPrint(a, "The connection to {s} ended.", .{pc});
    return std.fmt.allocPrint(a, "ssh did not get to {s}. It says: {s}", .{ pc, last[0..@min(last.len, 200)] });
}

const testing = std.testing;

test "over ssh: a name is a name, never an option or a command" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][3][]const u8{
        .{ " pc ", "pc", "pc" },
        .{ "ssh me@my-pc.local", "me@my-pc.local", "my-pc.local" },
        .{ "me@100.64.0.9:2222", "ssh://me@100.64.0.9:2222", "100.64.0.9" },
        .{ "me@fe80::1", "me@fe80::1", "fe80::1" },
    }) |x| {
        const got = (try computer(a, x[0])).?;
        try testing.expectEqualStrings(x[1], got);
        try testing.expectEqualStrings(x[2], short(got));
    }
    for ([_][]const u8{ "", "-oProxyCommand=x", "me@-oProxyCommand", "@pc", "me@", "a@b@c", "pc;ls", "$(ls)", "two words", "pc:x", "pc:99999", "pc/x", "`x`", "p\u{f6}" }) |x| {
        if (try computer(a, x)) |y| {
            std.debug.print("{s} -> {s}\n", .{ x, y });
            return error.TestUnexpectedResult;
        }
    }
}

test "over ssh: what ssh says, in plain words" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "ssh: Could not resolve hostname pc: Name or service not known\r\n", "No computer named pc was found." },
        .{ "ssh: connect to host pc port 22: Connection refused\r\n", "Remote Login" },
        .{ "ssh: connect to host pc port 22: Connection timed out\r\n", "pc does not answer." },
        .{ "me@pc: Permission denied (publickey,password).\r\n", "ssh-copy-id me@pc." },
        .{ "No ED25519 host key is known for pc and you have requested strict checking.\r\nHost key verification failed.\r\n", "Run ssh me@pc once" },
        .{ "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\r\nHost key verification failed.\r\n", "is not the computer it was" },
        .{ "a\r\nkex_exchange_identification: closed\r\n", "It says: kex_exchange_identification: closed" },
        .{ "", "The connection to pc ended." },
    }) |x| {
        const s = try why(a, "me@pc", false, x[0]);
        errdefer std.debug.print("{s}\n", .{s});
        try testing.expect(std.mem.indexOf(u8, s, x[1]) != null and std.mem.indexOfScalar(u8, s, '{') == null);
    }
    try testing.expect(std.mem.indexOf(u8, try why(a, "pc", true, ""), "no ssh on this computer") != null);
}
