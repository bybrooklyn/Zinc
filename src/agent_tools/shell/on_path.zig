//! Zinc finds the programs it starts by itself (git, bwrap, the notice) on PATH, as all do. But a
//! folder on it can lie in the project: a venv that was on when Zinc started, node_modules/.bin,
//! ~/bin when that is the project. A command in the sandbox can put a `git` of its own there, and
//! outside the sandbox it would run with the user's logins. Those folders are passed over here.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const win = builtin.os.tag == .windows;

var roots: std.ArrayList([]const u8) = .empty; // projects in which commands of the sandbox work, for as long as we run
const all = std.heap.smp_allocator;
var busy: std.atomic.Mutex = .unlocked;

fn lock() void {
    while (!busy.tryLock()) std.atomic.spinLoopHint();
}

/// `root`, its links followed: from now on nothing in it is taken for a program of the user's.
pub fn guard(root: []const u8) void {
    if (win or root.len < 2 or inside("/usr/bin", root) or inside("/bin", root)) return;
    lock();
    defer busy.unlock();
    for (roots.items) |r| if (std.mem.eql(u8, r, root)) return;
    roots.append(all, all.dupe(u8, root) catch return) catch {};
}

fn inside(p: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, p, dir) and (p.len == dir.len or p[dir.len] == '/');
}

/// Whether the folder `d` of PATH lies in one of them. (One without a / at its start is from the folder
/// we work in.)
fn theirs(d: []const u8) bool {
    if (comptime win) return false;
    lock();
    defer busy.unlock();
    if (roots.items.len == 0) return false;
    if (d.len == 0 or d[0] != '/') return true;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var to: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&b, "{s}", .{d}, 0) catch return true;
    const real = std.mem.span(std.c.realpath(z, &to) orelse return false);
    for (roots.items) |r| if (inside(real, r) or inside(d, r)) return true;
    return false;
}

fn runs(d: []const u8, name: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&b, "{s}/{s}", .{ d, name }, 0) catch return false;
    return std.c.access(p, std.c.X_OK) == 0;
}

fn env() []const u8 {
    return std.mem.span(std.c.getenv("PATH") orelse return "/usr/bin:/bin");
}

/// Where the user's program `name` is.
pub fn which(a: Allocator, name: []const u8) ?[]u8 {
    return in(a, env(), name);
}

fn in(a: Allocator, path: []const u8, name: []const u8) ?[]u8 {
    if (comptime win) return null;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| if (runs(d, name) and !theirs(d)) return std.fs.path.join(a, &.{ d, name }) catch null;
    return null;
}

/// The program to start for `name`: where it is, or a path that nothing has.
pub fn sure(a: Allocator, name: []const u8) []const u8 {
    if (win or std.mem.indexOfScalar(u8, name, '/') != null) return name;
    return which(a, name) orelse "/nonexistent/no-such-program";
}

/// PATH without the folders in projects; null: it has none.
pub fn clean(a: Allocator) !?[]const u8 {
    return cleaned(a, env());
}

fn cleaned(a: Allocator, path: []const u8) !?[]const u8 {
    if (comptime win) return null;
    var out: std.ArrayList(u8) = .empty;
    var left = false;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| {
        if (theirs(d)) {
            left = true;
            continue;
        }
        if (out.items.len > 0) try out.append(a, ':');
        try out.appendSlice(a, d);
    }
    return if (!left) null else if (out.items.len > 0) out.items else "/usr/bin:/bin";
}

/// Whether PATH leads into a project for `name`.
pub fn planted(name: []const u8) bool {
    return plantedIn(env(), name);
}

fn plantedIn(path: []const u8, name: []const u8) bool {
    if (comptime win) return false;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| if (runs(d, name)) return theirs(d);
    return false;
}

test "on_path: a program that lies in a project is not the user's" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const was = roots.items.len;
    defer roots.items.len = was;
    for ([_][]const u8{ "p/venv/bin", "own", "p2" }) |d| try t.dir.createDirPath(io, d);
    for ([_][]const u8{ "p/venv/bin/tool", "own/tool", "own/other" }) |f| try t.dir.writeFile(io, .{ .sub_path = f, .data = "x", .flags = .{ .permissions = if (win) .default_file else .fromMode(0o755) } });
    try t.dir.symLink(io, "p/venv/bin", "link", .{});
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fmt.allocPrint(a, "{0s}/link:{0s}/p/venv/bin:{0s}/own:{0s}/none", .{top});
    const venv = try std.fmt.allocPrint(a, "{s}/link/tool", .{top});
    const own = try std.fmt.allocPrint(a, "{s}/own/tool", .{top});
    try std.testing.expectEqualStrings(venv, in(a, path, "tool").?);
    try std.testing.expect(try cleaned(a, path) == null and !plantedIn(path, "tool"));
    guard(try std.fmt.allocPrint(a, "{s}/p", .{top}));
    try std.testing.expectEqualStrings(own, in(a, path, "tool").?);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{0s}/own:{0s}/none", .{top}), (try cleaned(a, path)).?);
    try std.testing.expect(plantedIn(path, "tool") and !plantedIn(path, "other") and !plantedIn(path, "nothing"));
    try std.testing.expect(in(a, "bin:.", "tool") == null);
    const n = roots.items.len;
    guard("/usr"); // (it would take the system's own programs away)
    guard("/");
    try std.testing.expectEqual(n, roots.items.len);
}
