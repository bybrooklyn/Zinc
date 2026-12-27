//! edit_file with `from` (ZINC_MOVE, tools/move.zig): what the model is told of it, and the call.
const std = @import("std");
const coder = @import("coder.zig");
const Coder = coder.Coder;
const servers = @import("servers.zig");
const move = @import("../../tools/move.zig");
const tool = @import("../../tools/tool.zig");
const Project = @import("../../tools/project.zig").Project;
const Call = @import("convo.zig").Call;
const Sink = @import("turn.zig").Sink;
const Allocator = std.mem.Allocator;

const told = " To move or copy lines that exist, do not write them out: from is the file they are in, old and until their first and last lines (or from is a.py:40-90), path where they go (may be a new file), behind the line after (left out: at the end). move true takes them out of from; indent shifts them by that many spaces.";
const fields =
    \\,"from":{"type":"string"},"after":{"type":"string","description":"a line of path, or its number; 0: the top"},"move":{"type":"boolean"},"indent":{"type":"integer"}
;

/// The tools with edit_file told of it.
pub fn with(a: Allocator, tools: []const u8) ![]const u8 {
    const i = std.mem.indexOf(u8, tools, "\"name\":\"edit_file\"") orelse return tools;
    const d = std.mem.indexOfPos(u8, tools, i, "\",\"parameters\"") orelse return tools;
    const e = std.mem.indexOfPos(u8, tools, d, "},\"required\":[\"path\"]}") orelse return tools;
    return std.mem.concat(a, u8, &.{ tools[0..d], told, tools[d..e], fields, tools[e..] });
}

pub fn asked(o: std.json.ObjectMap) bool {
    return std.mem.trim(u8, tool.str(o, "from") orelse "", " \n").len > 0;
}

/// A move changes `from` too: the user's hooks hear of that file as of any other.
pub fn before(c: *Coder, a: Allocator, x: Call, sink: Sink) !?Coder.Answer {
    if (c.hooks == null or !std.mem.eql(u8, x.name, "edit_file")) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch return null;
    if (v != .object or !asked(v.object) or !tool.yes(v.object, "move")) return null;
    var from = tool.str(v.object, "from").?;
    if (std.mem.lastIndexOfScalar(u8, from, ':')) |i| from = from[0..i];
    var y: Call = .{ .id = x.id, .name = x.name, .args = try std.json.Stringify.valueAlloc(a, .{ .path = from }, .{}) };
    return c.before(a, &y, sink);
}

fn ref(a: Allocator, o: std.json.ObjectMap) !move.Ref {
    const text = struct {
        fn of(m: std.json.ObjectMap, key: []const u8) ?[]const u8 {
            const s = tool.str(m, key) orelse return null;
            return if (s.len > 0) s else null;
        }
    }.of;
    var after = text(o, "after");
    if (o.get("after")) |v| if (v == .integer) {
        after = try std.fmt.allocPrint(a, "{d}", .{v.integer});
    };
    return .{ .from = tool.str(o, "from").?, .old = text(o, "old"), .until = text(o, "until"), .after = after, .move = tool.yes(o, "move"), .indent = tool.int(o, "indent") orelse 0 };
}

pub fn call(c: *Coder, a: Allocator, x: Call, path: []const u8, o: std.json.ObjectMap, sink: Sink, shown: *bool) !tool.Result {
    if (c.bare()) return coder.bad(a, x.name, "from works only inside a project");
    if (o.contains("edits") or (tool.str(o, "new") orelse @as([]const u8, "")).len > 0) return coder.bad(a, x.name, "with from there is no new and no edits: the lines themselves arrive");
    const p = c.project;
    const got = switch (try move.plan(p, a, path, try ref(a, o))) {
        .plan => |g| g,
        .no => |r| return r,
    };
    if (c.ground) |g| if (try g.may(c, a, sink)) |no| return no;
    if (try c.allow(a, x.name, got.dst, got.src, sink, shown)) |no| return no;
    const src = got.src orelse return make(c, a, got.dst, sink);
    // both or neither: look at the two before the first is written
    for ([_]Project.Plan{ src, got.dst }) |f| {
        const now: ?[]const u8 = p.loadMax(a, f.rel, 16 << 20) catch |e| if (e == error.FileNotFound) null else return e;
        if (if (f.before) |b| now == null or !std.mem.eql(u8, b, now.?) else now != null) return coder.bad(a, x.name, try std.mem.concat(a, u8, &.{ f.rel, " changed meanwhile: read it again" }));
    }
    const first = try p.commit(a, src);
    if (!first.ok) return first;
    var back = src;
    back.before = src.after;
    back.after = src.before.?;
    var r = make(c, a, got.dst, sink) catch |e| {
        _ = try p.commit(a, back);
        return e;
    };
    if (!r.ok) {
        _ = try p.commit(a, back);
        return r;
    }
    if (first.text.len > 0) r.text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ r.text, std.mem.trim(u8, first.text, "\n") });
    r.preview = try std.mem.concat(a, u8, &.{ r.preview, src.diff });
    return r;
}

fn make(c: *Coder, a: Allocator, plan: Project.Plan, sink: Sink) !tool.Result {
    return if (servers.on(c)) servers.change(c, a, plan, sink, Coder.make) else c.make(a, plan, sink);
}
