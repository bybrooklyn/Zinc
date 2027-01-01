//! Skills (docs/29): folders with a SKILL.md, found once when the chat starts. The model sees
//! one line of each and loads one with the `skill` tool; the user runs one with /name. A
//! loaded skill's folder can be read, and a sandboxed command sees it, read-only.
const std = @import("std");
const fit = @import("skills_fit.zig");
const file = @import("skill_file.zig");
const cmds = @import("../slash_commands/commands.zig");
const instructions = @import("instructions.zig");
const beneath = @import("../../../agent_tools/files/beneath.zig");
const text_mod = @import("../screen/text.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

pub const places = @import("../../../agent_tools/permissions/agent_dirs.zig").skills;
const held = @import("../permissions/held_dirs.zig");
const max_file = 1 << 20;
const max_text = 48 << 10; // as read_file gives at most
const max_skills = 200;

/// Every chat starts with the list, and the model reads all of it: about 1,000 tokens.
const max_rules = 3600;

pub const Skill = struct {
    name: []const u8,
    about: []const u8,
    hint: []const u8 = "", // its arguments, as it names them
    dir: []const u8, // its links followed
    at: []const u8, // as it was found
    project: bool, // the repository's, not the user's own
    model: bool,
    user: bool,
    broken: bool,
    /// One file of .claude/commands, not a folder with a SKILL.md: `file` in `dir`.
    command: bool = false,
    file: []const u8 = "SKILL.md",
    /// A project's command: its file as the user said yes to it (claude_project.zig).
    sum: [32]u8 = @splat(0),
    /// Claude Code's notes (claude_memory.zig): a folder to read, not a skill to call.
    memory: bool = false,
};

pub const Skills = struct {
    io: std.Io = undefined,
    home: []const u8 = "",
    all: []const Skill = &.{},
    open: []bool = &.{}, // loaded in this chat
    /// What "/" offers of them (menu.zig). Fixed for the chat: any thread may read it.
    menu: []const cmds.Named = &.{},
    /// Their part of the system prompt; empty: none for the model, so no `skill` tool.
    rules: []const u8 = "",
    /// The project's folders that are not loaded from until the user says so (held_dirs.zig).
    held: []const []const u8 = &.{},
    /// ~/.zinc/held-folders is there and cannot be read: nothing at all was loaded.
    unread: bool = false,

    /// Text of the repository's is in the prompt or can get there (instructions.fromProject).
    pub fn fromProject(s: *const Skills) bool {
        for (s.all) |k| if (k.project) return true;
        return false;
    }

    /// Another chat: its model has seen none of them.
    pub fn forget(s: *Skills) void {
        for (s.all, s.open) |k, *o| o.* = k.memory;
    }

    pub fn find(s: *const Skills, name: []const u8) ?usize {
        for (s.all, 0..) |k, i| if (std.mem.eql(u8, k.name, name)) return i;
        return null;
    }

    /// Its text, with `args` in it, after a line that says where it is from.
    pub fn load(s: *Skills, a: Allocator, i: usize, args: []const u8) ![]const u8 {
        return s.loadIn(a, i, args, true);
    }

    fn loadIn(s: *Skills, a: Allocator, i: usize, args: []const u8, end: bool) ![]const u8 {
        const k = s.all[i];
        const dir = try std.Io.Dir.cwd().openDir(s.io, k.dir, .{ .iterate = true });
        defer dir.close(s.io);
        const raw = try readAll(a, s.io, dir, k.file, k.project);
        if (k.command and k.project and !std.mem.eql(u8, &sumOf(raw), &k.sum)) return error.ChangedSinceYourYes;
        const got = try file.parse(a, raw);
        s.open[i] = true;
        var body = try file.fillIn(a, got.body, args, k.dir, end);
        if (body.len > max_text) body = try std.fmt.allocPrint(a, "{s}\n[cut here: the rest is in {s}/SKILL.md]", .{ text_mod.completePrefix(body[0..max_text]), k.dir });
        const more = if (!k.command and hasMore(s.io, dir)) " The files it names are in that folder: give read_file and run_command their full path." else "";
        return std.fmt.allocPrint(a, "The {s} \"{s}\", from {s}.{s}\n\n{s}", .{ if (k.command) "command" else "skill", k.name, k.dir, more, body });
    }

    pub const In = struct { i: usize, rel: []const u8 };

    /// The skill whose folder `path` is in, and the path in that folder.
    pub fn holding(s: *const Skills, a: Allocator, path: []const u8) !?In {
        const p = if (std.mem.startsWith(u8, path, "~/")) try std.mem.concat(a, u8, &.{ s.home, path[1..] }) else path;
        for (s.all, 0..) |k, i| if (!k.command) for ([_][]const u8{ k.dir, k.at }) |d| {
            if (std.mem.startsWith(u8, p, d) and (p.len == d.len or std.fs.path.isSep(p[d.len])))
                return .{ .i = i, .rel = if (p.len > d.len + 1) p[d.len + 1 ..] else "." };
        };
        return null;
    }

    /// The project's commands, once the user said yes: in the list, the menu and the prompt's list.
    /// One of them goes before a command of the user's own by that name; a skill goes before both.
    pub fn add(s: *Skills, a: Allocator, io: std.Io, more: []const Skill, cwd: []const u8) !void {
        if (s.unread or more.len == 0) return;
        var list: std.ArrayList(Skill) = .empty;
        try list.appendSlice(a, s.all);
        next: for (more) |k| {
            for (list.items) |*x| if (std.mem.eql(u8, x.name, k.name)) {
                if (x.command and !x.project) x.* = k;
                continue :next;
            };
            if (list.items.len < max_skills) try list.append(a, k);
        }
        const up = try instructions.chain(a, io, instructions.realDir(a, io, cwd) orelse cwd);
        s.* = try finish(a, io, s.home, &list, up[0], s.held);
    }

    /// The loaded ones' folders, for the sandbox.
    pub fn dirs(s: *const Skills, a: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (s.all, s.open) |k, o| if (o and !k.command) try out.append(a, k.dir);
        return out.items;
    }
};

/// Whether `b` can stand in a skill's name.
pub fn letter(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b == '-';
}

pub fn space(b: u8) bool {
    return b == ' ' or b == '\n' or b == '\t';
}

/// The texts of the skills that the message `t` names after its first word ("fix this with /tdd"), each
/// as if it had been called with the message; "": it names none. A path is no name.
pub fn named(c: *Chat, a: Allocator, t: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var had: [most_named]usize = undefined;
    var n: usize = 0;
    var i: usize = 0;
    next: while (std.mem.indexOfScalarPos(u8, t, i, '/')) |at| {
        i = at + 1;
        if (at == 0 or !space(t[at - 1])) continue;
        var e = i;
        while (e < t.len and letter(t[e])) e += 1;
        if (e < t.len and !space(t[e]) and std.mem.indexOfScalar(u8, ",.;:!?)", t[e]) == null) continue;
        const k = c.skills.find(t[i..e]) orelse continue;
        if (!c.skills.all[k].user or cmds.taken(t[i..e])) continue;
        for (had[0..n]) |x| if (x == k) continue :next;
        if (n == most_named) break;
        had[n] = k;
        n += 1;
        const args = std.mem.trim(u8, try std.mem.concat(a, u8, &.{ t[0..at], std.mem.trimStart(u8, t[e..], " ") }), " \t\n");
        const body = c.skills.loadIn(a, k, args, false) catch |err| {
            try c.fail("{s}/{s} cannot be read ({s})", .{ c.skills.all[k].dir, c.skills.all[k].file, @errorName(err) });
            continue;
        };
        try out.print(a, "{s}{s}", .{ if (out.items.len > 0) "\n\n" else "", body });
    }
    return out.items;
}
const most_named = 4; // in one message: each can be long

/// The skills of the project (`cwd`, and up to its git root: the nearest wins) and the
/// user's own. The project's wins when two have one name.
pub fn find(a: Allocator, io: std.Io, home: []const u8, cwd: []const u8) !Skills {
    var list: std.ArrayList(Skill) = .empty;
    const here = instructions.realDir(a, io, cwd) orelse cwd;
    const up = try instructions.chain(a, io, here);
    var own: [places.len]?[]const u8 = undefined;
    for (places, &own) |p, *o| o.* = instructions.realDir(a, io, try std.fs.path.join(a, &.{ home, p }));
    var kept: std.ArrayList([]const u8) = .empty;
    const held_ = held.list(a, io, home) catch return .{ .unread = true };
    var n = up.len;
    while (n > 0) : (n -= 1) for (places) |p| {
        const at = try std.fs.path.join(a, &.{ up[n - 1], p });
        const real = instructions.realDir(a, io, at) orelse continue;
        const mine = for (own) |o| {
            if (o != null and std.mem.eql(u8, o.?, real)) break true;
        } else false;
        if (mine) continue; // started in HOME, or HOME is a repository
        const by_name = std.fs.path.dirname(at).?; // held by the name it has, or by where it lies
        if (held.holds(held_, by_name)) {
            try kept.append(a, by_name);
        } else if (held.holds(held_, real)) {
            try kept.append(a, std.fs.path.dirname(real).?);
        } else try scan(a, io, at, up[0], &list);
    };
    var i: usize = 0; // one skill that is a link into a held folder
    while (i < list.items.len) if (held.holds(held_, list.items[i].dir)) {
        _ = list.orderedRemove(i);
    } else {
        i += 1;
    };
    for (places, own) |p, o| if (o != null) try scan(a, io, try std.fs.path.join(a, &.{ home, p }), null, &list);
    // Claude Code's commands, the user's own: after the skills, which go before one of the same name.
    // The project's wait for a yes (claude_project.zig); a held folder's is only named.
    n = up.len;
    while (n > 0) : (n -= 1) {
        const at = try std.fs.path.join(a, &.{ up[n - 1], ".claude" });
        if (std.mem.eql(u8, up[n - 1], home) or !held.holds(held_, at)) continue;
        for (kept.items) |x| {
            if (std.mem.eql(u8, x, at)) break;
        } else if (instructions.realDir(a, io, try std.fs.path.join(a, &.{ at, "commands" })) != null) try kept.append(a, at);
    }
    try commands(a, io, try std.fs.path.join(a, &.{ home, ".claude" }), null, &list);
    return finish(a, io, home, &list, up[0], kept.items);
}

fn finish(a: Allocator, io: std.Io, home: []const u8, list: *std.ArrayList(Skill), top: []const u8, kept: []const []const u8) !Skills {
    std.mem.sort(Skill, list.items, {}, struct {
        fn lt(_: void, x: Skill, y: Skill) bool {
            return if (x.project != y.project) x.project else std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    var menu: std.ArrayList(cmds.Named) = .empty;
    for (list.items) |k| if (k.user and !cmds.taken(k.name)) try menu.append(a, .{ .name = try std.mem.concat(a, u8, &.{ "/", k.name }), .desc = try cut(a, k.about, 100), .arg = .optional, .hint = try cut(a, k.hint, 100) });
    const open = try a.alloc(bool, list.items.len);
    for (list.items, open) |k, *o| o.* = k.memory;
    return .{ .io = io, .home = home, .all = list.items, .open = open, .menu = menu.items, .rules = try rules(a, list.items, try fit.project(a, io, top)), .held = kept };
}

/// The skills in one folder. `root`: a repository's, which must not lead out of it.
fn scan(a: Allocator, io: std.Io, at: []const u8, root: ?[]const u8, list: *std.ArrayList(Skill)) !void {
    var d = std.Io.Dir.cwd().openDir(io, at, .{ .iterate = true }) catch return;
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (e.name[0] != '.' and e.kind != .file and names.items.len < 1000) try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    next: for (names.items) |n| {
        if (list.items.len == max_skills) return;
        const path = try std.fs.path.join(a, &.{ at, n });
        const real = instructions.realDir(a, io, path) orelse continue;
        if (root) |r| if (!instructions.beneath(r, real)) continue;
        const dir = std.Io.Dir.cwd().openDir(io, real, .{}) catch continue;
        defer dir.close(io);
        const k = try file.parse(a, readAll(a, io, dir, "SKILL.md", root != null) catch continue);
        const name = try plain(a, if (k.name.len > 0) k.name else n);
        if (name.len == 0) continue;
        for (list.items) |x| if (std.mem.eql(u8, x.name, name) or std.mem.eql(u8, x.dir, real)) continue :next;
        try list.append(a, .{ .name = name, .about = k.about, .hint = k.hint, .dir = real, .at = path, .project = root != null, .model = k.model, .user = k.user, .broken = k.broken });
    }
}

/// The files of one `.claude/commands`: /name is the file's name. No `!` line of it is run.
pub fn commands(a: Allocator, io: std.Io, claude: []const u8, repo: ?[]const u8, list: *std.ArrayList(Skill)) !void {
    next: for (try @import("claude_dirs.zig").files(a, io, claude, "commands", repo)) |f| {
        if (list.items.len == max_skills) return;
        const k = try file.parse(a, f.raw);
        const name = try plain(a, std.fs.path.stem(f.name));
        if (name.len == 0) continue;
        for (list.items) |x| if (std.mem.eql(u8, x.name, name)) continue :next;
        try list.append(a, .{ .name = name, .about = k.about, .hint = k.hint, .dir = f.dir, .at = f.dir, .project = repo != null, .model = k.model, .user = k.user, .broken = k.broken, .command = true, .file = f.name, .sum = sumOf(f.raw) });
    }
}

pub fn sumOf(raw: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &out, .{});
    return out;
}

/// SKILL.md or a command's file. A repository's must be in its folder; the user's own may be a link.
fn readAll(a: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, project: bool) ![]const u8 {
    const f = if (project) try beneath.openRead(io, dir, name) else blk: {
        if ((try dir.statFile(io, name, .{})).kind != .file) return error.NotAFile; // a FIFO would block the open
        break :blk try dir.openFile(io, name, .{});
    };
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    return r.interface.allocRemaining(a, .limited(max_file));
}

fn hasMore(io: std.Io, dir: std.Io.Dir) bool {
    var it = dir.iterate();
    while (it.next(io) catch null) |e| if (e.name[0] != '.' and !std.mem.eql(u8, e.name, "SKILL.md")) return true;
    return false;
}

/// A name that is one word after a slash: letters, digits, "-" and "_".
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s[0..@min(s.len, 64)]) |b| {
        const ok = std.ascii.isAlphanumeric(b) or b == '_';
        if (ok) try out.append(a, b) else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') try out.append(a, '-');
    }
    return std.mem.trim(u8, out.items, "-");
}

/// At most `max` bytes, cut after a word.
fn cut(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    if (s.len <= max) return s;
    const t = text_mod.completePrefix(s[0..max]);
    const at = std.mem.lastIndexOfScalar(u8, t, ' ') orelse t.len;
    return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, t[0..if (at > max / 2) at else t.len], " ,.;:"), "…" });
}

const intro = "Skills are the user's own instructions for one kind of task. Before you start a task, go through this list. When one fits, even in part, load it with the skill tool first, before you look at anything else, and follow it: it knows what you would have to find out or ask.";

const few = 1200; // bytes of the list that nobody minds: then all are told

/// The list for the system prompt: the more skills, the less is said of each. In a long one those
/// that have nothing to do with the project (skills_fit.zig) are only named.
fn rules(a: Allocator, all: []const Skill, p: fit.Project) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest: std.ArrayList(u8) = .empty;
    var long = false;
    for ([_]usize{ 160, 160, 110, 70, 40 }, 0..) |max, i| {
        out.clearRetainingCapacity();
        rest.clearRetainingCapacity();
        for (all) |k| if (k.model) {
            if (long and !k.project and !try fit.fits(a, p, k.name, k.about))
                try rest.print(a, "{s}{s}", .{ if (rest.items.len > 0) ", " else "\nAlso there, mostly for other work: ", k.name })
            else
                try out.print(a, "\n- {s}: {s}", .{ k.name, try cut(a, k.about, max) });
        };
        if (out.items.len + rest.items.len == 0) return "";
        long = true;
        if (intro.len + out.items.len + rest.items.len <= if (i == 0) intro.len + few else max_rules) break;
    } else {
        if (rest.items.len > max_rules / 3) {
            rest.items.len = std.mem.lastIndexOfScalar(u8, rest.items[0 .. max_rules / 3], ',').?;
            try rest.appendSlice(a, " and more");
        }
        out.items.len = std.mem.lastIndexOfScalar(u8, out.items[0..@min(out.items.len, max_rules - intro.len - rest.items.len)], '\n') orelse 0;
    }
    return std.mem.concat(a, u8, &.{ intro, out.items, rest.items });
}

/// `/skills`.
pub fn show(c: *Chat) !void {
    const all = c.skills.all;
    if (all.len == 0) return c.note("No skills. A skill is a folder with a SKILL.md in .claude/skills, here or in your home folder. New ones count from the next start.", .{});
    try c.note("/name runs one. The model also loads one when it fits.", .{});
    for (all) |k| if (!k.memory) {
        const how: []const u8 = if (k.broken) ", only you can run it: its --- header does not close" else if (cmds.taken(k.name)) ", only the model can load it: the name is a command's here" else if (!k.user) ", only the model can load it" else if (!k.model) ", only you can run it" else "";
        var b: [160]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&b);
        try c.note("/{s}, {s}{s}: {s}", .{ k.name, if (k.project) "this project's" else "yours", how, try cut(fba.allocator(), k.about, 120) });
    };
}

test {
    _ = file;
    _ = @import("skills_test.zig");
}
