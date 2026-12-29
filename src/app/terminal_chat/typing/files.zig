//! The project's files for `@file`: what git lists, or else the folder.
const std = @import("std");
const text = @import("../screen/text.zig");
const term = @import("../screen/term.zig");

/// The path being typed: from `@` to `cur`; null if none (or an address, a@b).
pub fn atWord(line: []const u8, cur: usize) ?struct { start: usize, word: []const u8 } {
    var i = @min(cur, line.len);
    while (i > 0) {
        i -= 1;
        const c = line[i];
        if (c == '@') return if (i > 0 and std.ascii.isAlphanumeric(line[i - 1])) null else .{ .start = i, .word = line[i + 1 .. @min(cur, line.len)] };
        if (!(std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '_' or c == '-' or c == '.' or c == '/')) return null;
    }
    return null;
}

/// The branch checked out in `root`, read from the repository's HEAD; "" when there is none.
pub fn branch(io: std.Io, root: []const u8, buf: []u8) []const u8 {
    var a: [1100]u8 = undefined;
    var b: [512]u8 = undefined;
    const dir = std.Io.Dir.cwd();
    const head = std.fmt.bufPrint(&a, "{s}/.git/HEAD", .{root}) catch return "";
    const s = dir.readFile(io, head, &b) catch blk: { // a worktree's .git is a file that names the place
        const f = std.fmt.bufPrint(&a, "{s}/.git", .{root}) catch return "";
        const at = std.mem.trim(u8, dir.readFile(io, f, &b) catch return "", " \r\n");
        if (!std.mem.startsWith(u8, at, "gitdir: ")) return "";
        const h = (if (std.fs.path.isAbsolute(at[8..])) std.fmt.bufPrint(&a, "{s}/HEAD", .{at[8..]}) else std.fmt.bufPrint(&a, "{s}/{s}/HEAD", .{ root, at[8..] })) catch return "";
        break :blk dir.readFile(io, h, &b) catch return "";
    };
    const ref = "ref: refs/heads/";
    const name = std.mem.trim(u8, if (std.mem.startsWith(u8, s, ref)) s[ref.len..] else return "", " \r\n");
    if (name.len > buf.len) return "";
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// Paths (one per line) from `git ls-files` in `dir`; null when git fails/unavailable.
pub fn gitFiles(io: std.Io, a: std.mem.Allocator, dir: []const u8) ?[]u8 {
    const own = @import("../../../agent_tools/git/git_own.zig");
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const argv = own.argv(ar.allocator(), dir, &.{ "-c", "core.quotePath=false", "ls-files", "--cached", "--others", "--exclude-standard" }) catch return null;
    const env = own.environment(ar.allocator()) catch return null;
    const r = std.process.run(a, io, .{ .argv = argv, .environ_map = if (env) |*e| e else null, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(1 << 16) }) catch return null;
    a.free(r.stderr);
    if (!r.term.success() or r.stdout.len == 0) {
        a.free(r.stdout);
        return null;
    }
    return r.stdout;
}

/// A name with a line break or an escape sequence in it cannot be typed, and must not reach the
/// terminal. (git puts such a one in quotes.)
pub fn odd(name: []const u8) bool {
    var i: usize = 0;
    while (i < name.len) : (i += 1) if (name[i] < 0x20 or name[i] == 0x7f or (name[i] == 0xc2 and i + 1 < name.len and text.c1(name[i + 1]))) return true;
    return name.len > 0 and name[0] == '"';
}

/// Entries of a directory listing shaped like `git ls-files` output, for @file completion
/// outside a git repository.
pub fn listDir(io: std.Io, a: std.mem.Allocator, dir: []const u8) ![]u8 {
    var d = try std.Io.Dir.cwd().openDir(io, if (dir.len > 0) dir else ".", .{ .iterate = true });
    defer d.close(io);
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.name[0] == '.' or odd(e.name)) continue;
        try out.writer.writeAll(e.name);
        try out.writer.writeAll("\n");
    }
    return out.toOwnedSlice();
}

/// The files for `@file`, read beside: git looks through the whole project for them, and the thread
/// that asks draws and reads keys (30 ms in this repository, seconds from a cold drive).
pub const Lister = struct {
    on: ?std.Io.Future(void) = null,
    here: std.atomic.Value(bool) = .init(false),
    got: []u8 = &.{},
    read: *const fn (std.Io, std.mem.Allocator, bool) []u8 = all, // (a test holds it up)

    /// `flat`: only the names in this folder.
    pub fn ask(l: *Lister, io: std.Io, gpa: std.mem.Allocator, flat: bool) void {
        if (l.on != null) return; // one is on its way
        l.here.store(false, .release);
        l.on = io.concurrent(run, .{ l, io, gpa, flat }) catch null;
    }

    fn run(l: *Lister, io: std.Io, gpa: std.mem.Allocator, flat: bool) void {
        l.got = l.read(io, gpa, flat);
        l.here.store(true, .release);
        term.ring();
    }

    fn all(io: std.Io, gpa: std.mem.Allocator, flat: bool) []u8 {
        return (if (flat) null else gitFiles(io, gpa, ".")) orelse listDir(io, gpa, ".") catch &.{};
    }

    /// What it found, once; it is the caller's.
    pub fn take(l: *Lister, io: std.Io) ?[]u8 {
        if (l.on == null or !l.here.load(.acquire)) return null;
        l.on.?.await(io);
        l.on = null;
        defer l.got = &.{};
        return l.got;
    }

    /// Nobody wants it any more: git is ended too.
    pub fn end(l: *Lister, io: std.Io, gpa: std.mem.Allocator) void {
        if (l.on) |*f| f.cancel(io);
        l.on = null;
        gpa.free(l.got);
        l.got = &.{};
    }
};

/// One approval answer line, already read and echoed by the caller: classified as y/n/always.
pub const Answer = enum { allow, deny, always };
pub fn parseAnswer(s: []const u8) Answer {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len >= 6 and std.ascii.eqlIgnoreCase(t[0..6], "always")) return .always;
    if (t.len > 0 and (t[0] == 'y' or t[0] == 'Y')) return .allow;
    return .deny;
}

test "@word extraction" {
    const w = atWord("look @src/ma", 12).?;
    try std.testing.expectEqualStrings("src/ma", w.word);
    try std.testing.expectEqual(@as(usize, 5), w.start);
    try std.testing.expectEqualStrings("größe", atWord("look @größe", 13).?.word);
    try std.testing.expect(atWord("no at here", 10) == null);
    try std.testing.expect(atWord("me@example", 10) == null);
}

test "approval answers parse y/n/always" {
    try std.testing.expectEqual(Answer.allow, parseAnswer("y\n"));
    try std.testing.expectEqual(Answer.allow, parseAnswer("YES"));
    try std.testing.expectEqual(Answer.always, parseAnswer("always"));
    try std.testing.expectEqual(Answer.always, parseAnswer("ALWAYS"));
    try std.testing.expectEqual(Answer.deny, parseAnswer("n"));
    try std.testing.expectEqual(Answer.deny, parseAnswer(""));
    try std.testing.expectEqual(Answer.deny, parseAnswer("\r"));
}

test "gitFiles outside a repository frees what git printed" {
    // the testing allocator reports a leak of git's stderr or stdout
    try std.testing.expect(gitFiles(std.testing.io, std.testing.allocator, "/") == null);
}

test "files: a name with an escape sequence in it is not offered" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    for ([_][]const u8{ "plain.md", "evil\x1b]52;c;QQ==\x07.md", "two\nlines", "c1\xc2\x9b2J" }) |n| try t.dir.writeFile(io, .{ .sub_path = n, .data = "" });
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const got = try listDir(io, a, root);
    defer a.free(got);
    try std.testing.expectEqualStrings("plain.md\n", got);
    try std.testing.expect(odd("\"a\\033b\"") and !odd("übung.txt"));
}

test "gitFiles: letters beyond ASCII come as they are, not as \\303\\274" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const r = std.process.run(a, io, .{ .argv = &.{ "git", "init", "-q", root } }) catch return error.SkipZigTest;
    a.free(r.stdout);
    a.free(r.stderr);
    try t.dir.writeFile(io, .{ .sub_path = "übung.txt", .data = "" });
    const got = gitFiles(io, a, root) orelse return error.SkipZigTest;
    defer a.free(got);
    try std.testing.expectEqualStrings("übung.txt\n", got);
}

test "the branch is read from HEAD, a worktree's too" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var b: [80]u8 = undefined;
    try std.testing.expectEqualStrings("", branch(io, root, &b));
    try t.dir.createDirPath(io, "x");
    try t.dir.writeFile(io, .{ .sub_path = "x/HEAD", .data = "ref: refs/heads/fix/slug\n" });
    try t.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: x\n" });
    try std.testing.expectEqualStrings("fix/slug", branch(io, root, &b));
}
