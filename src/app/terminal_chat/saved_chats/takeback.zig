//! /undo and /redo in a chat: the exchange leaves the conversation, its changes leave the files
//! (agent_tools/undo/undo.zig), and what stays is named. After /clear, /undo brings the conversation back;
//! past the place where one was shortened it goes on in the whole one.
const std = @import("std");
const convo = @import("../convo.zig");
const saved = @import("saved.zig");
const rules = @import("../permissions/rules.zig");
const words = @import("../permissions/words.zig");
const redo_zig = @import("redo.zig");
const undo_zig = @import("../../../agent_tools/undo/undo.zig");
const Item = @import("../../../agent_tools/undo/undo_apply.zig").Item;
const Out = @import("../../../agent_tools/shell/shell.zig").Out;
const Project = @import("../../../agent_tools/files/project.zig").Project;
const panel = @import("../screen/panel.zig");
const Page = @import("../screen/page.zig").Page;
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;
const Part = @import("../coding/coder.zig").Coder.Own;
const Stay = undo_zig.Stay;
const How = @FieldType(undo_zig.Link, "how");

/// The conversation before this one, whole: a stored one has lost what the tools said.
const Past = struct {
    how: How,
    at: usize, // the messages from here on went over into this one
    row: usize, // the same place in the stored one
    convo: convo.Convo,
    id: ?[]u8,
    title: []const u8,
    saved: std.ArrayList(saved.Saved),
    system: ?saved.Saved,
    web: bool,
    private: bool,
    jobs: u32 = 0, // the commands in the background behind this one are its own
    failed: @import("../repl.zig").Failed = .none, // what /retry asks again there (its texts are in `convo`)
    page: ?Page = null, // what stood on the screen, when /clear emptied that
    full: [4]usize = @splat(0), // how full it was: context, and what of it was counted (repl.zig)
};

const Taken = struct { ar: std.heap.ArenaAllocator, msgs: []convo.Msg, files: []const Files, at: usize, read: bool = false };
/// What was taken out of the files of one project.
pub const Files = struct { part: Part, t: Project.Taken };

pub const Back = struct {
    past: ?Past = null,
    taken: std.ArrayList(Taken) = .empty, // the last one undone comes last
    kept: bool = false, // it stands on disk, too (redo.zig)

    /// The conversation goes on: /redo has nothing any more.
    pub fn forget(b: *Back, gpa: Allocator) void {
        for (b.taken.items) |*t| t.ar.deinit();
        b.taken.clearAndFree(gpa);
    }

    pub fn drop(b: *Back, gpa: Allocator) void {
        b.forget(gpa);
        b.kept = false; // (what is on disk stays with that conversation)
        b.unpage();
        const p = if (b.past) |*p| p else return;
        p.convo.deinit();
        if (p.id) |x| gpa.free(x);
        if (p.title.len > 0) gpa.free(p.title);
        for (p.saved.items) |x| gpa.free(x.id);
        p.saved.deinit(gpa);
        if (p.system) |x| gpa.free(x.id);
        b.past = null;
    }

    pub fn unpage(b: *Back) void {
        const p = if (b.past) |*p| p else return;
        if (p.page) |*x| x.drop();
        p.page = null;
    }
};

/// The conversation goes on: /redo has nothing any more, on disk neither.
pub fn forget(c: *Chat) void {
    c.back.forget(c.gpa);
    redo_zig.gone(c);
}

/// Start a new conversation from this one; its messages from `at` on are to go over.
pub fn setAside(c: *Chat, how: How, at: usize) !void {
    var new: convo.Convo = .init(c.gpa);
    errdefer new.deinit();
    new.think = c.convo.think;
    try new.setSystem(c.convo.system);
    const row = saved.rowOf(c.convo.msgs.items, at);
    c.back.drop(c.gpa);
    const jobs = if (c.coder) |k| (if (k.jobs) |s| s.before.load(.acquire) else 0) else 0;
    const page = if (how == .clear) try Page.aside(&c.disp) else null;
    c.back.past = .{ .page = page, .jobs = jobs, .failed = c.failed, .full = if (c.eng == .remote) .{ c.eng.remote.last.context, c.counted, c.fresh, c.beyond } else @splat(0), .how = how, .at = at, .row = row, .convo = c.convo, .id = c.conv_id, .title = c.conv_title, .saved = c.saved, .system = c.saved_system, .web = c.eng == .remote and c.eng.remote.web, .private = if (c.coder) |k| k.private else false };
    c.convo = new;
    c.conv_id = null;
    c.conv_title = "";
    c.saved = .empty;
    c.saved_system = null;
    if (how == .compact) c.storeAnew() else c.reset();
    try c.remember();
    if (c.coder) |k| try k.undoCut(.{ .from = c.back.past.?.id orelse "", .how = how, .row = row });
}

/// /clear in a conversation with nothing in it: the one it came from stays one /undo away.
pub fn empty(c: *Chat) !void {
    forget(c);
    if (try Page.aside(&c.disp)) |x| {
        var gone = x;
        gone.drop();
    }
    c.reset();
    try c.remember();
    const k = c.coder orelse return;
    if (c.back.past) |p| try k.undoCut(.{ .from = p.id orelse "", .how = p.how, .row = p.row }) else k.undoLeave();
}

/// Back into the conversation this one came from. Null: there is none. `shown`: it stands on the
/// screen again.
fn goBack(c: *Chat, shown: *bool) !?How {
    if (c.back.past) |past| {
        var p = past;
        c.back.past = null;
        c.convo.deinit();
        c.newConversation();
        c.convo = p.convo;
        c.conv_id = p.id;
        c.conv_title = p.title;
        c.saved = p.saved;
        c.saved_system = p.system;
        if (c.eng == .remote) c.eng.remote.web = p.web;
        if (c.coder) |k| k.private = p.private;
        if (c.coder) |k| if (k.jobs) |s| s.before.store(p.jobs, .release);
        if (p.id) |id| if (c.coder) |k| try k.undoOpen(id);
        if (p.how == .compact) cutTo(c, p.at) else c.failed = p.failed;
        if (p.how == .clear and c.eng == .remote) { // (as it was, not reckoned anew)
            c.eng.remote.last.context, c.counted, c.fresh, c.beyond = p.full;
            c.disp.seedMeters(p.full[0], c.eng.remote.n_ctx, 0);
        } else c.weigh();
        if (p.page) |*x| {
            try x.back();
            shown.* = true;
        }
        return p.how;
    }
    const l = (if (c.coder) |k| k.project.undo.link else null) orelse return null;
    if (l.from.len == 0) return null;
    const from = try c.gpa.dupe(u8, l.from);
    defer c.gpa.free(from);
    const row = l.row;
    const how = l.how;
    saved.resumeFrom(c, from) catch |e| return if (e == error.NoConversation) null else e;
    if (how == .compact) {
        cutTo(c, saved.atRow(c.convo.msgs.items, row));
        c.weigh();
    }
    return how;
}

fn cutTo(c: *Chat, at: usize) void {
    c.convo.msgs.shrinkRetainingCapacity(@min(at, c.convo.msgs.items.len));
}

/// It goes on until it is done, and the box says so meanwhile: the drive can take its time.
fn begin(c: *Chat, what: []const u8) void {
    c.whole.store(true, .release);
    c.disp.doing(what);
}

fn end(c: *Chat) void {
    c.disp.doing("");
    c.whole.store(false, .release);
}

/// The typed message stands in the line again, to be changed and sent (composer/questions.zig).
fn inLine(c: *Chat, text: []const u8) void {
    if (text.len == 0) return;
    if (c.refill) |x| c.gpa.free(x);
    c.refill = c.gpa.dupe(u8, text) catch null;
}

pub fn undo(c: *Chat) !void {
    begin(c, "Undoing");
    defer end(c);
    const failed = c.failed;
    c.failed = .none;
    switch (failed) { // that message is the last thing the user sees, and it is out already
        .none, .here => {},
        .held => |t| {
            inLine(c, t);
            return c.note("Took back: {s}", .{try head(c.convo.arena.allocator(), &.{ .role = .user, .content = t })});
        },
        .out => |m| {
            inLine(c, m.request());
            if (c.conv_id != null) try c.persist();
            return c.note("Took back: {s}", .{try head(c.convo.arena.allocator(), &m)});
        },
    }
    const at = c.lastAsked() orelse blk: {
        var shown = false;
        const how = try goBack(c, &shown) orelse return c.note("Nothing to undo.", .{});
        if (shown) return; // (all of it, as it was)
        if (how == .clear) if (c.disp.turn) |t| return anew(c, t);
        const n = saved.rowOf(c.convo.msgs.items, c.convo.msgs.items.len); // (an answer with its steps is one)
        if (how == .clear) return c.note("The last chat is back: {d} message{s}.", .{ n, if (n == 1) "" else "s" });
        break :blk c.lastAsked() orelse return c.note("The full chat is back.", .{});
    };
    return backTo(c, at);
}

/// Zinc was started anew after the /clear, so what stood on the screen is gone: the chat comes from
/// the disk, as `zinc -c` shows it.
fn anew(c: *Chat, turn: @import("../screen/page.zig").Turn) !void {
    turn.hold(turn.ctx, true);
    defer turn.hold(turn.ctx, false);
    if (try Page.aside(&c.disp)) |x| {
        var gone = x;
        gone.drop();
    }
    try c.head();
    try @import("replay.zig").all(c);
}

/// The messages from `at` on leave the chat, and what they did leaves the files.
fn backTo(c: *Chat, at: usize) !void {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    errdefer ar.deinit();
    const a = ar.allocator();
    const row = saved.rowOf(c.convo.msgs.items, at);
    const msgs = try a.dupe(convo.Msg, c.convo.msgs.items[at..]);
    const typed = if (asked(&msgs[0])) msgs[0].request() else "";
    try c.note("Took back: {s}", .{try heads(a, msgs)});
    const took = try files(c, a, row);
    cutTo(c, at);
    c.weigh();
    c.cut = false;
    if (c.conv_id != null) try c.persist();
    try c.back.taken.append(c.gpa, .{ .ar = ar, .msgs = msgs, .files = took, .at = at });
    inLine(c, typed); // the message that began it stands in the line again
    redo_zig.keep(c);
}

fn asked(m: *const convo.Msg) bool {
    return m.role == .user and !m.aside and m.words();
}

/// /rewind, or Esc twice: back to before one of the user's messages, which is in the line again.
/// /redo brings all of it back.
pub fn rewind(c: *Chat) !void {
    const show = c.disp.panel orelse return c.note("/rewind needs a full terminal. /undo takes back the last message.", .{});
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var at: std.ArrayList(usize) = .empty;
    var list: std.ArrayList(panel.Choice) = .empty;
    var i = c.convo.msgs.items.len;
    while (i > 0 and list.items.len < panel.max_choices) {
        i -= 1;
        const m = &c.convo.msgs.items[i];
        if (!asked(m)) continue;
        try at.append(a, i);
        try list.append(a, .{ .label = try head(a, m) });
    }
    if (at.items.len == 0) return c.note("Nothing to go back to.", .{});
    const k = try @import("../slash_commands/prefs.zig").pick(c, show, .{ .text = "Go back to before which message?", .note = "It goes back into the line. What followed leaves the chat and the files. /redo brings it back.", .choices = list.items, .other = "" }) orelse return;
    c.failed = .none;
    begin(c, "Going back");
    defer end(c);
    try backTo(c, at.items[k]); // (the message stands in the line again, as after /undo)
}

/// /retry: the files as they were before the exchange at `at`, whose first message stays. Until
/// the caller forgets it, `redo` can bring the old one back.
pub fn again(c: *Chat, at: usize) !void {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    errdefer ar.deinit();
    const a = ar.allocator();
    const row = saved.rowOf(c.convo.msgs.items, at);
    const msgs = try a.dupe(convo.Msg, c.convo.msgs.items[at..]);
    const took = try files(c, a, row);
    cutTo(c, at + 1);
    c.weigh();
    forget(c);
    if (c.coder) |k| k.begin(row);
    try c.back.taken.append(c.gpa, .{ .ar = ar, .msgs = msgs, .files = took, .at = at });
}

pub fn redo(c: *Chat) !void {
    begin(c, "Bringing it back");
    defer end(c);
    var t = c.back.taken.pop() orelse return c.note("Nothing to redo.", .{});
    defer t.ar.deinit();
    if (c.convo.msgs.items.len != t.at) {
        forget(c);
        return c.note("Nothing to redo: the chat went on since.", .{});
    }
    const a = t.ar.allocator();
    try c.note("Brought back: {s}", .{try heads(a, t.msgs)});
    for (t.files) |f| {
        try f.part.p.bringBack(a, f.t);
        var r: Report = .{ .c = c, .a = a, .part = f.part };
        try r.items(f.t.back, if (f.part.notes) .{ "Remembers as before", "Forgot again", "Moved again" } else .{ "Changed again", "Removed again", "Moved again" });
    }
    if (t.read) {
        for (t.msgs) |m| try c.convo.add(m); // from its file: their text goes with `t`
    } else try c.convo.msgs.appendSlice(c.convo.arena.allocator(), t.msgs); // their text never left
    if (t.msgs[t.msgs.len - 1].role != .assistant) c.failed = .here; // it had not come to its end
    if (c.conv_id != null) try c.persist();
    redo_zig.keep(c);
}

/// A message in a few words.
fn head(a: Allocator, m: *const convo.Msg) ![]const u8 {
    if (std.mem.startsWith(u8, m.content, convo.job_mark)) return std.fmt.allocPrint(a, "what followed when a job ended ({s})", .{convo.jobLine(m.content)});
    const s = std.mem.trim(u8, std.mem.sliceTo(if (m.words()) m.request() else m.content, '\n'), " \t\r");
    const n = @import("../../../server/chat_history/conv_store.zig").utf8Cut(s, 100);
    return std.fmt.allocPrint(a, "\"{s}{s}\"", .{ s[0..n], if (n < s.len) "…" else "" });
}

/// `msgs` by the first of them, and how many of the user's came after it.
fn heads(a: Allocator, msgs: []const convo.Msg) ![]const u8 {
    var after: usize = 0;
    for (msgs[1..]) |*m| after += @intFromBool(asked(m));
    const first = try head(a, &msgs[0]);
    return switch (after) {
        0 => first,
        1 => std.fmt.allocPrint(a, "{s} and the message after it", .{first}),
        else => std.fmt.allocPrint(a, "{s} and the {d} messages after it", .{ first, after }),
    };
}

/// Take the exchanges from `row` on out of the files, and say what came of each.
fn files(c: *Chat, a: Allocator, row: usize) ![]const Files {
    const k = c.coder orelse return &.{};
    if (k.behind.settle(k.jobs)) try k.project.undo.add(.{ .stays = &.{.{ .not_kept = .later }} }); // one still runs
    var out: std.ArrayList(Files) = .empty;
    const parts = try k.parts(a);
    // (on a ground the chat's own account is mostly empty, and so not there)
    var lacks = k.project.undo.lacks;
    for (parts[1..]) |p| if (p.p.undo.lacks == .busy) {
        lacks = .busy;
    } else if (p.p.undo.steps.items.len > 0 and lacks == .all) {
        lacks = .nothing;
    };
    if (lacks != .nothing) for (c.convo.msgs.items, 0..) |*m, i| if (m.acted and saved.rowOf(c.convo.msgs.items, i) >= row) {
        try c.note("{s}", .{if (lacks == .busy) "The files stay as they are: this chat is open in another terminal, and only that one can undo them." else "The files stay as they are: the copies for /undo are kept for 14 days, and these are gone."});
        break;
    };
    for (parts) |p| {
        var steps: std.ArrayList(undo_zig.Step) = .empty;
        for (p.p.undo.steps.items) |s| if (s.row >= row) try steps.append(a, s);
        const t = p.p.takeBack(a, row) catch |e| {
            if (e == error.OutOfMemory) return e;
            try c.fail("the files in {s} could not be put back ({s}). Check they can be written, then /undo again.", .{ p.p.root, @errorName(e) });
            continue;
        };
        var r: Report = .{ .c = c, .a = a, .part = p };
        try r.items(t.items, if (p.notes) .{ "Remembers as before", "Forgot again", "Moved back" } else .{ "Put back", "Removed", "Moved back" });
        try r.left(steps.items);
        try r.stays(steps.items);
        try out.append(a, .{ .part = p, .t = t });
    }
    return out.items;
}

const Report = struct {
    c: *Chat,
    a: Allocator,
    part: Part,

    fn path(r: *const Report, p: []const u8) ![]const u8 {
        if (r.part.notes) return std.fs.path.stem(p);
        return if (r.part.name.len > 0) std.mem.concat(r.a, u8, &.{ r.part.name, p }) else p;
    }

    const Names = std.ArrayList([]const u8);

    fn line(r: *Report, what: []const u8, l: Names) !void {
        if (l.items.len == 0) return;
        const max = 12;
        const n = if (l.items.len > max + 1) max else l.items.len;
        const more = if (n < l.items.len) try std.fmt.allocPrint(r.a, " and {d} more", .{l.items.len - n}) else "";
        try r.c.note("{s}: {s}{s}", .{ what, try std.mem.join(r.a, ", ", l.items[0..n]), more });
    }

    fn items(r: *Report, list: []const Item, words_: [3][]const u8) !void {
        var back: Names = .empty;
        var removed: Names = .empty;
        var moved: Names = .empty;
        var changed: Names = .empty;
        var full: Names = .empty;
        var mixed: Names = .empty;
        var twins: Names = .empty;
        for (list, 0..) |x, i| switch (x.did) {
            .waits, .nothing => {},
            // a folder is named only when nothing in it is
            .back => if (x.to != .dir or !within(list, i, null)) {
                try back.append(r.a, try r.name(x));
                if (x.mixed) try mixed.append(r.a, try r.path(x.path));
                if (x.twin) try twins.append(r.a, try r.path(x.path));
            },
            .removed => if (x.now != .dir or !within(list, i, null)) try removed.append(r.a, try r.name(x)),
            .moved => try moved.append(r.a, try std.fmt.allocPrint(r.a, "{s} to {s}", .{ try r.path(x.old.?.path), try r.path(x.path) })),
            .changed => try changed.append(r.a, try r.path(x.path)),
            .full => if (!within(list, i, .full)) try full.append(r.a, try r.name(x)),
            .no_copy, .failed => {},
        };
        for (words_, [_]Names{ back, removed, moved }) |w, l| try r.line(w, l);
        try r.line("Somebody else changed these in between, so they are back to that version", mixed);
        try r.line("These have a second name (a hard link), and what is under that one keeps the change", twins);
        try r.line("Left alone, changed since by somebody else", changed);
        try r.line("Left alone, other files are in it", full);
        for ([_]struct { undo_zig.Why, []const u8 }{
            .{ .large, "Left alone, too large to keep a copy of" },
            .{ .much, "Left alone, too much here to keep a copy of everything" },
            .{ .full, "Left alone, the drive had too little room to keep a copy" },
            .{ .lost, "Left alone, no copy could be made" },
            .{ .old, "Left alone, its copy had to make room" },
            .{ .fresh, "Left alone, it was large and still on its way to the drive, so there is no copy" },
        }) |w| {
            var l: Names = .empty;
            for (list) |x| if (x.did == .no_copy and x.to.file.no == w[0]) try l.append(r.a, if (w[0] != .large) try r.path(x.path) else try std.fmt.allocPrint(r.a, "{s} ({d} MB)", .{ try r.path(x.path), x.to.file.size >> 20 }));
            try r.line(w[1], l);
        }
        for (list) |x| if (x.did == .failed) try r.c.fail("{s} could not be put back: {s}", .{ try r.path(x.path), reason(x.err) });
    }

    fn name(r: *const Report, x: Item) ![]const u8 {
        const p = try r.path(x.path);
        return if (x.to == .dir or x.now == .dir and x.to == .none) std.mem.concat(r.a, u8, &.{ p, "/" }) else p;
    }

    /// Whether something in the folder at `i` is in the list (which is sorted), or fared like this.
    fn within(list: []const Item, i: usize, did: ?@FieldType(Item, "did")) bool {
        const d = list[i].path;
        for (list[i + 1 ..]) |y| {
            if (!std.mem.startsWith(u8, y.path, d)) return false;
            if (y.path.len > d.len and y.path[d.len] == '/' and (did == null or y.did == did.?)) return true;
        }
        return false;
    }

    fn left(r: *Report, steps: []const undo_zig.Step) !void {
        const u = &r.part.p.undo;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const Why = @FieldType(undo_zig.Left, "why");
        for ([_]struct { Why, []const u8 }{
            .{ .ignored, "Left alone, git ignores it and no copy is kept" },
            .{ .build, "Left alone, a build makes it again" },
            .{ .from_there, "Left alone, it came from a folder without copies" },
            .{ .other_chat, "Left alone, another chat was at it at the same time" },
        }) |w| {
            var l: Names = .empty;
            for (steps) |s| if (s.root == null) for (s.left) |x| {
                if (x.why != w[0] or (try seen.getOrPut(r.a, x.path)).found_existing) continue;
                const there = if (u.dir.statFile(u.io, x.path, .{ .follow_symlinks = false })) |st| st else |_| null;
                if (there == null and x.how == .made) continue; // it went again by itself
                try l.append(r.a, try std.mem.concat(r.a, u8, &.{ try r.path(x.path), if (there == null) " (gone)" else if (there.?.kind == .directory) "/" else "" }));
            };
            try r.line(w[1], l);
        }
    }

    fn stays(r: *Report, steps: []const undo_zig.Step) !void {
        const c = r.c;
        var commits: usize = 0;
        var last: Stay = undefined;
        var said: std.StringHashMapUnmanaged(void) = .empty;
        for (steps) |s| for (s.stays) |x| if (x == .commit) {
            commits += 1;
            last = x;
        };
        if (commits == 1) try c.note("It also committed {s} \"{s}\"; that stays.", .{ last.commit.id, last.commit.what });
        if (commits > 1) try c.note("It also made {d} commits, the last {s} \"{s}\"; they stay.", .{ commits, last.commit.id, last.commit.what });
        for (steps, 0..) |s, i| {
            if (s.root) |d| if (!(try said.getOrPut(r.a, d)).found_existing) try c.note("What it changed in {s} stays: /undo works in the folder the chat runs in.", .{d});
            for (s.stays) |x| {
                const l = switch (x) {
                    .commit => continue,
                    .git => |g| try git(r.a, g.what, g.files),
                    .stash => "It also stashed changes in git; the stash stays.",
                    .staged => if (committed(steps[i + 1 ..])) continue else "What it staged in git stays staged.",
                    .init => "It also made a git repository here; that stays.",
                    .push => |to| try std.fmt.allocPrint(r.a, "It also pushed to {s}; that stays.", .{to}),
                    .outside => |cmd| try std.fmt.allocPrint(r.a, "What {s} did outside the project stays.", .{cmd}),
                    .not_kept => |w| switch (w) {
                        .over => "What its commands did to files stays: there are too many here to look through each time.",
                        .disk => "What its commands did to files stays: nothing could be written to ~/.zinc/undo.",
                        .later => "What a command did to files once it was in the background stays.",
                    },
                };
                if (!(try said.getOrPut(r.a, l)).found_existing) try c.note("{s}", .{l});
            }
        }
    }
};

fn committed(steps: []const undo_zig.Step) bool {
    for (steps) |s| for (s.stays) |x| if (x == .commit) return true;
    return false;
}

/// "checkout: moving from main to fix", "pull: Fast-forward": git's own words for a move.
fn git(a: Allocator, what: []const u8, n: usize) ![]const u8 {
    const with = if (n == 0) "" else try std.fmt.allocPrint(a, ", with the {d} file{s} that changed with it", .{ n, if (n == 1) "" else "s" });
    const p = "checkout: moving from ";
    if (std.mem.startsWith(u8, what, p)) return std.fmt.allocPrint(a, "It also switched git from {s}; that stays{s}.", .{ what[p.len..], with });
    return std.fmt.allocPrint(a, "It also moved git to other commits ({s}); that stays{s}.", .{ what, with });
}

fn reason(e: ?anyerror) []const u8 {
    return switch (e orelse return "it is in the way of itself") {
        error.AccessDenied, error.PermissionDenied => "no permission",
        error.NoSpaceLeft, error.DiskQuota => "the drive is full",
        error.ReadOnlyFileSystem => "it is read-only there",
        error.NotKept => "its copy is damaged, or made room for newer ones",
        else => |x| @errorName(x),
    };
}

/// What a command did where no listing of the project shows it.
pub fn elsewhere(a: Allocator, cmd: []const u8, outside: bool, r: Out, out: *std.ArrayList(Stay)) !void {
    const s = try words.parse(a, cmd, "");
    var other = s.odd != null; // more than git, whose doings are looked up in the repository
    for (s.cmds) |x| {
        if (x.words.len == 0) continue;
        const n = rules.name(x.words[0]);
        if (!std.mem.eql(u8, n, "git")) {
            other = other or !rules.in("cd echo printf true test [ ls cat pwd sleep head tail grep", n);
            continue;
        }
        const w = @import("../permissions/rules_git.zig").sub(x.words);
        if (w.len == 0 or !std.mem.eql(u8, w[0].text, "push") or r.code != 0 or std.mem.indexOf(u8, r.text, "fatal: ") != null or std.mem.indexOf(u8, r.text, "error: failed to push") != null) continue;
        var to: []const u8 = "origin";
        for (w[1..]) |y| {
            if (rules.short(y.text, "n") or rules.long(y.text, "--dry-run")) break;
            if (y.text.len == 0 or y.text[0] == '-') continue;
            to = y.text;
            if (std.mem.indexOf(u8, to, "://")) |i| { // the host alone: a login can stand before it
                to = std.mem.sliceTo(to[i + 3 ..], '/');
                if (std.mem.lastIndexOfScalar(u8, to, '@')) |e| to = to[e + 1 ..];
            }
            try out.append(a, .{ .push = to });
            break;
        } else try out.append(a, .{ .push = to });
    }
    if (outside and other) try out.append(a, .{ .outside = std.mem.sliceTo(cmd, '\n') });
}

test {
    _ = @import("takeback_test.zig");
    _ = @import("../who_answers/retry_test.zig");
    _ = @import("../rounds_test.zig");
}
