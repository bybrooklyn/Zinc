//! The title of a question about a command: "Run this with sudo?", "Run git push --force?",
//! "Can I change passwd in /etc?". hot.zig finds the words, and whether a title may stand at all.
const std = @import("std");

pub const Range = [2]u32;

/// `words`: those of the part `part` of `cmd` that count, because of `why`. "": there is no good title.
pub fn of(a: std.mem.Allocator, cmd: []const u8, words: []const Range, why: []const u8, part: Range) ![]const u8 {
    if (words.len == 0) return "";
    const sorted = try a.dupe(Range, words); // the first file in the command, however they were found
    std.mem.sort(Range, sorted, {}, struct {
        fn before(_: void, x: Range, y: Range) bool {
            return x[0] < y[0];
        }
    }.before);
    const ws = sorted;
    const first = std.mem.trim(u8, cmd[ws[0][0]..ws[0][1]], "\"'");
    const lead = ws[0][0] == part[0];
    if (isPath(first) and !lead) {
        if (first.len > 48 or odd(first)) return "";
        const both = std.mem.startsWith(u8, why, "It reads or changes ");
        const reads = !both and std.mem.startsWith(u8, why, "It reads ");
        const changing = for ([_][]const u8{ "It changes ", "It writes ", "It deletes ", "It overwrites " }) |x| {
            if (std.mem.startsWith(u8, why, x)) break true;
        } else false;
        const changes = !both and changing;
        if (!reads and !changes) return ""; // no title: the question asks to run this
        for (ws[1..]) |r| {
            const w = std.mem.trim(u8, cmd[r[0]..r[1]], "\"'");
            if (!isPath(w) or w.len > 48 or odd(w)) return "";
        }
        const where = if (std.fs.path.dirnamePosix(first)) |d| if (d.len > 0 and !std.mem.eql(u8, d, ".")) try std.fmt.allocPrint(a, " in {s}", .{d}) else "" else "";
        const also = if (ws.len == 1) "" else try std.fmt.allocPrint(a, ", and {d} more", .{ws.len - 1});
        return std.fmt.allocPrint(a, "Can I {s} {s}{s}{s}?", .{ if (reads) "read" else "change", std.fs.path.basenamePosix(first), where, also });
    }
    if (!lead) return "";
    if (ws.len == 1) return if (first.len > 24 or odd(first)) "" else std.fmt.allocPrint(a, "Run this with {s}?", .{first});
    for (ws[1..], ws[0 .. ws.len - 1]) |x, y| if (std.mem.trim(u8, cmd[y[1]..x[0]], " ").len > 0) return "";
    const s = cmd[ws[0][0]..ws[ws.len - 1][1]];
    return if (s.len > 40 or odd(s)) "" else std.fmt.allocPrint(a, "Run {s}?", .{s});
}

/// Something in it is not what it looks like: the command shows it, a title does not.
fn odd(s: []const u8) bool {
    for (s, 0..) |c, i| if (c < 0x20 or c > 0x7e or c == '\\' or c == '`' or (c == '$' and i > 0)) return true;
    return false;
}

test "a path title says read or change, the file in its folder, and how many more" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = "~/.claude/CLAUDE.md";
    const cmd = "cat " ++ p;
    const at: u32 = @intCast(std.mem.indexOf(u8, cmd, p).?);
    const rd: Range = .{ at, at + @as(u32, @intCast(p.len)) };
    try t.expectEqualStrings("Can I read CLAUDE.md in ~/.claude?", try of(a, cmd, &.{rd}, "It reads a place where programs keep logins or settings.", .{ 0, 3 }));
    try t.expectEqualStrings("Can I change CLAUDE.md in ~/.claude?", try of(a, cmd, &.{rd}, "It changes a place where programs keep logins or settings.", .{ 0, 3 }));
    try t.expectEqualStrings("", try of(a, cmd, &.{rd}, "It reads or changes a place where programs keep logins or settings.", .{ 0, 3 }));
    const two = "cat ~/.ssh/a ~/.ssh/b";
    const x: Range = .{ 4, 12 };
    const y: Range = .{ 13, 21 };
    try t.expectEqualStrings("Can I read a in ~/.ssh, and 1 more?", try of(a, two, &.{ x, y }, "It reads a place where programs keep logins or settings.", .{ 0, 3 }));
}

pub fn isPath(w_: []const u8) bool {
    const w = std.mem.trim(u8, w_, "\"'");
    if (w.len == 0 or w[0] == '-') return false;
    return w[0] == '~' or w[0] == '/' or std.mem.startsWith(u8, w, ".") or std.mem.startsWith(u8, w, "$HOME") or (std.mem.indexOfScalar(u8, w, '/') != null and std.mem.indexOfAny(u8, w, " |:") == null);
}
