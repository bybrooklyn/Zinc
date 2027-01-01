//! Claude Code's custom agents (.claude/agents/*.md) as kinds of subagent: the file's text is the
//! subagent's role, and `tools` and `disallowedTools` narrow what it may use. Nothing in such a file
//! widens what runs without a question; its model and permission mode are not taken.
const std = @import("std");
const file = @import("skill_file.zig");
const dirs = @import("claude_dirs.zig");
const Allocator = std.mem.Allocator;

pub const Agent = struct {
    name: []const u8,
    about: []const u8,
    role: []const u8,
    tools: []const u8 = "",
    without: []const u8 = "",
    project: bool,
    sum: [32]u8 = @splat(0), // of its file

    /// Whether it may call Zinc's tool `name`.
    pub fn may(x: Agent, name: []const u8) bool {
        if (named(x.without, name)) return false;
        return x.tools.len == 0 or named(x.tools, name);
    }
};

/// Claude's name of a tool, and what it is here.
const theirs = [_]struct { []const u8, []const []const u8 }{
    .{ "Read", &.{ "read_file", "symbol" } },       .{ "Grep", &.{ "search", "symbol" } }, .{ "Glob", &.{"search"} },
    .{ "Write", &.{"write_file"} },                 .{ "Edit", &.{"edit_file"} },          .{ "MultiEdit", &.{"edit_file"} },
    .{ "Bash", &.{ "run_command", "background" } }, .{ "WebSearch", &.{"web_search"} },    .{ "WebFetch", &.{"fetch_url"} },
    .{ "Skill", &.{"skill"} },
};

/// "Read, Grep", "Bash(git *)" or a list of YAML's, which has come here in one line.
fn named(list: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, ",[] \"'");
    while (it.next()) |w| {
        const t = w[0 .. std.mem.indexOfScalar(u8, w, '(') orelse w.len];
        if (std.mem.eql(u8, t, name)) return true;
        for (theirs) |x| if (std.mem.eql(u8, x[0], t)) for (x[1]) |mine| if (std.mem.eql(u8, mine, name)) return true;
    }
    return false;
}

pub const Agents = struct {
    all: []const Agent = &.{},
    /// Their part of the system prompt; empty: there are none.
    rules: []const u8 = "",

    pub fn find(s: *const Agents, name: []const u8) ?Agent {
        for (s.all) |x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    pub fn fromProject(s: *const Agents) bool {
        for (s.all) |x| if (x.project) return true;
        return false;
    }

    /// With the project's before these, once the user said yes: one of them goes before the
    /// user's own by that name.
    pub fn under(s: Agents, a: Allocator, ahead: []const Agent) !Agents {
        var l: std.ArrayList(Agent) = .empty;
        try l.appendSlice(a, ahead);
        next: for (s.all) |x| {
            for (ahead) |y| if (std.mem.eql(u8, x.name, y.name)) continue :next;
            try l.append(a, x);
        }
        return .{ .all = l.items, .rules = try rules(a, l.items) };
    }
};

/// The tools with `agent` among what the task tool takes.
pub fn with(a: Allocator, tools: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, tools, "\"go_on\":{", "\"agent\":{\"type\":\"string\",\"description\":\"a kind of subagent from the list, by name; leave out for a plain one\"},\"go_on\":{");
}

const max_rules = 2000; // bytes of the list in the prompt

const max_role = 16 << 10;

/// The user's own. A project's wait for a yes (claude_project.zig).
pub fn find(a: Allocator, io: std.Io, home: []const u8) !Agents {
    var l: std.ArrayList(Agent) = .empty;
    try read(a, io, try std.fs.path.join(a, &.{ home, ".claude" }), null, &l);
    return .{ .all = l.items, .rules = try rules(a, l.items) };
}

fn rules(a: Allocator, all: []const Agent) ![]const u8 {
    if (all.len == 0) return "";
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "\n\nKinds of subagent from the user's and the project's files; to use one, give task its name as agent:");
    for (all) |x| {
        const about = @import("../screen/text.zig").completePrefix(x.about[0..@min(x.about.len, 160)]);
        if (s.items.len + x.name.len + about.len + 5 > max_rules) break;
        try s.print(a, "\n- {s}: {s}", .{ x.name, about });
    }
    return s.items;
}

pub fn read(a: Allocator, io: std.Io, claude: []const u8, repo: ?[]const u8, l: *std.ArrayList(Agent)) !void {
    next: for (try dirs.files(a, io, claude, "agents", repo)) |f| {
        const k = try file.parse(a, f.raw);
        // without a name and a description it is documentation, as there
        if (k.name.len == 0 or k.broken or !std.mem.startsWith(u8, f.raw, "---") or std.mem.indexOf(u8, f.raw, "\ndescription:") == null) continue;
        for (l.items) |x| if (std.mem.eql(u8, x.name, k.name)) continue :next;
        const role = @import("../screen/text.zig").completePrefix(k.body[0..@min(k.body.len, max_role)]);
        try l.append(a, .{ .name = k.name, .about = k.about, .role = role, .tools = k.tools, .without = k.without, .project = repo != null, .sum = @import("skills.zig").sumOf(f.raw) });
    }
}

test {
    _ = @import("claude_project.zig");
    _ = @import("claude_dirs_test.zig");
    _ = @import("claude_memory.zig");
}
