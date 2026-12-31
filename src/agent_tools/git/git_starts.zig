//! Whether git starts a program of a repository's own when it only reads there: a file watcher,
//! a filter, a hook of the index. A clone brings no settings, but an unpacked archive does, with
//! all of its .git. (`git config --list` itself starts nothing.)
const std = @import("std");
const on_path = @import("../shell/on_path.zig");
const apart = @import("../permissions/apart.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const join = std.fs.path.join;

/// The setting or hook in the repository that the folder `at` is in; null: there is none.
pub fn what(a: Allocator, io: std.Io, at: []const u8) Allocator.Error!?[]const u8 {
    const r = std.process.run(a, io, .{ .argv = apart.argv(a, &.{ on_path.sure(a, "git"), "-C", at, "config", "--null", "--list", "--local", "--includes" }) catch return error.OutOfMemory, .stdout_limit = .limited(4 << 20), .stderr_limit = .limited(1 << 16) }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null; // no git, or none that reads this
    var hooks: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, r.stdout, 0);
    while (it.next()) |kv| {
        const nl = std.mem.indexOfScalar(u8, kv, '\n') orelse continue; // a name alone is `true`
        const k = kv[0..nl];
        const v = std.mem.trim(u8, kv[nl + 1 ..], " \t");
        if (eql(u8, k, "core.hookspath")) hooks = v else if (starts(k, v)) return try a.dupe(u8, k);
    }
    const top = std.mem.trim(u8, (std.process.run(a, io, .{ .argv = apart.argv(a, &.{ on_path.sure(a, "git"), "-C", at, "rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel" }) catch return error.OutOfMemory, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return null).stdout, "\n");
    var lines = std.mem.splitScalar(u8, top, '\n');
    const git = lines.first();
    if (git.len == 0) return null;
    const dir = if (hooks) |h| try std.fs.path.resolve(a, &.{ lines.next() orelse git, h }) else try join(a, &.{ git, "hooks" });
    for ([_][]const u8{ "post-index-change", "reference-transaction" }) |n| {
        std.Io.Dir.cwd().access(io, try join(a, &.{ dir, n }), .{ .execute = true }) catch continue;
        return n;
    }
    return null;
}

/// `key` as git writes it: the outer parts in small letters.
fn starts(key: []const u8, v: []const u8) bool {
    if (v.len == 0) return false;
    const section = std.mem.sliceTo(key, '.');
    const last = key[(std.mem.lastIndexOfScalar(u8, key, '.') orelse return false) + 1 ..];
    if (eql(u8, section, "core")) {
        if (eql(u8, last, "fsmonitor")) {
            for ([_][]const u8{ "true", "false", "yes", "no", "on", "off", "1", "0" }) |x| if (std.ascii.eqlIgnoreCase(v, x)) return false;
            return true;
        }
        return any(last, &.{ "sshcommand", "gitproxy", "askpass", "alternaterefscommand" });
    }
    if (eql(u8, section, "diff")) return any(last, &.{ "external", "command", "textconv" });
    if (eql(u8, section, "filter")) return any(last, &.{ "clean", "smudge", "process" }) and !std.mem.startsWith(u8, v, "git-lfs ");
    if (eql(u8, section, "remote")) return any(last, &.{ "uploadpack", "receivepack", "vcs" }) or (eql(u8, last, "url") and std.mem.indexOf(u8, v, "::") != null);
    if (eql(u8, section, "credential")) return eql(u8, last, "helper") and std.mem.indexOfAny(u8, v, "/! ") != null;
    return eql(u8, section, "gpg") and eql(u8, last, "program");
}

fn any(x: []const u8, list: []const []const u8) bool {
    for (list) |y| if (eql(u8, x, y)) return true;
    return false;
}

test "git: which settings start a program for one who only reads" {
    const T = struct { []const u8, []const u8, bool };
    for ([_]T{
        .{ "core.fsmonitor", "./x", true },                 .{ "core.fsmonitor", "true", false },              .{ "core.bare", "false", false },               .{ "diff.pdf.textconv", "sh -c x", true },
        .{ "filter.lfs.process", "git-lfs filter", false }, .{ "filter.lfs.clean", "./git-lfs clean", true },  .{ "remote.origin.url", "https://e/x", false }, .{ "remote.origin.url", "ext::sh -c x", true },
        .{ "credential.helper", "store", false },           .{ "credential.https://e.x.helper", "!sh", true }, .{ "alias.st", "!sh", false },                  .{ "user.name", "x", false },
        .{ "gpg.ssh.program", "./x", true },                .{ "diff.algorithm", "histogram", false },
    }) |t| {
        errdefer std.debug.print("{s}={s}\n", .{ t[0], t[1] });
        try std.testing.expectEqual(t[2], starts(t[0], t[1]));
    }
}
