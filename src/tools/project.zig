//! The project's files for `zn chat` (docs/29): read, edit and write under one folder, with
//! undo (undo.zig). The terminal runs these itself, so a server never needs to write anywhere.
//! Nothing leads out of the folder (beneath.zig), and .git is read-only: a hook or a config
//! written there would run outside the sandbox.
const std = @import("std");
const tool = @import("tool.zig");
const beneath = @import("beneath.zig");
const whole_zig = @import("whole.zig");
const files = @import("files.zig");
const edit = @import("edit.zig");
const edits = @import("edits.zig");
const diagnose = @import("diagnose.zig");
const settings = @import("settings.zig");
const picture = @import("picture.zig");
const kept_zig = @import("kept.zig");
const undo_zig = @import("undo.zig");
const undo_apply = @import("undo_apply.zig");
const Allocator = std.mem.Allocator;
pub const Result = tool.Result;

const win = @import("builtin").os.tag == .windows;
const max_file = 16 << 20;
pub const max_lines = 2000;
pub const max_bytes = 48 << 10;
const diff_ctx = 3;

pub const Project = struct {
    gpa: Allocator,
    io: std.Io,
    root: []const u8, // absolute, its links followed
    dir: std.Io.Dir,
    /// What the model last saw of a file: overwriting one takes having read all of it as it is now.
    seen: std.StringHashMapUnmanaged(Seen) = .empty,
    /// The last commands' outputs: a file whose text stands whole in one was read too (`cat`).
    outputs: [8][]const u8 = @splat(""),
    outputs_n: usize = 0,
    outline: ?*@import("outline.zig").Given = null, // a long file asked for without lines: its outline first
    name: []const u8 = "", // what the model calls the file it reads, when that is not its path in here
    own_check: bool = true, // after a change, by diagnose.zig; false: chat/check.zig does it
    mine: bool = false, // the sandbox's /tmp: no file in it is the user's
    keeps: bool = false, // a refused write_file's text is held (kept.zig): the chat's own calls
    kept: ?kept_zig.Kept = null,
    writing: bool = false, // a command that may change files runs (chat/apart.zig)
    runner: ?*const diagnose.Runner = null, // for tests: in place of the checkers
    undo: undo_zig.Undo,

    /// `to`: its lines were shown from the first up to this one. `long`: the next one is too long
    /// to be shown whole.
    const Seen = struct { hash: u64, to: usize = 0, long: bool = false, all: bool = true };

    /// What another conversation has seen of it: a subagent's own, which stands in the place of the
    /// chat's while a call of its runs. One of them does not know what another one read.
    pub const View = struct {
        seen: @FieldType(Project, "seen") = .empty,
        outputs: @FieldType(Project, "outputs") = @splat(""),
        outputs_n: usize = 0,

        pub fn deinit(v: *View, gpa: Allocator) void {
            var it = v.seen.keyIterator();
            while (it.next()) |k| gpa.free(k.*);
            v.seen.deinit(gpa);
            for (v.outputs) |s| gpa.free(s);
            v.* = .{};
        }
    };

    pub fn swap(p: *Project, v: *View) void {
        inline for (@typeInfo(View).@"struct".field_names) |f| std.mem.swap(@FieldType(View, f), &@field(p, f), &@field(v, f));
    }

    pub fn open(gpa: Allocator, io: std.Io, root: []const u8) !Project {
        const dir = try std.Io.Dir.cwd().openDir(io, root, .{});
        errdefer dir.close(io);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = buf[0..try dir.realPath(io, &buf)];
        const own = try gpa.dupe(u8, real);
        return .{ .gpa = gpa, .io = io, .root = own, .dir = dir, .undo = .init(gpa, io, own, dir) };
    }

    /// On the heap: a chat can change between several (chat/ground.zig), and their undo has threads.
    pub fn onHeap(gpa: Allocator, io: std.Io, root: []const u8) !*Project {
        const p = try gpa.create(Project);
        errdefer gpa.destroy(p);
        p.* = try open(gpa, io, root);
        return p;
    }

    pub fn free(p: *Project) void {
        const gpa = p.gpa;
        p.deinit();
        gpa.destroy(p);
    }

    pub fn deinit(p: *Project) void {
        kept_zig.drop(p);
        var it = p.seen.keyIterator();
        while (it.next()) |k| p.gpa.free(k.*);
        p.seen.deinit(p.gpa);
        for (p.outputs) |s| p.gpa.free(s);
        p.undo.deinit();
        p.dir.close(p.io);
        p.gpa.free(p.root);
    }

    /// The model got this output of a command.
    pub fn printed(p: *Project, text: []const u8) !void {
        const s = try p.gpa.dupe(u8, text);
        const at = &p.outputs[p.outputs_n % p.outputs.len];
        p.gpa.free(at.*);
        at.* = s;
        p.outputs_n += 1;
    }

    fn wasPrinted(p: *const Project, text: []const u8) bool {
        for (p.outputs) |s| if (std.mem.indexOf(u8, s, text) != null) return true;
        return false;
    }

    /// The path inside the project: relative, or absolute under its root.
    fn inside(p: *const Project, a: Allocator, in: []const u8) ![]const u8 {
        var rel = std.mem.trim(u8, in, " \t\r\n");
        if (std.fs.path.isAbsolute(rel)) {
            if (!p.holds(rel) or rel.len == p.root.len) return error.BadPath;
            rel = rel[p.root.len + 1 ..];
        }
        return files.cleanPath(a, rel);
    }

    /// Whether a real path is the project's folder or in it.
    fn holds(p: *const Project, real: []const u8) bool {
        if (win) return @import("../cli/chat/places_win.zig").within(real, p.root); // (models write C:/x, in any case)
        return std.mem.startsWith(u8, real, p.root) and (real.len == p.root.len or std.fs.path.isSep(real[p.root.len]));
    }

    /// Whether writing `rel` would write into .git, by its name or through a link, or into a
    /// file that git's settings include.
    fn gitBound(p: *const Project, a: Allocator, rel: []const u8) !bool {
        if (ofGit(rel)) return true;
        // a HEAD in a folder without a .git makes git take the folder itself for a repository
        if (std.ascii.eqlIgnoreCase(rel, "HEAD")) p.dir.access(p.io, ".git", .{}) catch return true;
        var at: ?[]const u8 = rel;
        while (at) |x| : (at = std.fs.path.dirname(x)) {
            const real = p.dir.realPathFileAlloc(p.io, x, a) catch |e| switch (e) {
                error.FileNotFound => continue, // its nearest parent that exists decides
                else => return e,
            };
            if (!p.holds(real) or ofGit(real[p.root.len..])) return true;
            return @import("gitbox.zig").included(a, p.io, p.root, try std.mem.concat(a, u8, &.{ real, rel[x.len..] }));
        }
        return @import("gitbox.zig").included(a, p.io, p.root, try std.fs.path.join(a, &.{ p.root, rel }));
    }

    fn load(p: *const Project, a: Allocator, rel: []const u8) ![]const u8 {
        return p.loadMax(a, rel, max_file);
    }

    pub fn loadMax(p: *const Project, a: Allocator, rel: []const u8, max: usize) ![]const u8 {
        const f = try beneath.openRead(p.io, p.dir, rel);
        defer f.close(p.io);
        var buf: [4096]u8 = undefined;
        var r = f.reader(p.io, &buf);
        return r.interface.allocRemaining(a, .limited(max)) catch |e| switch (e) {
            error.StreamTooLong => error.TooLarge,
            else => e,
        };
    }

    fn note(p: *Project, rel: []const u8, x: Seen) !void {
        const g = try p.seen.getOrPut(p.gpa, rel);
        if (!g.found_existing) g.key_ptr.* = p.gpa.dupe(u8, rel) catch |e| {
            p.seen.removeByPtr(g.key_ptr);
            return e;
        };
        g.value_ptr.* = x;
    }

    /// Write `after`; how to take it back is written down first.
    fn store(p: *Project, a: Allocator, c: Plan) !void {
        // a command in the background can put a link where a folder was: then the name leads to
        // another file than the one that was checked. After this no link is followed (beneath.zig)
        if (!std.mem.eql(u8, try p.plain(a, c.rel), c.at)) return error.PathAlreadyExists;
        if (ofGit(c.at)) return error.AccessDenied; // (target() has looked already)
        try p.undo.edit(c.at, c.before, c.after);
        whole_zig.put(p.io, p.dir, c.at, c.before, c.after) catch |e| {
            if (e == error.Torn) try p.undo.torn(c.at);
            return e;
        };
    }

    /// The model wrote it: all of it, or an edit, which shows no more of the file than it had seen.
    fn wrote(p: *Project, c: Plan) !void {
        if (p.kept) |k| if (std.mem.eql(u8, k.rel, c.rel)) kept_zig.drop(p);
        var x: Seen = .{ .hash = hash(c.after) };
        if (c.before != null and !c.all) {
            x.all = false;
            if (p.seen.get(c.rel)) |s| if (s.hash == hash(c.before.?)) {
                x.all = s.all;
                x.long = s.long;
                x.to = s.to -| (std.mem.count(u8, c.before.?, "\n") -| std.mem.count(u8, c.after, "\n"));
            };
        }
        try p.note(c.rel, x);
    }

    /// `rel` without the links in it, also one that leads to nothing yet: the file is written
    /// there, and a command's changes are found under that name.
    fn plain(p: *const Project, a: Allocator, rel_: []const u8) ![]const u8 {
        if (win) return rel_;
        var rel = rel_;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        for (0..16) |_| {
            var at: ?[]const u8 = rel;
            rel = while (at) |x| : (at = std.fs.path.dirname(x)) {
                if (p.dir.realPathFileAlloc(p.io, x, a)) |real| {
                    if (!p.holds(real)) return error.AccessDenied;
                    if (real.len == p.root.len) return rel;
                    return std.mem.concat(a, u8, &.{ real[p.root.len + 1 ..], rel[x.len..] });
                } else |_| {}
                const n = p.dir.readLink(p.io, x, &b) catch continue;
                const up = p.dir.realPathFileAlloc(p.io, std.fs.path.dirname(x) orelse ".", a) catch return error.AccessDenied;
                const to = try std.fs.path.resolve(a, &.{ up, b[0..n] });
                if (!p.holds(to) or to.len == p.root.len) return error.AccessDenied;
                break try std.mem.concat(a, u8, &.{ to[p.root.len + 1 ..], rel[x.len..] });
            } else return rel;
        }
        return error.AccessDenied;
    }

    /// Put the files back as they were before the exchanges from `row` on. What came of each
    /// file, and the way back to now.
    pub fn takeBack(p: *Project, a: Allocator, row: usize) !Taken {
        const items = try undo_apply.plan(&p.undo, a, row);
        const back = try p.go(a, items);
        return .{ .items = items, .back = back, .steps = try p.undo.mark(row) };
    }

    pub const Taken = struct { items: []undo_apply.Item, back: []undo_apply.Item, steps: usize };

    /// Bring in again what takeBack() took.
    pub fn bringBack(p: *Project, a: Allocator, t: Taken) !void {
        _ = try p.go(a, t.back);
        try p.undo.unmark(t.steps);
    }

    fn go(p: *Project, a: Allocator, items: []undo_apply.Item) ![]undo_apply.Item {
        const back = try undo_apply.apply(&p.undo, a, items);
        for (items) |x| switch (x.did) { // what the model saw is not what it left there
            .back, .moved => if (x.to == .file) if (p.seen.getPtr(x.path)) |h| {
                h.hash = if (p.load(a, x.path)) |t| hash(t) else |_| 0;
            },
            .removed => if (p.seen.fetchRemove(x.path)) |kv| p.gpa.free(kv.key),
            else => {},
        };
        return back;
    }

    /// A folder's names, sorted, folders with a "/": a model reads "." to look around.
    fn list(p: *Project, a: Allocator, rel: []const u8) !Result {
        const real = p.dir.realPathFileAlloc(p.io, rel, a) catch |e| return refuse(a, rel, e);
        if (!p.holds(real)) return refuse(a, rel, error.BadPath);
        const at = if (real.len > p.root.len) std.mem.trimStart(u8, real[p.root.len..], "/\\") else ".";
        var d = beneath.names(p.io, p.dir, at) catch |e| return refuse(a, rel, if (e == error.NotDir) error.NotAFile else e);
        defer d.close(p.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(p.io)) |x| {
            if (std.mem.eql(u8, x.name, ".git")) continue;
            if (names.items.len == 5000) break;
            try names.append(a, try std.mem.concat(a, u8, &.{ x.name, if (x.kind == .directory) "/" else "" }));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        const n = @min(names.items.len, 300);
        const sum = try std.fmt.allocPrint(a, "{s}, a folder with {d} entr{s}", .{ rel, names.items.len, if (names.items.len == 1) "y" else "ies" });
        const more = if (names.items.len > n) try std.fmt.allocPrint(a, "\n[{d} more]", .{names.items.len - n}) else "";
        return .{ .text = try std.fmt.allocPrint(a, "{s}:\n{s}{s}", .{ sum, try std.mem.join(a, "\n", names.items[0..n]), more }), .summary = sum };
    }

    /// `offset` 0: no lines were asked for.
    pub fn read(p: *Project, a: Allocator, path: []const u8, offset: usize, limit: usize) !Result {
        const bare = std.mem.trimEnd(u8, path, if (win) "/\\" else "/");
        if (std.mem.eql(u8, bare, ".") or std.mem.eql(u8, bare, p.root) or (win and bare.len == p.root.len and p.holds(bare))) return p.list(a, ".");
        const rel = p.inside(a, bare) catch |e| return refuse(a, path, e);
        const pic = picture.named(rel);
        const text = p.loadMax(a, rel, if (pic) picture.max_file else max_file) catch |e| return switch (e) {
            error.IsDir, error.NotAFile => p.list(a, rel),
            else => if (pic and e == error.TooLarge) fail(a, "{s} {s}.", .{ rel, picture.too_big }) else refuse(a, rel, e),
        };
        const binary = std.mem.indexOfScalar(u8, text[0..@min(text.len, 8192)], 0) != null;
        if (picture.kindOf(text) != null or (binary and pic)) return look(a, rel, text);
        if (binary) return notText(a, rel, text);
        if (offset == 0 and limit >= std.math.maxInt(u32)) if (p.outline) |g| {
            const shown = if (p.name.len > 0) p.name else rel;
            if (try g.first(p.gpa, a, p.root, shown, text)) |s|
                return .{ .text = s, .summary = try std.fmt.allocPrint(a, "{s}, the outline of {d} lines", .{ shown, std.mem.count(u8, text, "\n") }) };
        };
        const total = std.mem.count(u8, text, "\n") + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
        var seen: Seen = .{ .hash = hash(text), .all = total == 0 };
        if (p.seen.get(rel)) |s| if (s.hash == seen.hash) {
            seen = s;
        };
        if (total == 0) try p.note(rel, seen);
        if (total == 0) return .{ .text = try std.fmt.allocPrint(a, "{s} is empty.", .{rel}), .summary = rel };
        const first = @max(1, offset);
        if (first > total) return fail(a, "{s} has {d} lines.", .{ rel, total });
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 1;
        var last = first - 1;
        var cut: usize = 0; // how long the line is that was cut
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| : (n += 1) {
            if (n < first) continue;
            if (n > total or n - first >= @min(limit, max_lines)) break;
            if (out.items.len + l.len + 1 > max_bytes and last >= first) break;
            try out.appendSlice(a, l[0..@min(l.len, max_bytes)]);
            try out.append(a, '\n');
            last = n;
            if (l.len > max_bytes) cut = l.len;
        }
        if (first <= seen.to + 1) {
            const to = if (cut > 0) last - 1 else last;
            if (to >= seen.to) seen.long = cut > 0;
            seen.to = @max(seen.to, to);
        }
        seen.all = seen.all or seen.to >= total;
        try p.note(rel, seen);
        const whole = first == 1 and last == total;
        const head = if (whole) try std.fmt.allocPrint(a, "{s}, {d} line{s}:\n", .{ rel, total, if (total == 1) "" else "s" }) else try std.fmt.allocPrint(a, "{s}, lines {d}-{d} of {d}:\n", .{ rel, first, last, total });
        const more = if (last < total) try std.fmt.allocPrint(a, "[more: read_file {s}:{d}-]", .{ if (p.name.len > 0) p.name else rel, last + 1 }) else "";
        const tail = if (cut > 0) try std.fmt.allocPrint(a, "[line {d} is cut: {d} of its {d} KB are shown]{s}{s}", .{ last, max_bytes >> 10, cut >> 10, if (more.len > 0) "\n" else "", more }) else more;
        return .{ .text = try std.mem.concat(a, u8, &.{ head, out.items, tail }), .summary = std.mem.trimEnd(u8, head, ":\n"), .version = if (more.len > 0) seen.hash else 0 };
    }

    fn look(a: Allocator, rel: []const u8, bytes: []const u8) !Result {
        const x = switch (picture.open(rel, bytes)) {
            .ok => |x| x,
            .no => |why| return fail(a, "{s} {s}.", .{ rel, why }),
        };
        var b: [64]u8 = undefined;
        return .{
            .text = try std.fmt.allocPrint(a, "{s}: a picture, {d}x{d} pixels.", .{ rel, x.w, x.h }),
            .summary = try std.fmt.allocPrint(a, "{s}, {s}", .{ rel, x.facts(&b) }),
            .picture = x,
        };
    }

    /// A change worked out but not made: `diff` can be shown before it is.
    /// `at`: where the file really is, without the links in `rel`.
    pub const Plan = struct { rel: []const u8, at: []const u8, before: ?[]const u8, after: []const u8, said: []const u8, diff: []const u8, all: bool = false }; // all: the model gave all of `after`
    pub const Planned = union(enum) { plan: Plan, no: Result };

    pub fn planEdit(p: *Project, a: Allocator, path: []const u8, old: []const u8, new: []const u8) !Planned {
        return p.planEdits(a, path, &.{.{ .old = old, .new = new }});
    }

    /// One or more changes to one file, each on the text the one before left. All or none: the
    /// first that cannot be made says why, and the file stays as it was.
    pub fn planEdits(p: *Project, a: Allocator, path: []const u8, changes: []const edits.Change) !Planned {
        const rel, const before, const at = switch (try p.target(a, path)) {
            .at => |t| t,
            .no => |r| return .{ .no = r },
        };
        const text = before orelse return no(refuse(a, rel, error.FileNotFound));
        if (wide(text)) return no(notText(a, rel, text));
        if (!std.unicode.utf8ValidateSlice(text)) for (changes) |c| {
            if (std.mem.indexOf(u8, c.old, "\u{fffd}") != null) return no(fail(a, "{s} is not UTF-8 text: \u{fffd} stands for a letter that cannot be shown. Take an old without such letters.", .{rel}));
            for (c.new) |x| if (x > 0x7f) return no(fail(a, "{s} is not UTF-8 text: new may hold only ASCII letters, or the file would mix two encodings.", .{rel}));
        };
        var cur = text;
        var said: std.ArrayList(u8) = .empty;
        for (changes, 1..) |c, i| {
            const out = if (c.until) |u| try edits.between(a, cur, c.old, u, c.new) else try edit.apply(a, cur, c.old, c.new);
            const e = switch (out) {
                .ok => |e| e,
                else => return no(refusal(a, rel, cur, c, out, if (changes.len > 1) .{ i, changes.len } else null)),
            };
            if (said.items.len > 0) try said.appendSlice(a, ", ");
            if (e.gone > 1 and c.until != null) try said.print(a, "{d}-{d}", .{ e.line, e.line + e.gone - 1 }) else try said.print(a, "{d}", .{e.line});
            cur = e.text;
        }
        const lead = if (changes.len == 1 and changes[0].until != null)
            try std.fmt.allocPrint(a, "Changed {s}: lines {s} replaced.", .{ rel, said.items })
        else
            try std.fmt.allocPrint(a, "Changed {s} at line{s} {s}.", .{ rel, if (changes.len > 1) "s" else "", said.items });
        return .{ .plan = .{ .rel = rel, .at = at, .before = text, .after = cur, .said = lead, .diff = try edit.diff(a, text, cur, diff_ctx) } };
    }

    /// Why a change cannot be made, to the model: the nearest text when it is not found, so that
    /// it need not read the file again. The user gets it in a few words, without the names of the call.
    fn refusal(a: Allocator, rel: []const u8, text: []const u8, c: edits.Change, out: edit.Outcome, of: ?struct { usize, usize }) !Result {
        const lead = if (of) |o| try std.fmt.allocPrint(a, "Edit {d} of {d} failed, and none was made. ", .{ o[0], o[1] }) else "";
        const m = switch (out) {
            .empty => "old is empty: give the text to replace, or use write_file for a new file.",
            .same => "old and new are the same: nothing changed.",
            .until_short => "until is too short to say where the block ends: give its last line or two.",
            .until_missing => try std.fmt.allocPrint(a, "until was not found after old in {s}: copy the block's last lines exactly.", .{rel}),
            .until_many => |m| try std.fmt.allocPrint(a, "until stands {d} times after old in {s} (lines {d} and {d}{s}): add lines to it so that it stands once.", .{ m.n, rel, m.lines[0], m.lines[1], if (m.n > 2) ", ..." else "" }),
            .many => |m| try std.fmt.allocPrint(a, "old stands {d} times in {s} (lines {d} and {d}{s}): add lines around it so that it stands once.", .{ m.n, rel, m.lines[0], m.lines[1], if (m.n > 2) ", ..." else "" }),
            .missing => |l| blk: {
                if (try edits.nearest(a, text, c.old) orelse try edits.alike(a, text, c.old)) |at| break :blk try std.fmt.allocPrint(a, "old was not found in {s}. The nearest text is lines {d}-{d}:\n{s}Copy from that exactly.", .{ rel, at[0], at[1], try edits.lines(a, text, at) });
                break :blk if (l) |n|
                    try std.fmt.allocPrint(a, "old was not found in {s}. Its first line stands at line {d}, but the text differs: read from there and copy it exactly.", .{ rel, n })
                else
                    try std.fmt.allocPrint(a, "old was not found in {s}: read the file and copy the text exactly.", .{rel});
            },
            .ok => unreachable,
        };
        var r = try fail(a, "{s}{s}", .{ lead, m });
        r.summary = try std.fmt.allocPrint(a, "Could not change {s}: {s}", .{ rel, switch (out) {
            .empty => "no text to replace was given",
            .same => "the new text is the old one",
            .until_short, .until_missing, .until_many => "where the block ends is not clear",
            .many => |x| try std.fmt.allocPrint(a, "the text to replace stands in it {d} times", .{x.n}),
            .missing => "the text to replace is not in it",
            .ok => unreachable,
        } });
        return r;
    }

    pub fn planWrite(p: *Project, a: Allocator, path: []const u8, text_: []const u8) !Planned {
        var text = text_;
        var kept: []const u8 = "";
        const rel, const before, const at = switch (try p.target(a, path)) {
            .at => |t| t,
            .no => |r| return .{ .no = r },
        };
        if (p.kept) |k| if (std.mem.eql(u8, k.rel, rel)) kept_zig.drop(p); // (a new text takes its place)
        if (if (p.mine) null else before) |b| {
            const known = p.wasPrinted(b);
            const was = p.seen.get(rel) orelse if (known) Seen{ .hash = 0 } else {
                const not_yours = "{s} exists, and is not yours. For a script of your own take another name, or /tmp. ";
                if (!p.keeps) return no(fail(a, not_yours ++ "To change this file use edit_file, or read it first and then write all of it.", .{rel}));
                try kept_zig.set(p, rel, text_);
                return no(fail(a, not_yours ++ "To change it use edit_file; to replace it, read all of it, then write_file with only the path writes the text you just sent.", .{rel}));
            };
            if (was.hash != hash(b) and !known) return no(fail(a, "{s} changed since you read it: read it again.", .{rel}));
            if (!was.all and !known and b.len > 0) return no(partly(a, rel, was, std.mem.count(u8, b, "\n") + @intFromBool(b[b.len - 1] != '\n')));
            if (!std.unicode.utf8ValidateSlice(b)) return no(fail(a, "{s} is not UTF-8 text, and what you saw of it has \u{fffd} for some letters: written whole it would lose them. Change it with edit_file, which leaves the rest as it is.", .{rel}));
            // a model writes neither of the two, and does not mean to take them away
            if (edit.dos(b) and !edit.dos(text)) {
                text = try edit.endings(a, text, true);
                kept = ", with its CRLF line ends";
            }
            if (std.mem.startsWith(u8, b, bom) and !std.mem.startsWith(u8, text, bom)) text = try std.mem.concat(a, u8, &.{ bom, text });
            if (std.mem.eql(u8, b, text)) return no(fail(a, "{s} already holds this text.", .{rel}));
        }
        // cmd loses its place in a batch file (goto, call :x) whose lines end with LF alone
        if (before == null and !edit.dos(text)) for ([_][]const u8{ ".bat", ".cmd" }) |e| if (std.ascii.endsWithIgnoreCase(rel, e)) {
            text = try edit.endings(a, text, true);
            kept = ", with CRLF line ends as cmd needs them";
        };
        const lines = std.mem.count(u8, text, "\n") + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
        return p.planned(a, rel, at, before, text, try std.fmt.allocPrint(a, "{s} {s}, {d} line{s}{s}.", .{ if (before == null) "Created" else "Wrote", rel, lines, if (lines == 1) "" else "s", kept }));
    }

    /// For a write_file without `content`: the text of the refused one, once the file it was for
    /// has been read, all of it, and is still as it was read. It is given once.
    pub fn keptFor(p: *Project, a: Allocator, path: []const u8) !union(enum) { none, unread: []const u8, text: []const u8 } {
        const k = p.kept orelse return .none;
        const rel = p.inside(a, path) catch return .none;
        if (!std.mem.eql(u8, k.rel, rel)) return .none;
        const now = p.load(a, rel) catch |e| if (e == error.OutOfMemory) return e else return .none;
        // (there was no entry when it was refused: this one is from a read after that)
        const s = p.seen.get(rel);
        if (s == null or !s.?.all or s.?.hash != hash(now)) return .{ .unread = try a.dupe(u8, rel) };
        const text = try a.dupe(u8, k.text);
        kept_zig.drop(p);
        return .{ .text = text };
    }

    /// Why a file of which the model knows a part is not written whole: the rest would be gone.
    fn partly(a: Allocator, rel: []const u8, s: Seen, total: usize) !Result {
        if (s.long) return fail(a, "Line {d} of {s} is too long to be shown whole, so writing all of the file would lose the rest of it. Change it with edit_file, or with a script.", .{ s.to + 1, rel });
        if (s.to == 0) return fail(a, "You have seen only a part of {s}, and the rest of its {d} lines would be gone. Change it with edit_file, or read all of it first.", .{ rel, total });
        return fail(a, "You have seen only lines 1-{d} of {s}, and the rest would be gone. Change it with edit_file, or first read {s}:{d}-{d}.", .{ s.to, rel, rel, s.to + 1, total });
    }

    /// The file a change is for, and its text now (null: a new file).
    fn target(p: *Project, a: Allocator, path: []const u8) !union(enum) { at: struct { []const u8, ?[]const u8, []const u8 }, no: Result } {
        const rel = p.inside(a, path) catch |e| return .{ .no = try refuse(a, path, e) };
        if (p.gitBound(a, rel) catch |e| return .{ .no = try refuse(a, rel, e) })
            return .{ .no = try fail(a, git_only, .{rel}) };
        const at = p.plain(a, rel) catch |e| return if (e == error.OutOfMemory) e else .{ .no = try fail(a, git_only, .{rel}) };
        if (!std.mem.eql(u8, at, rel) and p.gitBound(a, at) catch true) return .{ .no = try fail(a, git_only, .{rel}) };
        const text: ?[]const u8 = p.load(a, rel) catch |e| if (e == error.FileNotFound) null else return .{ .no = try refuse(a, rel, e) };
        return .{ .at = .{ rel, text, at } };
    }

    fn planned(_: *const Project, a: Allocator, rel: []const u8, at: []const u8, before: ?[]const u8, after: []const u8, said: []const u8) !Planned {
        return .{ .plan = .{ .rel = rel, .at = at, .before = before, .after = after, .said = said, .diff = try edit.diff(a, before orelse "", after, diff_ctx), .all = true } };
    }

    fn no(r: anyerror!Result) !Planned {
        return .{ .no = try r };
    }

    /// Make the change, unless the file moved on meanwhile; its checker's new errors follow.
    pub fn commit(p: *Project, a: Allocator, c: Plan) !Result {
        const abs = try std.fs.path.join(a, &.{ p.root, c.rel });
        var hook: diagnose.Hook = .{};
        const opts: diagnose.Options = .{ .enabled = p.own_check, .runner = p.runner, .quick = settings.check() };
        if (c.before != null) hook.snapshot(a, p.io, abs, p.root, opts);
        // after the checker, which can take seconds: the user may have saved the file meanwhile
        const now: ?[]const u8 = p.load(a, c.rel) catch |e| if (e == error.FileNotFound) null else return refuse(a, c.rel, e);
        const same = if (c.before) |b| now != null and std.mem.eql(u8, b, now.?) else now == null;
        if (!same) return fail(a, "{s} changed meanwhile: read it again.", .{c.rel});
        p.store(a, c) catch |e| return switch (e) { // where it lies was found to be fine before
            // (a link put there in the last moment is refused with the same word)
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => if (!std.mem.eql(u8, p.plain(a, c.rel) catch "", c.at)) refuse(a, c.rel, error.PathAlreadyExists) else fail(a, "{s} is read-only for you: the file or its folder is write-protected. Leave it so and tell the user, unless they asked for this change: then chmod u+w first.", .{c.rel}),
            else => refuse(a, c.rel, e),
        };
        try p.wrote(c);
        const errors = try hook.finish(a, p.io, abs, p.root, opts);
        return .{ .text = try diagnose.append(a, c.said, errors), .summary = c.said, .preview = c.diff };
    }

    pub fn change(p: *Project, a: Allocator, path: []const u8, old: []const u8, new: []const u8) !Result {
        return p.make(a, try p.planEdit(a, path, old, new));
    }

    pub fn change2(p: *Project, a: Allocator, path: []const u8, ch: []const edits.Change) !Result {
        return p.make(a, try p.planEdits(a, path, ch));
    }

    pub fn write(p: *Project, a: Allocator, path: []const u8, text: []const u8) !Result {
        return p.make(a, try p.planWrite(a, path, text));
    }

    fn make(p: *Project, a: Allocator, x: Planned) !Result {
        return switch (x) {
            .plan => |c| p.commit(a, c),
            .no => |r| r,
        };
    }
};

fn hash(s: []const u8) u64 {
    return std.hash.Wyhash.hash(0, s);
}

const bom = "\xef\xbb\xbf";

/// UTF-16, by the mark at its start.
fn wide(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "\xff\xfe") or std.mem.startsWith(u8, s, "\xfe\xff");
}

/// What to do instead stands in it: a small model tries the same call again otherwise.
fn notText(a: Allocator, rel: []const u8, s: []const u8) !Result {
    if (wide(s)) return fail(a, "{s} is UTF-16 text, which the file tools cannot read or change. Use a command: iconv -f UTF-16 -t UTF-8 shows it, and a script that opens it with that encoding changes it.", .{rel});
    return fail(a, "{s} is a binary file: a command can look into it (file, strings, xxd).", .{rel});
}

const git_only = "{s}: .git, the files its settings include and links out of the project are read-only.";

/// Any part named .git, or the short name Windows gives it.
fn ofGit(rel: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |x| {
        const n = std.mem.trimEnd(u8, x, ". ");
        if (std.ascii.eqlIgnoreCase(n, ".git") or std.ascii.eqlIgnoreCase(n, "git~1") or std.ascii.startsWithIgnoreCase(n, ".git:")) return true;
    }
    return false;
}

fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) !Result {
    const s = try std.fmt.allocPrint(a, fmt, args);
    return .{ .ok = false, .text = s, .summary = s };
}

fn refuse(a: Allocator, path: []const u8, e: anyerror) !Result {
    return switch (e) {
        error.OutOfMemory => e,
        error.FileNotFound => fail(a, "{s}: no such file.", .{path}),
        error.IsDir, error.NotAFile => fail(a, "{s} is not a file.", .{path}),
        error.BadPath, error.AccessDenied => fail(a, "{s}: outside the project, or not allowed.", .{path}),
        error.TooLarge => fail(a, "{s} is larger than 16 MB, too much for the file tools. Use a command on it: {s}.", .{ path, if (win) "Select-String, or Get-Content with -Tail" else "grep, tail, or sed -n '100,200p'" }),
        error.NotDir => fail(a, "{s}: a part of this path is a file, not a folder.", .{path}),
        error.SymLinkLoop => fail(a, "{s} is a link that leads in a circle.", .{path}),
        error.FileBusy => fail(a, "{s}: another program holds it (an editor, a virus scanner, a sync), for some seconds already. Try once more, then ask the user to close it.", .{path}), // (Windows; std has tried for 4 s)
        error.NoSpaceLeft, error.DiskQuota => fail(a, "{s}: the drive is full. Nothing was changed.", .{path}),
        error.PathAlreadyExists => fail(a, "{s} changed meanwhile: read it again.", .{path}),
        error.Torn => fail(a, "{s}: writing it failed half way, and so did putting the old text back. Tell the user: /undo has the old text.", .{path}),
        else => fail(a, "{s}: {s}", .{ path, @errorName(e) }),
    };
}

test {
    _ = edit;
    _ = edits;
    _ = whole_zig;
    _ = @import("project_test.zig");
    if (@import("builtin").os.tag == .linux) _ = @import("undo_test.zig"); // commands run only there
    _ = @import("ignore.zig");
    _ = picture;
}
