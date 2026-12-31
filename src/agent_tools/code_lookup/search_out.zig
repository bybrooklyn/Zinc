//! What a search says: a line of text for each hit, cut around the match, and the tool call
//! `search` for the chat (coder.zig). Few tokens: a file's name once, then "line: text".
const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const tool = @import("../tool.zig");
const Project = @import("../files/project.zig").Project;
const suggest = @import("../web/suggest.zig");
const Result = tool.Result;

const wide = 200; // longest text of a hit
const before = 60; // of it, in front of the match

/// A line for the model and the screen: indent gone, no control bytes, cut around `at`.
pub fn snippet(a: Allocator, line: []const u8, at: usize) ![]const u8 {
    var s = line;
    var m = at;
    const lead = s.len - std.mem.trimStart(u8, s, " \t").len;
    s = s[lead..];
    m = m -| lead;
    s = std.mem.trimEnd(u8, s, " \t\r");
    var from: usize = 0;
    var to = s.len;
    if (s.len > wide) {
        from = m -| before;
        to = @min(s.len, from + wide);
        while (from < s.len and from > 0 and s[from] & 0xC0 == 0x80) from += 1;
        while (to > from and to < s.len and s[to] & 0xC0 == 0x80) to -= 1;
    }
    var b: std.ArrayList(u8) = .empty;
    if (from > 0) try b.appendSlice(a, "...");
    for (s[from..to]) |c| try b.append(a, if (c < 0x20 or c == 0x7f) ' ' else c);
    if (to < s.len) try b.appendSlice(a, "...");
    return b.items;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

fn quoted(a: Allocator, p: []const u8) ![]const u8 {
    const t = if (p.len > 60) p[0..60] else p;
    var b: std.ArrayList(u8) = .empty;
    try b.append(a, '"');
    for (t) |c| try b.append(a, if (c < 0x20 or c == 0x7f) ' ' else c);
    if (t.len < p.len) try b.appendSlice(a, "...");
    try b.append(a, '"');
    return b.items;
}

/// One line for the user.
pub fn summary(a: Allocator, r: search.Report) ![]const u8 {
    if (r.pat.len == 0) return std.fmt.allocPrint(a, "Listed {d} file{s}", .{ r.names_all, plural(r.names_all, "", "s") });
    const p = try quoted(a, r.pat);
    if (r.total == 0) return std.fmt.allocPrint(a, "No match for {s}", .{p});
    return std.fmt.allocPrint(a, "Searched {s}: {d} hit{s} in {d} file{s}", .{ p, r.total, plural(r.total, "", "s"), r.in_files, plural(r.in_files, "", "s") });
}

/// The hits with `n` lines on both sides, as grep -C has them: "12: the hit", "13- beside it".
fn around(a: Allocator, p: *const Project, r: search.Report, n: usize) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < r.hits.len) {
        const path = r.hits[i].path;
        var j = i;
        while (j < r.hits.len and std.mem.eql(u8, r.hits[j].path, path)) j += 1;
        const hits = r.hits[i..j];
        i = j;
        if (b.items.len > most) {
            try b.print(a, "[the lines around {d} more hits are left out: narrow it]\n", .{r.hits.len - i + hits.len});
            break;
        }
        try b.print(a, "{s}\n", .{path});
        const all = p.loadMax(a, path, 2 << 20) catch continue;
        var k: usize = 0;
        var at: usize = 0;
        var last: usize = 0;
        var it = std.mem.splitScalar(u8, all, '\n');
        while (it.next()) |l| {
            at += 1;
            while (k < hits.len and hits[k].line + n < at) k += 1;
            if (k == hits.len) break;
            if (at + n < hits[k].line) continue;
            const hit = for (hits[k..]) |h| {
                if (h.line >= at) break h.line == at;
            } else false;
            if (last > 0 and at > last + 1) try b.appendSlice(a, "--\n");
            last = at;
            const t = std.mem.trimEnd(u8, l, " \t\r");
            try b.print(a, "{d}{c} {s}{s}\n", .{ at, @as(u8, if (hit) ':' else '-'), t[0..@min(t.len, wide)], if (t.len > wide) "..." else "" });
        }
    }
    return b.items;
}
pub var most: usize = 24 << 10; // (ZINC_TRY_SEARCH_KB)
pub const max_around = 30;

/// What the model reads.
pub fn text(a: Allocator, r: search.Report) ![]const u8 {
    return textOf(a, r, null);
}

/// `body` stands for the plain list of hits.
fn textOf(a: Allocator, r: search.Report, body: ?[]const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    if (r.plain) try b.appendSlice(a, "Not a valid pattern: searched as plain text.\n");
    if (r.pat.len == 0) {
        for (r.names) |n| try b.print(a, "{s}\n", .{n});
        if (r.names.len == 0) {
            try b.appendSlice(a, "No file matches. Check path and glob.\n");
            try leftOut(a, &b, r);
        } else try b.appendSlice(a, "(newest first)\n");
        if (r.names_all > r.names.len) try b.print(a, "[{d} more files: narrow it with path or glob]\n", .{r.names_all - r.names.len});
        return b.items;
    }
    var last: []const u8 = "";
    if (body) |x| try b.appendSlice(a, x) else for (r.hits) |h| {
        if (!std.mem.eql(u8, h.path, last)) try b.print(a, "{s}\n", .{h.path});
        last = h.path;
        try b.print(a, "{d}: {s}\n", .{ h.line, h.text });
    }
    const shown = r.hits.len;
    if (r.total > shown) {
        const files = r.in_files - r.shown_files;
        try b.print(a, "[{d} more hit{s}", .{ r.total - shown, plural(r.total - shown, "", "s") });
        if (files > 0) try b.print(a, " in {d} more file{s}", .{ files, plural(files, "", "s") });
        try b.appendSlice(a, ": narrow it with path or glob]\n");
    }
    if (r.total == 0) {
        if (r.searched == 0 and r.big == 0) {
            try b.appendSlice(a, "No files to search. Check path and glob.\n");
        } else {
            try b.print(a, "No match for {s} in {d} file{s}.", .{ try quoted(a, r.pat), r.searched, plural(r.searched, "", "s") });
            if (r.folded) |n| try b.print(a, " With case ignored: {d} hit{s}.", .{ n, plural(n, "", "s") });
            try b.append(a, '\n');
        }
        try leftOut(a, &b, r);
    }
    if (r.big > 0) try b.print(a, "[{d} file{s} over 2 MB left out]\n", .{ r.big, plural(r.big, "", "s") });
    switch (r.why) {
        .done => {},
        .user => try b.appendSlice(a, "[stopped by the user: not every file was searched]\n"),
        .time => try b.appendSlice(a, "[limit reached (5 s or 200,000 files): not every file was searched; narrow it with path or glob]\n"),
        .enough => try b.print(a, "[at least {d} hits: not every file was searched; narrow it]\n", .{r.total}),
    }
    return b.items;
}

/// After a search without a hit: what it wanted may lie in there.
fn leftOut(a: Allocator, b: *std.ArrayList(u8), r: search.Report) !void {
    if (r.left.len > 0) try b.print(a, "[hidden and build files are not searched: {s}. Name one in path to look into it]\n", .{try std.mem.join(a, ", ", r.left)});
}

/// The call: `pattern`, `path`, `glob`, `around`. A refusal says why in a line.
pub fn call(a: Allocator, p: *const Project, o: std.json.ObjectMap, stop: ?search.Stop) !Result {
    const pat = tool.str(o, "pattern") orelse "";
    const glob = tool.str(o, "glob") orelse "";
    if (pat.len == 0 and glob.len == 0) return fail(a, "Give a pattern, or a glob to list files.");
    const r = search.run(a, p.io, p.dir, p.root, .{ .pattern = pat, .path = tool.str(o, "path") orelse "", .glob = glob, .stop = stop }) catch |e| return switch (e) {
        error.OutOfMemory => e,
        error.FileNotFound => missing(a, p, tool.str(o, "path") orelse "", stop),
        error.BadPath, error.AccessDenied => fail(a, try std.fmt.allocPrint(a, "That path is outside the project, or not allowed. The project is {s}.", .{p.root})),
        else => fail(a, @errorName(e)),
    };
    const n: usize = @intCast(std.math.clamp(tool.int(o, "around") orelse 0, 0, max_around));
    return .{ .text = if (n > 0 and r.hits.len > 0) try textOf(a, r, try around(a, p, r, n)) else try text(a, r), .summary = try summary(a, r) };
}

/// A search in `p`, a folder that the model calls `name`: so do the hits. What holds a login by its
/// name is left out.
pub fn within(a: Allocator, p: *const Project, o: std.json.ObjectMap, stop: ?search.Stop, name: []const u8) !Result {
    const pat = tool.str(o, "pattern") orelse "";
    const glob = tool.str(o, "glob") orelse "";
    if (pat.len == 0 and glob.len == 0) return fail(a, "Give a pattern, or a glob to list files.");
    var r = search.run(a, p.io, p.dir, p.root, .{ .pattern = pat, .path = tool.str(o, "path") orelse "", .glob = glob, .stop = stop }) catch |e| return switch (e) {
        error.OutOfMemory => e,
        else => fail(a, "No such file or folder."),
    };
    const secret = @import("../../app/terminal_chat/permissions/places.zig").isSecret;
    var hits: std.ArrayList(search.Hit) = .empty;
    for (r.hits) |h| if (!secret(try std.fs.path.join(a, &.{ p.root, h.path }))) try hits.append(a, h);
    r.total -= r.hits.len - hits.items.len;
    r.hits = hits.items;
    const n: usize = @intCast(std.math.clamp(tool.int(o, "around") orelse 0, 0, max_around));
    const body = if (n > 0 and r.hits.len > 0) try around(a, p, r, n) else null;
    for (hits.items) |*h| h.path = try std.fs.path.join(a, &.{ name, h.path });
    var names: std.ArrayList([]const u8) = .empty;
    for (r.names) |x| if (!secret(try std.fs.path.join(a, &.{ p.root, x }))) try names.append(a, try std.fs.path.join(a, &.{ name, x }));
    r.names = names.items;
    const said = try textOf(a, r, body);
    return .{ .text = if (body != null) try std.fmt.allocPrint(a, "In {s}:\n{s}", .{ name, said }) else said, .summary = try std.fmt.allocPrint(a, "{s} in {s}", .{ try summary(a, r), name }) };
}

/// `base` and, in this project, what `path` likely meant.
fn withHint(a: Allocator, p: *const Project, path: []const u8, base: []const u8) ![]const u8 {
    const hint = suggest.suffix(a, p.io, p.dir, p.root, path) catch "";
    return std.fmt.allocPrint(a, "{s}{s}", .{ base, hint });
}

/// A path that is not there: what is, in the nearest folder above it, so the next try is not a guess.
fn missing(a: Allocator, p: *const Project, path: []const u8, stop: ?search.Stop) !Result {
    var at = std.fs.path.dirname(path) orelse "";
    const found = while (true) {
        if (search.run(a, p.io, p.dir, p.root, .{ .pattern = "", .path = at, .glob = "**", .stop = stop })) |r| break r else |e| if (e == error.OutOfMemory) return e;
        if (at.len == 0) return fail(a, try withHint(a, p, path, "No such file or folder."));
        at = std.fs.path.dirname(at) orelse "";
    };
    var names: std.ArrayList([]const u8) = .empty;
    for (found.names) |n| {
        const rest = std.mem.trimStart(u8, if (at.len > 0 and std.mem.startsWith(u8, n, at)) n[at.len..] else n, "/");
        const first = rest[0..if (std.mem.indexOfScalar(u8, rest, '/')) |i| i + 1 else rest.len];
        for (names.items) |x| {
            if (std.mem.eql(u8, x, first)) break;
        } else if (names.items.len < 30) try names.append(a, first);
    }
    if (names.items.len == 0) return fail(a, try withHint(a, p, path, "No such file or folder."));
    return fail(a, try withHint(a, p, path, try std.fmt.allocPrint(a, "No such file or folder. In {s} there is: {s}", .{ if (at.len > 0) at else "the project", try std.mem.join(a, ", ", names.items) })));
}

fn fail(a: Allocator, s: []const u8) !Result {
    return .{ .ok = false, .text = try a.dupe(u8, s), .summary = try a.dupe(u8, s) };
}

test "search: a path that is not there says what is" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "src/deep");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/main.py", .data = "x" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/deep/a.py", .data = "x" });
    var p = try Project.open(a, t.io, try tmp.dir.realPathFileAlloc(t.io, ".", a));
    defer p.deinit();
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "pattern", .{ .string = "x" });
    try o.put(a, "path", .{ .string = "src/lib/util.py" });
    const r = try call(a, &p, o, null);
    try t.expect(!r.ok);
    try t.expect(std.mem.indexOf(u8, r.text, "In src there is:") != null and std.mem.indexOf(u8, r.text, "main.py") != null and std.mem.indexOf(u8, r.text, "deep/") != null);
}

test "search: a missing file that stands elsewhere is named too" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "src/deep");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/main.py", .data = "x" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/deep/a.py", .data = "x" });
    var p = try Project.open(a, t.io, try tmp.dir.realPathFileAlloc(t.io, ".", a));
    defer p.deinit();
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "pattern", .{ .string = "x" });
    try o.put(a, "path", .{ .string = "src/lib/main.py" });
    const r = try call(a, &p, o, null);
    try t.expect(!r.ok);
    try t.expect(std.mem.indexOf(u8, r.text, "In src there is:") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "Did you mean: src/main.py?") != null);
}
