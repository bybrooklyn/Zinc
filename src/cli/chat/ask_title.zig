//! The title of a question about a command: "Run this with sudo?", "Run git push --force?",
//! "Let this change /etc/passwd?". hot.zig finds the words, and whether a title may stand at all.
const std = @import("std");

pub const Range = [2]u32;

/// `words`: those of the part `part` of `cmd` that count, because of `why`. "": there is no good title.
pub fn of(a: std.mem.Allocator, cmd: []const u8, words: []const Range, why: []const u8, part: Range) ![]const u8 {
    if (words.len == 0) return "";
    const first = std.mem.trim(u8, cmd[words[0][0]..words[0][1]], "\"'");
    const lead = words[0][0] == part[0];
    if (isPath(first) and !lead) {
        if (first.len > 48 or odd(first)) return "";
        const changes = for ([_][]const u8{ "It changes ", "It writes ", "It deletes ", "It overwrites " }) |x| {
            if (std.mem.startsWith(u8, why, x)) break true;
        } else false;
        return std.fmt.allocPrint(a, "Let this {s} {s}?", .{ if (changes) "change" else "use", first });
    }
    if (!lead) return "";
    if (words.len == 1) return if (first.len > 24 or odd(first)) "" else std.fmt.allocPrint(a, "Run this with {s}?", .{first});
    for (words[1..], words[0 .. words.len - 1]) |x, y| if (std.mem.trim(u8, cmd[y[1]..x[0]], " ").len > 0) return "";
    const s = cmd[words[0][0]..words[words.len - 1][1]];
    return if (s.len > 40 or odd(s)) "" else std.fmt.allocPrint(a, "Run {s}?", .{s});
}

/// Something in it is not what it looks like: the command shows it, a title does not.
fn odd(s: []const u8) bool {
    for (s, 0..) |c, i| if (c < 0x20 or c > 0x7e or c == '\\' or c == '`' or (c == '$' and i > 0)) return true;
    return false;
}

pub fn isPath(w_: []const u8) bool {
    const w = std.mem.trim(u8, w_, "\"'");
    if (w.len == 0 or w[0] == '-') return false;
    return w[0] == '~' or w[0] == '/' or std.mem.startsWith(u8, w, ".") or std.mem.startsWith(u8, w, "$HOME") or (std.mem.indexOfScalar(u8, w, '/') != null and std.mem.indexOfAny(u8, w, " |:") == null);
}
