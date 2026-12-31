//! How a command ended, as the model reads it under the output. Two things it took wrongly: a
//! program that printed nothing for a test that passed (`python3 test_all.py` without a main), and
//! a search without a hit for a failure.
const std = @import("std");
const words = @import("../permissions/words.zig");
const rules = @import("../permissions/rules.zig");
const Allocator = std.mem.Allocator;

/// Exit code 1 of a command that only looks and ends in a search or a comparison: no hit, or a difference.
pub fn noHit(a: Allocator, cmd: []const u8, code: i32) !bool {
    if (code != 1) return false;
    const s = try words.parse(a, cmd, "");
    if (s.odd != null or s.cmds.len == 0) return false;
    var pipe = true; // still in the last pipe, from its end
    var found = false;
    var i = s.cmds.len;
    while (i > 0) {
        i -= 1;
        const w = s.cmds[i].words;
        if (w.len == 0) return false;
        const n = rules.name(w[0]);
        const git = std.mem.eql(u8, n, "git") and w.len > 1 and rules.in("grep diff", w[1].text);
        if (!git and !rules.in("cd", n) and !rules.in(rules.reads, n) and !rules.in(rules.lists, n)) return false;
        if (pipe and (git or rules.in("grep egrep fgrep zgrep rg diff cmp test [", n))) found = true;
        pipe = pipe and s.cmds[i].fed;
    }
    return found;
}

/// `end`: how it ended, "exit 0". Said is that nothing was printed, else it is read as a success.
pub fn silent(a: Allocator, end: []const u8, text: []const u8, no_hit: bool) ![]const u8 {
    if (std.mem.trim(u8, text, " \t\r\n").len > 0) return end;
    return std.mem.concat(a, u8, &.{ end, if (no_hit) ": no match" else ", and it printed nothing" });
}

test "exit_line: a search without a hit is no failure, a test piped into one may be" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "grep -n x a.py", true },
        .{ "echo '=== x ==='; grep -rn 'func x' src/ | head -5", true },
        .{ "cd src && rg x", true },
        .{ "git grep x", true },
        .{ "diff a b", true },
        .{ "node --test 2>&1 | grep '^x'", false },
        .{ "make && grep x log", false },
        .{ "grep x a; python3 t.py", false },
        .{ "cat gone.txt", false },
        .{ "grep x a; cat gone.txt", false },
        .{ "for f in *; do grep x $f; done", false },
        .{ "git status", false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], try noHit(a, t[0], 1));
        try std.testing.expect(!try noHit(a, t[0], 2)); // grep's own errors
    }
    const eq = std.testing.expectEqualStrings;
    try eq("exit 0, and it printed nothing", try silent(a, "exit 0", "\n", false));
    try eq("exit 1: no match", try silent(a, "exit 1", "", true));
    try eq("exit 1", try silent(a, "exit 1", "=== x ===\n", true));
}
