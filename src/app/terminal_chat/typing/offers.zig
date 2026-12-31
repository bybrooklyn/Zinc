//! What may come after a command, for the menu (menu.zig): the user's models after /model, the
//! levels the present one has after /think, the files that changed after /diff, the earlier chats
//! after /resume. The chat's thread puts the first three together when nothing goes on: it alone may
//! read the chat. The chats are on the drive, so a thread of its own reads those.
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const saved = @import("../saved_chats/saved.zig");
const term = @import("../screen/term.zig");
const other_pc = @import("../who_answers/other_pc.zig");
const takes = @import("../../other_ai_providers/models/takes.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const levels_zig = @import("../../../engine/text_generation/thinking/think_level.zig");
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Chat = @import("../repl.zig").Chat;
const Value = cmds.Value;
const Allocator = std.mem.Allocator;

/// `free`: what is typed counts as it is, also where one of them begins so ("/diff src"). `acts`:
/// something is another then, so its name has to be clear.
pub const List = struct { all: []const Value, free: bool = false, acts: bool = false };

pub const Offers = struct {
    ar: ?std.heap.ArenaAllocator = null,
    models: []const Value = &.{},
    levels: []const Value = &.{},
    files: []const Value = &.{},
    here: []const u8 = "", // the chat's own id

    pub fn deinit(o: *Offers) void {
        if (o.ar) |*x| x.deinit();
        o.* = .{};
    }

    pub fn of(c: *const Chat) Offers {
        var o: Offers = .{ .ar = .init(c.gpa) };
        const a = o.ar.?.allocator();
        o.models = models(a, c) catch &.{};
        o.levels = levels(a, c) catch &.{};
        o.files = files(a, c) catch &.{};
        o.here = a.dupe(u8, c.conv_id orelse "") catch "";
        return o;
    }

    pub fn after(o: *const Offers, name: []const u8) ?List {
        if (std.mem.eql(u8, name, "/model")) return .{ .all = o.models, .acts = true };
        if (std.mem.eql(u8, name, "/think")) return .{ .all = if (o.levels.len > 0) o.levels else cmds.values(name) };
        if (std.mem.eql(u8, name, "/remote")) return .{ .all = cmds.values(name) };
        return if (std.mem.eql(u8, name, "/diff")) .{ .all = o.files, .free = true } else null;
    }
};

fn models(a: Allocator, c: *const Chat) ![]const Value {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return &.{};
    var out: std.ArrayList(Value) = .empty;
    const now = w.now.load(.acquire);
    if (w.zinc or w.installed) try out.append(a, .{ .name = try a.dupe(u8, w.ownName()), .put = "zinc", .note = try std.fmt.allocPrint(a, "on {s}{s}", .{ other_pc.place(w), if (now == null) ", answers now" else "" }) });
    for (w.s.d.used, 0..) |*p, i| {
        const from = w.s.d.provider(p.provider) orelse continue;
        const name = try a.dupe(u8, p.model.label());
        // (/model takes the first one of a name: another of it is called by its whole name)
        const taken = for (w.s.d.used[0..i]) |*x| {
            if (std.ascii.eqlIgnoreCase(x.model.label(), name)) break true;
        } else false;
        const answers = if (now) |x| store.named(p, x.by) else false;
        try out.append(a, .{
            .name = name,
            .put = if (taken) try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }) else "",
            .note = try std.fmt.allocPrint(a, "{s}{s}", .{ from.entry().name, if (answers) ", answers now" else "" }),
        });
    }
    return out.items;
}

/// Those that differ for the model that answers, and which one is set.
fn levels(a: Allocator, c: *const Chat) ![]const Value {
    const far = if (c.eng == .remote) c.eng.remote.far() else null;
    const all = cmds.values("/think");
    var out: std.ArrayList(Value) = .empty;
    for (all) |v| {
        const l = levels_zig.parse(v.name) orelse { // (show, hide)
            try out.append(a, v);
            continue;
        };
        var note = v.note;
        if (far) |f| switch (takes.thinks(&f.entry, &f.model, l)) {
            .nothing => continue,
            .budget, .off => {},
            .itself => note = try std.fmt.allocPrint(a, "{s} decides", .{f.model.label()}),
            .effort => |e| {
                // two levels can be one for it: the one of that name stands for both
                const name = @tagName(e);
                const other = for (all) |x| {
                    if (!std.mem.eql(u8, x.name, v.name) and std.mem.eql(u8, x.name, name)) break true;
                } else false;
                if (other) continue;
                note = if (std.mem.eql(u8, name, v.name)) "" else name;
            },
        };
        if (std.meta.eql(l, c.convo.think)) note = try std.mem.concat(a, u8, &.{ note, if (note.len > 0) ", " else "", "set now" });
        try out.append(a, .{ .name = v.name, .note = note });
    }
    return out.items;
}

/// Each file a step of this chat names, the last one first.
fn files(a: Allocator, c: *const Chat) ![]const Value {
    const k = c.coder orelse return &.{};
    var out: std.ArrayList(Value) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var looked: usize = 0; // (a build can have made thousands)
    for (try k.parts(a)) |p| {
        const steps = p.p.undo.steps.items;
        for (0..steps.len) |i| for (steps[steps.len - 1 - i].changes) |x| {
            looked += 1;
            if (out.items.len == 200 or looked > 5000) return out.items;
            if (steps[steps.len - 1 - i].root != null or x.now == .dir or x.was == .dir) continue;
            const path = try std.mem.concat(a, u8, &.{ p.name, x.path });
            if (!(try seen.getOrPut(a, path)).found_existing) try out.append(a, .{ .name = path });
        };
    }
    return out.items;
}

/// The earlier chats, read anew each time somebody asks; until then those of before.
pub const Chats = struct {
    from: ?saved.Place = null, // null: none are kept
    dir: []const u8 = "",
    all: []const Value = &.{},
    ar: ?std.heap.ArenaAllocator = null,
    known: bool = false, // they were read once
    on: ?std.Io.Future(void) = null,
    here: std.atomic.Value(bool) = .init(false),
    new: []const Value = &.{},
    new_ar: ?std.heap.ArenaAllocator = null,
    skip: [80]u8 = undefined, // the present one
    skip_n: usize = 0,

    pub fn ask(l: *Chats, io: std.Io, gpa: Allocator, skip: []const u8) void {
        if (l.on != null or l.from == null) return;
        l.skip_n = @min(skip.len, l.skip.len);
        @memcpy(l.skip[0..l.skip_n], skip[0..l.skip_n]);
        l.here.store(false, .release);
        l.on = io.concurrent(run, .{ l, io, gpa }) catch null;
    }

    fn run(l: *Chats, io: std.Io, gpa: Allocator) void {
        l.new_ar = .init(gpa);
        l.new = l.read(l.new_ar.?.allocator(), io) catch &.{};
        l.here.store(true, .release);
        term.ring();
    }

    fn read(l: *const Chats, a: Allocator, io: std.Io) ![]const Value {
        // (a store of its own: the chat never waits for a lock that is held while the drive is read)
        var s: Store = .{ .io = io, .dir = l.dir, .sync = false };
        const now = std.Io.Clock.real.now(io).toMilliseconds();
        const all = try saved.listed(l.from.?, a, try s.list(a, ""));
        var out: std.ArrayList(Value) = .empty;
        for (all, 0..) |x, i| {
            if (out.items.len == 200) break;
            if (std.mem.eql(u8, x.e.id, l.skip[0..l.skip_n])) continue;
            var b: [16]u8 = undefined;
            try out.append(a, .{
                .name = if (x.e.title.len > 0) x.e.title else "(no title)",
                .put = if (saved.byTitle(all[0..i], x.e.title, l.skip[0..l.skip_n]) == null and saved.callable(x.e.title)) "" else x.e.id,
                .note = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ saved.age(&b, now - x.e.updated), if (x.from.len > 0) "   " else "", x.from }),
            });
        }
        return out.items;
    }

    /// Takes in what was read. `old`: what stood there, to be freed once nobody shows it.
    pub fn take(l: *Chats, io: std.Io, old: *?std.heap.ArenaAllocator) bool {
        if (l.on == null or !l.here.load(.acquire)) return false;
        l.on.?.await(io);
        l.on = null;
        old.* = l.ar;
        l.all, l.ar = .{ l.new, l.new_ar };
        l.new, l.new_ar = .{ &.{}, null };
        l.known = true;
        return true;
    }

    pub fn deinit(l: *Chats, io: std.Io) void {
        if (l.on) |*f| f.cancel(io);
        for ([_]*?std.heap.ArenaAllocator{ &l.ar, &l.new_ar }) |x| if (x.*) |*y| y.deinit();
        l.* = .{};
    }
};

test "offers: the models she used, by a name that /model takes; the levels that differ for the one that answers; the files" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const Two = @import("../who_answers/who_test.zig").Two;
    var s: Two = undefined;
    try s.init(&.{}, &.{});
    defer s.deinit();
    const c = &s.g.c;
    try s.connect();
    for ([_][]const u8{ "a/one", "b/one", "solo" }) |id| _ = try s.w.s.use("at-x", .{ .id = id, .name = if (id.len > 4) "Big One" else "", .ctx = 100_000, .efforts = &.{ .low, .high } });
    try s.w.use(&s.g.r, "at-x/b/one");
    var o: Offers = .of(c);
    defer o.deinit();
    const m = o.after("/model").?.all;
    var b: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    for (m) |*v| try w.print("{s}={s} ({s})|", .{ v.name, v.text(), v.note });
    try t.expect(std.mem.endsWith(u8, w.buffered(), "solo=solo (Friend)|Big One=Big One (Friend, answers now)|Big One=at-x/a/one (Friend)|Big One=at-x/big (Friend)|"));
    for (m[m.len - 4 ..], [_][]const u8{ "solo", "b/one", "a/one", "big" }) |*v, id| { // each of them is what /model takes for it
        try t.expect(try c.line(try std.mem.concat(s.g.ar.allocator(), u8, &.{ "/model ", v.text() })));
        try t.expectEqualStrings(id, s.w.now.load(.acquire).?.model.id);
    }
    w.end = 0;
    try s.w.use(&s.g.r, "at-x/solo");
    c.convo.think = .{ .tokens = levels_zig.high };
    var l: Offers = .of(c);
    defer l.deinit();
    for (l.after("/think").?.all) |v| try w.print("{s}{s}{s}|", .{ v.name, if (v.note.len > 0) ": " else "", v.note });
    errdefer std.debug.print("{s}\n", .{w.buffered()});
    try t.expect(std.mem.startsWith(u8, w.buffered(), "auto: solo decides|low|high: set now|show: "));
    try t.expect(l.after("/diff").?.free and l.after("/plan") == null);
}

test "offers: the earlier chats have their age and a name that /resume takes; the present one is not among them" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const rig = @import("../coding/coder_test.zig");
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.says("one"), rig.says("two"), rig.says("three"), rig.says("four") });
    defer g.deinit();
    const a = g.ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var st: Store = .{ .io = io, .dir = try tmp.dir.realPathFileAlloc(io, ".", a), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    const c = &g.c;
    c.store = &st;
    c.last_file = try std.fs.path.join(a, &.{ st.dir, "last.json" });
    var ids: [4][]const u8 = undefined;
    for ([_][]const u8{ "fix the cart", "what is new", "fix the cart", "now" }, &ids) |s, *id| {
        try c.send(s);
        id.* = try a.dupe(u8, c.conv_id.?);
        c.newConversation();
        try c.convo.clear();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {}; // (each has a time of its own)
    }
    var m: @import("menu.zig").Menu = .{ .gpa = t.allocator, .io = io, .chats = .{ .from = .of(c), .dir = st.dir } };
    defer m.deinit();
    m.offer(.{ .here = ids[3] });
    m.follow("/resume ", 8);
    for (0..5000) |_| if (m.fill()) break else std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    const r = m.rows();
    try t.expectEqual(@as(usize, 3), r.len);
    for (r, [_][]const u8{ "fix the cart", "what is new", "fix the cart" }) |x, name| try t.expect(std.mem.eql(u8, x.name, name) and std.mem.eql(u8, x.note, "now") and !x.on);
    var hist = @import("history.zig").History.init(t.allocator, 4);
    defer hist.deinit();
    var ed = @import("editor.zig").Editor.init(t.allocator, &hist);
    defer ed.deinit();
    for ([_][]const u8{ "/resume fix the cart", "/resume what is new", "/resume c" }, [_]usize{ 2, 1, 0 }, 0..) |want, id, i| {
        try ed.setLine("/resume ");
        m.follow("", 0);
        m.follow(ed.line(), ed.cur);
        for (0..5000) |_| if (m.chats.on == null) break else {
            _ = m.fill();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        };
        for (0..i + 1) |_| m.move(1);
        try t.expect(try m.take(&ed));
        try t.expect(std.mem.startsWith(u8, ed.line(), want));
        try t.expect(try c.line(ed.line()));
        try t.expectEqualStrings(ids[id], c.conv_id.?);
    }
    m.follow("/resume what", 12);
    try t.expectEqualStrings(" is new", m.ghost());
}
