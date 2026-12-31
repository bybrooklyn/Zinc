//! Where a chat stands: in a project, or on a ground that is none (the home folder, one above
//! projects, a system folder), and which projects lie below that. Only names are read, two folders
//! deep, and it gives up soon: a home can hold a million files, or a drive that does not answer.
const std = @import("std");
const builtin = @import("builtin");
const coder = @import("../coding/coder.zig");
const places = @import("places.zig");
const listing = @import("../../../agent_tools/undo/listing.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const mac = builtin.os.tag == .macos;

pub const Near = struct { path: []const u8, at: i96 = 0 }; // from the ground; when git last did something there

pub const Stand = struct {
    ground: bool,
    what: []const u8 = "", // of a ground: "your home folder"
    below: []const Near = &.{}, // the newest first
    more: usize = 0, // that many besides
    whole: bool = true, // it was looked through to the end
};

pub const most = 20;
const max_names = 2000;
const max_ms = 50;

/// What only a project has at its top.
const signs = [_][]const u8{ ".git", "Makefile", "makefile", "justfile", "package.json", "Cargo.toml", "build.zig", "go.mod", "pyproject.toml", "setup.py", "requirements.txt", "CMakeLists.txt", "meson.build", "pom.xml", "build.gradle", "build.gradle.kts", "Gemfile", "composer.json", "mix.exs", "deno.json", "flake.nix", "Package.swift", "project.godot", "AGENTS.md", "CLAUDE.md" };

/// Folders of the system itself. (/opt/x, /srv/x or /var/www/x can be somebody's project.)
const systems = [_][]const u8{ "/etc", "/usr", "/boot", "/proc", "/sys", "/dev", "/run", "/bin", "/sbin", "/lib", "/lib64", "/root", "/System", "/Library", "/Applications", "/private/etc", "/private/var" };
const tops = [_][]const u8{ "/", "/home", "/Users", "/mnt", "/media", "/Volumes", "/opt", "/srv", "/var", "/private" };

/// macOS asks the user before a program may look into these of the home folder: a dialog that
/// nobody wants at the start. (Library: the system's and the programs' own.)
const shy = [_][]const u8{ "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Library", "Public", "Applications" };
/// Not looked into anywhere: programs' data, and clouds that fetch a file when it is looked at.
const never = [_][]const u8{ "node_modules", "snap", "AppData", "go", "OneDrive", "Dropbox", "Google Drive", "iCloud Drive", "Nextcloud" };

fn has(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// `root` and `home` with their links followed. `a` keeps the answer.
pub fn look(a: Allocator, io: std.Io, root: []const u8, home: []const u8) !Stand {
    // (they hold logins and say what agents may do; a CLAUDE.md or a .git in one makes it no project)
    if (@import("dots.zig").own(home, root) != .no) return .{ .ground = true, .what = "a folder where Zinc or Claude Code keeps its own things" };
    const at: places.Places = .{ .io = io, .root = "/dev/null/none", .home = home };
    switch (try at.of(a, "/", root)) {
        .login, .secret => return .{ .ground = true, .what = "a folder where programs keep logins or settings" },
        else => {},
    }
    const what: []const u8 = if (!coder.isProject(root, home))
        (if (std.mem.eql(u8, std.mem.trimEnd(u8, root, "/\\"), std.mem.trimEnd(u8, home, "/\\"))) "your home folder" else "a folder above your home")
    else if (has(&tops, root) or places.ofSystem(root)) "a folder of the system" else for (systems) |s| {
        if (places.within(root, s) and !there(io, root, ".git")) break "a folder of the system";
    } else "";
    if (what.len == 0) {
        for (signs) |s| if (there(io, root, s)) return .{ .ground = false };
        if (listing.Repo.find(a, io, root) catch null) |r| if (coder.isProject(r.top, home)) return .{ .ground = false }; // in one (and not in a repository of the whole home)
    }
    const got = try below(a, io, root, home);
    // one repository in it can be a part of what is made here; two beside each other are not
    if (what.len == 0 and got.side < 2) return .{ .ground = false };
    std.mem.sort(Near, got.all, {}, struct {
        fn newer(_: void, x: Near, y: Near) bool {
            return x.at > y.at;
        }
    }.newer);
    return .{ .ground = true, .what = if (what.len > 0) what else "a folder with projects in it", .below = got.all[0..@min(got.all.len, most)], .more = got.all.len -| most, .whole = got.whole };
}

/// The top of the project that `dir` is in: its git folder, or else the nearest with a build file.
/// Never the ground, what lies over it, or a folder of the system. All with their links followed.
pub fn projectOf(a: Allocator, io: std.Io, dir: []const u8, ground: []const u8, home: []const u8) !?[]const u8 {
    if (listing.Repo.find(a, io, dir) catch null) |r| if (fits(r.top, ground, home)) return r.top;
    var d = dir;
    while (fits(d, ground, home)) : (d = std.fs.path.dirname(d) orelse return null) {
        for (signs[1..]) |s| if (there(io, d, s)) return d;
    }
    return null;
}

fn fits(d: []const u8, ground: []const u8, home: []const u8) bool {
    if (!coder.isProject(d, home) or places.within(ground, d) or has(&tops, d) or places.ofSystem(d)) return false;
    for (systems) |s| if (places.within(d, s)) return false;
    return true;
}

fn there(io: std.Io, root: []const u8, name: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    Dir.cwd().access(io, std.fmt.bufPrint(&b, "{s}/{s}", .{ root, name }) catch return false, .{}) catch return false;
    return true;
}

const Found = struct { all: []Near = &.{}, side: usize = 0, whole: bool = true }; // side: directly in it

/// The look on a thread of its own: a network drive that is gone would hold the start up for ever.
/// Then that thread is left where it is, with what is its own.
const Search = struct {
    ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    io: std.Io,
    root: []const u8,
    home: bool, // it is the home folder
    until: i96,
    names: usize = 0,
    list: std.ArrayList(Near) = .empty,
    side: usize = 0,
    cut: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn run(s: *Search) void {
        s.folder(s.root, "", 0) catch {
            s.cut = true;
        };
        s.done.store(true, .release);
    }

    fn folder(s: *Search, full: []const u8, rel: []const u8, depth: usize) !void {
        const a = s.ar.allocator();
        var d = Dir.cwd().openDir(s.io, full, .{ .iterate = true, .follow_symlinks = depth == 0 }) catch return;
        defer d.close(s.io);
        var deeper: std.ArrayList([]const u8) = .empty; // first all of this folder, then what is in it
        var it = d.iterate();
        while (it.next(s.io) catch null) |e| {
            s.names += 1;
            if (s.names > max_names or std.Io.Clock.awake.now(s.io).nanoseconds > s.until) {
                s.cut = true;
                break;
            }
            if (e.kind != .directory or e.name[0] == '.' or has(&never, e.name) or has(&listing.build_dirs, e.name)) continue;
            if (mac and s.home and depth == 0 and has(&shy, e.name)) continue;
            const name = try a.dupe(u8, e.name);
            const sub = try std.fs.path.join(a, &.{ full, name });
            const at = try std.fs.path.join(a, &.{ rel, name });
            if (there(s.io, sub, ".git")) {
                try s.list.append(a, .{ .path = at, .at = s.newest(sub) });
                s.side += @intFromBool(depth == 0);
            } else if (depth == 0) try deeper.append(a, name);
        }
        for (deeper.items) |n| {
            if (s.cut) return;
            try s.folder(try std.fs.path.join(a, &.{ full, n }), try std.fs.path.join(a, &.{ rel, n }), depth + 1);
        }
    }

    fn newest(s: *Search, sub: []const u8) i96 {
        var at: i96 = 0;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        for ([_][]const u8{ ".git/index", ".git/logs/HEAD", ".git" }) |n| {
            const st = Dir.cwd().statFile(s.io, std.fmt.bufPrint(&b, "{s}/{s}", .{ sub, n }) catch continue, .{}) catch continue;
            at = @max(at, st.mtime.nanoseconds);
        }
        return at;
    }
};

fn below(a: Allocator, io: std.Io, root: []const u8, home: []const u8) !Found {
    const s = try std.heap.page_allocator.create(Search); // (never freed when its thread hangs)
    s.* = .{ .io = io, .root = "", .home = std.mem.eql(u8, root, home), .until = std.Io.Clock.awake.now(io).nanoseconds + max_ms * std.time.ns_per_ms };
    s.root = try s.ar.allocator().dupe(u8, root);
    const th = std.Thread.spawn(.{}, Search.run, .{s}) catch return .{ .whole = false };
    const last = s.until + 100 * std.time.ns_per_ms;
    while (!s.done.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds > last) {
            th.detach();
            return .{ .whole = false };
        }
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    th.join();
    defer {
        s.ar.deinit();
        std.heap.page_allocator.destroy(s);
    }
    const all = try a.alloc(Near, s.list.items.len);
    for (s.list.items, all) |x, *y| y.* = .{ .path = try a.dupe(u8, x.path), .at = x.at };
    return .{ .all = all, .side = s.side, .whole = !s.cut };
}

/// "~/x" for a path in the home folder.
pub fn short(a: Allocator, home: []const u8, path: []const u8) ![]const u8 {
    if (home.len > 1 and places.within(path, home)) return std.mem.concat(a, u8, &.{ "~", path[home.len..] });
    return path;
}

test "near: a home, a folder above projects, a project, an empty folder; the newest project first" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "h/utils/.git", "h/code/one/.git", "h/code/two/.git", "h/code/two/deep/er/.git", "h/.hidden/x/.git", "h/node_modules/y/.git", "h/empty", "h/app/vendor/lib/.git", "h/app/src", "h/made/sub" }) |d| try t.dir.createDirPath(io, d);
    try t.dir.writeFile(io, .{ .sub_path = "h/made/Cargo.toml", .data = "" });
    try t.dir.symLink(io, "code/one", "h/link", .{});
    const h = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "h" });
    try t.dir.writeFile(io, .{ .sub_path = "h/utils/.git/index", .data = "" });
    const later: std.Io.Timestamp = .{ .nanoseconds = std.Io.Clock.real.now(io).nanoseconds + 60 * std.time.ns_per_s };
    const f = try t.dir.openFile(io, "h/utils/.git/index", .{ .mode = .read_write });
    defer f.close(io);
    try f.setTimestamps(io, .{ .access_timestamp = .{ .new = later }, .modify_timestamp = .{ .new = later } });
    const home = try look(a, io, h, h);
    try std.testing.expect(home.ground and home.whole and home.more == 0);
    try std.testing.expectEqualStrings("your home folder", home.what);
    try std.testing.expectEqual(@as(usize, 3), home.below.len); // not hidden ones, no link, not in another
    try std.testing.expectEqualStrings("utils", home.below[0].path);
    const T = struct { []const u8, bool };
    for ([_]T{ .{ "code", true }, .{ "code/two", false }, .{ "code/two/deep", false }, .{ "empty", false }, .{ "app", false }, .{ "made", false } }) |x| {
        const s = try look(a, io, try std.fs.path.join(a, &.{ h, x[0] }), h);
        std.testing.expectEqual(x[1], s.ground) catch |e| {
            std.debug.print("{s}\n", .{x[0]});
            return e;
        };
    }
    // folders of the agents' own and of logins, whatever lies in them, also by a link
    for ([_][]const u8{ "h/.claude/skills/x/.git", "h/.zinc", "h/.config/gh/.git" }) |d| try t.dir.createDirPath(io, d);
    for ([_][]const u8{ "h/.claude/CLAUDE.md", "h/.zinc/AGENTS.md" }) |f_| try t.dir.writeFile(io, .{ .sub_path = f_, .data = "" });
    try t.dir.symLink(io, "h/.claude/skills", "mine", .{});
    for ([_][]const u8{ "h/.claude", "h/.claude/skills/x", "h/.zinc", "h/.config/gh", "h/.config", "mine/x" }) |d| {
        const s = try look(a, io, try t.dir.realPathFileAlloc(io, d, a), h);
        errdefer std.debug.print("{s}\n", .{d});
        try std.testing.expect(s.ground and s.below.len == 0);
    }
    const up = try look(a, io, std.fs.path.dirname(h).?, h);
    try std.testing.expect(up.ground and std.mem.eql(u8, up.what, "a folder above your home"));
    try std.testing.expect((try look(a, io, "/etc", h)).ground);
    try std.testing.expectEqualStrings("~/utils", try short(a, h, try std.fs.path.join(a, &.{ h, "utils" })));
}

test "near: thousands of names end it, and it says so" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var b: [32]u8 = undefined;
    for (0..max_names + 50) |i| try t.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&b, "f{d}", .{i}), .data = "" });
    const h = try t.dir.realPathFileAlloc(io, ".", a);
    const s = try look(a, io, h, h);
    try std.testing.expect(s.ground and !s.whole);
}
