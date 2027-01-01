//! Auto mode in the chat (coder.zig): a command runs where it can work, and nobody has to know where that
//! is. What asks at all is in rules_auto.zig; a yes holds for its kind for the rest of the chat.
const std = @import("std");
const builtin = @import("builtin");
const rules = @import("rules.zig");
const places = @import("places.zig");
const hot = @import("hot.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const tool = @import("../../../agent_tools/tool.zig");
const Coder = @import("../coding/coder.zig").Coder;
const Sink = @import("../turn.zig").Sink;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const Yes = struct { to: []const u8, web: bool }; // web: other people's text was in the chat by then

pub const Quiet = struct {
    folders: places.Granted = .{}, // a yes: same folder and kind again in this chat (places.zig)
    yes: std.ArrayList(Yes) = .empty, // owned
    ran: [32]u64 = @splat(0), // the last commands that had their try the usual way
    at: usize = 0,
    failed: bool = false, // the last one failed for want of what it only has as the user
    second: bool = false, // this is its second go
    no: struct { to: u64 = 0, left: usize = 0 } = .{}, // the user said no to so many more of this kind

    pub fn deinit(q: *Quiet, gpa: Allocator) void {
        for (q.yes.items) |y| gpa.free(y.to);
        q.yes.deinit(gpa);
        q.folders.deinit(gpa);
        q.* = .{};
    }

    /// Remember what a yes to `cmd` covers: its folders and kinds (rules.zig, `grantsFor`).
    pub fn remember(q: *Quiet, gpa: Allocator, a: Allocator, at: *const places.Places, cmd: []const u8, web: bool) !void {
        for (try rules.grantsFor(a, at, cmd)) |x| try q.folders.allow(gpa, x.kind, x.dir, web);
    }

    /// What was said yes to, by the question's title or by what a command is told to do. A yes from before
    /// other people's text came into the chat does not hold for what that text may want.
    pub fn holds(q: *const Quiet, to: []const u8, web: bool) bool {
        for (q.yes.items) |y| if (eql(u8, y.to, to) and (y.web or !web)) return true;
        return false;
    }

    pub fn agree(q: *Quiet, gpa: Allocator, to: []const u8, web: bool) !void {
        if (to.len == 0 or q.holds(to, web)) return;
        const own = try gpa.dupe(u8, to);
        errdefer gpa.free(own);
        try q.yes.append(gpa, .{ .to = own, .web = web });
    }

    /// The same no is for `n` more commands of this reply: they stood in the question.
    pub fn refuse(q: *Quiet, to: []const u8, n: usize) void {
        q.no = .{ .to = std.hash.Wyhash.hash(2, to), .left = n };
    }

    pub fn refused(q: *Quiet, to: []const u8) bool {
        if (q.no.left == 0 or q.no.to != std.hash.Wyhash.hash(2, to)) return false;
        q.no.left -= 1;
        return true;
    }

    fn tried(q: *const Quiet, cmd: []const u8) bool {
        const h = std.hash.Wyhash.hash(1, cmd);
        for (q.ran) |x| if (x == h) return true;
        return false;
    }

    pub fn note(q: *Quiet, cmd: []const u8) void {
        if (q.tried(cmd)) return;
        q.ran[q.at % q.ran.len] = std.hash.Wyhash.hash(1, cmd);
        q.at += 1;
    }
};

/// Whether a title says all that its yes would be for: "Run this with pass?" does not say which password.
pub fn whole(title: []const u8) bool {
    return title.len > 0 and !std.mem.startsWith(u8, title, "Run this") and !std.mem.startsWith(u8, title, "Can I run this") and std.mem.indexOf(u8, title, "sudo") == null;
}

/// Somebody is there, and wants to be asked about real damage only.
pub fn on(c: *const Coder, sink: Sink) bool {
    return builtin.os.tag != .windows and (c.mode == .auto or c.yolo) and !c.planning and sink.approve != null and !c.forProgram();
}

/// `at` with the rules of auto mode.
pub fn look(c: *Coder, at: places.Places) places.Places {
    var p = at;
    p.auto = true;
    p.grants = &c.quiet.folders;
    p.web = c.web;
    p.kept = !c.bare() and c.project.undo.base.len > 0;
    p.undo = if (p.kept) &c.project.undo else null;
    return p;
}

/// What a yes to the question `cmd` asks also covers in this chat (Granted, places.zig):
/// the folders and kinds of `grantsFor`, in words. A folder of real keys is left out:
/// a yes there covers nothing more, the next such file asks again (grantedReal).
pub fn coversNote(a: Allocator, at: *const places.Places, cmd: []const u8) ![]const u8 {
    const T = struct {
        fn short(b: Allocator, home: []const u8, dir: []const u8) ![]const u8 {
            if (home.len == 0 or !places.within(dir, home)) return dir;
            if (dir.len == home.len) return "~";
            return std.fmt.allocPrint(b, "~{s}", .{dir[home.len..]});
        }
    };
    var parts: std.ArrayList([]const u8) = .empty;
    for (try rules.grantsFor(a, at, cmd)) |x| {
        if (places.hardSecret(at.home, x.dir)) continue;
        const verb: []const u8 = switch (x.kind) {
            .read => "reading",
            .write => "changing",
            .delete => "deleting",
        };
        try parts.append(a, try std.fmt.allocPrint(a, "{s} other files in {s}", .{ verb, try T.short(a, at.home, x.dir) }));
    }
    if (parts.items.len == 0) return "";
    var list: std.ArrayList(u8) = .empty;
    for (parts.items, 0..) |p, i| {
        if (i > 0) try list.appendSlice(a, if (i + 1 == parts.items.len) " and " else ", ");
        try list.appendSlice(a, p);
    }
    return std.fmt.allocPrint(a, "Yes also covers {s} for this chat.", .{list.items});
}

/// The same for a look beside the one that counts: what a sudo in it says is not written down (sudo.zig).
pub fn apart(c: *Coder, a: Allocator) !places.Places {
    var p = look(c, c.where(false));
    if (p.sudo) |s| {
        const own = try a.create(@TypeOf(s.*));
        own.* = s.*;
        own.known = null;
        p.sudo = own;
    }
    return p;
}

/// Whether a command runs as the user. `asked`: the model wants that; `outside`: so it would be.
/// What needs their logins or their home goes there by itself, whatever the model said; what needs
/// nothing of it has a try without first, which asks nobody.
pub fn goes(c: *Coder, a: Allocator, cmd: []const u8, asked: bool, outside: bool, sink: Sink) !bool {
    if (!on(c, sink)) return outside;
    const x = try rules.outside(a, &try apart(c, a), cmd);
    // (what would be asked about goes there only when it could never work without: a login of git's or gh's)
    if (x.needs == .login or (x.v != .ask and (x.needs == .user or x.into.len > 0))) return true;
    if (x.v == .run and builtin.os.tag == .linux) if (c.tmp) |t| if (try @import("scratch.zig").theirs(a, c.project.io, cmd, t)) return true;
    if (!asked or c.bare()) return outside;
    return x.needs != .none or c.quiet.tried(cmd);
}

/// The commands after this one in the same reply that would ask the same, so that one question is for all.
pub fn alike(c: *Coder, a: Allocator, title: []const u8, key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const at = try apart(c, a);
    for (c.rest) |x| {
        if (!eql(u8, x.name, "run_command")) continue;
        const v = js.parse(a, x.args) catch continue;
        if (v != .object) continue;
        const cmd = std.mem.trim(u8, tool.str(v.object, "command") orelse continue, " \t\r\n");
        const r = try rules.outside(a, &at, cmd);
        const same = switch (r.v) {
            .run => false,
            .judge => key.len > 0 and r.keys.len == 1 and eql(u8, r.keys[0], key),
            .ask => title.len > 0 and eql(u8, (try hot.find(a, &at, cmd, true)).title, title),
        };
        if (same) try out.append(a, cmd);
    }
    return out.items;
}

/// "Push 3 branches?", "Run gh issue create 2 times?"
pub fn many(a: Allocator, title: []const u8, key: []const u8, n: usize) ![]const u8 {
    if (eql(u8, key, "git push")) return if (n == 1) "Push this branch?" else std.fmt.allocPrint(a, "Push {d} branches?", .{n});
    const one = if (title.len > 0) title else if (key.len > 0 and key.len <= 40) try std.fmt.allocPrint(a, "Run {s}?", .{key}) else return "";
    if (n == 1 or std.mem.startsWith(u8, one, "Can I read ") or std.mem.startsWith(u8, one, "Can I change ")) return one;
    return std.fmt.allocPrint(a, "{s} {d} times?", .{ std.mem.trimEnd(u8, one, "?"), n });
}

/// Whether a command that failed did so because it had neither the user's logins nor their home, screen
/// and services. `hidden`: it named something of theirs that it did not get to see.
pub fn wants(a: Allocator, text: []const u8, cmd: []const u8, hidden: bool) !bool {
    _ = a;
    const end = text[text.len -| (8 << 10)..];
    if (std.mem.indexOf(u8, end, again) != null) return true;
    if (hidden and missed(end)) return true;
    for ([_][]const u8{
        "Read-only file system",        "could not read Username",  "Permission denied (publickey",        "gh auth login", "cannot open display", "Can't open display",
        "could not connect to display", "Failed to connect to bus", "Cannot connect to the Docker daemon",
    }) |s| if (std.mem.indexOf(u8, end, s) != null) return true;
    // a service of this computer's own
    if (std.ascii.findIgnoreCase(end, "refused") != null) for ([_][]const u8{ end, cmd }) |s| for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]", "host.docker.internal" }) |h| if (std.mem.indexOf(u8, s, h) != null) return true;
    return false;
}

/// Something that it wanted was not there.
pub fn missed(text: []const u8) bool {
    for ([_][]const u8{ "o such file", "ot found", "annot access", "annot open", "oes not exist", "ENOENT" }) |s| if (std.mem.indexOf(u8, text, s) != null) return true;
    return false;
}

/// How each note ends that says why a command could not work as it ran (shell_mac.zig, seatbelt.zig).
pub const again = @import("../../../agent_tools/shell/shell.zig").as_user;

test "quiet: a yes holds for its kind, but not for what text from the web may want later" {
    const gpa = std.testing.allocator;
    var q: Quiet = .{};
    defer q.deinit(gpa);
    try q.agree(gpa, "git push", false);
    try std.testing.expect(q.holds("git push", false) and !q.holds("git push", true) and !q.holds("npm publish", false));
    try q.agree(gpa, "git push", true);
    try std.testing.expect(q.holds("git push", true) and q.holds("git push", false));
    try std.testing.expect(!q.tried("make"));
    q.note("make");
    for (0..20) |i| q.note(&.{@intCast(i)});
    try std.testing.expect(q.tried("make"));
    for (20..60) |i| q.note(&.{@intCast(i)});
    try std.testing.expect(!q.tried("make"));
    for ([_][]const u8{ "", "Run this with pass?", "Run sudo ls?" }) |t| try std.testing.expect(!whole(t));
    for ([_][]const u8{ "Run git push --force?", "Can I read .netrc in ~?" }) |t| try std.testing.expect(whole(t));
}

test "quiet: one question for several of a kind says how many" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, []const u8, usize, []const u8 }{
        .{ "", "git push", 3, "Push 3 branches?" },                       .{ "", "git push", 1, "Push this branch?" },     .{ "Run gh issue create?", "", 2, "Run gh issue create 2 times?" },
        .{ "Can I read .netrc in ~?", "", 2, "Can I read .netrc in ~?" }, .{ "", "gh pr create", 1, "Run gh pr create?" }, .{ "", "", 1, "" },
    }) |t| try std.testing.expectEqualStrings(t[3], try many(a, t[0], t[1], t[2]));
}

test "quiet: what a command failed for" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, []const u8, bool, bool };
    for ([_]T{
        .{ "touch: cannot touch 'x': Read-only file system", "touch x", false, true },
        .{ "connect ECONNREFUSED 127.0.0.1:5432", "npm test", false, true },
        .{ "curl: (7) Failed to connect: Connection refused", "curl localhost:3000", false, true },
        .{ "curl: (7) Failed to connect: Connection refused", "curl e.example", false, false },
        .{ "cat: x: No such file or directory", "cat x", false, false },
        .{ "cat: x: No such file or directory", "cat x", true, true },
        .{ "FAIL 3 of 40", "make test", true, false },
        .{ "git@github.com: Permission denied (publickey).", "make release", false, true },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[3], try wants(a, t[0], t[1], t[2]));
    }
}
