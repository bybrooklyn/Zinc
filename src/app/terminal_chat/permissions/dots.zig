//! Dot files of the home folder, in a chat that stands on it (ground.zig): one question for the
//! task, and not one for each command. ~/.zshrc itself starts programs, so nothing writes there
//! without the user. Their yes holds in this chat for the names in the question, for more dot
//! files directly in ~ and for ~/.config/PROGRAM. When other people's text comes into the chat
//! after it, it is asked again.
//! Never covered: logins, Zinc's own folder, what starts programs with the computer or the
//! session, and deleting. Each of those asks by itself, as ever (rules.zig).
//! What such a step changes has a copy in the home's own account for /undo.
const std = @import("std");
const places = @import("places.zig");
const agents = @import("../../../agent_tools/permissions/agent_dirs.zig");
const undo_zig = @import("../../../agent_tools/undo/undo.zig");
const Undo = undo_zig.Undo;
const Change = undo_zig.Change;
const Allocator = std.mem.Allocator;

const most = 4; // names in the question
const max_made = 2000; // files in a new folder that /undo takes away again

/// A yes is never for these: they start programs by themselves, hold keys, or are Zinc's own.
const never = agents.names ++ [_][]const u8{
    ".q4z",                   ".git",            ".ssh",            ".gnupg",                   ".config/autostart",    ".config/systemd",     ".config/environment.d",
    ".config/cron",           ".config/upstart", ".config/launchd", ".config/plasma-workspace", ".local/share/systemd", ".local/share/dbus-1", ".local/share/applications",
    ".local/share/autostart",
};

pub const Kind = enum {
    no, // no dot file, or one that asks by itself
    named, // covered when the question named it
    more, // covered by any yes: directly in ~, or in ~/.config
};

/// What stands behind `home` in `path`, with / between the names on every system.
fn below(home: []const u8, path: []const u8, b: *[2048]u8) ?[]const u8 {
    if (home.len == 0 or !places.within(path, home) or path.len <= home.len + 1) return null;
    const rel = path[home.len + 1 ..];
    if (@import("builtin").os.tag != .windows) return rel;
    if (rel.len > b.len) return null;
    for (rel, b[0..rel.len]) |c, *o| o.* = if (c == '\\') '/' else c;
    return b[0..rel.len];
}

pub fn kindOf(home: []const u8, path: []const u8) Kind {
    var b: [2048]u8 = undefined;
    const rel = below(home, path, &b) orelse return .no;
    if (rel.len < 2) return .no;
    if (rel[0] != '.') return .no;
    for (never) |n| if (std.ascii.startsWithIgnoreCase(rel, n) and (rel.len == n.len or rel[n.len] == '/')) return .no;
    if (std.mem.indexOfScalar(u8, rel, '/') == null) return .more;
    return if (std.mem.startsWith(u8, rel, ".config/")) .more else .named;
}

/// What a file in the folders of Zinc and Claude Code themselves is (~/.zinc, ~/.claude, ~/.agents).
pub const Own = enum {
    no, // it is somewhere else
    words, // a skill, a command, an agent's text: like any other named place of the user's
    rights, // it says what an agent may do, or starts programs by itself: who writes it asks each time, by its name
    shut, // keys, chats, copies
};

pub fn own(home: []const u8, path: []const u8) Own {
    var b: [2048]u8 = undefined;
    const rel = below(home, path, &b) orelse return .no;
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    const top = it.next() orelse return .no;
    for (agents.names ++ [_][]const u8{".q4z"}) |d| {
        if (std.ascii.eqlIgnoreCase(top, d)) break;
    } else return .no;
    const x = it.next() orelse return .rights; // all of it
    if (it.next() == null) { // a file right there
        if (std.ascii.eqlIgnoreCase(x, "remote-auth.json") or std.ascii.eqlIgnoreCase(x, "provider-keys.json")) return .shut; // keys: no question opens them
        if (std.ascii.endsWithIgnoreCase(x, ".md")) return .words;
        if (std.ascii.startsWithIgnoreCase(x, "settings") or std.ascii.startsWithIgnoreCase(x, "mcp")) return .rights;
        for ([_][]const u8{ "allowed.json", "config.json", "config.toml", "providers.json", "keybindings.json", "hooks", "plugins" }) |n| if (std.ascii.eqlIgnoreCase(x, n)) return .rights;
        for ([_][]const u8{ ".sh", ".py", ".js", ".ts" }) |e| if (std.ascii.endsWithIgnoreCase(x, e)) return .rights; // (a hook's script, a status line)
    }
    for ([_][]const u8{ "skills", "commands", "agents", "rules", "output-styles" }) |n| if (std.ascii.eqlIgnoreCase(x, n)) return .words;
    for ([_][]const u8{ "hooks", "plugins" }) |n| if (std.ascii.eqlIgnoreCase(x, n)) return .rights;
    return .shut;
}

/// Reading only, in auto mode: what `own` calls words in ~/.claude, ~/.zinc or ~/.agents, and the
/// text Claude Code kept in ~/.claude/projects/*/memory. A chat log is never words, and a name that
/// holds a login is not either. `own` still decides over writes.
pub fn readWords(home: []const u8, path: []const u8) bool {
    if (places.hardSecret(home, path) or std.ascii.endsWithIgnoreCase(path, ".jsonl")) return false;
    var b: [2048]u8 = undefined;
    const rel = below(home, path, &b) orelse return false;
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    const top = it.next() orelse return false;
    for (agents.names) |d| {
        if (std.ascii.eqlIgnoreCase(top, d)) break;
    } else return false;
    if (own(home, path) == .words) return true;
    if (!std.ascii.eqlIgnoreCase(top, ".claude")) return false;
    const projects = it.next() orelse return false;
    const project = it.next() orelse return false;
    const memory = it.next() orelse return false;
    return std.ascii.eqlIgnoreCase(projects, "projects") and
        !std.mem.eql(u8, project, ".") and !std.mem.eql(u8, project, "..") and
        std.ascii.eqlIgnoreCase(memory, "memory");
}

/// ~/.claude/projects/<one project>: the folder whose memory/ a listing may go into.
pub fn memoryProject(home: []const u8, path: []const u8) bool {
    var b: [2048]u8 = undefined;
    const rel = below(home, path, &b) orelse return false;
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    const top = it.next() orelse return false;
    const projects = it.next() orelse return false;
    const project = it.next() orelse return false;
    if (it.next() != null) return false;
    return std.ascii.eqlIgnoreCase(top, ".claude") and std.ascii.eqlIgnoreCase(projects, "projects") and
        !std.mem.eql(u8, project, ".") and !std.mem.eql(u8, project, "..");
}

/// Why a file of `rights` is asked about, by its name.
pub fn why(a: Allocator, home: []const u8, path: []const u8) ![]const u8 {
    const x = std.fs.path.basename(path);
    const what: []const u8 = if (x[0] == '.')
        "It may change what an agent is allowed to do here"
    else if (std.ascii.eqlIgnoreCase(x, "providers.json"))
        "It changes which model answers you, and where your words go"
    else if (std.ascii.startsWithIgnoreCase(x, "settings") or std.ascii.startsWithIgnoreCase(x, "allowed") or std.ascii.startsWithIgnoreCase(x, "config"))
        "It changes what may run without asking"
    else
        "It changes which programs start by themselves";
    return std.fmt.allocPrint(a, "{s}: ~{s}.", .{ what, path[home.len..] });
}

pub const Dots = struct {
    yes: bool = false,
    web: bool = false, // other people's text was in the chat already when it was said
    names: std.ArrayList([]const u8) = .empty, // in full, from the questions the user said yes to

    pub fn covers(d: *const Dots, home: []const u8, path: []const u8) bool {
        if (!d.yes) return false;
        for (d.names.items) |n| if (places.within(path, n)) return kindOf(home, path) != .no;
        return kindOf(home, path) == .more;
    }

    /// The user said yes to `list`.
    pub fn allow(d: *Dots, a: Allocator, list: []const []const u8, web: bool) !void {
        for (list) |p| try d.names.append(a, try a.dupe(u8, p));
        d.yes = true;
        d.web = web;
    }

    pub fn forget(d: *Dots) void {
        d.* = .{};
    }

    /// Other people's text came into the chat since: the yes does not hold for what it may want.
    pub fn stale(d: *const Dots, web: bool) bool {
        return web and !d.web;
    }
};

/// What a check of a command found (rules.zig): the dot files it writes, in full.
pub const Seen = struct {
    a: Allocator,
    dots: *const Dots,
    home: []const u8,
    web: bool,
    writes: std.ArrayList([]const u8) = .empty, // the user's yes covers them
    wants: std.ArrayList([]const u8) = .empty, // and these need one
    others: std.ArrayList([]const u8) = .empty, // ordinary files of the home that it writes: they get a copy too

    /// Whether a yes could cover it.
    pub fn could(s: *const Seen, path: []const u8) bool {
        return kindOf(s.home, path) != .no;
    }

    /// An ordinary file of the home, in full, that gets written, or is made. False: a copy of it is too much.
    pub fn keep(s: *Seen, io: std.Io, path: []const u8) !bool {
        if (!places.within(path, s.home) or path.len == s.home.len) return false;
        if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file or st.size > undo_zig.max_file) return false;
        } else |_| {}
        for (s.others.items) |x| {
            if (std.mem.eql(u8, x, path)) break;
        } else try s.others.append(s.a, try s.a.dupe(u8, path));
        return true;
    }

    /// Whether the yes covers a write to `path`; if a yes could, it is remembered for the question.
    pub fn may(s: *Seen, path: []const u8) !bool {
        if (kindOf(s.home, path) == .no) return false;
        const ok = s.dots.covers(s.home, path) and !s.dots.stale(s.web);
        const l = if (ok) &s.writes else &s.wants;
        for (l.items) |x| {
            if (std.mem.eql(u8, x, path)) break;
        } else try l.append(s.a, try s.a.dupe(u8, path));
        return ok;
    }
};

/// The question's one line: "Change dot files in your home: .zshrc, .gitconfig, 6 more?"
pub fn ask(a: Allocator, home: []const u8, list: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (list.len == 1) "Change a dot file in your home: " else "Change dot files in your home: ");
    const n = if (list.len > most) most - 1 else list.len;
    for (list[0..n], 0..) |p, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", p[home.len + 1 ..] });
    if (list.len > n) try out.print(a, ", {d} more", .{list.len - n});
    try out.append(a, '?');
    return out.items;
}

/// What stands over the question: all the names, when the question has no room for them.
pub fn head(a: Allocator, home: []const u8, list: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Change {d} dot file{s}", .{ list.len, if (list.len == 1) "" else "s" });
    if (list.len > most) for (list) |p| try out.print(a, "\n~{s}", .{p[home.len..]});
    return out.items;
}

/// How the files were before a command, with a copy of each in the home's account for /undo.
pub const Watch = struct {
    list: []const Change,

    pub fn begin(u: *Undo, a: Allocator, paths: []const []const u8) !Watch {
        var l: std.ArrayList(Change) = .empty;
        for (paths) |p| {
            var rel = std.mem.trimStart(u8, p[u.root.len..], "/");
            try before(u, a, &l, rel);
            // a folder on the way there that is not there yet goes away with it
            while (std.fs.path.dirname(rel)) |up| : (rel = up) {
                u.dir.access(u.io, up, .{}) catch {
                    try before(u, a, &l, up);
                    continue;
                };
                break;
            }
        }
        return .{ .list = l.items };
    }

    fn before(u: *Undo, a: Allocator, l: *std.ArrayList(Change), rel: []const u8) !void {
        for (l.items) |c| if (std.mem.eql(u8, c.path, rel)) return;
        try l.append(a, .{ .path = rel, .was = @import("../../../agent_tools/undo/undo_apply.zig").copied(u, a, rel), .now = .none });
    }

    pub fn end(w: *const Watch, u: *Undo, a: Allocator) !void {
        var out: std.ArrayList(Change) = .empty;
        for (w.list) |c| {
            const now = @import("../../../agent_tools/undo/undo_apply.zig").look(u, a, c.path, true);
            if (now.same(c.was)) continue;
            try one(&out, a, .{ .path = c.path, .was = c.was, .now = now });
            if (c.was == .none and now == .dir) try made(u, a, c.path, &out);
        }
        if (out.items.len > 0) try u.add(.{ .changes = out.items });
    }

    fn one(out: *std.ArrayList(Change), a: Allocator, c: Change) !void {
        for (out.items) |x| if (std.mem.eql(u8, x.path, c.path)) return;
        try out.append(a, c);
    }

    fn made(u: *Undo, a: Allocator, dir: []const u8, out: *std.ArrayList(Change)) !void {
        var d = u.dir.openDir(u.io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer d.close(u.io);
        var it = d.iterate();
        while (it.next(u.io) catch return) |e| {
            if (out.items.len > max_made) return; // (what is left stays, and /undo says that the folder is not empty)
            const rel = try std.fs.path.join(a, &.{ dir, e.name });
            const now = @import("../../../agent_tools/undo/undo_apply.zig").look(u, a, rel, true);
            try one(out, a, .{ .path = rel, .was = .none, .now = now });
            if (now == .dir) try made(u, a, rel, out);
        }
    }
};

test "dots: which files a yes covers" {
    const h = "/h";
    const T = struct { []const u8, Kind };
    for ([_]T{
        .{ "/h/.zshrc", .more },               .{ "/h/.config/nvim/init.lua", .more }, .{ "/h/.config/starship.toml", .more },
        .{ "/h/.vim/vimrc", .named },          .{ "/h/.zinc/allowed.json", .no },      .{ "/h/.zinc", .no },
        .{ "/h/.ssh/config", .no },            .{ "/h/.config/autostart/x", .no },     .{ "/h/.config/systemd/user/x.service", .no },
        .{ "/h/.git/hooks/post-commit", .no }, .{ "/h/.gitconfig", .more },            .{ "/h/notes/a", .no },
        .{ "/h", .no },                        .{ "/etc/.x", .no },                    .{ "/h/.SSH/config", .no },
        .{ "/home2/.zshrc", .no },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], kindOf(h, t[0]));
    }
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var d: Dots = .{};
    try std.testing.expect(!d.covers(h, "/h/.zshrc"));
    try d.allow(a, &.{"/h/.vim"}, false);
    for ([_][]const u8{ "/h/.zshrc", "/h/.vim/vimrc", "/h/.config/nvim/x" }) |p| try std.testing.expect(d.covers(h, p));
    for ([_][]const u8{ "/h/.emacs.d/init.el", "/h/.zinc/x", "/h/.config/autostart/x", "/h/notes" }) |p| try std.testing.expect(!d.covers(h, p));
    try std.testing.expect(!d.stale(false) and d.stale(true));
}

test "dots: what lies in the folders of Zinc and Claude Code themselves" {
    const T = struct { []const u8, Own };
    for ([_]T{
        .{ "/h/.claude/skills/x/SKILL.md", .words }, .{ "/h/.zinc/commands/a.md", .words },          .{ "/h/.claude/CLAUDE.md", .words },
        .{ "/h/.zinc/allowed.json", .rights },       .{ "/h/.claude/settings.json", .rights },       .{ "/h/.claude/settings.local.json", .rights },
        .{ "/h/.claude/hooks/a.sh", .rights },       .{ "/h/.zinc/plugins/p/plugin.toml", .rights }, .{ "/h/.zinc/providers.json", .rights },
        .{ "/h/.claude/line.sh", .rights },          .{ "/h/.zinc/provider-keys.json", .shut },      .{ "/h/.zinc/remote-auth.json", .shut },
        .{ "/h/.claude/.credentials.json", .shut },  .{ "/h/.zinc/conversations/a.jsonl", .shut },   .{ "/h/.claude/projects/x/y.jsonl", .shut },
        .{ "/h/.zinc", .rights },                    .{ "/h/.CLAUDE/settings.json", .rights },       .{ "/h/.zshrc", .no },
        .{ "/h/notes/.claude/settings.json", .no },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], own("/h", t[0]));
    }
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectEqualStrings("It changes what may run without asking: ~/.claude/settings.json.", try why(ar.allocator(), "/h", "/h/.claude/settings.json"));
    try std.testing.expectEqualStrings("It changes which programs start by themselves: ~/.claude/hooks/a.sh.", try why(ar.allocator(), "/h", "/h/.claude/hooks/a.sh"));
}

test "dots: reading words and a project's memory, nothing that holds a login or a chat" {
    for ([_][]const u8{
        "/h/.claude/CLAUDE.md",                   "/h/.claude/skills/x/SKILL.md",             "/h/.zinc/commands/a.md",       "/h/.agents/rules/r.txt",
        "/h/.claude/projects/p/memory/MEMORY.md", "/h/.claude/projects/p/memory/sub/fact.md", "/h/.claude/projects/p/memory",
    }) |p| {
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(readWords("/h", p));
    }
    for ([_][]const u8{
        "/h/.claude/.credentials.json",           "/h/.zinc/provider-keys.json",       "/h/.zinc/remote-auth.json",              "/h/.claude/settings.json",
        "/h/.claude/settings.local.json",         "/h/.zinc/providers.json",           "/h/.zinc/conversations/a.jsonl",         "/h/.claude/projects/p/y.jsonl",
        "/h/.claude/projects/p/memory/log.JSONL", "/h/.claude/projects/p/memory/.env", "/h/.claude/projects/p/memory/token.txt", "/h/.claude/hooks/a.sh",
        "/h/.claude/projects/p/other.md",         "/h/.q4z/commands/a.md",             "/h/.ssh/id_ed25519",                     "/h/.config/gh/hosts.yml",
        "/h/.claude/skills/x/.env",
    }) |p| {
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(!readWords("/h", p));
    }
    try std.testing.expect(memoryProject("/h", "/h/.claude/projects/p"));
    try std.testing.expect(!memoryProject("/h", "/h/.claude/projects/p/memory"));
    try std.testing.expect(!memoryProject("/h", "/h/.claude/projects"));
    // a write there is still shut to `own`, as ever
    try std.testing.expectEqual(Own.shut, own("/h", "/h/.claude/projects/p/memory/MEMORY.md"));
}

test "dots: the question names a few and counts the rest" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("Change a dot file in your home: .zshrc?", try ask(a, "/h", &.{"/h/.zshrc"}));
    try std.testing.expectEqualStrings("Change dot files in your home: .a, .b, .config/c, 2 more?", try ask(a, "/h", &.{ "/h/.a", "/h/.b", "/h/.config/c", "/h/.d", "/h/.e" }));
    try std.testing.expectEqualStrings("Change 1 dot file", try head(a, "/h", &.{"/h/.zshrc"}));
    try std.testing.expectEqualStrings("Change 5 dot files\n~/.a\n~/.b\n~/.config/c\n~/.d\n~/.e", try head(a, "/h", &.{ "/h/.a", "/h/.b", "/h/.config/c", "/h/.d", "/h/.e" }));
}
