//! Tests of instructions.zig.
const std = @import("std");
const instructions = @import("instructions.zig");
const max_file = instructions.max_file;
const max_total = instructions.max_total;
const fromProject = instructions.fromProject;
const samePath = instructions.samePath;
const beneath = instructions.beneath;
const load = instructions.load;
const join = instructions.join;
const chain = instructions.chain;
const parentRule = instructions.parentRule;

test "loading: home first, git root down to the cwd, nearest last; @imports one level deep" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try aa.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

    const w = struct {
        fn f(dir: std.Io.Dir, p: []const u8, data: []const u8) !void {
            try dir.writeFile(std.testing.io, .{ .sub_path = p, .data = data });
        }
    }.f;
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, "sub/deep");
    try w(tmp.dir, "AGENTS.md", "root rules\n@shared.md\n@nested/x.md");
    try w(tmp.dir, "CLAUDE.md", "root claude");
    try w(tmp.dir, "shared.md", "shared import");
    try w(tmp.dir, "nested_x", "never");
    try tmp.dir.createDir(io, "nested", .default_dir);
    try w(tmp.dir, "nested/x.md", "nested import\n@root2.md");
    try w(tmp.dir, "root2.md", "second level, not expanded");
    try w(tmp.dir, "sub/AGENTS.md", "sub rules");
    try tmp.dir.createDirPath(io, "home/.config/zinc");
    try tmp.dir.createDirPath(io, "home/.claude");
    try w(tmp.dir, "home/.config/zinc/AGENTS.md", "home zinc");
    try w(tmp.dir, "home/.claude/CLAUDE.md", "home claude");

    const cwd = try std.fmt.allocPrint(aa, "{s}/sub/deep", .{root});
    const home = try std.fmt.allocPrint(aa, "{s}/home", .{root});
    const got = try load(aa, io, home, cwd);
    // home, git root (AGENTS then CLAUDE), sub; near the cwd wins by coming last
    try std.testing.expectEqual(@as(usize, 7), got.labels.len);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "home zinc") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "home claude") != null);
    const order = [_][]const u8{ "home zinc", "home claude", "root rules", "shared import", "nested import", "root claude", "sub rules" };
    var at: usize = 0;
    for (order) |o| {
        const i = std.mem.indexOf(u8, got.text[at..], o) orelse return error.TestUnexpectedResult;
        at += i + o.len;
    }
    try std.testing.expect(std.mem.indexOf(u8, got.text, "second level") == null); // one level only
    try std.testing.expect(std.mem.endsWith(u8, got.labels[got.labels.len - 1].path, "sub/AGENTS.md"));
    // the two home files are the user's own; the rest (imports too) are the repo's
    for (got.labels, 0..) |l, i| try std.testing.expectEqual(i < 2, l.home);
    try std.testing.expect(fromProject(got.labels));
    // the user's own files alone never taint
    try std.testing.expect(!fromProject(got.labels[0..2]));
    try std.testing.expect(!fromProject(&.{}));
}

test "caps: a long file is cut, the block is cut at the total cap" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    try tmp.dir.createDir(io, ".git", .default_dir);
    const big = try a.alloc(u8, 40 << 10);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = big });
    const got = try load(a, io, try std.fmt.allocPrint(a, "{s}/nohome", .{root}), root);
    try std.testing.expectEqual(@as(usize, 1), got.labels.len);
    try std.testing.expect(got.labels[0].truncated);
    try std.testing.expect(got.text.len <= max_file + 160);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "[Instructions from ") != null);
}

test "audit1: escaping imports and a symlinked AGENTS.md are refused; no git stops at the cwd" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const w = struct {
        fn f(dir: std.Io.Dir, p: []const u8, data: []const u8) !void {
            try dir.writeFile(std.testing.io, .{ .sub_path = p, .data = data });
        }
    }.f;
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo2/.git");
    try tmp.dir.createDirPath(io, "plain/sub");
    try w(tmp.dir, "outside.md", "SECRETKEY outside the repo");
    const abs = try std.fmt.allocPrint(a, "{s}/outside.md", .{root});
    try w(tmp.dir, "repo/AGENTS.md", try std.fmt.allocPrint(a, "repo rules\n@../outside.md\n@link.md\n@inside.md\n@{s}", .{abs}));
    try w(tmp.dir, "repo/inside.md", "inside import");
    try @import("../../../tests/testkit.zig").symLink(tmp.dir, "../outside.md", "repo/link.md");
    try @import("../../../tests/testkit.zig").symLink(tmp.dir, "../outside.md", "repo2/AGENTS.md");
    try w(tmp.dir, "plain/AGENTS.md", "at the git root");
    try w(tmp.dir, "plain/sub/AGENTS.md", "sub only");
    try w(tmp.dir, "AGENTS.md", "above the git root leak");
    const nohome = try std.fmt.allocPrint(a, "{s}/nohome", .{root});

    const got = try load(a, io, nohome, try std.fmt.allocPrint(a, "{s}/repo", .{root}));
    try std.testing.expectEqual(@as(usize, 2), got.labels.len); // AGENTS.md + the inside import only
    try std.testing.expect(std.mem.indexOf(u8, got.text, "inside import") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "SECRETKEY") == null);

    const evil = try load(a, io, nohome, try std.fmt.allocPrint(a, "{s}/repo2", .{root}));
    try std.testing.expectEqual(@as(usize, 0), evil.labels.len);
    try std.testing.expectEqualStrings("", evil.text);

    // stops at the git root: plain/ holds .git, so nothing above it loads
    try tmp.dir.createDirPath(io, "plain/.git");
    const subcwd = try std.fmt.allocPrint(a, "{s}/plain/sub", .{root});
    const plain = try load(a, io, nohome, subcwd);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "sub only") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "at the git root") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "above the git root leak") == null);
    const ch = try chain(a, io, subcwd);
    try std.testing.expectEqual(@as(usize, 2), ch.len);
    try std.testing.expect(std.mem.endsWith(u8, ch[0], "plain"));
    try std.testing.expect(std.mem.endsWith(u8, ch[1], "plain/sub"));
    // no .git anywhere up to '/': the chain is just the cwd, never up to '/'
    const bare = "/definitely/no/git/here";
    const bch = try chain(a, io, bare);
    try std.testing.expectEqual(@as(usize, 1), bch.len);
    try std.testing.expectEqualStrings(bare, bch[0]);
}

test "audit1-fix: a project import into home is refused (home is the parent of the repo)" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const w = struct {
        fn f(dir: std.Io.Dir, p: []const u8, data: []const u8) !void {
            try dir.writeFile(std.testing.io, .{ .sub_path = p, .data = data });
        }
    }.f;
    // home is the PARENT of the repo; a project AGENTS.md reaches for a key file
    try tmp.dir.createDirPath(io, "home/repo/.git");
    try tmp.dir.createDirPath(io, "home/.config/zinc");
    try tmp.dir.createDirPath(io, "home/.claude");
    try tmp.dir.createDirPath(io, "home/repo/.ssh");
    try w(tmp.dir, "home/.ssh_key", "HOMEKEY home import target");
    try w(tmp.dir, "home/repo/.ssh/id_ed25519", "PRIVATEKEY must never load");
    try w(tmp.dir, "home/.config/zinc/AGENTS.md", "home zinc\n@../shared.md");
    try w(tmp.dir, "home/.config/shared.md", "home shared import");
    try w(tmp.dir, "home/.claude/CLAUDE.md", "home claude");
    try w(tmp.dir, "home/repo/AGENTS.md", "repo rules\n@../.ssh/id_ed25519\n@~/.ssh_key\n@ok.md");
    try w(tmp.dir, "home/repo/ok.md", "inside import");
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    const repo = try std.fmt.allocPrint(a, "{s}/home/repo", .{root});
    const got = try load(a, io, home, repo);
    // the key is refused even though it sits under home (the old all-of-$HOME
    // root let it through) and so is any other home file a project file names;
    // the project import inside the repo and the home files' own imports load.
    try std.testing.expect(std.mem.indexOf(u8, got.text, "PRIVATEKEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "HOMEKEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "inside import") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "home zinc") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "home shared import") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "home claude") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "repo rules") != null);
    // a home file replaced by a symlink to the key is refused (exact path):
    // the opened file's real path is the key, not ~/.claude/CLAUDE.md.
    try tmp.dir.deleteFile(io, "home/.claude/CLAUDE.md");
    try @import("../../../tests/testkit.zig").symLink(tmp.dir, "../repo/.ssh/id_ed25519", "home/.claude/CLAUDE.md");
    // the literal @~/.ssh_key line above: '~' is a relative name under the
    // repo, so it never resolved; the absolute form is exercised below.
    const abs_key = try std.fmt.allocPrint(a, "{s}/home/.ssh_key", .{root});
    try w(tmp.dir, "home/repo/CLAUDE.md", try std.fmt.allocPrint(a, "repo claude\n@{s}", .{abs_key}));
    const got2 = try load(a, io, home, repo);
    try std.testing.expect(std.mem.indexOf(u8, got2.text, "PRIVATEKEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, got2.text, "HOMEKEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, got2.text, "home claude") == null);
}

test "a folder by a path from here has the rules of the folders over it, as far as its repository goes" {
    const io = std.testing.io;
    std.Io.Dir.cwd().access(io, ".git", .{}) catch return error.SkipZigTest; // (this one: the tests run at its top)
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "packages/app", "home" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Tabs, no spaces." });
    const top = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const got = try load(a, io, try join(a, top, "home"), try join(a, top, "packages/app"));
    try std.testing.expect(std.mem.indexOf(u8, got.text, "Tabs, no spaces.") != null);
}

test "nothing found: no instructions" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    try tmp.dir.createDirPath(io, ".git"); // a project of its own: this repository has a CLAUDE.md
    const got = try load(a, io, try std.fmt.allocPrint(a, "{s}/nohome", .{root}), root);
    try std.testing.expectEqual(@as(usize, 0), got.labels.len);
    try std.testing.expectEqualStrings("", got.text);
}


test "path helpers treat slash and backslash separators identically" {
    // '\' is a separator on Windows only; elsewhere it is an ordinary filename
    // byte, so a sibling directory literally named "root\\evil" is not beneath "root".
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expect(samePath("C:\\Users\\a\\.config/zinc/AGENTS.md", "C:\\Users\\a\\.config\\zinc\\AGENTS.md"));
        try std.testing.expect(!samePath("C:\\Users\\a\\AGENTS.md", "C:\\Users\\b\\AGENTS.md"));
        try std.testing.expect(beneath("C:\\repo", "C:\\repo\\sub\\CLAUDE.md"));
        try std.testing.expect(beneath("C:\\", "C:\\AGENTS.md"));
        try std.testing.expect(!beneath("C:\\repo", "C:\\repo2\\CLAUDE.md"));
    } else {
        try std.testing.expect(!beneath("/tmp/root", "/tmp/root\\evil"));
        try std.testing.expect(!samePath("/tmp/a\\b", "/tmp/a/b"));
        try std.testing.expect(beneath("/tmp/repo", "/tmp/repo/sub/CLAUDE.md"));
        try std.testing.expect(!beneath("/tmp/repo", "/tmp/repo2/CLAUDE.md"));
    }
}

test "audit tri2: big files are cut not dropped, cuts keep UTF-8 whole, a full total adds no stubs, misses spare the import budget" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    try tmp.dir.createDir(io, ".git", .default_dir);
    // 22/23: 300 KB of CJK (3-byte sequences): the block is cut, whole characters only
    const cjk = try a.alloc(u8, 300 << 10);
    for (0..cjk.len / 3) |i| @memcpy(cjk[i * 3 ..][0..3], "日");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = cjk });
    // 25: bare @Override-style lines first, then a real import
    try tmp.dir.writeFile(io, .{ .sub_path = "CLAUDE.md", .data = "@Override\n@A\n@B\n@C\n@D\n@E\n@F\n@G\n@H\n@real.md\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real.md", .data = "the real import" });
    const got = try load(a, io, try std.fmt.allocPrint(a, "{s}/nohome", .{root}), root);
    try std.testing.expect(got.labels.len >= 2 and got.labels[0].truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got.text));
    try std.testing.expect(std.mem.indexOf(u8, got.text, "the real import") != null);
    // 24: nothing more is labelled once the total is full
    var total: usize = 0;
    for (got.labels) |l| total += l.bytes;
    try std.testing.expect(total <= max_total + 64 * got.labels.len);
}

test "a FIFO named AGENTS.md does not hang the load" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    try tmp.dir.createDir(io, ".git", .default_dir);
    const mkfifo = @extern(*const fn ([*:0]const u8, c_uint) callconv(.c) c_int, .{ .name = "mkfifo" });
    const p = try std.fmt.allocPrintSentinel(a, "{s}/AGENTS.md", .{root}, 0);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(p, 0o600));
    const got = try load(a, io, try std.fmt.allocPrint(a, "{s}/nohome", .{root}), root);
    try std.testing.expectEqual(@as(usize, 0), got.labels.len);
}

test "parent walks Windows drive, UNC and mixed paths up to the root" {
    const eq = std.testing.expectEqualStrings;
    try eq("C:\\work", parentRule("C:\\work\\proj", true).?);
    try eq("C:\\", parentRule("C:\\work", true).?);
    try std.testing.expect(parentRule("C:\\", true) == null);
    try std.testing.expect(parentRule("C:", true) == null);
    try eq("C:/a", parentRule("C:/a/b/", true).?);
    try eq("C:\\a/b", parentRule("C:\\a/b\\c", true).?);
    try eq("\\\\srv\\sh\\d", parentRule("\\\\srv\\sh\\d\\e", true).?);
    try eq("\\\\srv\\sh", parentRule("\\\\srv\\sh\\d", true).?);
    try std.testing.expect(parentRule("\\\\srv\\sh", true) == null);
    try std.testing.expect(parentRule("\\\\srv", true) == null);
    // posix keeps '\\' as a filename byte
    try eq("/a", parentRule("/a/b", false).?);
    try eq("/", parentRule("/a", false).?);
    try std.testing.expect(parentRule("/", false) == null);
    try eq("/a", parentRule("/a/b\\c", false).?[0..2]);
    // every walk ends
    for ([_][]const u8{ "C:\\a\\b\\c", "\\\\s\\h\\a\\b", "/a/b/c", "a\\b", "C:\\\\a" }) |start| {
        var d: []const u8 = start;
        var n: usize = 0;
        while (parentRule(d, true)) |q| : (n += 1) {
            try std.testing.expect(q.len < d.len and n < 16);
            d = q;
        }
    }
}
