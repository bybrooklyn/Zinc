//! One program, two names: `zinc` opens the agent, `zn` is everything around it.
const std = @import("std");

/// The arguments as `zn` takes them. As `zinc`: nothing, or a flag, is the chat's; a sentence
/// is its first message; a command's name is still that command.
pub fn asZn(a: std.mem.Allocator, args: []const [:0]const u8) ![]const [:0]const u8 {
    if (args.len == 0 or !isAgent(args[0])) return args;
    if (args.len > 1) {
        const x = args[1];
        if (std.mem.eql(u8, x, "--version") or std.mem.eql(u8, x, "-V")) return args;
        if (!std.mem.startsWith(u8, x, "-") and !sentence(x)) return args;
    }
    const v = try a.alloc([:0]const u8, args.len + 1);
    v[0] = args[0];
    v[1] = "chat";
    @memcpy(v[2..], args[1..]);
    return v;
}

pub fn isAgent(argv0: []const u8) bool {
    const name = std.fs.path.basename(argv0);
    const n = if (std.ascii.endsWithIgnoreCase(name, ".exe")) name.len - 4 else name.len;
    return std.ascii.eqlIgnoreCase(name[0..n], "zinc"); // (Windows starts it as "Zinc" and "ZINC.EXE" too)
}

/// Words to say, not a command or a flag.
pub fn sentence(s: []const u8) bool {
    return s.len > 0 and s[0] != '-' and std.mem.indexOfAny(u8, s, " \t\n") != null;
}

test "zinc is the chat, zn is the commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { in: []const [:0]const u8, out: []const [:0]const u8 };
    for ([_]Case{
        .{ .in = &.{"zinc"}, .out = &.{ "zinc", "chat" } },
        .{ .in = &.{"Zinc.EXE"}, .out = &.{ "Zinc.EXE", "chat" } },
        .{ .in = &.{ "/usr/bin/zinc", "-c" }, .out = &.{ "/usr/bin/zinc", "chat", "-c" } },
        .{ .in = &.{ "zinc.exe", "fix the tests" }, .out = &.{ "zinc.exe", "chat", "fix the tests" } },
        .{ .in = &.{ "zinc", "--help" }, .out = &.{ "zinc", "chat", "--help" } },
        .{ .in = &.{ "zinc", "--version" }, .out = &.{ "zinc", "--version" } },
        .{ .in = &.{ "zinc", "serve", "--port", "1" }, .out = &.{ "zinc", "serve", "--port", "1" } },
        .{ .in = &.{ "zinc", "chat", "-c" }, .out = &.{ "zinc", "chat", "-c" } },
        .{ .in = &.{"zn"}, .out = &.{"zn"} },
        .{ .in = &.{ "zn", "-c" }, .out = &.{ "zn", "-c" } },
    }) |c| {
        const got = try asZn(arena.allocator(), c.in);
        try std.testing.expectEqual(c.out.len, got.len);
        for (c.out, got) |w, g| try std.testing.expectEqualStrings(w, g);
    }
}
