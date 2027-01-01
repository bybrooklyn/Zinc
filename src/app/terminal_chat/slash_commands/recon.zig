//! `/recon [what matters]`: look at every branch and worktree, and give the model that list, and how to merge and clean up.
const std = @import("std");
const Chat = @import("../repl.zig").Chat;

/// Newest first; what is beyond is counted, not listed.
const most = 60;

/// `zinc -p "/recon ..."`: what the model is to get for that task, the list included. Null: another task.
pub fn expand(a: std.mem.Allocator, io: std.Io, root: []const u8, msg: []const u8) !?[]const u8 {
    if (!std.mem.eql(u8, msg, "/recon") and !std.mem.startsWith(u8, msg, "/recon ") and !std.mem.startsWith(u8, msg, "/recon\n")) return null;
    return try message(a, try inventory(a, io, root), std.mem.trim(u8, msg["/recon".len..], " \n"));
}

pub fn run(c: *Chat, arg: []const u8) !void {
    const coder = c.coder orelse return c.fail("/recon needs a project: start zinc in its folder", .{});
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const list = inventory(a, c.io, coder.project.root) catch |e| return c.fail("/recon: git could not be read in {s} ({s}). Check that folder is a git project, then /recon again.", .{ coder.project.root, @errorName(e) });
    try c.send(try message(a, list, arg));
}

fn git(a: std.mem.Allocator, io: std.Io, root: []const u8, args: []const []const u8) !struct { ok: bool, out: []const u8 } {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "git", "-c", "core.fsmonitor=false", "--no-optional-locks" });
    try argv.appendSlice(a, args);
    const r = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = root } });
    return .{ .ok = r.term == .exited and r.term.exited == 0, .out = std.mem.trimEnd(u8, r.stdout, "\n") };
}

/// Branches with work the current one lacks, and the worktrees. Names, counts and files only: no commit messages.
fn inventory(a: std.mem.Allocator, io: std.Io, root: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const head = try git(a, io, root, &.{ "rev-parse", "--abbrev-ref", "HEAD" });
    if (!head.ok) return error.NoRepository;
    try w.print("Current branch: {s}\n\nBranches with commits it lacks (new = not there in another form; conflicts = files a merge would stop at):\n", .{head.out});
    const refs = try git(a, io, root, &.{ "for-each-ref", "--sort=-committerdate", "--no-merged=HEAD", "--format=%(refname:short) %(committerdate:short)", "refs/heads", "refs/remotes" });
    var done: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    var aside: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, refs.out, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, ' ');
        const name = parts.first();
        const date = parts.rest();
        if (std.mem.endsWith(u8, name, "/HEAD")) continue;
        if (std.mem.indexOf(u8, name, "archive/") != null or shown == most) {
            aside += 1;
            continue;
        }
        const cherry = try git(a, io, root, &.{ "cherry", "HEAD", name });
        var new: usize = 0;
        var picks = std.mem.tokenizeScalar(u8, cherry.out, '\n');
        while (picks.next()) |p| {
            if (p[0] == '+') new += 1;
        }
        if (new == 0) {
            try done.print(a, "- {s}  (same changes already here)\n", .{name});
            continue;
        }
        const tree = try git(a, io, root, &.{ "merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", name });
        var files = std.mem.tokenizeScalar(u8, tree.out, '\n');
        _ = files.next(); // the tree it would be
        var conflicts: usize = 0;
        while (files.next()) |_| conflicts += 1;
        try w.print("- {s}  {s}  new {d}  conflicts {d}\n", .{ name, date, new, if (tree.ok) 0 else conflicts });
        shown += 1;
    }
    if (shown == 0) try w.writeAll("- none\n");
    if (aside > 0) try w.print("({d} more not listed: archived ones, or older than the {d} above)\n", .{ aside, most });
    const merged = try git(a, io, root, &.{ "for-each-ref", "--merged=HEAD", "--format=%(refname:short)", "refs/heads" });
    var in = std.mem.tokenizeScalar(u8, merged.out, '\n');
    while (in.next()) |name| {
        if (!std.mem.eql(u8, name, head.out)) try done.print(a, "- {s}\n", .{name});
    }
    if (done.items.len > 0) try w.print("\nAll of it is in {s} already:\n{s}", .{ head.out, done.items });
    try w.writeAll("\nWorktrees:\n");
    const trees = try git(a, io, root, &.{ "worktree", "list", "--porcelain" });
    var path: []const u8 = "";
    var blocks = std.mem.splitScalar(u8, trees.out, '\n');
    while (blocks.next()) |line| {
        if (std.mem.startsWith(u8, line, "worktree ")) path = line["worktree ".len..];
        if (!std.mem.startsWith(u8, line, "HEAD ")) continue;
        const state = try git(a, io, path, &.{ "status", "--porcelain" });
        const changed = if (state.out.len == 0) 0 else std.mem.count(u8, state.out, "\n") + 1;
        const in_head = try git(a, io, root, &.{ "merge-base", "--is-ancestor", line["HEAD ".len..], "HEAD" });
        try w.print("- {s}  uncommitted files {d}{s}\n", .{ path, changed, if (changed == 0 and in_head.ok) "  nothing only here" else "" });
    }
    return out.written();
}

const plan =
    \\Bring together the finished work of this repository's branches and worktrees, and clean up what is left over.
    \\
    \\1. Spread out: give subagents groups of the branches below to read. Each says for its branches: finished, unfinished, already in, or meant to stay apart, and why.
    \\2. Show me that as a short table and the order you would merge in. Ask before you go on.
    \\3. Merge in a new worktree on a new branch, one branch at a time. After each, build and test; a merge that fails is fixed or left out before the next.
    \\4. Then clean up. List the branches whose work is all in, the worktrees with nothing only in them, and their build folders and caches, with sizes. Ask once, then remove what I agree to: `git worktree remove` and `git branch -d`, which refuse to lose work.
    \\5. Never remove uncommitted or unmerged work. Keep dropped work as a branch named archive/..., with a line on why. Leave private branches alone, and do not push unless I say so.
    \\6. End with what is in, what is removed, what is left and why.
;

fn message(a: std.mem.Allocator, list: []const u8, arg: []const u8) ![]const u8 {
    const extra = std.mem.trim(u8, arg, " \t\n");
    return std.fmt.allocPrint(a, "{s}\n{s}{s}\n\n{s}", .{ plan, if (extra.len > 0) "\nWhat matters to me: " else "", extra, list });
}

test "/recon: the list says what is new and what would conflict" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const script =
        \\set -e
        \\export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        \\c() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$1"; }
        \\git init -q -b main; echo one > f; git add f; c one
        \\git checkout -qb side; echo side > f; git add f; c side
        \\git checkout -qb archive/old main; echo old > g; git add g; c old
        \\git checkout -q main; echo two > f; git add f; c two
    ;
    const made = try std.process.run(a, t.io, .{ .argv = &.{ "sh", "-c", script }, .cwd = .{ .path = root } });
    try t.expect(made.term == .exited and made.term.exited == 0);
    try t.expect((try expand(a, t.io, root, "/recondo")) == null);
    const list = try inventory(a, t.io, root);
    try t.expect(std.mem.indexOf(u8, list, "- side ") != null);
    try t.expect(std.mem.indexOf(u8, list, "new 1  conflicts 1") != null);
    try t.expect(std.mem.indexOf(u8, list, "- archive/old") == null);
    try t.expect(std.mem.indexOf(u8, list, "nothing only here") != null);
    try t.expect(std.mem.indexOf(u8, list, "1 more not listed") != null);
}
