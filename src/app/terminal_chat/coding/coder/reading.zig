//! Files that the model reads.
const std = @import("std");
pub const Project = @import("../../../../agent_tools/files/project.zig").Project;
pub const Result = @import("../../../../agent_tools/tool.zig").Result;
const tool = @import("../../../../agent_tools/tool.zig");
const shell_zig = @import("../../../../agent_tools/shell/shell.zig");
pub const Skills = @import("../../extensions/skills.zig").Skills;
const scratch = @import("../../permissions/scratch.zig");
const rules = @import("../../permissions/rules.zig");
const places = @import("../../permissions/places.zig");
const settings = @import("../../../../agent_tools/permissions/settings.zig");
const coder = @import("../coder.zig");
pub const Allocator = coder.Allocator;
const mac = coder.mac;
const win = coder.win;
const Coder = coder.Coder;
pub const bad = coder.bad;
const max_reads = coder.max_reads;
const many_bytes = coder.many_bytes;
const part = coder.part;
pub const count = coder.count;
const several = coder.several;
pub const told = coder.told;

/// read_file: one file, or several in `paths`, each with the lines wanted of it behind it.
pub fn readFiles(c: *Coder, a: Allocator, o: std.json.ObjectMap) !Result {
    c.outlines.least = settings.outline();
    c.project.outline = if (c.outlines.least > 0) &c.outlines else null;
    const list = try several(a, o.get("paths")) orelse try several(a, o.get("path")) orelse &.{};
    if (list.len < 2) {
        const at = part(if (list.len == 1) list[0].string else tool.str(o, "path") orelse tool.str(o, "paths") orelse return bad(a, "read_file", "path is missing"));
        return c.readOne(a, at.path, count(o, "offset", at.from), count(o, "limit", at.lines));
    }
    var text: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    var good: usize = 0;
    for (list, 0..) |x, i| {
        if (i == max_reads or text.items.len >= many_bytes) {
            try text.print(a, "[{d} more not read: the answer is full. Ask for them again]\n", .{list.len - i});
            break;
        }
        const at = part(x.string);
        const r = try c.readOne(a, at.path, at.from, at.lines);
        if (text.items.len > 0) try text.append(a, '\n');
        if (r.picture != null) try text.print(a, "{s}: a picture. Read it alone to see it.\n", .{at.path}) else try text.appendSlice(a, r.text);
        if (text.items[text.items.len - 1] != '\n') try text.append(a, '\n');
        good += @intFromBool(r.ok);
        if (names.items.len > 0) try names.appendSlice(a, ", ");
        try names.appendSlice(a, try told(a, list, at.path));
    }
    const sum = if (good == list.len) try std.fmt.allocPrint(a, "Read {d} files: {s}", .{ good, names.items }) else try std.fmt.allocPrint(a, "Read {d} of {d} files: {s}", .{ good, list.len, names.items });
    return .{ .ok = good > 0, .text = text.items, .summary = sum };
}

pub fn readOne(c: *Coder, a: Allocator, path_: []const u8, from: usize, lines: usize) !Result {
    const path = if (mac or win) try c.ofTmp(a, path_) else path_;
    const in = try c.ofSkill(a, path);
    var folder = if (in) |s| blk: {
        const k = c.skills.all[s.i];
        if (!c.skills.open[s.i]) return bad(a, "read_file", try std.mem.concat(a, u8, &.{ "that is in the folder of the skill ", k.name, ", which is not loaded in this chat" }));
        break :blk Project.open(a, c.project.io, k.dir) catch |e| return bad(a, "read_file", @errorName(e));
    } else null;
    defer if (folder) |*f| f.deinit();
    if (folder) |*f| f.name = path;
    var r = if (folder) |*f| try f.read(a, in.?.rel, from, lines) else try c.readFile(a, path, from, lines);
    if (r.ok) r.summary = try std.mem.concat(a, u8, &.{ "Read ", if (in) |s| c.skills.all[s.i].name else "", if (in != null) "/" else "", r.summary });
    return r;
}

/// Not on Linux: a command's folder for scratch files by the names it has there, as /tmp.
/// In the chat's own /tmp, or in a skill's folder: no place of the ground's.
pub fn special(c: *Coder, a: Allocator, path: []const u8) !bool {
    return places.within(try c.ofTmp(a, path), "/tmp") or try c.ofSkill(a, path) != null;
}

pub fn ofTmp(c: *const Coder, a: Allocator, path: []const u8) ![]const u8 {
    for ([_][]const u8{ shell_zig.own_tmp, "${TMPDIR}", c.tmp orelse return path }) |n|
        if (places.within(path, n)) return std.mem.concat(a, u8, &.{ "/tmp", path[n.len..] });
    return path;
}

/// A path in a skill's folder outside the project.
pub fn ofSkill(c: *Coder, a: Allocator, path: []const u8) !?Skills.In {
    const p = std.mem.trim(u8, path, " \t\r\n");
    const root = c.project.root;
    if (std.mem.startsWith(u8, p, root) and (p.len == root.len or std.fs.path.isSep(p[root.len]))) return null;
    return c.skills.holding(a, p);
}

/// A file of the project; of the sandbox's /tmp; or an ordinary one elsewhere, as `cat`
/// outside the sandbox may (rules.zig).
pub fn readFile(c: *Coder, a: Allocator, path: []const u8, offset: usize, lines: usize) !Result {
    const said = std.mem.trim(u8, path, " \t\r\n");
    const t = if (win) try std.mem.replaceOwned(u8, a, said, "\\", "/") else said;
    const p = if (std.mem.trimEnd(u8, t, "/").len > 0) std.mem.trimEnd(u8, t, "/") else if (t.len > 0) "/" else return bad(a, "read_file", "path is missing");
    const out = c.bare() or places.within(p, "/tmp") or std.mem.startsWith(u8, p, "~/") or std.mem.startsWith(u8, p, "..") or (std.fs.path.isAbsolute(p) and !places.within(p, c.project.root));
    if (!out or (c.fenced and !places.within(p, "/tmp"))) return c.project.read(a, path, offset, lines);
    var dir: []const u8 = undefined;
    var rel: []const u8 = undefined;
    if (places.within(p, "/tmp") and !places.within(c.project.root, "/tmp")) {
        dir = c.tmp orelse return c.project.read(a, path, offset, lines);
        rel = if (p.len > 5) p[5..] else ".";
        if (!c.fenced and !places.isSecret(p) and try scratch.system(a, c.project.io, std.mem.sliceTo(rel, '/'), dir)) dir = "/tmp"; // (one of the system's)
    } else {
        var at = c.where(false);
        at.auto = (c.mode == .auto or c.yolo) and !c.planning;
        const full = if (p[0] == '~') try std.mem.concat(a, u8, &.{ c.home, p[1..] }) else p;
        if (c.bare()) {
            if (try c.ground.?.names(c, a, full, c.sink)) |r| return r;
        } else if (!try rules.readable(a, &at, full)) return c.project.read(a, path, offset, lines); // it says no
        const real = (try at.real(a, c.project.root, full)).?;
        if (places.within(real, c.home)) if (c.ground) |g| try g.reads(c, a, real) else {
            c.private = true;
        };
        const folder = if (std.Io.Dir.cwd().statFile(c.project.io, real, .{})) |st| st.kind == .directory else |_| false;
        dir = if (folder) real else std.fs.path.dirname(real) orelse "/";
        rel = if (folder) "." else std.fs.path.basename(real);
    }
    // (on a ground by its own project: a file has to be read before it may be written over)
    const own = c.bare() and !std.mem.eql(u8, rel, ".") and places.within(dir, c.project.root) and !places.within(p, "/tmp");
    if (own) rel = std.mem.trimStart(u8, try std.fs.path.join(a, &.{ dir[c.project.root.len..], rel }), if (win) "/\\" else "/");
    var other: Project = undefined;
    if (!own) other = Project.open(c.project.gpa, c.project.io, dir) catch return bad(a, p, "there is no such file");
    defer if (own) {
        c.project.name = "";
    } else other.deinit();
    const q: *Project = if (own) c.project else &other;
    q.outline = c.project.outline;
    q.name = p;
    var r = try q.read(a, rel, offset, lines);
    for ([_]*[]const u8{ &r.text, &r.summary }) |s| if (std.mem.startsWith(u8, s.*, rel)) {
        s.* = try std.mem.concat(a, u8, &.{ p, s.*[rel.len..] });
    };
    return r;
}

pub fn where(c: *Coder, inside: bool) places.Places {
    const bare_ = c.bare();
    return .{ .undo = if (inside and !bare_ and c.project.undo.base.len > 0) &c.project.undo else null, .io = c.project.io, .ground = bare_, .root = c.stands(), .home = if (inside) shell_zig.guest_home else c.home, .since = c.since, .chat = &c.project.undo, .tmp = if (inside) &.{} else c.own_dirs, .sudo = if (inside) null else c.root, .grants = &c.quiet.folders, .web = c.web };
}
