//! What the other program gets back: Zinc's answer as it wrote it, and beside it what this
//! program itself saw: the files, the commands with their exit codes, what was refused. The
//! answer's claims can be held against that. Once as text for a model, once as JSON.
const std = @import("std");
const undo_zig = @import("../../agent_tools/undo/undo.zig");
const cut = @import("../../server/chat_history/conv_store.zig").utf8Cut;
const clean = @import("../terminal_chat/screen/text.zig").utf8Clean;
const Allocator = std.mem.Allocator;

pub const max_answer = 40_000; // bytes: past 50,000 characters Claude Code puts a result into a file
const max_list = 40;

pub const How = enum {
    answered, // it ended with an answer: whether that is a success, the answer says
    failed,
    out_of_time,
    cancelled,
};

pub const Ran = struct { command: []const u8, ended: []const u8, exit: ?i32 = null };
pub const Refused = struct { what: []const u8, why: []const u8 };
pub const File = struct { path: []const u8, did: enum { created, changed, deleted } };

pub const Report = struct {
    status: How,
    why: []const u8 = "", // it is not "answered"
    answer: []const u8 = "",
    session: []const u8 = "",
    folder: []const u8 = "",
    files: []const File = &.{},
    more_files: usize = 0,
    also: []const []const u8 = &.{}, // what it did besides, such as a commit
    commands: []const Ran = &.{},
    more_commands: usize = 0, // left out, from the middle
    refused: []const Refused = &.{},
    earlier: []const u8 = "", // an earlier task here was broken off
    undo: []const u8 = "",
};

/// The fields of a tools/call result. An error, for the client, is all but an answer.
pub fn fields(a: Allocator, r: *const Report) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"structuredContent\":{f},\"isError\":{}", .{ std.json.fmt(try text(a, r), .{}), std.json.fmt(r.*, .{}), r.status != .answered });
}

/// The result of a call that never began: the model that made it can mend it.
pub fn refusal(a: Allocator, why: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"isError\":true", .{std.json.fmt(why, .{})});
}

fn text(a: Allocator, r: *const Report) Allocator.Error![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    if (r.status != .answered) try s.print(a, "Zinc did not finish: {s}\n", .{r.why});
    if (r.status != .answered and r.answer.len > 0) try s.appendSlice(a, "Its last words:\n");
    if (r.answer.len > 0) try s.print(a, "{s}\n", .{r.answer});
    if (r.session.len == 0) return s.items;
    try s.appendSlice(a, "\n[What this program saw. The text above is Zinc's own account.]\n");
    if (r.files.len > 0) {
        try s.appendSlice(a, "Files: ");
        for (r.files, 0..) |f, i| try s.print(a, "{s}{s}{s}", .{ if (i > 0) ", " else "", f.path, switch (f.did) {
            .created => " (new)",
            .deleted => " (deleted)",
            .changed => "",
        } });
        if (r.more_files > 0) try s.print(a, " and {d} more", .{r.more_files});
        try s.append(a, '\n');
    } else try s.appendSlice(a, "Files: none changed\n");
    for (r.also) |x| try s.print(a, "Also: {s}\n", .{x});
    if (r.commands.len > 0) try s.appendSlice(a, "Commands:\n");
    for (r.commands) |x| try s.print(a, "- {s}: {s}\n", .{ x.command, x.ended });
    if (r.more_commands > 0) try s.print(a, "- and {d} more\n", .{r.more_commands});
    if (r.refused.len > 0) try s.appendSlice(a, "Refused, this needs the user:\n");
    for (r.refused) |x| try s.print(a, "- {s}: {s}\n", .{ x.what, x.why });
    if (r.earlier.len > 0) try s.print(a, "{s}\n", .{r.earlier});
    try s.print(a, "Session: {s}\n", .{r.session});
    if (r.undo.len > 0) try s.print(a, "To take it back: {s}\n", .{r.undo});
    return s.items;
}

/// Collected while it runs, by the chat's thread and its subagents'.
pub const Seen = struct {
    a: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    commands: std.ArrayList(Ran) = .empty,
    left_out: usize = 0,
    refused: std.ArrayList(Refused) = .empty,

    pub fn ran(s: *Seen, command: []const u8, how: []const u8, code: ?i32) !void {
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        if (s.commands.items.len == max_list) { // the first ones and the last ones say most
            _ = s.commands.orderedRemove(max_list / 4);
            s.left_out += 1;
        }
        try s.commands.append(s.a, .{ .command = try short(s.a, command, 200), .ended = try s.a.dupe(u8, how), .exit = code });
    }

    pub fn denied(s: *Seen, what: []const u8, why: []const u8) !void {
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        const x = try short(s.a, what, 300);
        for (s.refused.items) |y| if (std.mem.eql(u8, x, y.what) and std.mem.eql(u8, why, y.why)) return; // it tried again
        if (s.refused.items.len < max_list) try s.refused.append(s.a, .{ .what = x, .why = try s.a.dupe(u8, why) });
    }
};

/// A copy that is valid text of at most `n` bytes.
pub fn short(a: Allocator, s_in: []const u8, n: usize) Allocator.Error![]const u8 {
    const s = try clean(a, s_in);
    return std.mem.concat(a, u8, &.{ s[0..cut(s, n)], if (s.len <= n) "" else "..." });
}

/// What the steps of one exchange came to: a file that was made and went again is none.
pub fn files(a: Allocator, u: *undo_zig.Undo, r: *Report) !void {
    const Pair = struct { was: undo_zig.State, now: undo_zig.State, kept: bool = true };
    var all: std.StringArrayHashMapUnmanaged(Pair) = .empty;
    var also: std.ArrayList([]const u8) = .empty;
    for (u.steps.items) |s| if (s.row == u.row and s.root == null) {
        for (s.changes) |c| {
            const g = try all.getOrPut(a, c.path);
            if (!g.found_existing) g.value_ptr.was = c.was;
            g.value_ptr.now = c.now;
            g.value_ptr.kept = true;
        }
        for (s.left) |l| if (l.why == .other_chat) {
            try also.append(a, try std.fmt.allocPrint(a, "{s} changed while another chat worked here too", .{try short(a, l.path, 400)}));
        } else if (l.why != .build) {
            const g = try all.getOrPut(a, l.path);
            if (g.found_existing) continue;
            // (only whether something is there counts below)
            g.value_ptr.* = .{ .was = if (l.how == .made) .none else .other, .now = if (l.how == .gone) .none else .{ .link = "" }, .kept = false };
        };
        for (s.stays) |x| try also.append(a, switch (x) {
            .commit => |c| try std.fmt.allocPrint(a, "committed {s} \"{s}\"", .{ c.id, try short(a, c.what, 100) }),
            .git => |g| try std.fmt.allocPrint(a, "moved git ({s})", .{try short(a, g.what, 100)}),
            .stash => "stashed changes in git",
            .staged => "staged changes in git",
            .init => "made a git repository",
            .push => |to| try std.fmt.allocPrint(a, "pushed to {s}", .{to}),
            .outside => |c| try std.fmt.allocPrint(a, "ran as you, beyond the folder: {s}", .{c}),
            .not_kept => |w| switch (w) {
                .over => "what its commands did to files is not known: there are too many files here to look through each time",
                .disk => "what its commands did to files is not known: nothing could be written to Zinc's own folder",
                .later => "what a command did to files once it was in the background is not known",
            },
        });
    };
    var out: std.ArrayList(File) = .empty;
    var bare: std.ArrayList([]const u8) = .empty;
    for (all.keys(), all.values()) |p, x| {
        if (x.was == .dir or x.now == .dir or x.was.same(x.now)) continue;
        if (out.items.len == max_list) {
            r.more_files += 1;
            continue;
        }
        const path = try short(a, p, 400);
        try out.append(a, .{ .path = path, .did = if (x.now == .none) .deleted else if (x.was == .none) .created else .changed });
        if (!x.kept) try bare.append(a, path);
    }
    if (bare.items.len > 0) try also.append(a, try std.fmt.allocPrint(a, "undo does not bring these back, no copy is kept of what git ignores: {s}", .{try short(a, try std.mem.join(a, ", ", bare.items), 600)}));
    r.files = out.items;
    var once: std.ArrayList([]const u8) = .empty;
    next: for (also.items) |x| {
        for (once.items) |y| if (std.mem.eql(u8, x, y)) continue :next;
        if (once.items.len < max_list) try once.append(a, x);
    }
    r.also = once.items;
}

test "mcp server: a report tells its own account from Zinc's, and is an error unless it was answered" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r: Report = .{ .status = .answered, .answer = "All tests pass.", .session = "c1", .folder = "/p", .files = &.{ .{ .path = "a", .did = .created }, .{ .path = "b", .did = .changed } }, .commands = &.{.{ .command = "make", .ended = "exit 2", .exit = 2 }}, .refused = &.{.{ .what = "git push", .why = "It pushes." }}, .undo = "x" };
    for ([_]bool{ false, true }) |bad| {
        if (bad) {
            r.status = .out_of_time;
            r.why = "its time was up.";
        }
        const v = (try std.json.parseFromSliceLeaky(std.json.Value, a, try std.mem.concat(a, u8, &.{ "{", try fields(a, &r), "}" }), .{})).object;
        try std.testing.expectEqual(bad, v.get("isError").?.bool);
        const t = v.get("content").?.array.items[0].object.get("text").?.string;
        for ([_][]const u8{ "All tests pass.", "Files: a (new), b\n", "- make: exit 2\n", "- git push: It pushes.\n", "Session: c1\n" }) |w| try std.testing.expect(std.mem.indexOf(u8, t, w) != null);
        try std.testing.expectEqual(bad, std.mem.startsWith(u8, t, "Zinc did not finish: its time was up."));
        const o = v.get("structuredContent").?.object;
        try std.testing.expectEqual(@as(i64, 2), o.get("commands").?.array.items[0].object.get("exit").?.integer);
    }
}

test "mcp server: of many commands the first and the last are told" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Seen = .{ .a = ar.allocator(), .io = std.testing.io };
    var b: [8]u8 = undefined;
    for (0..60) |i| try s.ran(try std.fmt.bufPrint(&b, "c{d}", .{i}), "exit 0", 0);
    try std.testing.expectEqual(@as(usize, 20), s.left_out);
    try std.testing.expectEqualStrings("c0", s.commands.items[0].command);
    try std.testing.expectEqualStrings("c59", s.commands.items[max_list - 1].command);
    for (0..3) |_| try s.denied("git push", "no");
    try std.testing.expectEqual(@as(usize, 1), s.refused.items.len);
}
