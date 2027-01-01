//! rules.zig for links that a command goes through without naming them: `cat x/*`, `rg -L`. A
//! command in the sandbox can make one in the project that leads to any file of the user's, and
//! only outside there is something behind it.
const std = @import("std");
const rules = @import("rules.zig");
const places = @import("places.zig");
const Word = @import("words.zig").Word;
const Place = places.Place;
const Ctx = rules.Ctx;
const eql = std.mem.eql;
const Error = std.mem.Allocator.Error;

const most = 20_000; // names that are looked at; with more it cannot be told

/// The worst place that a link leads to which `path`, one with a pattern in it, can stand for.
pub fn pattern(c: *Ctx, path: []const u8) Error!Place {
    var worst: Place = .inside;
    var left: usize = most;
    for (c.bases.items) |b| worst = max(worst, try part(c, if (std.fs.path.isAbsolute(path)) "/" else b, path, &left));
    return worst;
}

fn part(c: *Ctx, dir: []const u8, path: []const u8, left: *usize) Error!Place {
    const rest = std.mem.trimStart(u8, path, "/");
    const first = std.mem.sliceTo(rest, '/');
    const more = std.mem.trimStart(u8, rest[first.len..], "/");
    if (rest.len == 0) return .inside;
    if (!wild(first)) {
        if (!wild(more)) return c.at.of(c.a, dir, rest);
        return part(c, try c.at.real(c.a, dir, first) orelse return .unclear, more, left);
    }
    var worst = try see(c, "/", dir);
    const named = worst != .inside; // elsewhere a login is known by its name, too
    var d = std.Io.Dir.cwd().openDir(c.at.io, dir, .{ .iterate = true }) catch return worst;
    defer d.close(c.at.io);
    var it = d.iterate();
    while (it.next(c.at.io) catch return .unclear) |e| {
        if (left.* == 0) return .unclear;
        left.* -= 1;
        if (e.name[0] == '.' and first[0] != '.') continue;
        // (bash has more inside a [ than is read here: then everything fits)
        const more_in = std.mem.indexOf(u8, first, "[^") != null or std.mem.indexOf(u8, first, "[[") != null or std.mem.indexOf(u8, first, "[![") != null;
        if (!more_in and !@import("../../../agent_tools/files/ignore.zig").match(first, e.name)) continue;
        if (more.len > 0) {
            if (e.kind != .file) worst = max(worst, try part(c, try c.at.real(c.a, dir, e.name) orelse return .unclear, more, left));
        } else if (e.kind == .file or e.kind == .directory) {
            if (named and (places.isSecret(e.name) or (c.at.auto and std.ascii.eqlIgnoreCase(e.name, "auth.json")))) worst = max(worst, if (c.at.auto) .secret else .hidden); // (what is only hidden is free there)
        } else worst = max(worst, try see(c, dir, e.name));
    }
    return worst;
}

fn wild(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[") != null;
}

fn max(a: Place, b: Place) Place {
    return if (@backingInt(b) > @backingInt(a)) b else a;
}

fn see(c: *Ctx, dir: []const u8, name: []const u8) Error!Place {
    const p = try c.at.of(c.a, dir, name);
    if (p != .inside and !c.home) c.home = if (try c.at.real(c.a, dir, name)) |r| places.within(r, c.at.home) else true;
    return p;
}

/// Whether a reading command looks through a folder and goes after the links in it.
pub fn through(w: []const Word, n: []const u8) bool {
    if (eql(u8, n, "rg")) return rules.anyFlag(w, "-L", "--follow");
    if (rules.in("grep egrep fgrep zgrep", n)) return rules.anyFlag(w, "-R", "--dereference-recursive");
    return eql(u8, n, "diff") and rules.anyFlag(w, "-r", "--recursive");
}

/// The worst place that a link below the folders in `w` leads to (none is named: below this one).
pub fn below(c: *Ctx, w: []const Word) Error!Place {
    var worst: Place = .inside;
    var left: usize = most;
    var any = false;
    for (c.bases.items) |b| for (w[1..]) |x| {
        if (x.text.len == 0 or x.text[0] == '-' or x.unknown or x.glob) continue;
        const dir = try c.at.real(c.a, b, x.text) orelse continue;
        if ((std.Io.Dir.cwd().statFile(c.at.io, dir, .{}) catch continue).kind != .directory) continue;
        any = true;
        worst = max(worst, try walk(c, dir, &left));
    };
    if (!any) for (c.bases.items) |b| {
        worst = max(worst, try walk(c, b, &left));
    };
    return worst;
}

fn walk(c: *Ctx, dir: []const u8, left: *usize) Error!Place {
    var worst: Place = .inside;
    var d = std.Io.Dir.cwd().openDir(c.at.io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return worst;
    defer d.close(c.at.io);
    var it = d.iterate();
    while (it.next(c.at.io) catch return .unclear) |e| {
        if (left.* == 0) return .unclear;
        left.* -= 1;
        if (e.kind == .directory) {
            worst = max(worst, try walk(c, try std.fs.path.join(c.a, &.{ dir, e.name }), left));
        } else if (e.kind != .file) worst = max(worst, try see(c, dir, e.name));
    }
    return worst;
}

/// Whether folders named in `w` hold a real key anywhere below, or something that cannot be told
/// (a link, too much): a recursive read of them then still asks in auto mode.
pub fn secretBelow(c: *Ctx, w: []const Word) Error!bool {
    var left: usize = most;
    var any = false;
    for (c.bases.items) |b| for (w[1..]) |x| {
        if (x.text.len == 0 or x.text[0] == '-' or x.unknown or x.glob) continue;
        const dir = try c.at.real(c.a, b, x.text) orelse return true;
        if ((std.Io.Dir.cwd().statFile(c.at.io, dir, .{}) catch continue).kind != .directory) continue;
        if (places.hardSecret(c.at.home, dir)) return true;
        any = true;
        if (try walkSecret(c, dir, &left)) return true;
    };
    if (!any) for (c.bases.items) |b| if (try walkSecret(c, b, &left)) return true;
    return !any;
}

fn walkSecret(c: *Ctx, dir: []const u8, left: *usize) Error!bool {
    var d = std.Io.Dir.cwd().openDir(c.at.io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return true;
    defer d.close(c.at.io);
    var it = d.iterate();
    while (it.next(c.at.io) catch return true) |e| {
        if (left.* == 0) return true;
        left.* -= 1;
        const at = try std.fs.path.join(c.a, &.{ dir, e.name });
        if (places.hardSecret(c.at.home, at)) return true;
        if (e.kind == .directory) {
            if (try walkSecret(c, at, left)) return true;
        } else if (e.kind != .file) return true; // a link or another kind: not told
    }
    return false;
}

/// `rg -g '.env*'`, also `-g '*'`: a pattern goes over what rg leaves out by itself, hidden files with
/// logins too. `w` begins with the option.
pub fn hiddenGlob(w: []const Word) bool {
    const t = w[0].text;
    if (rules.long(t, "--type-add")) return true;
    const next = if (w.len > 1) w[1].text else "";
    const g = std.mem.indexOfScalar(u8, t, 'g');
    const v = if (rules.long(t, "--glob") or rules.long(t, "--iglob"))
        (if (std.mem.indexOfScalar(u8, t, '=')) |e| t[e + 1 ..] else next)
    else if (rules.short(t, "g"))
        (if (g.? + 1 < t.len) t[g.? + 1 ..] else next)
    else
        return false;
    if (v.len == 0 or v[0] == '!') return false;
    const name = v[if (std.mem.lastIndexOfScalar(u8, v, '/')) |i| i + 1 else 0..];
    if (name.len == 0 or name[0] == '.') return true;
    for ([_][]const u8{ ".env", ".env.local", ".npmrc", ".netrc", ".pypirc", ".pgpass", ".git-credentials" }) |x| if (@import("../../../agent_tools/code_lookup/search.zig").globs(name, x)) return true;
    return false;
}
