//! What was typed while Zinc works waits here for its turn, in sight over the line, and can
//! still be changed. Up goes from the line into the last one, and on to those before it; Down
//! comes back. Enter keeps the change, an emptied one is gone, Esc leaves it as it was. The
//! one being changed is not sent meanwhile; the others are. When the message before them failed
//! nothing goes out by itself (`giveBack`).
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const ed_zig = @import("editor.zig");
const Editor = ed_zig.Editor;
const Line = ed_zig.Line;
const Row = @import("menu.zig").Row;

pub const Waiting = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,
    /// the one that stands in the line, and what stood there before
    open: ?u32 = null,
    draft: ?Line = null,
    last_id: u32 = 0,
    /// The message before them failed: they wait for the user's next one, and go behind it.
    held: bool = false,

    pub const What = union(enum) { line: Line, expand, wake, job, stands, audit }; // job: one in the background ended; stands: Zinc's own model does (or will not); audit: /superverify has something
    const Item = struct { id: u32, what: What };

    pub fn deinit(w: *Waiting) void {
        for (w.items.items) |x| if (x.what == .line) x.what.line.deinit(w.gpa);
        w.items.deinit(w.gpa);
        if (w.draft) |d| d.deinit(w.gpa);
    }

    pub fn push(w: *Waiting, x: What) !void {
        w.last_id += 1;
        const it: Item = .{ .id = w.last_id, .what = x };
        if (x != .line or !w.held) return w.items.append(w.gpa, it);
        try w.items.insert(w.gpa, 0, it);
        w.held = false;
    }

    /// The message before them failed, and they were written for its answer. The first ones stand in
    /// the line, as one message, if nothing is being typed there; a command only alone. Those that are
    /// left are held. True: the line has them.
    pub fn giveBack(w: *Waiting, ed: *Editor) !bool {
        _ = try w.keep(ed);
        if (w.lines() == 0) return false;
        w.held = true;
        if (ed.line().len > 0) return false;
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(w.gpa);
        var pastes: std.ArrayList([]u8) = .empty;
        errdefer {
            for (pastes.items) |p| w.gpa.free(p);
            pastes.deinit(w.gpa);
        }
        var i: usize = 0;
        while (i < w.items.items.len) {
            const x = w.items.items[i].what;
            if (x != .line or x.line.ours) {
                i += 1;
                continue;
            }
            const l = x.line;
            const cmd = cmds.parse(l.shown) != null or cmds.own(l.shown) != null;
            if (cmd and all.items.len > 0) break;
            const own = try l.renumbered(w.gpa, pastes.items.len);
            defer w.gpa.free(own);
            if (all.items.len > 0) try all.append(w.gpa, '\n');
            try all.appendSlice(w.gpa, own);
            try pastes.ensureUnusedCapacity(w.gpa, l.pastes.len);
            pastes.appendSliceAssumeCapacity(l.pastes);
            w.gpa.free(l.shown);
            w.gpa.free(l.pastes);
            _ = w.items.orderedRemove(i);
            if (cmd) break;
        }
        const line = try all.toOwnedSlice(w.gpa);
        errdefer w.gpa.free(line);
        ed.lay(.{ .shown = line, .pastes = try pastes.toOwnedSlice(w.gpa) });
        w.held = w.lines() > 0;
        return true;
    }

    /// Messages and commands, not the keys' own work, and not Zinc's own opening.
    pub fn lines(w: *const Waiting) usize {
        var n: usize = 0;
        for (w.items.items) |x| n += @intFromBool(x.what == .line and !x.what.line.ours);
        return n;
    }

    fn free(w: *const Waiting, x: Item) bool {
        return (w.open == null or x.id != w.open.?) and !(w.held and x.what == .line);
    }

    pub fn any(w: *const Waiting) bool {
        for (w.items.items) |x| if (w.free(x)) return true;
        return false;
    }

    /// The next one, when nothing is going on.
    pub fn pop(w: *Waiting) ?What {
        return w.popBut(false);
    }

    /// `held`: there is no model yet that a message could go to. Commands go on.
    pub fn popBut(w: *Waiting, held: bool) ?What {
        for (w.items.items, 0..) |x, i| if (w.free(x) and !(held and message(x.what))) return w.items.orderedRemove(i).what;
        return null;
    }

    fn message(x: What) bool {
        return x == .line and cmds.parse(x.line.shown) == null and cmds.own(x.line.shown) == null;
    }

    /// The last message goes back into the line. False: there is none.
    pub fn takeBack(w: *Waiting, ed: *Editor) bool {
        if (w.open != null) return false;
        var i = w.items.items.len;
        while (i > 0) {
            i -= 1;
            if (!message(w.items.items[i].what) or w.items.items[i].what.line.ours) continue;
            ed.lay(w.items.orderedRemove(i).what.line);
            return true;
        }
        return false;
    }

    /// The messages, the first one first; the last ones, as `rows` shows them, when there are
    /// more than fit.
    pub fn messages(w: *const Waiting, buf: *[shown][]const u8) []const []const u8 {
        var total: usize = 0;
        for (w.items.items) |x| total += @intFromBool(message(x.what) and !x.what.line.ours);
        var skip = total -| buf.len;
        var n: usize = 0;
        for (w.items.items) |x| if (message(x.what) and !x.what.line.ours) {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (n < buf.len) {
                buf[n] = x.what.line.shown;
                n += 1;
            }
        };
        return buf[0..n];
    }

    /// The next message for a step of what is going on. A command waits for its end, and what
    /// was typed after it too.
    pub fn take(w: *Waiting) ?Line {
        for (w.items.items, 0..) |x, i| if (x.what == .line) {
            if (cmds.parse(x.what.line.shown) != null or cmds.own(x.what.line.shown) != null) return null;
            if (w.free(x)) return w.items.orderedRemove(i).what.line;
        };
        return null;
    }

    fn at(w: *const Waiting, id: u32) ?usize {
        for (w.items.items, 0..) |x, i| if (x.id == id) return i;
        return null;
    }

    /// Up at the line's first row. False: nothing waits, and the key means what it always does.
    pub fn up(w: *Waiting, ed: *Editor) !bool {
        const from = if (w.open) |id| w.at(id).? else w.items.items.len;
        var i = from;
        while (i > 0) {
            i -= 1;
            if (w.items.items[i].what == .line and !w.items.items[i].what.line.ours) {
                try w.leave(ed);
                try w.enter(ed, w.items.items[i].id);
                return true;
            }
        }
        return w.open != null; // the first one already
    }

    /// Down at its last row.
    pub fn down(w: *Waiting, ed: *Editor) !bool {
        const id = w.open orelse return false;
        const from = w.at(id).? + 1;
        const next = for (w.items.items[from..]) |x| {
            if (x.what == .line and !x.what.line.ours) break x.id;
        } else null;
        try w.leave(ed);
        if (next) |n| try w.enter(ed, n) else w.back(ed);
        return true;
    }

    /// Enter: the change is kept. True: there was one open.
    pub fn keep(w: *Waiting, ed: *Editor) !bool {
        if (w.open == null) return false;
        try w.leave(ed);
        w.back(ed);
        return true;
    }

    /// Esc: as it was before.
    pub fn undo(w: *Waiting, ed: *Editor) bool {
        if (w.open == null) return false;
        ed.reset();
        w.open = null;
        w.back(ed);
        return true;
    }

    /// The line goes back to its place; an empty one leaves it.
    fn leave(w: *Waiting, ed: *Editor) !void {
        if (w.open) |id| {
            const i = w.at(id).?;
            const gone = std.mem.trim(u8, ed.line(), " \t\r\n").len == 0;
            const new = try ed.lift();
            w.open = null;
            w.items.items[i].what.line.deinit(w.gpa);
            if (gone) {
                new.deinit(w.gpa);
                _ = w.items.orderedRemove(i);
            } else w.items.items[i].what.line = new;
        } else if (w.draft == null) w.draft = try ed.lift();
    }

    fn enter(w: *Waiting, ed: *Editor, id: u32) !void {
        const l = try w.items.items[w.at(id).?].what.line.copy(w.gpa);
        ed.lay(l);
        w.open = id;
    }

    fn back(w: *Waiting, ed: *Editor) void {
        if (w.draft) |d| ed.lay(d);
        w.draft = null;
    }

    pub const shown = 16; // as many rows over the line as a queue shows: each one in it stands there

    /// The last ones, for the rows over the line; `on`: in the line now.
    pub fn rows(w: *const Waiting, buf: *[shown]Row) []const Row {
        var n = w.lines();
        var skip = n -| shown;
        n = 0;
        for (w.items.items) |x| if (x.what == .line and !x.what.line.ours) {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            buf[n] = .{ .name = x.what.line.shown, .on = w.open != null and x.id == w.open.? };
            n += 1;
        };
        return buf[0..n];
    }
};

const T = struct {
    hist: ed_zig.History,
    ed: Editor,
    w: Waiting,

    fn init(t: *T) void {
        const a = std.testing.allocator;
        t.hist = .init(a, 10);
        t.ed = .init(a, &t.hist);
        t.w = .{ .gpa = a };
    }
    fn deinit(t: *T) void {
        t.w.deinit();
        t.ed.deinit();
        t.hist.deinit();
    }
    fn add(t: *T, s: []const u8) !void {
        try t.ed.setLine(s);
        try t.w.push(.{ .line = try t.ed.lift() });
    }
    fn all(t: *T, b: *[256]u8) []const u8 {
        var r: [Waiting.shown]Row = undefined;
        var n: usize = 0;
        for (t.w.rows(&r)) |x| n += (std.fmt.bufPrint(b[n..], "{s}{s}|", .{ if (x.on) ">" else "", x.name }) catch unreachable).len;
        return b[0..n];
    }
};

test "waiting: Up goes back through them, Enter keeps a change, an emptied one is gone, Esc undoes" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    var b: [256]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try std.testing.expect(!try t.w.up(&t.ed)); // nothing waits
    try t.add("one");
    try t.add("two");
    try t.ed.setLine("half a th");
    try std.testing.expect(try t.w.up(&t.ed));
    try eq("two", t.ed.line());
    try eq("one|>two|", t.all(&b));
    try t.ed.insert("!");
    try std.testing.expect(try t.w.up(&t.ed));
    try eq("one", t.ed.line());
    try eq(">one|two!|", t.all(&b));
    try std.testing.expect(try t.w.up(&t.ed)); // the first: it stays
    try eq("one", t.ed.line());
    try std.testing.expect(try t.w.down(&t.ed) and try t.w.down(&t.ed));
    try eq("half a th", t.ed.line());
    try std.testing.expect(!try t.w.down(&t.ed));
    _ = try t.w.up(&t.ed);
    try t.ed.setLine("  ");
    try std.testing.expect(try t.w.keep(&t.ed));
    try eq("one|", t.all(&b));
    try eq("half a th", t.ed.line());
    _ = try t.w.up(&t.ed);
    try t.ed.setLine("nonsense");
    try std.testing.expect(t.w.undo(&t.ed));
    try eq("one|", t.all(&b));
    try eq("half a th", t.ed.line());
    try std.testing.expect(!try t.w.keep(&t.ed) and !t.w.undo(&t.ed));
}

test "waiting: more than five stand in the rows, each one, in order" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    var b: [256]u8 = undefined;
    for (0..8) |i| {
        var s: [4]u8 = undefined;
        try t.add(try std.fmt.bufPrint(&s, "m{d}", .{i + 1}));
    }
    try std.testing.expectEqualStrings("m1|m2|m3|m4|m5|m6|m7|m8|", t.all(&b));
    var mb: [Waiting.shown][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), t.w.messages(&mb).len);
    try std.testing.expectEqualStrings("m1", mb[0]);
    try std.testing.expectEqualStrings("m8", mb[7]);
}

test "waiting: the one being changed is not sent, the others are; a command holds what follows" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const a = std.testing.allocator;
    try t.add("one");
    try t.add("two");
    try t.add("/undo");
    try t.add("three");
    _ = try t.w.up(&t.ed);
    _ = try t.w.up(&t.ed);
    _ = try t.w.up(&t.ed); // two
    const x = t.w.take().?;
    defer x.deinit(a);
    try std.testing.expectEqualStrings("one", x.shown);
    try std.testing.expect(t.w.take() == null); // two is open, and then comes a command
    try std.testing.expect(t.w.any());
    const y = t.w.pop().?.line;
    defer y.deinit(a);
    try std.testing.expectEqualStrings("/undo", y.shown);
    _ = try t.w.keep(&t.ed);
    const z = t.w.take().?;
    defer z.deinit(a);
    try std.testing.expectEqualStrings("two", z.shown);
}

test "waiting: while no model stands messages stay and commands go on; Esc has the last message in the line again" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const a = std.testing.allocator;
    for ([_][]const u8{ "fix it", "/model", "and the test" }) |s| try t.add(s);
    var b: [Waiting.shown][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), t.w.messages(&b).len);
    const x = t.w.popBut(true).?.line;
    defer x.deinit(a);
    try std.testing.expectEqualStrings("/model", x.shown);
    try std.testing.expect(t.w.popBut(true) == null and t.w.any());
    try std.testing.expect(t.w.takeBack(&t.ed));
    try std.testing.expectEqualStrings("and the test", t.ed.line());
    const y = t.w.popBut(false).?.line;
    defer y.deinit(a);
    try std.testing.expectEqualStrings("fix it", y.shown);
    try std.testing.expect(!t.w.takeBack(&t.ed));
}

test "waiting: Zinc's own opening waits unseen: not a row, not in the line, and still first out" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const a = std.testing.allocator;
    try t.w.push(.{ .line = .{ .shown = try a.dupe(u8, "Start teaching"), .ours = true } });
    try t.add("mine next");
    try std.testing.expectEqual(@as(usize, 1), t.w.lines());
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("mine next|", t.all(&b));
    var mb: [Waiting.shown][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), t.w.messages(&mb).len);
    try std.testing.expect(try t.w.up(&t.ed)); // theirs opens in the line; ours never does
    try std.testing.expectEqualStrings("mine next", t.ed.line());
    try std.testing.expect(try t.w.up(&t.ed)); // already at theirs: ours above it is skipped
    try std.testing.expectEqualStrings("mine next", t.ed.line());
    _ = try t.w.keep(&t.ed);
    const first = t.w.pop().?.line;
    defer first.deinit(a);
    try std.testing.expect(first.ours);
    const copied = try first.copy(a);
    defer copied.deinit(a);
    try std.testing.expect(copied.ours);
    const second = t.w.pop().?.line;
    defer second.deinit(a);
    try std.testing.expectEqualStrings("mine next", second.shown);
}

test "waiting: a long paste comes back into the line as its mark" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const a = std.testing.allocator;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~" }) |s| _ = try t.ed.feedAll(s);
    try t.w.push(.{ .line = try t.ed.lift() });
    _ = try t.w.up(&t.ed);
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines]", t.ed.line());
    try t.ed.insert(" please");
    _ = try t.w.keep(&t.ed);
    const x = t.w.take().?;
    defer x.deinit(a);
    const full = try x.full(a);
    defer a.free(full);
    try std.testing.expect(std.mem.startsWith(u8, full, "see row\nrow\n") and std.mem.endsWith(u8, full, "row\n please"));
}

test "waiting: what was written for an answer that failed stands in the line, and goes only when the user sends it" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    try std.testing.expect(!try t.w.giveBack(&t.ed)); // nothing waits
    try t.add("and the tests");
    for ([_][]const u8{ "log one ", "log two " }) |s| { // with long pastes in them
        try t.ed.setLine(s);
        const p = try a.alloc([]u8, 1);
        p[0] = try a.dupe(u8, comptime blk: {
            var x: []const u8 = "";
            for (0..20) |_| x = x ++ "x\n";
            break :blk x;
        });
        var b: [64]u8 = undefined;
        try t.ed.insert(Editor.mark(&b, 1, p[0]));
        try t.w.push(.{ .line = .{ .shown = try a.dupe(u8, t.ed.line()), .pastes = p } });
    }
    try t.ed.setLine("");
    try t.add("/compact");
    try t.add("then this");
    try std.testing.expect(try t.w.giveBack(&t.ed));
    try eq("and the tests\nlog one [pasted 1: 20 lines]\nlog two [pasted 2: 20 lines]", t.ed.line());
    const whole = try t.ed.full(a);
    defer a.free(whole);
    try std.testing.expect(std.mem.indexOf(u8, whole, "[pasted") == null and whole.len > 80);
    var b: [256]u8 = undefined;
    try eq("/compact|then this|", t.all(&b)); // in sight, and held
    try std.testing.expect(!t.w.any() and t.w.pop() == null and t.w.take() == null);
    // the user sends it: the rest follows, in its order
    try t.w.push(.{ .line = try t.ed.lift() });
    for ([_][]const u8{ "and the tests", "/compact", "then this" }) |s| {
        const l = t.w.pop().?.line;
        defer l.deinit(a);
        try std.testing.expect(std.mem.startsWith(u8, l.shown, s));
    }
    // a command alone; and a draft stays as it is
    try t.add("/compact");
    try std.testing.expect(try t.w.giveBack(&t.ed));
    try eq("/compact", t.ed.line());
    try t.add("more");
    try t.ed.setLine("half a dr");
    try std.testing.expect(!try t.w.giveBack(&t.ed) and !t.w.any());
    try eq("half a dr", t.ed.line());
}
