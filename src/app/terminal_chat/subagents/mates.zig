//! Subagents that are over and can go on: what each one has read and said stays for a while, so that
//! one that was cut off need not begin anew, and one that is done can be asked more. And what is each
//! one's own while its calls run: which files it has seen, and which it changed.
const std = @import("std");
const convo = @import("../convo.zig");
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Coder = @import("../coding/coder.zig").Coder;
const Pages = @import("../coding/pages.zig").Pages;
const Room = @import("../permissions/ground.zig").Room;
const As = @import("sub_model.zig").As;
const text = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

const most = 8;

pub const Mate = struct {
    gpa: Allocator,
    id: u32 = 0,
    cv: convo.Convo,
    pages: Pages,
    files: Files,
    as: As = .same,
    agent: ?usize = null, // the kind it is, of the chat's (claude_agents.zig)
    think: usize = 0, // tokens left to think with, for Zinc's own model
    tried: bool = false, // a broken line was tried once more

    pub fn create(gpa: Allocator) !*Mate {
        const m = try gpa.create(Mate);
        m.* = .{ .gpa = gpa, .cv = .init(gpa), .pages = .{ .gpa = gpa }, .files = .{ .gpa = gpa } };
        return m;
    }

    pub fn destroy(m: *Mate) void {
        m.cv.deinit();
        m.pages.deinit();
        m.files.deinit();
        m.gpa.destroy(m);
    }
};

/// Those of a chat, the newest last. (One thread at a time: the subagents have a lock.)
pub const Mates = struct {
    all: std.ArrayList(*Mate) = .empty,
    last: u32 = 0,

    pub fn clear(ms: *Mates, gpa: Allocator) void {
        for (ms.all.items) |m| m.destroy();
        ms.all.clearAndFree(gpa);
    }

    pub fn number(ms: *Mates) u32 {
        ms.last += 1;
        return ms.last;
    }

    pub fn keep(ms: *Mates, m: *Mate) void {
        if (ms.all.items.len == most) ms.all.orderedRemove(0).destroy();
        ms.all.append(m.gpa, m) catch m.destroy();
    }

    /// The caller has it then. Null: it is gone, or somebody has it.
    pub fn take(ms: *Mates, id: u32) ?*Mate {
        for (ms.all.items, 0..) |m, i| if (m.id == id) return ms.all.orderedRemove(i);
        return null;
    }
};

/// The project's files as one subagent knows them. What another one wrote since is news to it: it is
/// told to read again before it writes over that.
pub const Files = struct {
    gpa: Allocator,
    all: std.ArrayList(One) = .empty,
    // on a ground (ground.zig): where its "cd" led, and the projects whose rules are not read on the other side
    now: ?*Room = null,
    lost: bool = false,
    told: std.ArrayList(*Room) = .empty,

    const One = struct { p: *Project, v: Project.View = .{}, in: bool = false, steps: usize = 0 };

    pub fn deinit(f: *Files) void {
        for (f.all.items) |*x| x.v.deinit(f.gpa);
        f.all.deinit(f.gpa);
        f.told.deinit(f.gpa);
    }

    /// What it knows of the ground for what the chat knows, or back.
    fn turn(f: *Files, k: *const Coder) !void {
        const g = k.ground orelse return;
        std.mem.swap(?*Room, &f.now, &g.now);
        std.mem.swap(bool, &f.lost, &g.lost);
        for (g.rooms.items) |r| {
            const at = std.mem.indexOfScalar(*Room, f.told.items, r);
            if ((at != null) == r.told) continue;
            if (at) |i| _ = f.told.swapRemove(i) else try f.told.append(f.gpa, r);
            r.told = !r.told;
        }
    }

    fn of(f: *Files, p: *Project) !*One {
        for (f.all.items) |*x| if (x.p == p) return x;
        try f.all.append(f.gpa, .{ .p = p });
        return &f.all.items[f.all.items.len - 1];
    }

    /// A call of its begins.
    pub fn enter(f: *Files, k: *const Coder, a: Allocator) !void {
        try f.turn(k);
        for (try k.parts(a)) |x| {
            if (x.notes) continue; // (it changes none)
            const o = try f.of(x.p);
            x.p.swap(&o.v);
            o.in = true;
            o.steps = x.p.undo.steps.items.len;
        }
    }

    /// It is over; the files it changed go into `changed`, once each.
    pub fn leave(f: *Files, k: *const Coder, a: Allocator, changed: *std.ArrayList([]const u8), keep: Allocator) !void {
        try f.turn(k);
        for (try k.parts(a)) |x| {
            if (x.notes) continue;
            const o = try f.of(x.p); // (a project that was opened meanwhile is its own from here on)
            const from = if (o.in) o.steps else 0;
            x.p.swap(&o.v);
            o.in = false;
            const steps = x.p.undo.steps.items;
            for (steps[@min(from, steps.len)..]) |s| next: for (s.changes) |c| {
                if (c.now == .dir or c.was == .dir) continue;
                const name = try std.mem.concat(a, u8, &.{ x.name, c.path });
                for (changed.items) |y| if (std.mem.eql(u8, y, name)) continue :next;
                if (changed.items.len < 40) try changed.append(keep, try keep.dupe(u8, name));
            };
        }
    }
};

/// Before the reason (display.zig takes that from behind it).
pub const cut_off = "It was cut off before its report: ";

/// What one that was cut off leaves: what it did, and what it wrote on the way.
pub fn unfinished(a: Allocator, msgs: []const convo.Msg, id: u32, why: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // (first of all: at the end of the rest a model read over it, and sent out a new one)
    try out.print(a, cut_off ++ "{s} To let it finish call task with go_on {d}, not a new one: it still knows all that it read.", .{ why, id });
    var did: std.ArrayList(u8) = .empty;
    var more: usize = 0;
    next: for (msgs, 0..) |*m, i| {
        const s = (m.step orelse continue).sum;
        for (msgs[0..i]) |*y| if (y.step) |z| if (std.mem.eql(u8, z.sum, s)) continue :next;
        if (did.items.len + s.len > 2000) {
            more += 1;
        } else try did.print(a, "{s}{s}", .{ if (did.items.len > 0) "; " else "", std.mem.trimEnd(u8, s, ".") });
    }
    if (did.items.len > 0) try out.print(a, "\nUntil then: {s}", .{did.items});
    if (more > 0) try out.print(a, "; and {d} more steps", .{more});
    // its words beside the calls, the last ones where it is much
    var said: std.ArrayList(u8) = .empty;
    var thought: []const u8 = "";
    for (msgs) |*m| if (m.role == .assistant) {
        const s = std.mem.trim(u8, m.content, " \t\r\n");
        if (s.len > 0) try said.print(a, "{s}{s}", .{ if (said.items.len > 0) "\n" else "", s });
        if (m.reasoning.len > 0) thought = m.reasoning;
    };
    const words = if (said.items.len > 0) end(said.items, 5000) else end(std.mem.trim(u8, thought, " \t\r\n"), 1500);
    if (words.len > 0) try out.print(a, "\n{s}\n{s}", .{ if (said.items.len > 0) "What it wrote on the way:" else "Its last thoughts:", words });
    return out.items;
}

/// The last `n` bytes of `s`, from the start of a line where there is one.
fn end(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var from = s.len - n;
    if (std.mem.indexOfScalarPos(u8, s, from, '\n')) |i| if (i + 1 < s.len and i - from < n / 2) {
        return s[i + 1 ..];
    };
    while (from < s.len and s[from] & 0xc0 == 0x80) from += 1;
    return s[from..];
}

test "mates: one that was cut off leaves its steps and its words, or its last thoughts" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const read: convo.Msg = .{ .role = .tool, .content = "x", .step = .{ .sum = "Read a.zig, 4 lines.", .show = "", .ok = true, .ms = 1 } };
    const l = [_]convo.Msg{ .{ .role = .user, .content = "look" }, .{ .role = .assistant, .content = "", .reasoning = "hm, a.zig is empty" }, read, read };
    try t.expectEqualStrings("It was cut off before its report: the line broke. To let it finish call task with go_on 3, not a new one: it still knows all that it read.\nUntil then: Read a.zig, 4 lines\nIts last thoughts:\nhm, a.zig is empty", try unfinished(a, &l, 3, "the line broke."));
    try t.expectEqualStrings(
        "It was cut off before its report: x To let it finish call task with go_on 3, not a new one: it still knows all that it read.\nUntil then: Read a.zig, 4 lines\nWhat it wrote on the way:\nThe lock is never let go, a.zig:3.",
        try unfinished(a, &(l ++ [_]convo.Msg{.{ .role = .assistant, .content = "The lock is never let go, a.zig:3.\n" }}), 3, "x"),
    );
    try t.expect(std.mem.indexOf(u8, try unfinished(a, l[0..1], 3, "x"), "Until then") == null);
    try t.expectEqualStrings("two", end("one\ntwo", 5));
}

test "mates: each has its own place on a ground, and its own rules read there" {
    const t = std.testing;
    const ground = @import("../permissions/ground.zig");
    var g: ground.Ground = .init(t.allocator, "/h", .{ .ground = true });
    defer g.rooms.deinit(t.allocator);
    var one: Room = .{ .project = undefined };
    var two: Room = .{ .project = undefined, .told = true };
    try g.rooms.appendSlice(t.allocator, &.{ &one, &two });
    g.now = &two;
    var k: Coder = .{ .project = undefined, .ground = &g };
    var f: Files = .{ .gpa = t.allocator };
    defer f.deinit();
    try f.turn(&k); // it begins: at the top, and has read nothing
    try t.expect(g.now == null and !one.told and !two.told);
    g.now = &one;
    one.told = true;
    try f.turn(&k); // the chat is where it was
    try t.expect(g.now == &two and !one.told and two.told);
    try f.turn(&k); // and so is this one
    try t.expect(g.now == &one and one.told and !two.told);
}
