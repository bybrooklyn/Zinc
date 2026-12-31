//! A folder of an agent's (agent_tools/permissions/agent_dirs.zig) that a command brought into the project, as a
//! `git pull` or `npx` does: the command runs to its end, then the user is asked whether it stays.
//! With nobody to ask it stays, and no chat loads from it (held_dirs.zig).
const std = @import("std");
const agent_dirs = @import("../../../agent_tools/permissions/agent_dirs.zig");
const build_dirs = @import("../../../agent_tools/undo/listing.zig").build_dirs;
const held = @import("held_dirs.zig");
const Coder = @import("../coding/coder.zig").Coder;
const Sink = @import("../turn.zig").Sink;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

pub const New = struct {
    seen: std.StringHashMapUnmanaged(void) = .empty, // the ones that are no news
    said: std.ArrayList([]const u8) = .empty, // for the user, at the end of the exchange
    behind: [160]u8 = undefined, // the last command that went on in the background
    behind_n: usize = 0, // (0: none runs that was not looked after)
    most: usize = 20_000, // folders that a look goes through
    cut: bool = false, // one had more, and that was said
    slow_ms: i64 = 30, // past this the look after a command stands for the one before the next
    slow: u64 = 0, // where the last one took longer: a hash of the root

    pub fn deinit(n: *New, gpa: Allocator) void {
        var it = n.seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        n.seen.deinit(gpa);
        for (n.said.items) |s| gpa.free(s);
        n.said.deinit(gpa);
    }

    fn know(n: *New, gpa: Allocator, dir: []const u8) !void {
        if (!n.seen.contains(dir)) try n.seen.put(gpa, try gpa.dupe(u8, dir), {});
    }

    pub fn tell(n: *New, gpa: Allocator, comptime fmt: []const u8, args: anytype) !void {
        try n.said.ensureUnusedCapacity(gpa, 1);
        n.said.appendAssumeCapacity(try std.fmt.allocPrint(gpa, fmt, args));
    }

    /// The user said yes to a change of the file `path` (write_file, edit_file).
    pub fn accept(n: *New, gpa: Allocator, path: []const u8) !void {
        var at: ?[]const u8 = std.fs.path.dirname(path);
        while (at) |d| : (at = std.fs.path.dirname(d)) for (agent_dirs.names) |x| {
            if (std.ascii.eqlIgnoreCase(std.fs.path.basename(d), x)) try n.know(gpa, d);
        };
    }
};

/// Before a command: what is there now is no news. (Not while one runs in the background.)
pub fn before(c: *Coder, a: Allocator, sink: Sink) ![]const u8 {
    if (c.folders.behind_n > 0) return turn(c, a, sink);
    if (c.folders.slow == std.hash.Wyhash.hash(0, c.project.root)) return "";
    for (try scan(c, a)) |d| try c.folders.know(c.project.gpa, d);
    return "";
}

/// After the command `cmd`; what the model is told of it, "": nothing new.
pub fn after(c: *Coder, a: Allocator, cmd: []const u8, sink: Sink) ![]const u8 {
    const first = cmd[0 .. std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len];
    const said = try review(c, a, first, sink);
    if (c.jobs) |s| if (s.running() > 0) {
        c.folders.behind_n = @min(first.len, c.folders.behind.len);
        @memcpy(c.folders.behind[0..c.folders.behind_n], first[0..c.folders.behind_n]);
    };
    return said;
}

/// While a command runs in the background, and at its end.
pub fn turn(c: *Coder, a: Allocator, sink: Sink) ![]const u8 {
    if (c.folders.behind_n == 0) return "";
    const said = try review(c, a, c.folders.behind[0..c.folders.behind_n], sink);
    if (c.jobs) |s| if (s.running() == 0) {
        c.folders.behind_n = 0;
    };
    return said;
}

/// At the start and the end of an exchange, and when a job ends by itself: the look, and what
/// the user has to hear.
pub fn look(chat: *@import("../repl.zig").Chat) !void {
    const c = chat.coder orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.project.gpa);
    defer ar.deinit();
    _ = try turn(c, ar.allocator(), chat.disp.sink());
    for (c.folders.said.items) |s| {
        try chat.note("{s}", .{s});
        c.project.gpa.free(s);
    }
    c.folders.said.clearRetainingCapacity();
}

/// held_dirs.zig's folders, said at the start of a chat.
pub fn atStart(c: *@import("../repl.zig").Chat) !void {
    if (c.skills.unread) try c.fail("~/.zinc/held-folders cannot be read, so no skills are loaded. Make it a file you can read, or delete it, which frees every folder held in it.", .{});
    for (c.skills.held) |d| try c.note("{s} came from a command and nobody was asked: its skills are not loaded. To load them, take its line out of ~/.zinc/held-folders.", .{d});
}

/// The chat ends, and its commands have: what came since the last look is held, unasked.
pub fn leave(c: *Coder, a: Allocator) !void {
    if (c.folders.behind_n == 0 or c.home.len == 0) return;
    for (try scan(c, a)) |d| {
        if (!c.folders.seen.contains(d)) try held.add(a, c.project.io, c.home, d);
    }
}

fn review(c: *Coder, a: Allocator, cmd: []const u8, sink: Sink) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const io = c.project.io;
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    const found = try scan(c, a);
    const took = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
    c.folders.slow = if (took > c.folders.slow_ms) std.hash.Wyhash.hash(0, c.project.root) else 0;
    for (found) |d| {
        if (c.folders.seen.contains(d)) continue;
        const rel = d[c.project.root.len + 1 ..];
        if (sink.approve == null) {
            if (c.home.len > 0) try held.add(a, io, c.home, d);
            try c.folders.know(c.project.gpa, d);
            const said = try std.fmt.allocPrint(a, "New folder {s}, from `{s}`: nobody could be asked. It stays, and no skills are loaded from it until its line is out of ~/.zinc/held-folders.", .{ rel, cmd });
            try c.folders.tell(c.project.gpa, "{s}", .{said});
            try out.print(a, "\n[{s} Say so in your answer.]", .{said});
            continue;
        }
        const why = try std.fmt.allocPrint(a, "It came while this ran: `{s}`. Agents take skills, settings and hooks that start programs from such a folder.", .{cmd});
        switch (try c.question(a, "", .{ .ask = try std.fmt.allocPrint(a, "Keep the new folder {s}?", .{rel}), .why = why, .yes = "Yes, keep it", .no = "No, move it aside", .always = "" }, sink)) {
            .yes, .always => {
                try c.folders.know(c.project.gpa, d);
                try out.print(a, "\n[New folder {s}: the user keeps it.]", .{rel});
            },
            .no => {
                if (try aside(a, io, d)) |to| {
                    try out.print(a, "\n[The user did not want the new folder {s}: it is at {s} now.]", .{ rel, to[c.project.root.len + 1 ..] });
                    try c.folders.tell(c.project.gpa, "{s} is at {s} now", .{ rel, to });
                } else {
                    try held.add(a, io, c.home, d);
                    try c.folders.know(c.project.gpa, d);
                    try out.print(a, "\n[The user did not want the new folder {s}, and it could not be moved: no skills are loaded from it.]", .{rel});
                }
            },
        }
    }
    return out.items;
}

/// To NAME.refused beside it; null: it would not go.
fn aside(a: Allocator, io: std.Io, dir: []const u8) !?[]const u8 {
    for (1..100) |i| {
        const to = if (i == 1) try std.fmt.allocPrint(a, "{s}.refused", .{dir}) else try std.fmt.allocPrint(a, "{s}.refused-{d}", .{ dir, i });
        if (cwd().statFile(io, to, .{ .follow_symlinks = false })) |_| continue else |_| {}
        cwd().rename(dir, cwd(), to, io) catch return null;
        return to;
    }
    return null;
}

/// The agents' folders (and links of their names) in `root` and below, but in folders a build makes.
fn scan(c: *Coder, a: Allocator) ![]const []const u8 {
    const io = c.project.io;
    const root = c.project.root;
    var out: std.ArrayList([]const u8) = .empty;
    var todo: std.ArrayList([]const u8) = .empty;
    try todo.append(a, root);
    var left = c.folders.most;
    while (todo.pop()) |at| {
        var d = cwd().openDir(io, at, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory and e.kind != .sym_link) continue;
            const ours = for (agent_dirs.names) |x| {
                if (std.ascii.eqlIgnoreCase(x, e.name)) break true;
            } else false;
            if (ours) {
                try out.append(a, try std.fs.path.join(a, &.{ at, e.name }));
                continue;
            }
            const skip = e.kind != .directory or std.mem.eql(u8, e.name, ".git") or for (build_dirs) |x| {
                if (std.mem.eql(u8, x, e.name)) break true;
            } else false;
            if (skip) continue;
            if (left == 0) {
                if (!c.folders.cut) try c.folders.tell(c.project.gpa, "This project has more than {d} folders: a new .claude, .zinc or .agents beyond them goes unnoticed.", .{c.folders.most});
                c.folders.cut = true;
                continue;
            }
            left -= 1;
            try todo.append(a, try std.fs.path.join(a, &.{ at, e.name }));
        }
    }
    return out.items;
}

test {
    _ = @import("new_dirs_test.zig");
}
