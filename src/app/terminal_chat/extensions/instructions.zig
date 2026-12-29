//! Project instructions for `zn chat` (harness-only, never on /v1 turns): AGENTS.md and
//! CLAUDE.md from the cwd up to the git root, plus the user's own files, farthest first so
//! the nearest wins on conflict, each with its path header. @file imports expand one level
//! deep; everything is size-capped. Loaded once at session start (chat.zig) and listed by
//! /instructions (commands.zig); the text becomes part of the system prompt after Zinc's own.
const std = @import("std");

/// Per file, with its imports, and for the whole block.
pub const max_file: usize = 32 << 10;
pub const max_total: usize = 128 << 10;
const max_imports: usize = 8;
const max_misses: usize = 32; // @lines that named no readable file
const read_cap: usize = 256 << 10;

pub const Loaded = struct {
    path: []const u8,
    bytes: usize,
    truncated: bool = false,
    /// The user's own file (or its import), not the project's.
    home: bool = false,
};

/// Any file came from the project (the repo, not the user's home): untrusted
/// text, so the turn starts tainted (the injection gate, agent_tools/loop.zig).
pub fn fromProject(labels: []const Loaded) bool {
    for (labels) |l| if (!l.home) return true;
    return false;
}

pub const Instructions = struct {
    labels: []Loaded = &.{},
    /// The block that goes in the system prompt ("" when nothing was found).
    text: []const u8 = "",
};

const State = struct {
    a: std.mem.Allocator,
    io: std.Io,
    labels: std.ArrayList(Loaded) = .empty,
    blocks: std.ArrayList([]const u8) = .empty,
    seen: std.ArrayList([]const u8) = .empty,
    total: usize = 0,
    imports: usize = 0,
    misses: usize = 0,
    /// The one root this session's files live under: the project (the git root,
    /// or the cwd without one), as a real path. Imports of a project file stay
    /// under it; the two home files are allowed only by exact real path, and
    /// their own imports stay under home. Nothing else is ever read.
    root: ?[]const u8 = null,
    home: ?[]const u8 = null,

    /// Read (once per real path) and sanitize a file; null when missing, outside
    /// the caller's root (by the opened file's real path, so a symlink or a
    /// swapped file counts), or unreadable. The file is opened once and read
    /// from that handle: no check-then-reopen.
    fn readFile(st: *State, path: []const u8, allowed_root: ?[]const u8, exact: ?[]const u8) !?[]u8 {
        if (!exists(st.io, path)) return null; // a FIFO would block the open: look before opening
        const f = std.Io.Dir.cwd().openFile(st.io, path, .{}) catch return null;
        defer f.close(st.io);
        if ((f.stat(st.io) catch return null).kind != .file) return null; // no FIFOs/dirs
        var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = f.realPath(st.io, &pb) catch return null;
        const real = pb[0..n];
        for (st.seen.items) |s| if (samePath(s, real)) return null;
        if (exact) |e| {
            if (!samePath(e, real)) return null;
        } else if (allowed_root) |r| {
            if (!beneath(r, real)) return null;
        } else return null;
        try st.seen.append(st.a, try st.a.dupe(u8, real));
        var buf: [8192]u8 = undefined;
        var rdr = f.readerStreaming(st.io, &buf);
        // a file past read_cap is cut there (and then at max_file, labelled), not dropped
        const buf2 = try st.a.alloc(u8, read_cap);
        const got = rdr.interface.readSliceShort(buf2) catch return null;
        return try sanitize(st.a, buf2[0..got]);
    }
};

const is_windows = @import("builtin").os.tag == .windows;

fn isSep(c: u8) bool {
    return isSepRule(c, is_windows);
}

fn isSepRule(c: u8, win: bool) bool {
    // '\' separates paths only on Windows; elsewhere it is a filename byte, so
    // treating it as a separator there would widen the containment roots below.
    return c == '/' or (win and c == '\\');
}

pub fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca == cb) continue;
        if (isSep(ca) and isSep(cb)) continue;
        return false;
    }
    return true;
}

pub fn beneath(root: []const u8, path: []const u8) bool {
    if (samePath(root, path)) return true;
    if (path.len <= root.len or !samePath(path[0..root.len], root)) return false;
    return (root.len > 0 and isSep(root[root.len - 1])) or isSep(path[root.len]);
}

/// The instruction files for a session in `cwd` (absolute), oldest (farthest) first:
/// ~/.config/zinc/AGENTS.md, ~/.claude/CLAUDE.md, then AGENTS.md and CLAUDE.md in each
/// directory from the git root down to `cwd`. Missing files are skipped.
pub fn load(a: std.mem.Allocator, io: std.Io, home: []const u8, cwd: []const u8) !Instructions {
    var st: State = .{ .a = a, .io = io };
    const dirs = try chain(a, io, if (std.fs.path.isAbsolute(cwd)) cwd else realDir(a, io, cwd) orelse cwd); // (its parents have to have names)
    // each file's own root: project files (and their imports) under the project
    // root alone; home is never an allowed root for them. The two home files
    // are allowed by exact path; only their own imports may use home.
    if (dirs.len > 0) st.root = realDir(a, io, dirs[0]);
    st.home = realDir(a, io, home);
    // the exact expected real paths: home's real path joined to each name, so
    // a symlink at that path resolves elsewhere and is refused when opened
    try fileHome(&st, try std.fmt.allocPrint(a, "{s}/.config/zinc/AGENTS.md", .{home}), try join(a, st.home orelse home, ".config/zinc/AGENTS.md"), 1);
    try fileHome(&st, try std.fmt.allocPrint(a, "{s}/.claude/CLAUDE.md", .{home}), try join(a, st.home orelse home, ".claude/CLAUDE.md"), 1);
    for (dirs) |d| {
        try file(&st, try join(a, d, "AGENTS.md"), .project, 1, null);
        try file(&st, try join(a, d, "CLAUDE.md"), .project, 1, null);
    }
    if (st.blocks.items.len == 0) return .{};
    return .{ .labels = st.labels.items, .text = try std.mem.join(a, "\n\n", st.blocks.items) };
}

/// The real path of a directory (for the containment roots); null when it does not resolve.
pub fn realDir(a: std.mem.Allocator, io: std.Io, dir: []const u8) ?[]const u8 {
    var b: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(io, dir, &b) catch return null;
    return a.dupe(u8, b[0..n]) catch null;
}

pub fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (dir.len > 0 and isSep(dir[dir.len - 1])) return std.fmt.allocPrint(a, "{s}{s}", .{ dir, name });
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
}

fn exists(io: std.Io, path: []const u8) bool {
    const s = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return s.kind == .file;
}

/// Any entry (a `.git` directory, or a worktree file) counts.
fn hasEntry(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `cwd` and each parent up to (and including) the first directory holding a `.git`
/// entry, farthest first; without one, just `cwd` (never up to '/').
pub fn chain(a: std.mem.Allocator, io: std.Io, cwd: []const u8) ![][]const u8 {
    var up: std.ArrayList([]const u8) = .empty;
    var dir: []const u8 = cwd;
    var has_git = false;
    while (true) {
        try up.append(a, dir);
        if (hasEntry(io, try join(a, dir, ".git"))) {
            has_git = true;
            break;
        }
        dir = parent(dir) orelse break;
    }
    if (!has_git) {
        up.clearRetainingCapacity();
        try up.append(a, cwd);
    } else std.mem.reverse([]const u8, up.items);
    return up.items;
}

fn parent(p: []const u8) ?[]const u8 {
    return parentRule(p, is_windows);
}

/// The parent directory, or null at a root (`/`, `C:\`, `\\server\share`). Always shorter than `p`,
/// so a walk ends. `win` picks the separator rule (testable anywhere).
pub fn parentRule(p: []const u8, win: bool) ?[]const u8 {
    var t = p;
    while (t.len > 0 and isSepRule(t[t.len - 1], win)) t = t[0 .. t.len - 1];
    var root: usize = 0; // bytes that are the root itself
    if (win and t.len >= 2 and t[1] == ':' and std.ascii.isAlphabetic(t[0])) {
        root = 2;
    } else if (win and p.len >= 2 and isSepRule(p[0], true) and isSepRule(p[1], true)) {
        var i: usize = 2; // \\server\share: both components are the root
        var parts: usize = 0;
        while (parts < 2) : (parts += 1) {
            while (i < t.len and !isSepRule(t[i], true)) i += 1;
            if (parts == 0 and i < t.len) i += 1;
        }
        root = @min(i, t.len);
    }
    if (t.len <= root) return null;
    var s = t.len;
    while (s > 0 and !isSepRule(t[s - 1], win)) s -= 1;
    if (s == 0) return null;
    s -= 1; // index of the separator
    while (s > root and isSepRule(t[s - 1], win)) s -= 1; // a doubled separator
    if (s == 0) return t[0..1]; // "/a" -> "/"
    if (s <= root) return t[0 .. root + @intFromBool(root == 2 and t.len > 2 and isSepRule(t[2], win))]; // "C:\a" -> "C:\"
    return t[0..s];
}

/// Where a file lives, hence what may read it and what its imports may reach.
const Origin = enum { project, home };

/// One home file, allowed only at its exact expected real path.
fn fileHome(st: *State, path: []const u8, exact: []const u8, depth: usize) !void {
    try file(st, path, .home, depth, exact);
}

/// One file (and, at depth 1, its @imports) as a headed block; missing files add nothing.
fn file(st: *State, path: []const u8, origin: Origin, depth: usize, exact: ?[]const u8) !void {
    const a = st.a;
    const raw = (try st.readFile(path, st.root, exact)) orelse return;
    const clean = raw;
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, clean);
    var truncated = clean.len > max_file;
    if (truncated) body.items.len = cutAt(clean, max_file);
    const head = try std.fmt.allocPrint(a, "[Instructions from {s}]\n", .{path});
    const text = try std.mem.concat(a, u8, &.{ head, std.mem.trim(u8, body.items, " \t\r\n") });
    const room = max_total -| st.total;
    if (room == 0) return; // the total is full: no stub block, no label
    var included: []const u8 = text;
    if (text.len > room) {
        truncated = true;
        included = try std.mem.concat(a, u8, &.{ text[0..cutAt(text, room)], "\n[... instructions cut at the size cap]" });
    }
    if (included.len == 0) return;
    try st.blocks.append(a, included);
    try st.labels.append(a, .{ .path = path, .bytes = included.len, .truncated = truncated, .home = origin == .home });
    st.total += included.len;
    if (depth > 0) {
        var lines = std.mem.splitScalar(u8, clean, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len < 2 or t[0] != '@') continue;
            const rest = std.mem.trim(u8, t[1..], " \t");
            if (rest.len == 0 or std.mem.indexOfAny(u8, rest, " \t") != null or rest[0] == '-') continue;
            if (st.imports >= max_imports or st.misses >= max_misses) break;
            const target = if (std.fs.path.isAbsolute(rest)) rest else try join(a, parent(path) orelse "/", rest);
            // a project file's imports stay under the project root; a home
            // file's imports stay under home. Never the other way round.
            // only an import that added a block spends the budget; misses are bounded apart
            if (try imported(st, target, if (origin == .project) st.root else st.home, origin)) st.imports += 1 else st.misses += 1;
        }
    }
}

/// An @import: the file's (capped) text as its own headed block, no further expansion.
fn imported(st: *State, path: []const u8, root: ?[]const u8, origin: Origin) !bool {
    const a = st.a;
    const raw = (try st.readFile(path, root, null)) orelse return false;
    var clean: []u8 = raw;
    var truncated = clean.len > max_file;
    if (truncated) clean.len = cutAt(clean, max_file);
    const head = try std.fmt.allocPrint(a, "[Instructions from {s} (imported)]\n", .{path});
    const text = try std.mem.concat(a, u8, &.{ head, std.mem.trim(u8, clean, " \t\r\n") });
    const room = max_total -| st.total;
    if (room == 0) return false;
    var included: []const u8 = text;
    if (text.len > room) {
        truncated = true;
        included = try std.mem.concat(a, u8, &.{ text[0..cutAt(text, room)], "\n[... instructions cut at the size cap]" });
    }
    if (included.len == 0) return false;
    try st.blocks.append(a, included);
    try st.labels.append(a, .{ .path = path, .bytes = included.len, .truncated = truncated, .home = origin == .home });
    st.total += included.len;
    return true;
}

/// `n` moved back to the start of a UTF-8 sequence, so a cut never splits one (the text goes
/// into a JSON request).
fn cutAt(s: []const u8, n: usize) usize {
    var i = @min(n, s.len);
    while (i > 0 and i < s.len and s[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

/// Valid UTF-8, with U+FFFD for bad bytes (the block goes into a JSON request).
fn sanitize(a: std.mem.Allocator, s: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            try out.appendSlice(a, s[i..][0..n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
        }
    }
    return out.items;
}

test {
    _ = @import("instructions_test.zig");
}
