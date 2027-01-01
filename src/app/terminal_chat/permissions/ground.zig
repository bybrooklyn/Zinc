//! A chat on a ground that is no project (near.zig): the home folder, one above projects, a system
//! folder. Nothing in it counts as the project's, so all of it goes by the rules for places
//! elsewhere (places.zig), and nothing here ever walks through it.
//! A project below is a room: opened by the first step in it, with a sandbox, /undo and rules of
//! its own. `cd ~/x` at the start of a command makes it the one that paths without a start are
//! from. While a step runs in a room, that room's things stand in the Coder.
const std = @import("std");
const builtin = @import("builtin");
const coder = @import("../coding/coder.zig");
const near = @import("near.zig");
const places = @import("places.zig");
const rules = @import("rules.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const tool = @import("../../../agent_tools/tool.zig");
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Held = @import("../../../agent_tools/files/held.zig").Held;
const dots_zig = @import("dots.zig");
const quiet_zig = @import("quiet.zig");
const Coder = coder.Coder;
const Call = @import("../convo.zig").Call;
const Sink = @import("../turn.zig").Sink;
const Result = tool.Result;
const Allocator = std.mem.Allocator;

const win = builtin.os.tag == .windows;
const slashes = if (win) "/\\" else "/";
const quote = if (win) "''" else "'\\''"; // a ' in '...', as the shell there takes it

const max_rooms = 32;
const max_rules = 12 << 10;

/// Under a command that failed on a ground.
pub const hint = "\n[In no project a command gets only the files that stand in it, to read: begin it with cd ~/x to work in the project x.]";

pub const Room = struct {
    project: *Project,
    held: ?Held = null,
    ahead: bool = false,
    always: bool = false,
    checks: @import("../coding/check.zig").State = .{},
    servers: @import("../coding/servers.zig").Pool = .{},
    name: []const u8 = "", // "~/utils"
    told: bool = false, // the model has its rules
    yes: bool = false, // the user named it
};

pub const Ground = struct {
    gpa: Allocator,
    ar: std.heap.ArenaAllocator,
    stand: near.Stand,
    root: []const u8, // the ground's own folder
    rooms: std.ArrayList(*Room) = .empty,
    now: ?*Room = null, // where `cd` led
    in: ?*Room = null, // the one the running call works in
    spot: ?[]const u8 = null, // the folder in no project that its command stands in
    lost: bool = false, // the model may think it is in a room still
    dots: dots_zig.Dots = .{}, // the dot files of the home that may be changed
    spots: std.ArrayList([]const u8) = .empty, // and other places outside the projects: folders, files
    first: []const u8 = "", // the project whose files were read first
    tops: std.ArrayList([]const u8) = .empty, // the projects that something was read of: their logins stay here
    own: Room = undefined, // the ground's things, meanwhile

    pub fn init(gpa: Allocator, root: []const u8, stand: near.Stand) Ground {
        return .{ .gpa = gpa, .ar = .init(gpa), .root = root, .stand = stand };
    }

    pub fn deinit(g: *Ground) void {
        for (g.rooms.items) |r| {
            r.checks.deinit(g.gpa);
            r.servers.deinit(g.gpa);
            r.project.free();
            g.gpa.destroy(r);
        }
        g.rooms.deinit(g.gpa);
        g.ar.deinit();
    }

    /// Another chat, or another mode: no "always" goes on.
    pub fn quiet(g: *Ground) void {
        g.own.always = false;
        for (g.rooms.items) |r| r.always = false;
    }

    /// Another chat: it has heard nothing yet, and nothing was allowed in it.
    pub fn forget(g: *Ground) void {
        g.quiet();
        g.now = null;
        g.first = "";
        g.tops = .empty;
        g.dots.forget();
        g.spots = .empty;
        for (g.rooms.items) |r| {
            r.told = false;
            r.yes = false;
        }
    }

    /// The chat was shortened: the rooms' rules are gone from it.
    pub fn retell(g: *Ground) void {
        for (g.rooms.items) |r| r.told = false;
    }

    const mine = .{ "project", "held", "ahead", "always", "checks", "servers" }; // what a Coder and a Room both have

    fn swap(c: *Coder, out: *Room, in: *const Room) void {
        inline for (mine) |f| {
            @field(out, f) = @field(c, f);
            @field(c, f) = @field(in, f);
        }
    }

    /// The running call waits, and others may work elsewhere meanwhile (apart.zig).
    pub fn stepOut(g: *Ground, c: *Coder) ?*Room {
        const r = g.in orelse return null;
        swap(c, r, &g.own);
        g.in = null;
        return r;
    }

    pub fn stepIn(g: *Ground, c: *Coder, r: *Room) void {
        swap(c, &g.own, r);
        g.in = r;
    }

    /// Where the running call works: null on the ground itself.
    const Aim = struct { room: ?*Room = null, moved: bool = false };

    pub fn call(g: *Ground, c: *Coder, a: Allocator, x_: Call, sink: Sink) !Coder.Answer {
        var x = x_;
        defer g.spot = null;
        const to = try g.aim(c, a, &x);
        const r = to.room orelse {
            var ans = try c.callHere(a, x, sink);
            if (to.moved or g.lost) ans.text = try std.fmt.allocPrint(a, "{s}{s}[You are in {s} again: relative paths are from there.]", .{ ans.text, end(ans.text), try near.short(a, c.home, g.root) });
            g.lost = false;
            return ans;
        };
        swap(c, &g.own, r);
        g.in = r;
        try g.from(c, r.project.root);
        defer {
            swap(c, r, &g.own);
            g.in = null;
        }
        g.lost = false;
        var ans = try c.callHere(a, x, sink);
        const new = !r.told;
        if (!r.told or to.moved) ans.text = try g.tell(a, c.project.io, r, ans.text, to.moved);
        if (new) if (c.memory) |m| {
            ans.text = try std.mem.concat(a, u8, &.{ ans.text, try m.room(a, r.project.root, r.name) });
        };
        return ans;
    }

    fn end(s: []const u8) []const u8 {
        return if (s.len > 0 and s[s.len - 1] != '\n') "\n" else "";
    }

    /// Under the first result from a room: where it is, and its AGENTS.md or CLAUDE.md. (Not in the
    /// system text: that would change what stands before the whole chat.)
    fn tell(g: *Ground, a: Allocator, io: std.Io, r: *Room, text: []const u8, moved: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{s}{s}", .{ text, end(text) });
        if (moved or (!r.told and g.now == r)) try out.print(a, "[You are in the project {s} now: relative paths are from there, and commands run there. A command that begins with cd ~ leads back.]\n", .{r.name});
        if (r.told) return out.items;
        r.told = true;
        const got = @import("../extensions/instructions.zig").load(a, io, "/dev/null/none", r.project.root) catch return out.items;
        if (got.text.len == 0) return out.items;
        const n = @import("../screen/text.zig").completePrefix(got.text[0..@min(got.text.len, max_rules)]).len;
        try out.print(a, "[The rules of {s}, for your work in it:]\n{s}{s}\n", .{ r.name, got.text[0..n], if (n < got.text.len) "\n[cut here: read_file has the rest]" else "" });
        return out.items;
    }

    // which place a call means

    fn aim(g: *Ground, c: *Coder, a: Allocator, x: *Call) !Aim {
        const eql = std.mem.eql;
        const stay: Aim = .{ .room = g.now };
        const run = eql(u8, x.name, "run_command");
        const changes = eql(u8, x.name, "edit_file") or eql(u8, x.name, "write_file");
        const look = eql(u8, x.name, "read_file") or eql(u8, x.name, "search");
        if (!run and !changes and !look) return if (c.plugins.tool(x.name) != null) stay else .{};
        const v = js.parse(a, x.args) catch return stay;
        if (v != .object) return stay;
        var o = v.object;
        if (run) {
            const cmd = tool.str(o, "command") orelse return stay;
            const l = try lead(a, cmd, c.home) orelse return stay;
            const full_ = try g.full(c, a, l.to) orelse return stay;
            if (try c.special(a, l.to) or !isDir(c, full_)) return stay;
            if (g.now) |r| if (places.within(full_, r.project.root)) return stay;
            const top = places.within(g.root, full_);
            const to = if (top) null else try g.room(c, a, full_);
            if (to == null) g.spot = full_;
            // (in the sandbox ~ is another folder)
            try o.put(a, "command", .{ .string = try std.fmt.allocPrint(a, "cd '{s}'{s}", .{ try std.mem.replaceOwned(u8, a, full_, "'", quote), cmd[l.end..] }) });
            x.args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
            const moved = (top or to != null) and to != g.now;
            if (moved) g.now = to;
            return .{ .room = to, .moved = moved };
        }
        if (o.get("paths")) |l| if (l == .array and l.array.items.len > 0) {
            // together: where the first one is, when the others are there too
            const out = try a.alloc(std.json.Value, l.array.items.len);
            var all: ?*Room = null;
            for (l.array.items, out, 0..) |p, *q, i| {
                q.* = p;
                if (p != .string) continue;
                const r, const s = try g.place(c, a, p.string, false);
                q.* = .{ .string = s };
                if (i == 0) all = r else if (all != r) all = null;
            }
            if (all) |r| {
                for (out) |*q| if (q.* == .string) {
                    q.* = .{ .string = inRoom(r, q.string) };
                };
            }
            try o.put(a, "paths", .{ .array = .fromOwnedSlice(a, out) });
            x.args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
            return .{ .room = all };
        };
        const p = tool.str(o, "path") orelse return stay;
        if (p.len == 0) return stay;
        const r, const s = try g.place(c, a, p, changes);
        try o.put(a, "path", .{ .string = if (r) |y| inRoom(y, s) else s });
        x.args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
        return .{ .room = r };
    }

    fn inRoom(r: *const Room, path: []const u8) []const u8 {
        if (!places.within(path, r.project.root)) return path;
        const s = std.mem.trimStart(u8, path[r.project.root.len..], slashes);
        return if (s.len > 0) s else ".";
    }

    /// The room a path is in, and the path in full. Reading in another room than the current one
    /// opens nothing: those are ordinary files elsewhere.
    fn place(g: *Ground, c: *Coder, a: Allocator, p: []const u8, change_: bool) !struct { ?*Room, []const u8 } {
        const s = std.mem.trim(u8, p, " \t\r\n");
        if (try c.special(a, s)) return .{ g.now, p }; // /tmp, a skill's folder
        const f = try g.full(c, a, s) orelse return .{ null, p };
        if (g.now) |r| if (places.within(f, r.project.root)) return .{ r, f };
        const r = if (change_) try g.room(c, a, std.fs.path.dirname(f) orelse "/") else null;
        return .{ r, if (r != null) f else try near.short(a, c.home, f) };
    }

    /// A path as the model says it, in full, its links followed. One without a start is from the
    /// current room; or from the ground, when only that has such a file (it said ~/utils/x before,
    /// and says utils/x now). Null: it cannot be told.
    fn full(g: *Ground, c: *Coder, a: Allocator, p: []const u8) !?[]const u8 {
        const at = c.where(false);
        if (p.len > 0 and p[0] == '~' and (p.len == 1 or std.fs.path.isSep(p[1]))) return at.real(a, "/", try std.mem.concat(a, u8, &.{ c.home, p[1..] }));
        if (std.fs.path.isAbsolute(p)) return at.real(a, "/", p);
        if (g.now) |r| {
            const first = p[0 .. std.mem.indexOfAny(u8, p, slashes) orelse p.len];
            if (try at.exists(a, &.{ r.project.root, first }) or !try at.exists(a, &.{ g.root, first })) return at.real(a, r.project.root, p);
        }
        return at.real(a, g.root, p);
    }

    fn isDir(c: *Coder, p: []const u8) bool {
        return if (std.Io.Dir.cwd().statFile(c.project.io, p, .{})) |st| st.kind == .directory else |_| false;
    }

    /// The project that the folder `dir` is in, opened when it was not yet. Null: it is in none, or
    /// in one that lies where programs keep their own things.
    fn room(g: *Ground, c: *Coder, a: Allocator, dir_: []const u8) !?*Room {
        const io = c.project.io;
        var dir = dir_;
        while (!isDir(c, dir)) dir = std.fs.path.dirname(dir) orelse return null; // it may be made yet
        const top = try near.projectOf(a, io, dir, g.root, c.home) orelse return null;
        for (g.rooms.items) |r| if (std.mem.eql(u8, r.project.root, top)) return r;
        const at: places.Places = .{ .io = io, .root = "/dev/null/none", .home = c.home };
        if (try at.of(a, "/", top) != .plain or g.rooms.items.len == max_rooms) return null;
        const p = Project.onHeap(g.gpa, io, top) catch return null;
        errdefer p.free();
        if (!std.mem.eql(u8, p.root, top)) {
            p.free();
            return null; // it became a link meanwhile
        }
        @import("../../../agent_tools/shell/on_path.zig").guard(top);
        const r = try g.gpa.create(Room);
        errdefer g.gpa.destroy(r);
        r.* = .{ .project = p, .held = Held.from(io, p.dir, p.root), .name = try near.short(g.ar.allocator(), c.home, try g.ar.allocator().dupe(u8, top)) };
        const mine_ = &(if (g.in != null) g.own.project else c.project).undo;
        p.undo.base = mine_.base;
        p.undo.home = mine_.home;
        p.undo.pen = mine_.pen;
        p.undo.row = mine_.row;
        try g.rooms.append(g.gpa, r);
        if (mine_.named_) g.named(r, mine_.name) catch {};
        return r;
    }

    // /undo in the rooms: an account for each, beside the chat's own ("ID@hash of its folder")

    fn account(b: []u8, r: *const Room, id: []const u8) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}@{x}", .{ id, std.hash.Wyhash.hash(0, r.project.root) });
    }

    pub fn named(_: *Ground, r: *Room, id: []const u8) !void {
        var b: [300]u8 = undefined;
        try r.project.undo.named(try account(&b, r, id));
    }

    /// A stored conversation goes on: the rooms it had, with what it changed in them. (Under a room
    /// that is gone nothing can be put back.)
    pub fn reopen(g: *Ground, c: *Coder, id: []const u8) !void {
        var ar: std.heap.ArenaAllocator = .init(g.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const io = c.project.io;
        const base = c.project.undo.base;
        if (std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true })) |d_| {
            var d = d_;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if (e.kind != .directory or !std.mem.startsWith(u8, e.name, id) or e.name.len <= id.len or e.name[id.len] != '@') continue;
                const f = d.openFile(io, try std.fs.path.join(a, &.{ e.name, "log" }), .{}) catch continue;
                defer f.close(io);
                var b: [std.fs.max_path_bytes + 200]u8 = undefined; // a line at its start names the folder
                var lines = std.mem.splitScalar(u8, b[0 .. f.readPositionalAll(io, &b, 0) catch continue], '\n');
                while (lines.next()) |l| {
                    const x = std.json.parseFromSliceLeaky(struct { root: []const u8 }, a, l, .{ .ignore_unknown_fields = true }) catch continue;
                    if (isDir(c, x.root)) if (try g.room(c, a, x.root)) |_| {
                        g.lost = true;
                    };
                    break;
                }
            }
        } else |_| {}
        for (g.rooms.items) |r| {
            var b: [300]u8 = undefined;
            const u = &r.project.undo;
            try u.open(try account(&b, r, id));
            if (u.lacks == .all) u.lacks = .nothing; // it was only never worked in
        }
    }

    /// A file changed in another room than the current one is called by its whole name.
    pub fn rename(g: *const Ground, a: Allocator, x: Call, r: *Result) !void {
        const in = g.in orelse return;
        if (in == g.now or !(std.mem.eql(u8, x.name, "edit_file") or std.mem.eql(u8, x.name, "write_file"))) return;
        const v = js.parse(a, x.args) catch return;
        const p = if (v == .object) tool.str(v.object, "path") orelse return else return;
        const dir = try std.mem.concat(a, u8, &.{ in.name, "/" });
        for ([_]*[]const u8{ &r.text, &r.summary }) |s| s.* = try @import("own_tmp.zig").named(a, s.*, p, dir);
    }

    /// Files of a second project are in the chat now, or some that are in none: from here on what a
    /// command sends out is looked at (Coder.private).
    pub fn reads(g: *Ground, c: *Coder, a: Allocator, path: []const u8) !void {
        const top = if (isDir(c, path)) path else std.fs.path.dirname(path) orelse "/";
        const in = try near.projectOf(a, c.project.io, top, g.root, c.home) orelse {
            c.private = true;
            return;
        };
        try g.from(c, in);
    }

    fn from(g: *Ground, c: *Coder, top: []const u8) !void {
        if (g.first.len == 0) g.first = try g.ar.allocator().dupe(u8, top);
        try g.keep(top);
        c.private = c.private or !std.mem.eql(u8, g.first, top);
    }

    fn keep(g: *Ground, top: []const u8) !void {
        for (g.tops.items) |x| if (std.mem.eql(u8, x, top)) return;
        try g.tops.append(g.ar.allocator(), try g.ar.allocator().dupe(u8, top));
    }

    /// The projects that a command names files of, wherever it runs.
    pub fn names_(g: *Ground, c: *Coder, a: Allocator, cmd: []const u8) !void {
        for (try rules.elsewhere(a, &c.where(false), cmd)) |x| {
            const dir = if (isDir(c, x)) x else std.fs.path.dirname(x) orelse continue;
            if (try near.projectOf(a, c.project.io, dir, g.root, c.home)) |top| try g.keep(top);
        }
    }

    /// Before the first change in a room: null when it may go on. It may where somebody sits there: /undo works
    /// in it as it does here, and in Manual each step is asked about. Else only when the user named the project.
    pub fn may(g: *Ground, c: *Coder, a: Allocator, sink: Sink) !?Result {
        const r = g.in orelse return null;
        if (r.yes or sink.approve != null) return null;
        if (try saidSo(c, a, std.fs.path.basename(r.project.root))) {
            r.yes = true;
            return null;
        }
        if (sink.denied) |f| try f(sink.ctx, try std.fmt.allocPrint(a, "Work in {s}: change its files and run its commands", .{r.name}), "You have not named this project.");
        return .{ .ok = false, .text = try std.fmt.allocPrint(a, "The user has not named {s}, and nobody is here to say yes to changes there. Reading works. Say what they have to run.", .{r.name}), .summary = try std.fmt.allocPrint(a, "Nothing changed in {s}", .{r.name}) };
    }

    fn saidSo(c: *Coder, a: Allocator, name: []const u8) !bool {
        const x = c.chat orelse return false;
        for (x.convo.msgs.items) |*m| {
            const own = m.said();
            if (own.len > 0 and try spoken(a, try x.pasted.without(a, own), name)) return true;
        }
        return false;
    }

    // what is different on the ground itself

    /// What the sandbox shows of it to a command.
    pub fn shows(g: *Ground, c: *Coder, a: Allocator, cmd: []const u8) ![]const []const u8 {
        var at = c.where(false);
        at.auto = (c.mode == .auto or c.yolo) and !c.planning;
        const l = try rules.elsewhere(a, &at, cmd);
        const s = g.spot orelse return l;
        return if (try at.of(a, "/", s) == .plain) std.mem.concat(a, []const u8, &.{ l, &.{s} }) else l;
    }

    /// read_file there. A folder's names give nothing away, and what is in an ordinary file may be
    /// read (null: go on); the rest is shut.
    pub fn names(g: *Ground, c: *Coder, a: Allocator, path: []const u8, sink: ?Sink) !?Result {
        const at = c.where(false);
        const kind = try at.of(a, at.root, path);
        // in auto mode a real key (an `auth.json` reads plain) is shut, whatever the kind; a folder's names are not a key
        if ((c.mode == .auto or c.yolo) and !c.planning) if (try at.real(a, at.root, path)) |f| if (!isDir(c, f) and places.hardSecret(c.home, f) and !(g.dots.covers(c.home, f) and !g.dots.stale(c.web))) return try shut(a, c.home, path);
        if (kind == .plain) return null;
        const own_ = if (kind == .secret) .no else dots_zig.own(c.home, try at.real(a, at.root, path) orelse "");
        if (own_ == .words and !isDir(c, (try at.real(a, at.root, path)).?)) return null;
        // in auto mode what may be read anywhere reads here too, for real keys aside; writes do not
        if ((c.mode == .auto or c.yolo) and !c.planning) if (try at.real(a, at.root, path)) |f| if (!isDir(c, f) and (dots_zig.readWords(c.home, f) or (!places.hardSecret(c.home, f) and kind != .secret))) return null;
        if (kind == .hidden or own_ == .rights) if (try at.real(a, at.root, path)) |f| if (!isDir(c, f)) {
            if (g.dots.covers(c.home, f) and !g.dots.stale(c.web)) return null;
            // a dot file: by the same rule as `cat` outside the sandbox, so mostly the judge decides
            const s = sink orelse return try shut(a, c.home, path);
            if (s.approve == null or (own_ != .rights and dots_zig.kindOf(c.home, f) == .no)) return try shut(a, c.home, path);
            const name = try near.short(a, c.home, f);
            const cmd = try std.fmt.allocPrint(a, "cat '{s}'", .{try std.mem.replaceOwned(u8, a, f, "'", "'\\''")});
            const q = try c.weigh(a, cmd, true, try std.mem.concat(a, u8, &.{ "Read ", name }), s, null) orelse return null;
            if (s.diff) |d| try d(s.ctx, try std.mem.concat(a, u8, &.{ "Read ", name }), "");
            return switch (try c.question(a, "", .{ .ask = try std.fmt.allocPrint(a, "Read {s}?", .{name}), .why = q.why, .always = "" }, s)) {
                .yes, .always => null,
                .no => |w| .{ .ok = false, .text = w orelse "The user said no to reading this file.", .summary = try std.fmt.allocPrint(a, "Not read: {s}", .{name}) },
            };
        };
        const real = try at.real(a, at.root, path) orelse return try shut(a, c.home, path);
        if (kind == .secret or kind == .unclear or !isDir(c, real)) return try shut(a, c.home, path);
        var d = Project.open(c.project.gpa, c.project.io, real) catch return try coder.bad(a, "read_file", "it cannot be opened");
        defer d.deinit();
        var r = try d.read(a, ".", 0, 0);
        const name = try near.short(a, c.home, real);
        for ([_]*[]const u8{ &r.text, &r.summary }) |s| if (std.mem.startsWith(u8, s.*, ".,")) {
            s.* = try std.mem.concat(a, u8, &.{ name, s.*[1..] });
        };
        return r;
    }

    /// The home's own things, also while a call works in a room.
    pub fn house(g: *Ground, c: *Coder) *Project {
        return if (g.in != null) g.own.project else c.project;
    }

    /// edit_file and write_file on a file in no project: a dot file, or one in the user's other
    /// folders. Null: go on, `path` is from the ground now.
    pub fn open(g: *Ground, c: *Coder, a: Allocator, said: []const u8, path: *[]const u8, sink: Sink) !?Result {
        const f = try g.full(c, a, said) orelse return try shut(a, c.home, said);
        if (!places.within(f, g.root) or f.len == g.root.len) return try g.refuse(c, a, f);
        const at = c.where(false);
        const kind = try at.of(a, "/", f);
        path.* = std.mem.trimStart(u8, f[g.root.len..], slashes);
        if (kind == .plain) return g.other(c, a, f, sink);
        if (kind != .secret) switch (dots_zig.own(c.home, f)) {
            .no => {},
            .words => return g.other(c, a, f, sink),
            .rights => return g.askRights(c, a, f, sink),
            .shut => return try shut(a, c.home, f),
        };
        if (kind != .hidden) return try shut(a, c.home, f);
        if (dots_zig.kindOf(c.home, f) == .no) return try g.refuse(c, a, f);
        if (g.dots.covers(c.home, f) and !g.dots.stale(c.web)) return null;
        return g.askDots(c, a, &.{f}, sink);
    }

    /// The one question for the dot files: these, and the ones that the rest of this reply is about
    /// to change. Null: yes.
    pub fn askDots(g: *Ground, c: *Coder, a: Allocator, first: []const []const u8, sink: Sink) !?Result {
        var seen: dots_zig.Seen = .{ .a = a, .dots = &g.dots, .home = c.home, .web = c.web };
        try seen.wants.appendSlice(a, first);
        var at = c.where(false);
        for (c.rest) |x| {
            const v = js.parse(a, x.args) catch continue;
            if (v != .object) continue;
            if (std.mem.eql(u8, x.name, "run_command")) {
                at.dots = &seen;
                _ = try rules.outside(a, &at, tool.str(v.object, "command") orelse continue);
            } else if (std.mem.eql(u8, x.name, "edit_file") or std.mem.eql(u8, x.name, "write_file")) {
                const f = try g.full(c, a, tool.str(v.object, "path") orelse continue) orelse continue;
                if (try at.of(a, "/", f) == .hidden) _ = try seen.may(f);
            }
        }
        const paths = seen.wants.items;
        const q = try dots_zig.ask(a, c.home, paths);
        const sum = "Not changed: dot files in your home";
        if (sink.approve == null) {
            if (sink.denied) |f| try f(sink.ctx, std.mem.trimEnd(u8, q, "?"), "It asks before it changes dot files in the home folder.");
            return .{ .ok = false, .text = coder.nobody, .summary = sum };
        }
        if (sink.diff) |f| try f(sink.ctx, try dots_zig.head(a, c.home, paths), "");
        const why = if (c.web) "Text from the web is in this chat: look at the list first. /undo has copies." else "For this task and its other dot files. /undo has copies. Deleting still asks.";
        switch (try c.question(a, "", .{ .ask = q, .yes = "Yes, for this task", .why = why, .always = "" }, sink)) {
            .yes, .always => try g.dots.allow(g.ar.allocator(), paths, c.web),
            .no => |w| return .{ .ok = false, .text = w orelse "The user said no to changing dot files in their home. Leave them alone, and ask what they want instead.", .summary = sum },
        }
        return null;
    }

    /// A file that says what an agent may do, or starts programs: asked by its name, each time.
    fn askRights(_: *Ground, c: *Coder, a: Allocator, f: []const u8, sink: Sink) !?Result {
        const name = try near.short(a, c.home, f);
        const what = try std.fmt.allocPrint(a, "Change {s}", .{name});
        const sum = try std.fmt.allocPrint(a, "Not changed: {s}", .{name});
        if (sink.approve == null) {
            if (sink.denied) |d| try d(sink.ctx, what, "It decides what an agent may do, or starts programs.");
            return .{ .ok = false, .text = coder.nobody, .summary = sum };
        }
        if (sink.diff) |d| try d(sink.ctx, what, "");
        return switch (try c.question(a, "", .{ .ask = try std.fmt.allocPrint(a, "Change {s}?", .{name}), .why = try std.mem.concat(a, u8, &.{ try dots_zig.why(a, c.home, f), if (c.web) " Text from the web is in this chat." else "" }), .always = "" }, sink)) {
            .yes, .always => null,
            .no => |w| .{ .ok = false, .text = w orelse "The user said no to changing this file. Leave it alone.", .summary = sum },
        };
    }

    /// An ordinary file in no project: free in auto mode, for /undo has a copy, unless programs are found
    /// there. Else asked once for its folder, unless the user named it.
    fn other(g: *Ground, c: *Coder, a: Allocator, f: []const u8, sink: Sink) !?Result {
        for (g.spots.items) |s| if (places.within(f, s)) return null;
        if (quiet_zig.on(c, sink) and !@import("rules_auto.zig").starts(f)) return null;
        const dir = std.fs.path.dirname(f) orelse "/";
        const spot = if (std.mem.eql(u8, dir, g.root) or std.mem.eql(u8, dir, c.home)) f else dir; // (not all of the home)
        if (!c.web) for ([_][]const u8{ f, spot }) |x| if (try saidSo(c, a, std.fs.path.basename(x))) {
            try g.spots.append(g.ar.allocator(), try g.ar.allocator().dupe(u8, x));
            return null;
        };
        const name = try near.short(a, c.home, spot);
        const what = try std.fmt.allocPrint(a, "Change {s}{s}, which is in no project", .{ if (spot.ptr == dir.ptr) "files in " else "", name });
        const sum = try std.fmt.allocPrint(a, "Not changed: {s}", .{try near.short(a, c.home, f)});
        if (sink.approve == null) {
            if (sink.denied) |d| try d(sink.ctx, what, "The user has not named it.");
            return .{ .ok = false, .text = coder.nobody, .summary = sum };
        }
        if (sink.diff) |d| try d(sink.ctx, what, "");
        switch (try c.question(a, "", .{ .ask = try std.fmt.allocPrint(a, "Change {s}{s}?", .{ if (spot.ptr == dir.ptr) "files in " else "", name }), .why = "You have not named it. A yes holds for this chat. /undo has a copy.", .always = "" }, sink)) {
            .yes, .always => try g.spots.append(g.ar.allocator(), try g.ar.allocator().dupe(u8, spot)),
            .no => |w| return .{ .ok = false, .text = w orelse "The user said no to this change. Ask what they want instead.", .summary = sum },
        }
        return null;
    }

    /// `path` as the model gave it, or in full.
    fn shut(a: Allocator, home: []const u8, path: []const u8) !Result {
        const s = try std.fmt.allocPrint(a, "{s} is not opened: programs keep logins or settings there.", .{try near.short(a, home, path)});
        return .{ .ok = false, .text = s, .summary = try std.fmt.allocPrint(a, "Not opened: {s}, a place of logins or settings", .{try near.short(a, home, path)}) };
    }

    fn refuse(g: *Ground, c: *Coder, a: Allocator, f: []const u8) !Result {
        const s = try near.short(a, c.home, f);
        return .{
            .ok = false,
            .text = try std.fmt.allocPrint(a, "{s} is not for this tool. When the user asked for just that, change it with a command and outside set: they are asked. {s}", .{ s, try g.list(a, c.home) }),
            .summary = try std.fmt.allocPrint(a, "Not changed: {s}", .{s}),
        };
    }

    /// `search` there: it needs a place, and says which there are.
    pub fn search(g: *Ground, c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
        const out = @import("../../../agent_tools/code_lookup/search_out.zig");
        const said = std.mem.trim(u8, tool.str(o, "path") orelse "", " ");
        var at = c.where(false);
        at.auto = (c.mode == .auto or c.yolo) and !c.planning;
        const path = if (said.len == 0) "" else try g.full(c, a, said) orelse return shut(a, c.home, said);
        if (path.len == 0 or places.within(g.root, path)) return .{
            .ok = false,
            .text = try std.fmt.allocPrint(a, "{s} is too much to search whole. Give the folder in path. {s}", .{ try near.short(a, c.home, g.root), try g.list(a, c.home) }),
            .summary = "Not searched: it needs a folder here",
        };
        if (!try rules.readable(a, &at, path)) return shut(a, c.home, path);
        const file = !isDir(c, path);
        const dir = if (file) std.fs.path.dirname(path) orelse "/" else path;
        const p = Project.onHeap(g.gpa, c.project.io, dir) catch return .{ .ok = false, .text = "No such file or folder.", .summary = "No such file or folder." };
        defer p.free();
        if (places.within(path, c.home)) try g.reads(c, a, path);
        var q = o;
        try q.put(a, "path", .{ .string = if (file) std.fs.path.basename(path) else "" });
        return out.within(a, p, q, .{ .f = sink.stop, .ctx = sink.ctx }, try near.short(a, c.home, dir));
    }

    /// Where the model is, for the system text. (It stays the same for the whole chat.)
    pub fn about(g: *const Ground, a: Allocator, home: []const u8, with_run: bool) ![]const u8 {
        const first = if (g.stand.below.len > 0) g.stand.below[0].path else "project";
        const one = try near.short(a, home, try std.fs.path.join(a, &.{ g.root, first }));
        return std.fmt.allocPrint(a,
            \\You are in {s}, {s}. That is no project of its own. {s}
            \\
            \\Here every tool works, and these are the differences:
            \\- The user says "my utils repo" or "the site": find it among those names. Ask only when two fit.
            \\{s}- edit_file and write_file change files in those projects, wherever you are, and dot files or notes that the user asked you to change. Give the path from ~ or in full.
            \\- read_file opens ordinary files anywhere, and lists a folder. A dot file (~/.zshrc) opens after a check. Places of logins, keys and programs' own data are shut: leave them alone.
            \\- search wants a path here, the folder to look in.
        , .{
            g.root,
            try std.mem.replaceOwned(u8, a, g.stand.what, "your", "the user's"),
            try g.list(a, home),
            if (with_run) try std.fmt.allocPrint(a, "- To work in one, begin a command with a cd to it: cd {s} && git status. From then on you are in that project: relative paths are from there, its files can be changed, its commands run. cd ~ alone leads back.\n", .{one}) else "",
        });
    }

    /// The projects below, for the model.
    pub fn list(g: *const Ground, a: Allocator, home: []const u8) ![]const u8 {
        const s = &g.stand;
        if (s.below.len == 0) return if (s.whole) "There is no git project in it, two folders deep." else "";
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "The projects below it, the last used first: ");
        for (s.below, 0..) |n, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", try near.short(a, home, try std.fs.path.join(a, &.{ g.root, n.path })) });
        if (s.more > 0) try out.print(a, ", and {d} more", .{s.more});
        try out.append(a, '.');
        return out.items;
    }
};

/// Whether a text of the user's names the project: "my utils repo", "in dot files" for dotfiles.
fn spoken(a: Allocator, text: []const u8, name: []const u8) !bool {
    var i: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, i, name)) |at| : (i = at + 1) {
        const e = at + name.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) and (e == text.len or !std.ascii.isAlphanumeric(text[e]))) return true;
    }
    if (name.len < 5) return false;
    return std.ascii.findIgnoreCase(try letters(a, text), try letters(a, name)) != null;
}

fn letters(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| if (std.mem.indexOfScalar(u8, " -_.", ch) == null) try out.append(a, ch);
    return out.items;
}

test "ground: whether the user named a project" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const T = struct { []const u8, []const u8, bool };
    for ([_]T{
        .{ "set up my dot files from my Utils repo", "utils", true },
        .{ "set up my dot files", "dotfiles", true },
        .{ "did you update lealand", "lealand", true },
        .{ "build it", "ui", false },
        .{ "fix the ui", "ui", true },
        .{ "the utility", "util", false },
        .{ "fix my-site", "my_site", true },
        .{ "", "x", false },
    }) |t| try std.testing.expectEqual(t[2], try spoken(ar.allocator(), t[0], t[1]));
}

/// A `cd` that a command begins with: where to, and where the rest of the command starts.
pub fn lead(a: Allocator, cmd: []const u8, home: []const u8) !?struct { to: []const u8, end: usize } {
    var i = cmd.len - std.mem.trimStart(u8, cmd, " \t\n").len;
    if (!std.mem.startsWith(u8, cmd[i..], "cd") or (i + 2 < cmd.len and std.mem.indexOfScalar(u8, " \t;&\n", cmd[i + 2]) == null)) return null;
    i += 2;
    while (i < cmd.len and cmd[i] == ' ') i += 1;
    if (std.mem.startsWith(u8, cmd[i..], "-- ")) i += 3;
    const q: u8 = if (i < cmd.len and (cmd[i] == '"' or cmd[i] == '\'')) cmd[i] else 0;
    const from = i + @intFromBool(q != 0);
    i = from;
    while (i < cmd.len and if (q != 0) cmd[i] != q else std.mem.indexOfScalar(u8, " \t\n;&|<>()", cmd[i]) == null) i += 1;
    if (q != 0 and i >= cmd.len) return null;
    var to = cmd[from..i];
    i += @intFromBool(q != 0);
    const rest = std.mem.trimStart(u8, cmd[i..], " \t");
    // (`cd x || y`, `cd x | y`, `cd x &`: no plain way there)
    if (rest.len > 0 and rest[0] != ';' and rest[0] != '\n' and !std.mem.startsWith(u8, rest, "&&")) return null;
    if (to.len == 0) return if (q == 0) .{ .to = home, .end = i } else null;
    if (q != '\'') for ([_][]const u8{ "$HOME", "${HOME}" }) |h| if (std.mem.startsWith(u8, to, h) and (to.len == h.len or std.fs.path.isSep(to[h.len]))) {
        to = try std.mem.concat(a, u8, &.{ home, to[h.len..] });
    };
    if (q != 0 and to[0] == '~') return null; // a folder of that name
    if (to[0] == '-' or std.mem.indexOfAny(u8, to, if (q == '\'') "\x00" else if (win) "$`*?[{\x00" else "$`\\*?[{\x00") != null) return null;
    return .{ .to = to, .end = i };
}

/// The command with the folder it begins with written out: in the sandbox ~ is another one, and the
/// `cd ~/x` that worked outside, or a step before, found nothing there.
pub fn straight(a: Allocator, cmd: []const u8, home: []const u8) ![]const u8 {
    const l = try lead(a, cmd, home) orelse return cmd;
    const said = cmd[0..l.end];
    if (home.len < 2 or (std.mem.indexOfScalar(u8, said, '~') == null and std.mem.indexOf(u8, said, "HOME") == null)) return cmd;
    const to = if (l.to[0] != '~') l.to else if (l.to.len == 1 or std.fs.path.isSep(l.to[1])) try std.mem.concat(a, u8, &.{ home, l.to[1..] }) else return cmd;
    return std.fmt.allocPrint(a, "cd '{s}'{s}", .{ try std.mem.replaceOwned(u8, a, to, "'", quote), cmd[l.end..] });
}

test "a command that begins with a cd into the home has the folder's whole path" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_][2][]const u8{
        .{ "cd ~/utils && make", "cd '/h/utils' && make" },
        .{ "cd \"$HOME/my notes\"; ls ~", "cd '/h/my notes'; ls ~" },
        .{ "cd ~", "cd '/h'" },
        .{ "cd /h/utils && ls", "cd /h/utils && ls" },
        .{ "cd src && ls ~/x", "cd src && ls ~/x" },
        .{ "cd ~other/x && ls", "cd ~other/x && ls" },
        .{ "cd && ls", "cd && ls" },
        .{ "ls ~/x", "ls ~/x" },
    }) |t| try std.testing.expectEqualStrings(t[1], try straight(ar.allocator(), t[0], "/h"));
}

/// Under a command in the sandbox: what it names of the home is there, whatever the command said.
pub fn veil(a: Allocator, at: *const places.Places, cmd: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    next: for (try rules.veiled(a, at, cmd)) |x| {
        const rel = std.mem.trimStart(u8, x[at.home.len..], slashes);
        for (@import("own_home.zig").caches) |c| if (rel.len > 0 and places.within(rel, c)) continue :next; // the sandbox has its own
        n += 1;
        if (n <= 6) try out.print(a, "{s}{s}", .{ if (n > 1) ", " else "", if (rel.len == 0) "~ as a whole" else try near.short(a, at.home, x) });
    }
    if (n == 0) return "";
    return std.fmt.allocPrint(a, "\n[The command did not get {s}{s}, which the user has. " ++ @import("../../../agent_tools/shell/shell.zig").as_user ++ "]", .{ out.items, if (n > 6) " and more" else "" });
}

test "ground: the cd that a command begins with" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, ?[]const u8, []const u8 };
    for ([_]T{
        .{ "cd ~/utils && make", "~/utils", " && make" },
        .{ " cd \"$HOME/my notes\"; ls", "/h/my notes", "; ls" },
        .{ "cd 'a b'\nls", "a b", "\nls" },
        .{ "cd", "/h", "" },
        .{ "cd ~", "~", "" },
        .{ "cd ${HOME}/x&&ls", "/h/x", "&&ls" },
        .{ "cd x || ls", null, "" },
        .{ "cd x | ls", null, "" },
        .{ "cd $X && ls", null, "" },
        .{ "cd '$X' && ls", "$X", " && ls" },
        .{ "cd -", null, "" },
        .{ "cd \"~/x\" && ls", null, "" },
        .{ "cd a b && ls", null, "" },
        .{ "cdx && ls", null, "" },
        .{ "ls; cd x", null, "" },
        .{ "cd *", null, "" },
    }) |t| {
        const l = try lead(a, t[0], "/h");
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1] == null, l == null);
        if (l) |x| {
            try std.testing.expectEqualStrings(t[1].?, x.to);
            try std.testing.expectEqualStrings(t[2], t[0][x.end..]);
        }
    }
}

test {
    _ = @import("ground_test.zig");
}
