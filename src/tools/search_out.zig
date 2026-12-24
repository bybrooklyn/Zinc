//! What a search says: a line of text for each hit, cut around the match, and the tool call
//! `search` for the chat (coder.zig). Few tokens: a file's name once, then "line: text".
const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const tool = @import("tool.zig");
const Project = @import("project.zig").Project;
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

/// What the model reads.
pub fn text(a: Allocator, r: search.Report) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    if (r.plain) try b.appendSlice(a, "Not a valid pattern: searched as plain text.\n");
    if (r.pat.len == 0) {
        for (r.names) |n| try b.print(a, "{s}\n", .{n});
        if (r.names.len == 0) try b.appendSlice(a, "No file matches. Check path and glob.\n") else try b.appendSlice(a, "(newest first)\n");
        if (r.names_all > r.names.len) try b.print(a, "[{d} more files: narrow it with path or glob]\n", .{r.names_all - r.names.len});
        return b.items;
    }
    var last: []const u8 = "";
    for (r.hits) |h| {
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

/// The call: `pattern`, `path`, `glob`. A refusal says why in a line.
pub fn call(a: Allocator, p: *const Project, o: std.json.ObjectMap, stop: ?search.Stop) !Result {
    const pat = tool.str(o, "pattern") orelse "";
    const glob = tool.str(o, "glob") orelse "";
    if (pat.len == 0 and glob.len == 0) return fail(a, "Give a pattern, or a glob to list files.");
    const r = search.run(a, p.io, p.dir, p.root, .{ .pattern = pat, .path = tool.str(o, "path") orelse "", .glob = glob, .stop = stop }) catch |e| return switch (e) {
        error.OutOfMemory => e,
        error.FileNotFound => fail(a, "No such file or folder."),
        error.BadPath, error.AccessDenied => fail(a, "That path is outside the project, or not allowed."),
        else => fail(a, @errorName(e)),
    };
    return .{ .text = try text(a, r), .summary = try summary(a, r) };
}

fn fail(a: Allocator, s: []const u8) !Result {
    return .{ .ok = false, .text = try a.dupe(u8, s), .summary = try a.dupe(u8, s) };
}
