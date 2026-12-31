//! The model likes to end a test or a build with `| tail -20`. When it fails, most of what failed
//! is cut away: in 51 of 91 failed test runs of 24 December it saw only some of the failures, and
//! repaired them one run at a time. So all of the output is kept beside the pipe, and when the
//! command failed and it fits, all of it is shown. A command that went well is cut as it was asked.
const std = @import("std");
const shell = @import("shell.zig");
const beneath = @import("../files/beneath.zig");
const Allocator = std.mem.Allocator;

pub const Cut = struct {
    command: []const u8, // the same, and all that goes into tail or head is also in `name`
    name: []const u8, // a file in the sandbox's /tmp
    lines: usize,
    first: bool = false, // head
};

/// Commands that end by themselves: only then may `head` be fed to its end. (`tail` always is.)
const ends = [_][]const u8{ " --test", "unittest", "pytest", "cargo test", "cargo build", "cargo check", "cargo clippy", "zig build test", "zig test", "go test", "go build", "go vet", "npm test", "npm run test", "npm run build", "npm run lint", "bun test", "make test", "make check", "just test", "just check", "ctest", "tsc" };

/// Null: the command does not end in a plain `| tail -N` or `| head -N`, or the pipe does more.
pub fn of(a: Allocator, cmd: []const u8, name: []const u8) !?Cut {
    const s = std.mem.trimEnd(u8, cmd, " \t\r\n");
    const bar = std.mem.lastIndexOfScalar(u8, s, '|') orelse return null;
    // (a here-document may have lost its end: then this would become a part of its text)
    if (bar == 0 or std.mem.indexOfScalar(u8, "|\\>", s[bar - 1]) != null or std.mem.indexOf(u8, s, "<<") != null) return null;
    const both: usize = @intFromBool(bar + 1 < s.len and s[bar + 1] == '&');
    const rest = s[bar + 1 + both ..];
    if (std.mem.indexOfScalar(u8, rest, '\n') != null) return null;
    var it = std.mem.tokenizeAny(u8, rest, " \t");
    const prog = it.next() orelse return null;
    const first = std.mem.eql(u8, prog, "head");
    if (!first and !std.mem.eql(u8, prog, "tail")) return null;
    var lines: usize = 10;
    if (it.next()) |w| {
        const n = if (std.mem.eql(u8, w, "-n") or std.mem.eql(u8, w, "--lines")) it.next() orelse return null else for ([_][]const u8{ "--lines=", "-n", "-" }) |p| {
            if (std.mem.startsWith(u8, w, p)) break w[p.len..];
        } else return null;
        if (n.len == 0 or std.mem.indexOfNone(u8, n, "0123456789") != null) return null; // +5, -5 and -f mean something else
        lines = std.fmt.parseInt(u32, n, 10) catch return null;
        if (it.next() != null or lines == 0) return null;
    }
    if (first) {
        const from = if (std.mem.lastIndexOfAny(u8, s[0..bar], ";\n")) |i| i + 1 else 0;
        for (ends) |e| {
            if (std.mem.indexOf(u8, s[from..bar], e) != null) break;
        } else return null;
    }
    // head goes away early: tee goes on without it, and the command's own end is what counts
    const quiet = if (first) "trap '' PIPE; " else "";
    return .{
        .command = try std.fmt.allocPrint(a, "{s} {{ {s}tee \"" ++ shell.own_tmp ++ "/{s}\"; :; }} 2>/dev/null |{s}", .{ s[0 .. bar + 1 + both], quiet, name, rest }),
        .name = name,
        .lines = lines,
        .first = first,
    };
}

pub const Whole = union(enum) { all: []const u8, large: usize }; // large: its size, and it stays where it is

/// What was printed, with all of it in the place of the lines that `shown` has. Null: nothing was cut.
pub fn whole(a: Allocator, io: std.Io, tmp: []const u8, c: Cut, shown: []const u8, most: usize) !?Whole {
    const d = std.Io.Dir.cwd().openDir(io, tmp, .{}) catch return null;
    defer d.close(io);
    const f = beneath.openRead(io, d, c.name) catch return null; // (no link of the command's is followed)
    defer f.close(io);
    const size = (f.stat(io) catch return null).size;
    if (size > most) return .{ .large = @intCast(size) };
    const text = try a.alloc(u8, @intCast(size));
    if ((f.readPositionalAll(io, text, 0) catch return null) != text.len) return null;
    const part = if (c.first) head(text, c.lines) else tail(text, c.lines);
    if (text.len == 0) return null;
    const found = std.mem.lastIndexOf(u8, shown, part);
    if (found != null and part.len == text.len) return null;
    const at = found orelse shown.len; // a command that was stopped has printed none of it
    return .{ .all = try std.mem.concat(a, u8, &.{ shown[0..at], text, shown[@min(at + part.len, shown.len)..] }) };
}

pub fn drop(io: std.Io, tmp: []const u8, c: Cut) void {
    const d = std.Io.Dir.cwd().openDir(io, tmp, .{}) catch return;
    defer d.close(io);
    d.deleteFile(io, c.name) catch {};
}

fn head(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    for (0..n) |_| i = (std.mem.indexOfScalarPos(u8, s, i, '\n') orelse return s) + 1;
    return s[0..i];
}

fn tail(s: []const u8, n: usize) []const u8 {
    var i = if (std.mem.endsWith(u8, s, "\n")) s.len - 1 else s.len;
    for (0..n) |_| i = std.mem.lastIndexOfScalar(u8, s[0..i], '\n') orelse return s;
    return s[i + 1 ..];
}

test "untail: only a plain tail or head at the end, and head only behind what ends by itself" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, ?usize };
    for ([_]T{
        .{ "node --test 2>&1 | tail -20", 20 },
        .{ "a; cd x && zig build test |& tail -n 5 \n", 5 },
        .{ "make | tail --lines=7", 7 },
        .{ "make | tail", 10 },
        .{ "python3 -m unittest -v 2>&1 | head -60", 60 },
        .{ "make | grep x | tail -n3", 3 },
        .{ "yes | head -5", null },
        .{ "python3 -m unittest; yes | head -5", null },
        .{ "tail -20 log", null },
        .{ "make | tail -20 > out", null },
        .{ "make | tail -20 | wc -l", null },
        .{ "make | tail -20; echo x", null },
        .{ "make | tail -n +5", null },
        .{ "node --test | head -n -5", null },
        .{ "make | tail -c 100", null },
        .{ "make | tail -f", null },
        .{ "make | tail -20 log", null },
        .{ "make | tail -0", null },
        .{ "make || tail -20", null },
        .{ "echo x >| tail -5", null },
        .{ "cat > x.sh <<'EOF'\nmake | tail -20", null },
        .{ "x=$(make | tail -20)", null },
        .{ "echo 'make | tail -20'", null },
    }) |t| {
        const c = try of(a, t[0], "all-1.txt");
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], if (c) |x| x.lines else null);
    }
    try std.testing.expectEqualStrings("a |& { tee \"" ++ shell.own_tmp ++ "/n\"; :; } 2>/dev/null | tail -5", (try of(a, "a |& tail -5", "n")).?.command);
}

test "untail: the ends as tail and head make them" {
    const eq = std.testing.expectEqualStrings;
    try eq("b\nc\n", tail("a\nb\nc\n", 2));
    try eq("b\nc", tail("a\nb\nc", 2));
    try eq("a\nb\n", tail("a\nb\n", 5));
    try eq("a\n", head("a\nb\n", 1));
    try eq("a", head("a", 1));
    try eq("", tail("", 3));
}
