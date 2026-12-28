//! The project's repository inside the sandbox (shell.zig). Commits, branches and stashes work.
//! What could make the user's own git start a program later cannot be written: hooks, settings
//! and the files they include, other worktrees, submodules, and what stands for them when they
//! are missing. The user's git name goes in with the environment; their settings stay outside.
const std = @import("std");
const linux = std.os.linux;
const libc = @import("../sys/pc.zig").c;
const Held = @import("held.zig").Held;
const agent_dirs = @import("agent_dirs.zig");
const on_path = @import("on_path.zig");
const Allocator = std.mem.Allocator;
const apart = @import("../sys/apart.zig");
const eql = std.mem.eql;
const join = std.fs.path.join;
const cwd = std.Io.Dir.cwd;

const Kind = enum { none, dir, file, other };
pub const git_file = "/zn-gitignore"; // the user's list of files to pass over, in the sandbox

pub const Box = struct {
    io: std.Io,
    root: []const u8,
    off: bool = false, // `root` is no project: there is nothing to guard, and nothing is ever deleted
    held: ?Held = null, // that folder: nothing is deleted once `root` leads elsewhere
    dir: ?[]const u8 = null, // this checkout's git folder
    was: Kind = .none, // .git, before the command
    args: std.ArrayList([]const u8) = .empty, // for bwrap, after the project's own bind
    up: std.ArrayList([]const u8) = .empty, // folders bound so that they stay where they are,
    pins: std.ArrayList([]const u8) = .empty, // and what is held in them
    env: std.ArrayList([2][]const u8) = .empty,
    absent: std.ArrayList([]const u8) = .empty, // must not appear while a command runs
    links: []const []const u8 = &.{}, // folders git takes for submodules
    index: [3]i128 = .{ 0, 0, 0 },
    hash: usize = 20,
    config: ?[]const u8 = null, // the settings, and a hash of them
    config_hash: u64 = 0,
    hooks_inside: bool = false, // hooks in the project's own files (husky): edit_file can change them

    /// Every 50 ms while a command runs, and once after it: why it has to stop. What it made
    /// is deleted.
    pub fn broken(b: *const Box) ?[]const u8 {
        for (b.absent.items) |p| if (kind(b.io, p) != .none) {
            if (b.held) |h| if (!h.still(b.io, b.root)) return "its folder was moved or replaced";
            if (b.away(p)) return "it made a folder that agents take skills and settings from, which nothing here may do; it is kept as NAME.refused";
            return "it made a file that decides what programs git runs";
        };
        return null;
    }

    /// `p` must not appear, where it is not there now.
    pub fn never(b: *Box, a: Allocator, p: []const u8) !void {
        if (kind(b.io, p) == .none) try b.absent.append(a, p);
    }

    /// Takes away what stands at `p` now. A link on the way there that leads out of the project
    /// goes itself: what it leads to is the user's, and was deleted here (2026-12-24).
    /// An agent's folder is moved aside instead (true): the user, or another agent of theirs, may
    /// have made it meanwhile.
    fn away(b: *const Box, p: []const u8) bool {
        const agent = for (agent_dirs.names) |n| {
            if (eql(u8, std.fs.path.basename(p), n) and eql(u8, std.fs.path.dirname(p) orelse "", b.root)) break true;
        } else false;
        var end = p.len;
        while (std.fs.path.dirname(p[0..end])) |up| : (end = up.len) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const real = buf[0 .. cwd().realPathFile(b.io, up, &buf) catch continue];
            if (!inside(real, b.root) and !eql(u8, real, up)) continue;
            const h = Held.of(b.io, real) catch continue;
            defer h.close(b.io);
            const name = std.fs.path.basename(p[0..end]);
            if (end == p.len) {
                if (agent and aside(b.io, h.dir, name)) return true;
                h.dir.deleteTree(b.io, name) catch {};
            } else h.dir.deleteFile(b.io, name) catch {};
            return false;
        }
        return false;
    }

    fn aside(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
        var buf: [64]u8 = undefined;
        for (1..100) |i| {
            const to = (if (i == 1) std.fmt.bufPrint(&buf, "{s}.refused", .{name}) else std.fmt.bufPrint(&buf, "{s}.refused-{d}", .{ name, i })) catch return false;
            if (dir.statFile(io, to, .{ .follow_symlinks = false })) |_| continue else |_| {}
            dir.rename(name, dir, to, io) catch return false;
            return true;
        }
        return false;
    }

    /// After a command. A repository inside the project is not taken into git here: git runs
    /// what the settings of such a one say. The paths to take out again.
    pub fn after(b: *Box, a: Allocator) !struct { gone: ?[]const u8 = null, links: []const []const u8 = &.{} } {
        if (b.off) return .{};
        const dot = try join(a, &.{ b.root, ".git" });
        if (b.was == .none or (b.was == .other and kind(b.io, dot) != .other)) {
            switch (kind(b.io, dot)) {
                .none => return .{},
                .dir => if (!try runsPrograms(a, b.io, dot)) {
                    b.dir = dot;
                } else {
                    cwd().deleteTree(b.io, dot) catch {};
                    return .{ .gone = "The repository this command made is deleted: its settings would have run a program" };
                },
                else => {
                    cwd().deleteFile(b.io, dot) catch {};
                    return .{ .gone = "The .git this command made is deleted: it led somewhere else" };
                },
            }
        }
        const dir = b.dir orelse return .{};
        // the user's own `git config` meanwhile puts a new file there, which is not held read-only
        const moved: ?[]const u8 = if (b.config) |p| if (hashOf(a, b.io, p) != b.config_hash) "Git's settings (.git/config) changed while this ran. If that was not the user, they have to look at them before using git" else null else null;
        const now = stamp(b.io, try join(a, &.{ dir, "index" }));
        if (std.mem.eql(i128, &now, &b.index)) return .{ .gone = moved };
        var new: std.ArrayList([]const u8) = .empty;
        for (try links(a, b.io, dir, b.hash)) |p| for (b.links) |q| {
            if (eql(u8, p, q)) break;
        } else try new.append(a, p);
        return .{ .gone = moved, .links = new.items };
    }

    fn ro(b: *Box, a: Allocator, p: []const u8) !void {
        try b.args.appendSlice(a, &.{ "--ro-bind", p, p });
    }

    /// Read-only inside the project, and held in place: a folder above it could be renamed.
    fn pin(b: *Box, a: Allocator, p: []const u8) !void {
        if (!inside(p, b.root) or p.len == b.root.len) return;
        if (kind(b.io, p) == .none) return b.absent.append(a, p);
        const real = cwd().realPathFileAlloc(b.io, p, a) catch return;
        if (!eql(u8, real, p)) return; // through a link: no place to hold
        var i = b.root.len + 1;
        while (std.mem.indexOfScalarPos(u8, p, i, '/')) |e| : (i = e + 1) try once(a, &b.up, p[0..e]);
        try once(a, &b.pins, p);
    }

    /// A folder bound a second time shows what was read-only in it as it is outside. So the
    /// folders come first, then git's own, and what is held in the project last.
    fn order(b: *Box, a: Allocator, around: bool) !void {
        var l: std.ArrayList([]const u8) = .empty;
        if (around) { // the project lies in git's folder, which was bound over it
            try l.appendSlice(a, b.args.items);
            try l.appendSlice(a, &.{ "--bind", b.root, b.root });
        }
        for (b.up.items) |p| try l.appendSlice(a, &.{ "--bind", p, p });
        if (!around) try l.appendSlice(a, b.args.items);
        for (b.pins.items) |p| try l.appendSlice(a, &.{ "--ro-bind", p, p });
        b.args = l;
    }

    /// A git folder: writable but for these.
    fn open(b: *Box, a: Allocator, dir: []const u8, folders: []const []const u8) !void {
        try b.args.appendSlice(a, &.{ "--bind", dir, dir });
        const h: ?Held = Held.of(b.io, dir) catch null; // (made in it, and nowhere a link leads by now)
        defer if (h) |x| x.close(b.io);
        for (folders) |n| {
            const p = try join(a, &.{ dir, n });
            if (kind(b.io, p) == .none) if (h) |x| x.dir.createDir(b.io, n, .default_dir) catch {};
            try b.ro(a, p);
        }
        for ([_][]const u8{ "config", "config.worktree", "commondir", "gitdir" }) |n| {
            const p = try join(a, &.{ dir, n });
            if (kind(b.io, p) == .none) try b.absent.append(a, p) else try b.ro(a, p);
        }
    }

    /// Worktrees kept inside a bare repository's folder: the other ones are no part of this project.
    fn others(b: *Box, a: Allocator, shared: []const u8) !void {
        var d = cwd().openDir(b.io, try join(a, &.{ shared, "worktrees" }), .{ .iterate = true }) catch return;
        defer d.close(b.io);
        var it = d.iterate();
        while (it.next(b.io) catch null) |e| {
            const at = try join(a, &.{ shared, "worktrees", e.name });
            const t = read(a, b.io, try join(a, &.{ at, "gitdir" })) orelse continue;
            const p = cwd().realPathFileAlloc(b.io, std.fs.path.dirname(try std.fs.path.resolve(a, &.{ at, trim(t) })) orelse continue, a) catch continue;
            if (inside(p, shared) and p.len > shared.len and !eql(u8, p, b.root) and kind(b.io, p) == .dir) try b.ro(a, p);
        }
    }
};

/// `keep`: more of the project that is only to read, where it is there.
pub fn plan(a: Allocator, io: std.Io, root: []const u8, keep: []const []const u8) !Box {
    var b: Box = .{ .io = io, .root = root };
    const dot = try join(a, &.{ root, ".git" });
    b.was = kind(io, dot);
    const dir: ?[]const u8 = switch (b.was) {
        .none, .other => null,
        .dir => dot,
        .file => try elsewhere(a, io, root, dot),
    };
    for (keep) |p| if (kind(io, p) != .none) try b.pin(a, p);
    var shared = dir; // a worktree's settings are the main checkout's
    if (dir) |d| {
        shared = try common(a, io, root, d) orelse { // a command made this .git, and is not over yet
            try b.args.appendSlice(a, &.{ "--ro-bind", dot, dot });
            try b.order(a, false);
            return b;
        };
        for ([_][]const u8{ "hooks", "config", "modules", "worktrees", "remotes", "branches" }) |n| if (kind(io, try join(a, &.{ shared.?, n })) == .other) { // a link can be replaced: nothing is writable then
            try b.args.appendSlice(a, &.{ "--ro-bind", dot, dot, "--ro-bind-try", shared.?, shared.? });
            try b.order(a, inside(root, shared.?));
            return b;
        };
        // (remotes and branches: a file there is a remote, where a push goes)
        try b.open(a, shared.?, &.{ "hooks", "modules", "worktrees", "remotes", "branches" });
        try b.others(a, shared.?);
        if (!eql(u8, d, shared.?)) try b.open(a, d, &.{});
        b.dir = d;
        b.config = try join(a, &.{ shared.?, "config" });
        b.config_hash = hashOf(a, io, b.config.?);
        b.index = stamp(io, try join(a, &.{ d, "index" }));
    }
    if (b.was == .file) {
        try b.pin(a, dot);
        if (dir == null) if (target(a, io, root, dot)) |d| try b.pin(a, d); // git's folder in the project (--separate-git-dir)
    }
    // without a .git a HEAD here, with a config beside it, is a repository to git
    const head = try join(a, &.{ root, "HEAD" });
    if (b.was == .none and kind(io, head) == .none) try b.absent.append(a, head);
    try settings(&b, a, shared);
    if (dir) |d| {
        b.links = try links(a, io, d, b.hash);
        for (b.links) |p| try b.pin(a, try join(a, &.{ root, p, ".git" }));
    }
    try b.order(a, if (shared) |d| inside(root, d) else false);
    return b;
}

/// The folder a .git file names.
fn target(a: Allocator, io: std.Io, root: []const u8, dot: []const u8) ?[]const u8 {
    const t = read(a, io, dot) orelse return null;
    if (!std.mem.startsWith(u8, t, "gitdir:")) return null;
    return cwd().realPathFileAlloc(io, std.fs.path.resolve(a, &.{ root, trim(t[7..]) }) catch return null, a) catch null;
}

/// Whether the user's settings name this list of files to pass over, not only the project's.
fn usersOwn(a: Allocator, io: std.Io, v: []const u8) !bool {
    const r = std.process.run(a, io, .{ .argv = try apart.argv(a, &.{ on_path.sure(a, "git"), "-C", "/", "config", "--includes", "--null", "--get", "core.excludesfile" }), .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return false;
    return eql(u8, std.mem.trimEnd(u8, r.stdout, "\x00"), v);
}

/// The main checkout's git folder for `d`. Only a worktree's names another one, and lies in it.
/// Null: a commondir that says anything else; it would open that place for writing.
fn common(a: Allocator, io: std.Io, root: []const u8, d: []const u8) !?[]const u8 {
    if (kind(io, try join(a, &.{ d, "commondir" })) == .none) return d;
    const t = read(a, io, try join(a, &.{ d, "commondir" })) orelse return null;
    const all = std.fs.path.dirname(d) orelse return null;
    const main = std.fs.path.dirname(all) orelse return null;
    if (!eql(u8, std.fs.path.basename(all), "worktrees") or !eql(u8, try std.fs.path.resolve(a, &.{ d, trim(t) }), main)) return null;
    // made in the project it cannot lead out of it either
    return if (inside(d, root) and (!inside(main, root) or main.len == root.len)) null else main;
}

fn once(a: Allocator, l: *std.ArrayList([]const u8), p: []const u8) !void {
    for (l.items) |x| if (eql(u8, x, p)) return;
    try l.append(a, p);
}

/// The folder a .git file names, if that folder names this checkout too: the file alone is no
/// proof, a command may have written it.
fn elsewhere(a: Allocator, io: std.Io, root: []const u8, dot: []const u8) !?[]const u8 {
    const d = target(a, io, root, dot) orelse return null;
    if (read(a, io, try join(a, &.{ d, "gitdir" }))) |back| { // a worktree
        return if (eql(u8, trim(back), dot)) d else null;
    }
    const conf = read(a, io, try join(a, &.{ d, "config" })) orelse return null; // a submodule
    var it = std.mem.splitScalar(u8, conf, '\n');
    while (it.next()) |l| {
        const e = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        if (std.mem.eql(u8, trim(l[0..e]), "worktree") and eql(u8, try std.fs.path.resolve(a, &.{ d, trim(l[e + 1 ..]) }), root)) return d;
    }
    return null;
}

/// From `git config`, as the user's own git sees it here: their name, hooks and included files
/// in the project, and the few settings without which a commit would come out different.
fn settings(b: *Box, a: Allocator, dir: ?[]const u8) !void {
    var pass: std.ArrayList([2][]const u8) = .empty;
    // no upkeep that deletes, and no note in the (read-only) settings about a new branch
    try pass.appendSlice(a, &.{ .{ "gc.auto", "0" }, .{ "maintenance.auto", "false" }, .{ "branch.autoSetupMerge", "false" } });
    var name: []const u8 = "";
    var mail: []const u8 = "";
    const home = std.mem.span(libc.getenv("HOME") orelse "");
    var ignore: []const u8 = if (libc.getenv("XDG_CONFIG_HOME")) |x| try join(a, &.{ std.mem.span(x), "git/ignore" }) else try join(a, &.{ home, ".config/git/ignore" });
    if (std.process.run(a, b.io, .{ .argv = try apart.argv(a, &.{ on_path.sure(a, "git"), "-C", b.root, "config", "--null", "--list", "--show-origin" }), .stdout_limit = .limited(4 << 20), .stderr_limit = .limited(1 << 16) })) |r| {
        var it = std.mem.splitScalar(u8, r.stdout, 0);
        while (it.next()) |from| {
            const kv = it.next() orelse break;
            const nl = std.mem.indexOfScalar(u8, kv, '\n') orelse kv.len;
            const k = kv[0..nl];
            const v = kv[@min(nl + 1, kv.len)..];
            if (std.mem.startsWith(u8, k, "include") and std.mem.endsWith(u8, k, ".path") and std.mem.startsWith(u8, from, "file:")) {
                const p = try under(a, home, std.fs.path.dirname(try std.fs.path.resolve(a, &.{ b.root, from[5..] })) orelse "/", v);
                if (dir == null or !inside(p, dir.?)) try b.pin(a, p);
            }
            if (eql(u8, k, "user.name")) name = v;
            if (eql(u8, k, "user.email")) mail = v;
            if (eql(u8, k, "core.excludesfile")) {
                const p = try under(a, home, b.root, v);
                // a command that made this .git could name any file of the user's, and read it as this list
                if (inside(p, b.root)) {
                    const real = cwd().realPathFileAlloc(b.io, p, a) catch "";
                    if (inside(real, b.root)) ignore = real;
                } else if (try usersOwn(a, b.io, v)) ignore = p;
            }
            if (eql(u8, k, "extensions.objectformat") and eql(u8, v, "sha256")) b.hash = 32;
            if (eql(u8, k, "core.hookspath")) {
                const p = try under(a, home, b.root, v);
                b.hooks_inside = inside(p, b.root) and (dir == null or !inside(p, dir.?));
                if (b.hooks_inside) try b.pin(a, p);
            }
            // unsigned commits from somebody who signs, or a big file in place of its pointer
            if (eql(u8, k, "commit.gpgsign") or eql(u8, k, "core.autocrlf") or std.mem.startsWith(u8, k, "filter.lfs.")) try pass.append(a, .{ k, v });
        }
    } else |_| {}
    if (name.len > 0 and mail.len > 0) for ([_][]const u8{ "GIT_AUTHOR", "GIT_COMMITTER" }) |w| {
        try b.env.append(a, .{ try std.mem.concat(a, u8, &.{ w, "_NAME" }), name });
        try b.env.append(a, .{ try std.mem.concat(a, u8, &.{ w, "_EMAIL" }), mail });
    };
    if (kind(b.io, ignore) != .none) {
        try b.args.appendSlice(a, &.{ "--ro-bind-try", ignore, git_file });
        try pass.append(a, .{ "core.excludesFile", git_file });
    }
    try b.env.append(a, .{ "GIT_CONFIG_COUNT", try std.fmt.allocPrint(a, "{d}", .{pass.items.len}) });
    for (pass.items, 0..) |kv, i| for (kv, [2][]const u8{ "KEY", "VALUE" }) |x, w| try b.env.append(a, .{ try std.fmt.allocPrint(a, "GIT_CONFIG_{s}_{d}", .{ w, i }), x });
}

/// Whether `file` (its real path) is one that git's settings here include: it decides what git runs.
pub fn included(a: Allocator, io: std.Io, root: []const u8, file: []const u8) !bool {
    const r = std.process.run(a, io, .{ .argv = try apart.argv(a, &.{ on_path.sure(a, "git"), "-C", root, "config", "--null", "--list", "--show-origin" }), .stdout_limit = .limited(4 << 20), .stderr_limit = .limited(1 << 16) }) catch |e| return if (e == error.OutOfMemory) e else false; // no git, no settings
    const home = std.mem.span(libc.getenv("HOME") orelse "");
    var it = std.mem.splitScalar(u8, r.stdout, 0);
    while (it.next()) |from| {
        const kv = it.next() orelse break;
        const nl = std.mem.indexOfScalar(u8, kv, '\n') orelse continue;
        if (!std.mem.startsWith(u8, kv, "include") or !std.mem.endsWith(u8, kv[0..nl], ".path") or !std.mem.startsWith(u8, from, "file:")) continue;
        const p = try under(a, home, std.fs.path.dirname(try std.fs.path.resolve(a, &.{ root, from[5..] })) orelse "/", kv[nl + 1 ..]);
        if (std.ascii.eqlIgnoreCase(p, file)) return true;
        const real = cwd().realPathFileAlloc(io, p, a) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
        if (std.ascii.eqlIgnoreCase(real, file)) return true;
    }
    return false;
}

/// Whether git in this repository would start a program that its own files name.
fn runsPrograms(a: Allocator, io: std.Io, dot: []const u8) !bool {
    if (kind(io, try join(a, &.{ dot, "commondir" })) != .none or kind(io, try join(a, &.{ dot, "config.worktree" })) != .none) return true;
    const conf = try join(a, &.{ dot, "config" });
    if (kind(io, conf) != .none and !plain(read(a, io, conf) orelse return true)) return true;
    var d = cwd().openDir(io, try join(a, &.{ dot, "hooks" }), .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return true) |e| if (!std.mem.endsWith(u8, e.name, ".sample")) return true;
    return false;
}

/// Settings that name no program, and no other place for the files. A new one is not among them.
const quiet_settings = [_][2][]const u8{
    .{ "core", "repositoryformatversion filemode bare logallrefupdates ignorecase precomposeunicode symlinks autocrlf eol safecrlf sparsecheckout sparsecheckoutcone longpaths hidedotfiles quotepath" },
    .{ "remote", "url fetch push pushurl tagopt prune promisor partialclonefilter gh-resolved" },
    .{ "branch", "remote merge rebase pushremote description gh-merge-base vscode-merge-base" },
    .{ "extensions", "objectformat compatobjectformat refstorage partialclone preciousobjects noop" },
    .{ "submodule", "url active branch path" },
    .{ "merge", "conflictstyle ff" },
    .{ "diff", "algorithm renames colormoved mnemonicprefix" },
};
const quiet_sections = "user init pull push fetch color log status rerere advice column";

fn plain(conf: []const u8) bool {
    var keys: []const u8 = "";
    var all = false;
    var it = std.mem.splitScalar(u8, conf, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#' or l[0] == ';') continue;
        if (l[0] == '[') { // [name] or [name "sub"], and nothing after it
            var name = l[1 .. l.len - @intFromBool(l[l.len - 1] == ']')];
            if (name.len + 2 != l.len) return false;
            if (std.mem.indexOf(u8, name, " \"")) |q| {
                if (name.len < q + 3 or std.mem.indexOfAny(u8, name[q + 2 ..], "\"\\") != name.len - q - 3) return false;
                name = name[0..q];
            }
            all = has(quiet_sections, name);
            keys = for (quiet_settings) |x| {
                if (std.ascii.eqlIgnoreCase(x[0], name)) break x[1];
            } else "";
            if (!all and keys.len == 0) return false;
        } else if (!all and !has(keys, trim(l[0 .. std.mem.indexOfScalar(u8, l, '=') orelse l.len]))) return false;
    }
    return true;
}

fn has(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (std.ascii.eqlIgnoreCase(w, x)) return true;
    return false;
}

/// Whether git, started in `at` (in the project), or from there in a repository inside this
/// one, reads settings that a command or an edit here can have written and that start a
/// program. The project's own .git is read-only for both. `deep`: also what `git add` may find.
pub fn planted(a: Allocator, io: std.Io, root: []const u8, at_in: []const u8, deep: bool) !bool {
    if (!inside(at_in, root)) return false;
    var at = at_in;
    while (true) : (at = std.fs.path.dirname(at) orelse return false) {
        const dot = try join(a, &.{ at, ".git" });
        if (kind(io, dot) != .none) {
            if (at.len > root.len) return foreign(a, io, root, dot);
            break;
        }
        // HEAD and objects without a .git: the folder is a repository itself
        if (kind(io, try join(a, &.{ at, "HEAD" })) != .none and kind(io, try join(a, &.{ at, "objects" })) != .none) return runsPrograms(a, io, at);
        if (at.len <= root.len) return false;
    }
    const dot = try join(a, &.{ root, ".git" });
    const dir = switch (kind(io, dot)) {
        .file => try elsewhere(a, io, root, dot) orelse return false,
        else => dot,
    };
    const conf = read(a, io, try join(a, &.{ dir, "config" })) orelse "";
    for (try links(a, io, dir, if (std.ascii.findIgnoreCase(conf, "sha256") != null) 32 else 20)) |l| {
        if (try foreign(a, io, root, try join(a, &.{ root, l, ".git" }))) return true;
    }
    var left: usize = 200_000;
    return deep and try search(a, io, root, root, &left);
}

/// Whether the repository behind this nested .git starts programs.
fn foreign(a: Allocator, io: std.Io, root: []const u8, dot: []const u8) !bool {
    switch (kind(io, dot)) {
        .none => return false,
        .dir => return runsPrograms(a, io, dot),
        .other => return true,
        .file => { // a submodule's or a worktree's: their settings are in the project's own .git
            const t = read(a, io, dot) orelse return true;
            if (!std.mem.startsWith(u8, t, "gitdir:")) return false; // git stops there
            const d = cwd().realPathFileAlloc(io, try std.fs.path.resolve(a, &.{ std.fs.path.dirname(dot).?, trim(t[7..]) }), a) catch return false;
            return !inside(d, try join(a, &.{ root, ".git" })) and try runsPrograms(a, io, d);
        },
    }
}

fn search(a: Allocator, io: std.Io, root: []const u8, at: []const u8, left: *usize) !bool {
    var d = cwd().openDir(io, at, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return true) |e| {
        if (left.* == 0) return true;
        left.* -= 1;
        const p = if (e.kind == .directory or eql(u8, e.name, ".git")) try join(a, &.{ at, e.name }) else continue;
        if (eql(u8, e.name, ".git")) {
            if (at.len > root.len and try foreign(a, io, root, p)) return true;
        } else if (try search(a, io, root, p, left)) return true;
    }
    return false;
}

/// The index's entries that are repositories of their own.
fn links(a: Allocator, io: std.Io, dir: []const u8, hash: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const s = cwd().readFileAlloc(io, try join(a, &.{ dir, "index" }), a, .limited(256 << 20)) catch return &.{};
    defer a.free(s);
    var it: @import("git_index.zig").Index = .init(a, s, hash);
    while (try it.next()) |e| if (e.isRepo()) try out.append(a, try a.dupe(u8, e.path));
    return out.items;
}

fn kind(io: std.Io, p: []const u8) Kind {
    const st = cwd().statFile(io, p, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound or e == error.NotDir) .none else .other;
    return switch (st.kind) {
        .directory => .dir,
        .file => .file,
        else => .other,
    };
}

fn stamp(io: std.Io, p: []const u8) [3]i128 {
    const st = cwd().statFile(io, p, .{}) catch return .{ 0, 0, 0 };
    return .{ st.mtime.nanoseconds, st.size, st.inode };
}

fn read(a: Allocator, io: std.Io, p: []const u8) ?[]const u8 {
    return cwd().readFileAlloc(io, p, a, .limited(1 << 20)) catch null;
}

fn hashOf(a: Allocator, io: std.Io, p: []const u8) u64 {
    return std.hash.Wyhash.hash(0, read(a, io, p) orelse "");
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\"");
}

fn inside(p: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, p, dir) and (p.len == dir.len or p[dir.len] == '/');
}

fn under(a: Allocator, home: []const u8, root: []const u8, v: []const u8) ![]const u8 {
    return if (std.mem.startsWith(u8, v, "~/")) join(a, &.{ home, v[2..] }) else std.fs.path.resolve(a, &.{ root, v });
}

test {
    _ = @import("gitbox_test.zig");
}
