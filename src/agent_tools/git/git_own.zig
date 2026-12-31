//! git as Zinc starts it by itself, outside the sandbox and without a question: for the list of
//! files after @ and for /undo. The repository's settings can be anybody's (a command made the
//! .git, or the project was downloaded), and git starts programs that they name: a file watcher
//! even for a list of files (2026-12-24). All of that is overruled here, however it came about.
//! Only for ls-files, check-attr and cat-file --batch. Where git needs a program of theirs (a
//! filter, as LFS has one), it runs in the sandbox: undo_git.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;

const safe = [_][]const u8{ "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.sshCommand=false", "-c", "core.askPass=false", "-c", "credential.helper=" };

pub fn argv(a: Allocator, dir: []const u8, rest: []const []const u8) ![]const []const u8 {
    return @import("../permissions/apart.zig").argv(a, try std.mem.concat(a, []const u8, &.{ &.{ @import("../shell/on_path.zig").sure(a, "git"), "-C", dir }, &safe, rest }));
}

/// Ours, without what it says to git; nothing is fetched and nobody is asked. (A missing object
/// can be fetched from a "remote" that is a program.) Null: as it is.
pub fn environment(a: Allocator) !?std.process.Environ.Map {
    if (comptime win) return null;
    var env = std.process.Environ.Map.init(a);
    var it = std.c.environ;
    while (it[0]) |kv| : (it += 1) {
        const s = std.mem.span(kv);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (!std.mem.startsWith(u8, s, "GIT_")) try env.put(s[0..eq], s[eq + 1 ..]);
    }
    for ([_][2][]const u8{ .{ "GIT_NO_LAZY_FETCH", "1" }, .{ "GIT_ALLOW_PROTOCOL", "none" }, .{ "GIT_OPTIONAL_LOCKS", "0" }, .{ "GIT_TERMINAL_PROMPT", "0" }, .{ "GIT_PAGER", "cat" }, .{ "GIT_SSH_COMMAND", "false" }, .{ "GIT_ASKPASS", "false" }, .{ "SSH_ASKPASS", "false" } }) |x| try env.put(x[0], x[1]);
    return env;
}
