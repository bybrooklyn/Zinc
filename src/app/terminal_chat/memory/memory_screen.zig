//! /memory: what Zinc remembers (memory.zig), as a list like the other ones: look at a note, change it
//! in the editor, delete it, say yes to one that waits, or switch all of it off.
const std = @import("std");
const board = @import("../screen/board.zig");
const panel = @import("../screen/panel.zig");
const prefs = @import("../slash_commands/prefs.zig");
const outside = @import("../typing/outside.zig");
const memory = @import("memory.zig");
const wrap = @import("../screen/wrap.zig");
const age = @import("../saved_chats/saved.zig").age;
const Chat = @import("../repl.zig").Chat;
const Note = memory.Note;
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;

/// (a test has its own)
pub var editor: []const u8 = outside.editor;

const none = "Nothing yet. Zinc notes by itself what will matter in later chats, and what you ask it to remember.";

pub fn run(c: *Chat) !void {
    const m = &c.memory;
    const k = c.coder orelse return c.note("/memory needs Zinc's tools, and they are off in this chat.", .{});
    if (m.base.len == 0) return c.note("There is no memory in this chat.", .{});
    var at: usize = 0;
    while (true) {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const root = if (k.ground) |g| (if (g.now) |r| r.project.root else null) else k.project.root;
        const key = if (root) |r| try memory.keyOf(a, c.io, r, m.home) else "";
        const all = try waitingFirst(a, try m.list(a, key));
        const to = c.disp.panel orelse {
            for (all) |n| try c.note("{s}: {s}{s}", .{ n.name, n.fact, if (n.waits) "   waits for your yes" else "" });
            return if (all.len == 0) c.note("{s}", .{none}) else {};
        };
        if (all.len == 0 and m.on) return c.note(none ++ " /config switches it off.", .{});
        const rows = try a.alloc(board.Row, all.len + 1);
        for (all, rows[0..all.len]) |n, *r| r.* = .{ .name = n.name, .note = if (n.waits) try std.mem.concat(a, u8, &.{ "waits for your yes: ", n.fact }) else n.fact, .words = n.more };
        rows[all.len] = if (m.on) .{ .name = "Turn it off", .note = "nothing is noted, and no new chat reads these" } else .{ .name = "Turn it on", .note = "it is off: nothing is noted, and no new chat reads these" };
        var say: Say = .{ .a = a, .all = all, .now = std.Io.Clock.real.now(c.io).nanoseconds };
        var b: board.Board = .{ .gpa = c.gpa, .title = "What Zinc remembers", .enter = "enter opens it", .short = all.len <= 7 };
        defer b.deinit();
        b.numbers = if (b.short) all.len else 0;
        b.hint = try std.fmt.allocPrint(a, "type a word, {d} in all", .{all.len});
        const past = try m.over(a, all);
        if (past > 0) b.say = try std.fmt.allocPrint(a, "{d} too many for Zinc's own model to be told all at the start: the oldest it knows only by name.", .{past});
        b.more = .{ .ctx = &say, .below = Say.below };
        try b.renew(rows, @min(at, all.len -| 1)); // (never by itself on the last row, which is no note)
        const i = board.show(&b, to) orelse return;
        at = i;
        if (i == all.len) return turn(c, a, !m.on);
        try one(c, a, to, key, &all[i]);
        if (c.convo.msgs.items.len == 0) try c.remember();
    }
}

fn turn(c: *Chat, a: Allocator, on: bool) !void {
    prefs.save(a, c, if (on) "{\"chat\":{\"memory\":true}}" else "{\"chat\":{\"memory\":false}}") catch return c.fail("Zinc's server does not answer, and it keeps the settings. zn serve starts it.", .{});
    c.memory.on = on;
    if (c.convo.msgs.items.len == 0) try c.remember();
    try c.note("{s}", .{if (on) "Zinc remembers again, from the next chat on." else "Off: nothing is noted, and no new chat reads what is there."});
}

fn waitingFirst(a: Allocator, all: []const Note) ![]Note {
    var out: std.ArrayList(Note) = .empty;
    for ([_]bool{ true, false }) |w| for (all) |n| if (n.waits == w) try out.append(a, n);
    return out.items;
}

fn about(k: memory.Kind) []const u8 {
    return switch (k) {
        .user => "who you are",
        .feedback => "how you want the work",
        .project => "plans and decisions",
        .reference => "where things are",
    };
}

/// What stands under the list of the marked one: all of it, as far as there is room.
const Say = struct {
    a: Allocator,
    all: []const Note,
    now: i96,

    fn below(ctx: *anyopaque, _: *board.Board, i: usize, width: usize) anyerror![]const []const board.Word {
        const s: *Say = @ptrCast(@alignCast(ctx));
        if (i >= s.all.len) return &.{};
        const n = &s.all[i];
        var out: std.ArrayList([]const board.Word) = .empty;
        const whole = try memory.flat(s.a, try std.mem.concat(s.a, u8, &.{ n.fact, " ", n.more }));
        var rows: std.ArrayList(usize) = .empty;
        try wrap.starts(s.a, &rows, whole, width -| 4);
        for (rows.items[0..@min(rows.items.len, 5)], 0..) |from, r| {
            const row = whole[from..if (r + 1 < rows.items.len) rows.items[r + 1] else whole.len];
            try out.append(s.a, try s.a.dupe(board.Word, &.{ .{ .s = std.mem.trimEnd(u8, row, " ") }, .{ .s = if (r == 4 and rows.items.len > 5) " …" else "" } }));
        }
        var b: [16]u8 = undefined;
        const old = age(&b, @intCast(@divFloor(s.now - n.at, std.time.ns_per_ms)));
        try out.append(s.a, try s.a.dupe(board.Word, &.{
            .{ .s = if (n.everywhere) "every project" else "this project", .bold = true },
            .{ .s = try std.fmt.allocPrint(s.a, "   {s}   {s}{s}", .{ about(n.kind), old, if (std.mem.eql(u8, old, "now")) "" else " ago" }) },
        }));
        return out.items;
    }
};

const Do = enum { yes, edit, delete, wider, narrower };

fn one(c: *Chat, a: Allocator, to: anytype, key: []const u8, n: *const Note) !void {
    const m = &c.memory;
    var cs: std.ArrayList(panel.Choice) = .empty;
    var ds: std.ArrayList(Do) = .empty;
    for (std.enums.values(Do)) |d| {
        const x: panel.Choice = switch (d) {
            .yes => if (n.waits) .{ .label = "Yes, remember it", .letter = 'y' } else continue,
            .edit => .{ .label = "Change it in the editor", .letter = 'e' },
            .delete => .{ .label = if (n.waits) "No, delete it" else "Delete it", .letter = 'd' },
            .wider => if (n.everywhere) continue else .{ .label = "Let it count in every project" },
            .narrower => if (!n.everywhere or key.len == 0) continue else .{ .label = "Only in this project" },
        };
        try cs.append(a, x);
        try ds.append(a, d);
    }
    const i = try prefs.pick(c, to, .{ .text = n.fact, .note = if (n.waits) "Text from the web or a file was in the chat that wrote it." else "", .choices = cs.items, .other = "" }) orelse return;
    var new = n.*;
    new.waits = false;
    if (ds.items[i] == .edit and !try edit(c, a, to, &new)) return;
    const f = try m.lock(a) orelse return c.fail("Another chat is writing its notes just now. Try again.", .{});
    defer f.close(c.io);
    switch (ds.items[i]) {
        .yes, .edit => {},
        .delete => return m.drop(a, key, n) catch |e| c.fail("Not deleted from {s} ({s}). Check that folder can be written, then /memory and try again.", .{ m.base, @errorName(e) }),
        .wider => new.everywhere = true,
        .narrower => new.everywhere = false,
    }
    const is = try memory.Memory.fileOf(a, key, n);
    if (!std.mem.eql(u8, new.name, n.name) and m.there(a, try memory.Memory.fileOf(a, key, &new))) new.name = n.name; // (that is another one)
    m.put(a, key, &new) catch |e| return c.fail("Not saved in {s} ({s}). Check that folder can be written, then /memory and try again.", .{ m.base, @errorName(e) });
    if (!std.mem.eql(u8, is, try memory.Memory.fileOf(a, key, &new))) m.drop(a, key, n) catch {};
}

/// False: nothing is to be written.
fn edit(c: *Chat, a: Allocator, to: anytype, n: *Note) !bool {
    if (win) {
        try c.note("Change it in {s}.", .{c.memory.base});
        return false;
    }
    var x: Edit = .{ .c = c, .s = try memory.write(a, n) };
    var box: panel.Panel = .init(c.gpa, "", &.{});
    defer box.deinit();
    box.aside = .{ .ctx = &x, .f = Edit.f };
    to.f(to.ctx, &box);
    const got = x.got orelse {
        try c.fail("{s}", .{if (x.code == 127) "Set EDITOR to the program that should open." else "The editor failed: nothing is changed."});
        return false;
    };
    defer c.gpa.free(got);
    if (std.mem.eql(u8, got, x.s)) return false;
    var new = try memory.parse(a, try a.dupe(u8, got));
    if (new.fact.len == 0) {
        try c.note("It was empty, so it stays as it was.", .{});
        return false;
    }
    if (new.name.len == 0) new.name = n.name;
    new.everywhere = n.everywhere;
    n.* = new;
    return true;
}

const Edit = struct {
    c: *Chat,
    s: []const u8,
    got: ?[]u8 = null,
    code: u8 = 255,

    fn f(ctx: *anyopaque) void {
        const x: *Edit = @ptrCast(@alignCast(ctx));
        x.got = outside.run(x.c.gpa, x.c.io, std.fs.path.dirname(x.c.memory.base) orelse ".", editor, x.s, &x.code) catch null;
    }
};
