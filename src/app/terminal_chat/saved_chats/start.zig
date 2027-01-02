//! The start of a chat: the projects here with the chat each had last or, in a project, its own
//! last chats, the newest right above the line. A thread of its own reads them, the start waits for
//! nothing. A click opens one; Tab in the empty line goes into the list, Enter takes one, Up and
//! Down move, and any other key is for the line again.
const std = @import("std");
const builtin = @import("builtin");
const cs = @import("../../../server/chat_history/conv_store.zig");
const saved = @import("saved.zig");
const last = @import("last.zig");
const near = @import("../permissions/near.zig");
const places = @import("../permissions/places.zig");
const files = @import("../typing/files.zig");
const text = @import("../screen/text.zig");
const wrap = @import("../screen/wrap.zig");
const theme = @import("../screen/theme.zig");
const term = @import("../screen/term.zig");
const pc = @import("../../../operating_systems/pc.zig");
const Allocator = std.mem.Allocator;

pub const most = 6;
const late = 1000; // ms; what comes after that would only make the screen jump

pub const Row = struct {
    name: []const u8 = "", // of the project, from here; "" in a project
    branch: []const u8 = "",
    title: []const u8 = "", // the first words of its last chat; "": it has none
    when: []const u8 = "",
    put: []const u8 = "", // what /resume takes for it, in this folder
    id: []const u8 = "",
    folder: []const u8 = "", // another one than this
};

pub const Start = struct {
    on: bool = false, // nothing was sent yet
    rows: []const Row = &.{},
    at: ?usize = null, // the user is in the list, at this one
    first: usize = 0, // the first row that shows
    ar: ?std.heap.ArenaAllocator = null,
    fut: ?std.Io.Future(void) = null,
    here: std.atomic.Value(bool) = .init(false),
    new: []const Row = &.{},
    began: i64 = 0,
    place: saved.Place = undefined,
    dir: []const u8 = "", // the store's
    stand: ?*const near.Stand = null, // no project, but projects below

    pub fn ask(s: *Start, io: std.Io, gpa: Allocator, place: saved.Place, dir: []const u8, stand: ?*const near.Stand) void {
        s.place = place;
        s.dir = dir;
        s.stand = stand;
        s.ar = .init(gpa);
        s.began = term.nowMs();
        s.fut = io.concurrent(run, .{ s, io }) catch null;
    }

    fn run(s: *Start, io: std.Io) void {
        s.new = read(s.ar.?.allocator(), io, s.place, s.dir, s.stand, cs.nowMs()) catch &.{};
        s.here.store(true, .release);
        term.ring();
    }

    /// Takes in what was read. True: there is something to draw.
    pub fn take(s: *Start, io: std.Io) bool {
        if (s.fut == null or !s.here.load(.acquire)) return false;
        s.fut.?.await(io);
        s.fut = null;
        if (!s.on or term.nowMs() - s.began > late) return false;
        s.rows = s.new;
        return s.rows.len > 0;
    }

    /// Something was sent: the chat has begun.
    pub fn over(s: *Start) void {
        s.on = false;
        s.at = null;
    }

    pub fn deinit(s: *Start, io: std.Io) void {
        if (s.fut) |*f| f.cancel(io);
        if (s.ar) |*x| x.deinit();
        s.* = .{};
    }

    /// Into the list, at the newest. False: there is none.
    pub fn enter(s: *Start) bool {
        if (!s.on or s.rows.len == 0) return false;
        s.at = s.rows.len - 1;
        return true;
    }

    /// Down from the last one leads back to the line.
    pub fn move(s: *Start, up: bool) void {
        const i = s.at orelse return;
        s.at = if (up) i -| 1 else if (i + 1 < s.rows.len) i + 1 else null;
    }

    /// At most `room` rows of `cols` columns, the newest ones, a '\n' after each:
    /// "  code/site   main   audit my codebase   yesterday 20:59".
    pub fn draw(s: *Start, w: *std.Io.Writer, room: usize, cols: usize, color: bool) !void {
        const n = @min(s.rows.len, room);
        s.first = s.rows.len - n;
        if (s.at) |i| s.first = @min(s.first, i);
        const all = s.rows[s.first..][0..n];
        var name: usize = 0;
        var branch: usize = 0;
        var title: usize = 0;
        var when: usize = 0;
        for (all) |x| {
            name = @max(name, @min(text.width(x.name), 24));
            branch = @max(branch, @min(text.width(x.branch), 16));
            title = @max(title, text.width(x.title));
            when = @max(when, text.width(x.when));
        }
        const have = cols -| 2;
        const left = have -| (if (name > 0) name + text.sep.len else 0);
        const tail = if (when > 0) when + text.sep.len else 0;
        if (branch > 0 and branch + text.sep.len + @min(title, 40) + tail > left) branch = 0; // (it goes first)
        const free = left -| (if (branch > 0) branch + text.sep.len else 0);
        const dated = free >= tail + 12;
        title = @min(title, free -| if (dated) tail else 0);
        const dim, const off, const bold = if (color) .{ theme.dim, theme.reset, theme.picked } else .{ "", "", "" };
        for (all, s.first..) |x, i| {
            const on = if (s.at) |k| k == i else false;
            var at: usize = 0;
            var pad: usize = 0; // (none at the end of a row)
            try w.writeAll(if (on) theme.pick ++ " " else "  ");
            for ([_]struct { []const u8, usize, []const u8 }{ .{ x.name, name, if (on) bold else "" }, .{ x.branch, branch, dim }, .{ x.title, title, if (on) bold else "" }, .{ if (dated) x.when else "", when, dim } }) |c| {
                if (c[1] == 0) continue;
                var b: [400]u8 = undefined;
                const t = wrap.truncate(&b, c[0], c[1]);
                if (t.len > 0) {
                    try w.splatByteAll(' ', pad);
                    try w.print("{s}{f}{s}", .{ c[2], text.safe(t), off });
                    pad = 0;
                }
                at += c[1];
                pad += c[1] - text.width(t) + text.sep.len;
            }
            try w.writeAll("\n");
        }
    }
};

/// The rows, the newest last.
pub fn read(a: Allocator, io: std.Io, place: saved.Place, dir: []const u8, stand: ?*const near.Stand, now: i64) ![]const Row {
    var store: cs.Store = .{ .io = io, .dir = dir, .sync = false };
    const all = try saved.listed(place, a, try store.list(a, ""));
    const folders = try last.Folders.read(a, io, place.last_file);
    var out: std.ArrayList(Row) = .empty;
    const ground = stand orelse {
        for (all, 0..) |x, i| {
            if (out.items.len == most or !std.mem.eql(u8, folderOf(&folders, x.e), place.root)) break; // (this folder's come first)
            if (x.e.by == .user and x.e.messages > 0) try out.append(a, try chat(a, all, i, now, ""));
        }
        std.mem.reverse(Row, out.items);
        return out.items;
    };
    // the newest chat of each project; one that lies deeper than was looked shows by its chat
    const order = try a.alloc(usize, all.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, all, struct {
        fn newer(l: []const saved.Listed, x: usize, y: usize) bool {
            return l[x].e.updated > l[y].e.updated;
        }
    }.newer);
    for (order) |i| {
        if (out.items.len == most) break;
        const e = all[i].e;
        const f = folderOf(&folders, e);
        if (e.by != .user or e.messages == 0 or !places.within(f, place.root)) continue;
        const rel = std.mem.trimStart(u8, f[place.root.len..], "/");
        const name = for (ground.below) |x| {
            if (places.within(rel, x.path)) break x.path;
        } else if (rel.len == 0) try near.short(a, place.home, f) else rel;
        const had = for (out.items) |x| {
            if (std.mem.eql(u8, x.name, name)) break true;
        } else false;
        if (had) continue;
        std.Io.Dir.cwd().access(io, f, .{}) catch continue; // it is gone
        var r = try chat(a, all, i, now, if (rel.len > 0) f else "");
        r.name = name;
        r.branch = try branchOf(a, io, f);
        if (r.branch.len == 0 and rel.len > name.len) r.branch = try branchOf(a, io, try std.fs.path.join(a, &.{ place.root, name }));
        try out.append(a, r);
    }
    for (ground.below) |x| {
        if (out.items.len == most) break;
        const had = for (out.items) |y| {
            if (std.mem.eql(u8, x.path, y.name)) break true;
        } else false;
        if (had) continue;
        const f = try std.fs.path.join(a, &.{ place.root, x.path });
        try out.append(a, .{ .name = x.path, .folder = f, .branch = try branchOf(a, io, f) });
    }
    std.mem.reverse(Row, out.items);
    return out.items;
}

fn folderOf(old: *const last.Folders, e: cs.Entry) []const u8 {
    return if (e.folder.len > 0) e.folder else old.of(e.id);
}

fn branchOf(a: Allocator, io: std.Io, folder: []const u8) ![]const u8 {
    var b: [80]u8 = undefined;
    return a.dupe(u8, files.branch(io, folder, &b));
}

fn chat(a: Allocator, all: []const saved.Listed, i: usize, now: i64, folder: []const u8) !Row {
    const e = all[i].e;
    const first = saved.byTitle(all[0..i], e.title, "") == null and saved.callable(e.title);
    return .{ .title = words(e), .when = try onDay(a, e.updated, now), .put = if (first) e.title else e.id, .id = e.id, .folder = folder };
}

/// A title that was made of the first six words goes on as the message did.
fn words(e: cs.Entry) []const u8 {
    if (e.title.len == 0) return if (e.preview.len > 0) std.mem.sliceTo(e.preview, '\n') else "(no title)";
    return if (std.mem.startsWith(u8, e.preview, e.title)) std.mem.trimEnd(u8, std.mem.sliceTo(e.preview, '\n'), " \r\t") else e.title;
}

const days = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "today 14:02", "yesterday 20:59", "Wednesday", "12 Nov", by the clock on the wall.
pub fn onDay(a: Allocator, ms: i64, now: i64) ![]const u8 {
    const t = local(ms) orelse return "";
    const n = local(now) orelse return "";
    const ago = day(n) - day(t);
    if (ago <= 0) return std.fmt.allocPrint(a, "today {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(t.hour)), @as(u32, @intCast(t.min)) });
    if (ago == 1) return std.fmt.allocPrint(a, "yesterday {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(t.hour)), @as(u32, @intCast(t.min)) });
    if (ago < 7) return days[@intCast(t.wday)];
    const m = months[@intCast(t.mon)];
    return if (t.year == n.year) std.fmt.allocPrint(a, "{d} {s}", .{ t.mday, m }) else std.fmt.allocPrint(a, "{d} {s} {d}", .{ t.mday, m, @as(i32, t.year) + 1900 });
}

fn local(ms: i64) ?pc.Tm {
    var tm = std.mem.zeroes(pc.Tm);
    const s = @divFloor(ms, 1000);
    return if (pc.localtime_r(&s, &tm) == null) null else tm;
}

/// Counts the days on the wall.
fn day(t: pc.Tm) i64 {
    var y: i64 = @as(i64, t.year) + 1900;
    const m: i64 = @mod(@as(i64, t.mon) + 10, 12); // from March on
    if (t.mon < 2) y -= 1;
    return 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(m * 306 + 5, 10) + t.mday;
}

/// A chat of another folder goes on there, with its rules and its files: the program begins anew in
/// that folder once this chat has ended. (There is no such thing on Windows.)
pub const Then = struct {
    folder: [std.fs.max_path_bytes:0]u8 = undefined,
    id: [64:0]u8 = undefined,
    chat: bool = false,
    mode_buf: [16:0]u8 = @splat(0), // --restart-mode's value, when a restart keeps the mode (restart.zig)
    mode_n: usize = 0,
    learn: bool = false, // a restart of a `zinc learn` chat: --restart-learn, in its learning folder (restart.zig)
    handover: bool = false, // a restart in place (restart.zig): --restart-handover, state in the environment
    use_buf: [160:0]u8 = @splat(0), // --use's value: the model that answered, when it is not this server's
    use_n: usize = 0,

    pub const can = builtin.os.tag != .windows;

    pub fn of(r: *const Row) ?Then {
        var t: Then = .{ .chat = r.id.len > 0 };
        if (!can or r.folder.len >= t.folder.len or r.id.len >= t.id.len) return null;
        @memcpy(t.folder[0..r.folder.len], r.folder);
        t.folder[r.folder.len] = 0;
        @memcpy(t.id[0..r.id.len], r.id);
        t.id[r.id.len] = 0;
        return t;
    }

    pub fn setMode(t: *Then, m: []const u8) void {
        if (m.len == 0 or m.len >= t.mode_buf.len) return;
        @memcpy(t.mode_buf[0..m.len], m);
        t.mode_n = m.len;
    }

    pub fn modeText(t: *const Then) []const u8 {
        return t.mode_buf[0..t.mode_n];
    }

    pub fn setUse(t: *Then, m: []const u8) void {
        if (m.len == 0 or m.len >= t.use_buf.len) return;
        @memcpy(t.use_buf[0..m.len], m);
        t.use_n = m.len;
    }

    /// Returns only when it could not. `args` are those the program was started with.
    pub fn go(t: *const Then, gpa: Allocator, args: []const []const u8) void {
        if (!can) return;
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const all = t.argv(a, args) catch return;
        var b: [std.fs.max_path_bytes:0]u8 = undefined;
        const exe = @import("../restart.zig").pathOf(&b) orelse return;
        if (exe.len >= b.len) return;
        if (@intFromPtr(exe.ptr) != @intFromPtr(&b)) @memcpy(b[0..exe.len], exe); // (pathOf read into b itself)
        b[exe.len] = 0;
        if (std.c.chdir(&t.folder) != 0) return;
        // the path, not /proc/self/exe: after an update that one is still the old program
        _ = pc.c.execve(&b, all.ptr, @ptrCast(pc.c.environ));
        if (builtin.os.tag == .linux) _ = pc.c.execve("/proc/self/exe", all.ptr, @ptrCast(pc.c.environ));
    }

    /// The same options, but for the folder and the chat they named.
    fn argv(t: *const Then, a: Allocator, args: []const []const u8) ![:null]const ?[*:0]const u8 {
        var out: std.ArrayList(?[*:0]const u8) = .empty;
        try out.append(a, "zinc");
        var i: usize = 0;
        var opened: bool = false; // a learn chat's opening message, already sent: not again on a resume
        while (i < args.len) : (i += 1) {
            const x = args[i];
            if (std.mem.eql(u8, x, "--cwd")) {
                i += 1;
            } else if (std.mem.eql(u8, x, "--resume")) {
                if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) i += 1;
            } else if (std.mem.eql(u8, x, "--restart-mode")) {
                if (i + 1 < args.len) i += 1;
            } else if (std.mem.eql(u8, x, "--use")) {
                if (i + 1 < args.len) i += 1; // (a hand-over names the model itself)
            } else if (std.mem.eql(u8, x, "--restart-handover")) {
                // kept only by the flag below, when this restart hands the chat over
            } else if (std.mem.eql(u8, x, "--restart-learn")) {
                // kept only by the flag below, when this restart is a learn one
            } else if (t.learn and t.chat and !opened and @import("../../commands/names.zig").sentence(x)) {
                opened = true;
            } else if (!std.mem.eql(u8, x, "-c") and !std.mem.eql(u8, x, "--continue")) try out.append(a, try a.dupeSentinel(u8, x, 0));
        }
        if (t.chat) try out.appendSlice(a, &.{ "--resume", &t.id });
        if (t.mode_n > 0) try out.appendSlice(a, &.{ "--restart-mode", t.mode_buf[0..t.mode_n :0] });
        if (t.learn) try out.append(a, "--restart-learn");
        if (t.use_n > 0) try out.appendSlice(a, &.{ "--use", t.use_buf[0..t.use_n :0] });
        if (t.handover) try out.append(a, "--restart-handover");
        return out.toOwnedSliceSentinel(a, null);
    }
};

/// Where to go once all of this chat is put away (chat.zig).
pub var then: ?Then = null;

/// How this program was started, for a restart's exec (restart.zig).
pub var my_args: []const []const u8 = &.{};

test "start: when a chat was, in the words of the wall clock" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const now: i64 = 1_798_200_000_000; // 25 December 2026, noon in the world's time
    const l = local(now) orelse return error.SkipZigTest;
    const midnight = now - (@as(i64, l.hour) * 60 + l.min) * 60_000 - @as(i64, l.sec) * 1000;
    try std.testing.expect(std.mem.startsWith(u8, try onDay(a, now - 1000, now), "today "));
    try std.testing.expectEqualStrings("today 00:00", try onDay(a, midnight, now));
    try std.testing.expectEqualStrings("yesterday 23:59", try onDay(a, midnight - 60_000, now));
    try std.testing.expectEqualStrings(days[@intCast(@mod(l.wday + 7 - 3, 7))], try onDay(a, midnight - 60_000 - 2 * 86_400_000, now));
    try std.testing.expectEqualStrings("18 Dec", (try onDay(a, midnight - 60_000 - 6 * 86_400_000, now))[0..6]);
    try std.testing.expect(std.mem.endsWith(u8, try onDay(a, now - 400 * 86_400_000, now), " 2025"));
    for (0..1600) |i| { // over a leap year and the hours that a summer moves
        const at = now + @as(i64, @intCast(i)) * 86_400_000;
        try std.testing.expectEqual(day(local(now).?) + @as(i64, @intCast(i)), day(local(at).?));
    }
}

test "start: the rows fit the window; the branch goes first, then the title gets shorter, and the newest stay" {
    const a = std.testing.allocator;
    const all = [_]Row{
        .{ .name = "lealand", .branch = "main" },
        .{ .name = "utils", .branch = "main", .title = "can you set up my dot files here from my utils repo", .when = "Wednesday" },
        .{ .name = "code/site", .branch = "main", .title = "audit my codebase", .when = "yesterday 20:59" },
    };
    var s: Start = .{ .on = true, .rows = &all };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try s.draw(&out.writer, 9, 140, false);
    try std.testing.expectEqualStrings(
        \\  lealand     main
        \\  utils       main   can you set up my dot files here from my utils repo   Wednesday
        \\  code/site   main   audit my codebase                                     yesterday 20:59
        \\
    , out.written());
    out.clearRetainingCapacity();
    try s.draw(&out.writer, 2, 60, false);
    try std.testing.expectEqualStrings(
        \\  utils       can you set up my dot files…   Wednesday
        \\  code/site   audit my codebase              yesterday 20:59
        \\
    , out.written());
    for (8..90) |cols| for ([_]bool{ false, true }) |color| {
        out.clearRetainingCapacity();
        try s.draw(&out.writer, 3, cols, color);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
        while (it.next()) |r| {
            var b: [900]u8 = undefined;
            errdefer std.debug.print("{d}: {s}\n", .{ cols, r });
            try std.testing.expect(text.width(@import("../screen/live.zig").strip(&b, r)) <= @max(cols, 14));
        }
    };
    // into it at the newest, up to the oldest and no further, and down out of it
    try std.testing.expect(s.enter() and s.at == 2);
    for (0..5) |_| s.move(true);
    try std.testing.expect(s.at == 0);
    out.clearRetainingCapacity();
    try s.draw(&out.writer, 1, 60, true);
    try std.testing.expectEqualStrings(theme.pick ++ " " ++ theme.picked ++ "lealand" ++ theme.reset ++ "   " ++ theme.dim ++ "main" ++ theme.reset ++ "\n", out.written()); // the marked one shows
    for (0..3) |_| s.move(false);
    try std.testing.expect(s.at == null);
    s.over();
    try std.testing.expect(!s.enter());
}

test "start: at home the projects by their last chat, in a project its own, the newest last; no script's, none that is gone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "site/.git", "utils/.git", "code/deep/er/.git", "bare/.git", "store" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "site/.git/HEAD", .data = "ref: refs/heads/main\n" });
    const dir = try std.fs.path.join(a, &.{ home, "store" });
    var st: cs.Store = .{ .io = io, .dir = dir, .sync = false };
    const now = cs.nowMs();
    var ids: [9][]const u8 = undefined;
    for ([_]struct { []const u8, []const u8, cs.By }{
        .{ "site", "an old one of the site", .user },
        .{ "utils", "fix the script", .user },
        .{ "site", "make it dark", .user },
        .{ "site", "make it dark", .script },
        .{ "gone", "what is this", .user },
        .{ "", "set up my dot", .user },
        .{ "code/deep/er", "find the leak", .user },
        .{ "../other", "not from here", .user },
        .{ "site", "make it dark", .user },
    }, 0..) |x, i| {
        const id = try st.create(a, x[1]);
        ids[i] = id;
        try st.place(a, id, std.mem.trimEnd(u8, try std.fs.path.resolve(a, &.{ home, x[0] }), "/"), x[2]);
        try st.putMsg(a, id, try cs.message(a, "m1", "user", if (i == 5) "set up my dot files here,\nplease" else x[1]));
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    const stand: near.Stand = .{ .ground = true, .below = &.{ .{ .path = "bare" }, .{ .path = "utils" }, .{ .path = "site" } } };
    const p: saved.Place = .{ .io = io, .last_file = "", .root = home, .home = home };
    const all = try read(a, io, p, dir, &stand, now);
    var w: std.Io.Writer.Allocating = .init(a);
    for (all) |r| try w.writer.print("{s} {s}: {s}{s}\n", .{ r.name, r.branch, r.title, if (r.folder.len > 0) "" else " (here)" });
    try t.expectEqualStrings("bare : \nutils : fix the script\n~ : set up my dot files here, (here)\ncode/deep/er : find the leak\nsite main: make it dark\n", w.written());
    try t.expect(std.mem.startsWith(u8, all[4].when, "today ") and std.mem.eql(u8, all[4].id, ids[8]) and all[0].id.len == 0);
    // in the project: a title that two have is no name for the older one
    var q = p;
    q.root = try std.fs.path.join(a, &.{ home, "site" });
    const own = try read(a, io, q, dir, null, now);
    try t.expectEqual(@as(usize, 3), own.len);
    for (own, [_][]const u8{ "an old one of the site", ids[2], "make it dark" }) |r, put| try t.expectEqualStrings(put, r.put);
    try t.expect(own[2].name.len == 0 and own[2].folder.len == 0 and std.mem.eql(u8, own[2].id, ids[8]));
}

test "start: a chat of another folder goes on there with the options of this one, but not its folder or chat" {
    if (!Then.can) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "c9", "" }, [_][]const u8{ "zinc --no-color --think low --resume c9", "zinc --no-color --think low" }) |id, want| {
        const t = Then.of(&.{ .folder = "/a/site", .id = id }).?;
        const all = try t.argv(ar.allocator(), &.{ "--no-color", "--cwd", "/a", "-c", "--think", "low", "--resume", "c1", "--resume" });
        var w: std.Io.Writer.Allocating = .init(ar.allocator());
        for (all, 0..) |x, i| try w.writer.print("{s}{s}", .{ if (i > 0) " " else "", x.? });
        try std.testing.expectEqualStrings(want, w.written());
        try std.testing.expect(all.ptr[all.len] == null);
    }
    // a restart keeps the mode it was given, and an old --restart-mode does not survive
    var t2 = Then.of(&.{ .folder = "/a/site", .id = "c9" }).?;
    t2.setMode("plan");
    const all2 = try t2.argv(ar.allocator(), &.{ "--restart-mode", "auto", "--no-color" });
    var w2: std.Io.Writer.Allocating = .init(ar.allocator());
    for (all2, 0..) |x, i| try w2.writer.print("{s}{s}", .{ if (i > 0) " " else "", x.? });
    try std.testing.expectEqualStrings("zinc --no-color --resume c9 --restart-mode plan", w2.written());
    // a learn restart keeps learn, an old --restart-learn does not survive a plain one, and
    // the opening message a learn chat was started with is not sent again on the resume
    var t3 = Then.of(&.{ .folder = "/a/site", .id = "c9" }).?;
    t3.learn = true;
    const all3 = try t3.argv(ar.allocator(), &.{ "--cwd", "/a/elsewhere", "Start teaching: say where I am, then stop and wait for me.", "--restart-learn", "--think", "low" });
    var w3: std.Io.Writer.Allocating = .init(ar.allocator());
    for (all3, 0..) |x, i| try w3.writer.print("{s}{s}", .{ if (i > 0) " " else "", x.? });
    try std.testing.expectEqualStrings("zinc --think low --resume c9 --restart-learn", w3.written());
    const t4 = Then.of(&.{ .folder = "/a/site", .id = "c9" }).?;
    const all4 = try t4.argv(ar.allocator(), &.{"--restart-learn"});
    var w4: std.Io.Writer.Allocating = .init(ar.allocator());
    for (all4, 0..) |x, i| try w4.writer.print("{s}{s}", .{ if (i > 0) " " else "", x.? });
    try std.testing.expectEqualStrings("zinc --resume c9", w4.written());
}
