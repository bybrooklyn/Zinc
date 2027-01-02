//! undo.zig with real commands in the sandbox: what becomes of each kind of file.
const std = @import("std");
const Project = @import("../files/project.zig").Project;
const undo_zig = @import("undo.zig");
const watch = @import("undo_watch.zig");
const listing = @import("listing.zig");
const copies = @import("undo_copies.zig");
const Item = @import("undo_apply.zig").Item;
const shell = @import("../shell/shell.zig");
const line = @import("../../tests/test_line.zig");
const testing = std.testing;
const io = testing.io;

const mac = @import("builtin").os.tag == .macos;
/// What the user types here, for macOS' own tools.
const gnu = "stat(){ if [ \"$1\" = -c ]; then case $2 in %a) command stat -f %Lp \"$3\";; %s) command stat -f %z \"$3\";; esac; else command stat \"$@\"; fi; }; ";

const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    p: Project,
    base: []const u8,
    sandbox: bool = true,

    fn init(b: *Box) !void {
        if (shell.check(testing.allocator, io) != null) return error.SkipZigTest;
        b.* = .{ .tmp = testing.tmpDir(.{}), .ar = .init(testing.allocator), .p = undefined, .base = undefined };
        if (copies.low == null) copies.low = false; // the drive the tests run on may be
        try b.tmp.dir.createDirPath(io, "p");
        b.base = try std.fmt.allocPrint(b.a(), "{s}/undo", .{try b.tmp.dir.realPathFileAlloc(io, ".", b.a())});
        b.p = try b.open();
    }

    fn open(b: *Box) !Project {
        var p = try Project.open(testing.allocator, io, try b.tmp.dir.realPathFileAlloc(io, "p", b.a()));
        p.undo.base = b.base;
        p.undo.copies.wait = 30_000; // the computer may be busy
        return p;
    }

    fn deinit(b: *Box) void {
        b.p.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
        copies.low = null;
    }

    fn a(b: *Box) std.mem.Allocator {
        return b.ar.allocator();
    }

    /// The user, or another program: nobody watches.
    fn user(b: *Box, cmd: []const u8) !void {
        const r = try std.process.run(b.a(), io, .{ .argv = &.{ "bash", "-ec", if (mac) try std.mem.concat(b.a(), u8, &.{ gnu, cmd }) else cmd }, .cwd = .{ .dir = b.p.dir } });
        if (!r.term.success()) {
            std.debug.print("{s}\n{s}\n", .{ cmd, r.stderr });
            return error.TestUnexpectedResult;
        }
    }

    /// The same in the folder over the project, where undo's own is.
    fn sh(b: *Box, cmd: []const u8) !void {
        const r = try std.process.run(b.a(), io, .{ .argv = &.{ "bash", "-ec", cmd }, .cwd = .{ .dir = b.tmp.dir } });
        if (!r.term.success()) {
            std.debug.print("{s}\n{s}\n", .{ cmd, r.stderr });
            return error.TestUnexpectedResult;
        }
    }

    /// The chat's run_command.
    fn run(b: *Box, cmd: []const u8) !void {
        const w = try watch.begin(&b.p.undo);
        const cache = try std.fmt.allocPrint(b.a(), "{s}-home", .{b.base});
        const r = try shell.run(b.a(), io, .{ .root = b.p.root, .command = cmd, .cache = cache });
        if (r.code != 0) std.debug.print("{s}: {s}\n", .{ cmd, r.text });
        try testing.expectEqual(@as(i32, 0), r.code);
        try watch.end(&b.p.undo, w.?, &.{});
    }

    /// Every file, folder and link with its mode and contents, .git left out.
    fn all(b: *Box) ![]const u8 {
        if (mac) return (try std.process.run(b.a(), io, .{ .argv = &.{ "bash", "-c", "find . -name .git -prune -o -print0 | sort -z | xargs -0 stat -f '%N %HT %Lp %Y'; find . -name .git -prune -o -type f -print0 | sort -z | xargs -0r shasum -a 256" }, .cwd = .{ .dir = b.p.dir } })).stdout;
        const r = try std.process.run(b.a(), io, .{ .argv = &.{ "bash", "-c", "find . -name .git -prune -o -printf '%p %y %m %l\\n' | sort; find . -name .git -prune -o -type f -print0 | sort -z | xargs -0r sha256sum" }, .cwd = .{ .dir = b.p.dir } });
        return r.stdout;
    }

    fn undo(b: *Box, row: usize) ![]Item {
        return (try b.p.takeBack(b.a(), row)).items;
    }
};

fn did(items: []const Item, path: []const u8) []const u8 {
    for (items) |x| if (std.mem.eql(u8, x.path, path)) return if (x.did == .no_copy) @tagName(x.to.file.no) else @tagName(x.did);
    return "-";
}

const git = "git init -q; git config user.name t; git config commit.gpgsign false; git config user.email t@t; ";

test "undo: everything a command does to files comes back, in a repository and without one" {
    for ([_]bool{ true, false }) |repo| {
        var b: Box = undefined;
        try b.init();
        defer b.deinit();
        try b.user("mkdir -p src/deep empty; echo one > src/a.txt; echo two > src/deep/b.txt; echo '#!/bin/sh' > run.sh; chmod 755 run.sh; ln -s src/a.txt link; printf 'x\\0y' > bin; echo five > dup; echo five > dup2; echo long > 'a b.txt'");
        if (repo) try b.user(git ++ "git add -A; git commit -qm a; echo dirty > src/a.txt; echo new > untracked");
        const before = try b.all();
        try b.run("echo changed >> src/a.txt; rm src/deep/b.txt; rmdir src/deep; chmod 644 run.sh; ln -sf dup link; mv bin bin2; mkdir made made/x; echo n > made/n; rmdir empty; rm 'a b.txt'; mkdir 'a b.txt'; echo z > 'a b.txt/in'; cp dup dup3; perl -pi -e s/five/six/ dup");
        const after = try b.all();
        const t = try b.p.takeBack(b.a(), 0);
        try testing.expectEqualStrings(before, try b.all());
        const Want = struct { []const u8, []const u8 };
        for ([_]Want{
            .{ "src/a.txt", "back" }, .{ "src/deep/b.txt", "back" }, .{ "src/deep", "back" },  .{ "run.sh", "back" },  .{ "link", "back" },
            .{ "bin", "moved" },      .{ "bin2", "nothing" },        .{ "made/n", "removed" }, .{ "made", "removed" }, .{ "empty", "back" },
            .{ "a b.txt", "back" },   .{ "a b.txt/in", "removed" },  .{ "dup3", "removed" },   .{ "dup", "back" },     .{ "dup2", "-" },
        }) |w| {
            errdefer std.debug.print("{s} (repo {}): {s}\n", .{ w[0], repo, did(t.items, w[0]) });
            try testing.expectEqualStrings(w[1], did(t.items, w[0]));
        }
        try b.p.bringBack(b.a(), t); // /redo
        try testing.expectEqualStrings(after, try b.all());
        _ = try b.undo(0);
        try testing.expectEqualStrings(before, try b.all());
    }
}

test "undo: a folder that got another name, or came from where nothing is kept" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("mkdir -p src/deep node_modules/pkg/lib; echo 1 > src/a; echo 2 > src/deep/b; echo 3 > node_modules/pkg/lib/c; echo node_modules > .gitignore; echo 4 > one; truncate -s 20M big");
    const before = try b.all();
    try b.run("mv src lib; mv big lib/huge; rm one");
    const items = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());
    for ([_][2][]const u8{ .{ "src/a", "moved" }, .{ "src/deep/b", "moved" }, .{ "big", "moved" }, .{ "lib", "removed" }, .{ "one", "back" } }) |w| try testing.expectEqualStrings(w[1], did(items, w[0]));
    try b.run("mv node_modules/pkg src/pkg; echo x > src/pkg/lib/c");
    try testing.expectEqualStrings("src/pkg", b.p.undo.steps.items[0].left[1].path);
    _ = try b.undo(0);
    try b.p.dir.access(io, "src/pkg/lib/c", .{}); // the only copy there is
}

test "undo: the look at the project before a command ends when the user breaks in" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    for (0..40) |i| {
        var n: [32]u8 = undefined;
        try b.p.dir.createDirPath(io, try std.fmt.bufPrint(&n, "d{d}", .{i}));
    }
    const S = struct {
        left: usize,
        fn stop(ctx: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.left -|= 1;
            return s.left == 0;
        }
    };
    var s: S = .{ .left = 5 };
    const w = (try watch.beginUntil(&b.p.undo, .{ .ctx = &s, .f = S.stop })) orelse return error.SkipZigTest;
    defer watch.drop(w);
    try testing.expect(w.list.over and s.left == 0);
    try testing.expect(b.p.undo.copies.halt == null and b.p.undo.look.halt == null); // (nobody asks it later)
}

test "undo: a rule for git that comes or goes with the command changes nothing" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("mkdir gen hid; echo g > gen/g; echo h > hid/h; echo 'hid/' > .gitignore");
    const before = try b.all();
    try b.run("echo 'gen/' > .gitignore; echo changed > gen/g; rm gen/g; echo more > gen/h");
    const items = try b.undo(0);
    try testing.expectEqualStrings("back", did(items, "gen/g"));
    try testing.expectEqualStrings("-", did(items, "hid/h")); // it only came into sight
    try b.user("rm gen/h"); // made where git ignored it by then: named, not removed
    try testing.expectEqualStrings(before, try b.all());
}

test "undo: what somebody else did since stays, and so does what lies in a folder that would go" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("echo 1 > a; echo 1 > b; echo 1 > c; echo 1 > d; mkdir keep; echo 1 > keep/x");
    try b.run("echo 2 > a; echo 2 > b; rm c; echo 2 > d; mkdir new; echo 2 > new/n; echo 2 > new/m; rm -r keep");
    try b.user("echo mine > b; echo mine > c; echo mine > new/mine; echo 2 > d; echo mine > new/m");
    const items = try b.undo(0);
    for ([_][2][]const u8{ .{ "a", "back" }, .{ "b", "changed" }, .{ "c", "changed" }, .{ "d", "back" }, .{ "new/n", "removed" }, .{ "new/m", "changed" }, .{ "new", "full" }, .{ "keep/x", "back" } }) |w| {
        errdefer std.debug.print("{s}: {s}\n", .{ w[0], did(items, w[0]) });
        try testing.expectEqualStrings(w[1], did(items, w[0]));
    }
    try b.user("test $(cat a) = 1; test $(cat b) = mine; test $(cat c) = mine; test $(cat d) = 1; test $(cat new/mine) = mine; test ! -e new/n");
    // changed by somebody between two steps of the chat: back to theirs, no further
    try b.run("echo 3 > a");
    try b.user("echo theirs > a");
    try b.run("echo 4 > a");
    const again = try b.undo(0);
    try testing.expect(again[0].mixed);
    try b.user("test $(cat a) = theirs");
}

test "undo: a file somebody else put where a pipe was stays: `.other` is not known to be the chat's" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("echo 1 > a");
    try b.run("mkfifo pipe; echo 2 > a");
    try b.user("rm pipe; echo mine > pipe"); // the user's file, where the chat's pipe was
    const items = try b.undo(0);
    errdefer std.debug.print("pipe: {s}\n", .{did(items, "pipe")});
    try testing.expectEqualStrings("changed", did(items, "pipe"));
    try testing.expectEqualStrings("back", did(items, "a"));
    try b.user("test $(cat pipe) = mine; test $(cat a) = 1");
}

test "undo: tools and commands one after the other on one file" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.user("echo '#!/bin/sh' > run.sh; ln -s run.sh alias; mkdir d; ln -s d e");
    const before = try b.all();
    _ = try b.p.read(a, "run.sh", 1, 9);
    try testing.expect((try b.p.write(a, "run.sh", "#!/bin/bash\n")).ok);
    try b.run("chmod 700 run.sh; echo ls >> run.sh");
    _ = try b.p.read(a, "alias", 1, 9);
    try testing.expect((try b.p.change(a, "alias", "ls", "pwd")).ok); // through a link: the same file
    try testing.expect((try b.p.write(a, "e/f/g.txt", "x\n")).ok);
    try b.run("mv run.sh d/f/run2.sh");
    try testing.expect((try b.p.change(a, "d/f/run2.sh", "pwd", "id")).ok);
    const t = try b.p.takeBack(a, 0);
    errdefer for (t.items) |x| std.debug.print("{s} {t}\n", .{ x.path, x.did });
    try testing.expectEqualStrings(before, try b.all());
    try b.p.bringBack(a, t);
    try b.user("test \"$(cat d/f/run2.sh)\" = \"$(printf '#!/bin/bash\\nid')\"; test $(stat -c %a d/f/run2.sh) = 700; test ! -e run.sh");
}

test "undo: too large, not to be read, no file at all: named, and nothing else suffers" {
    copies.no_clones = true;
    defer copies.no_clones = false;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const odd = if (mac) "$'odd\\n\\xc3\\xbf name'" else "$'odd\\n\\xff name'"; // (macOS takes no name that is not UTF-8)
    try b.user("truncate -s 17M big; echo s > shut; chmod 000 shut; mkfifo pipe; echo ok > ok; printf 'x' > " ++ odd);
    try b.run("echo x >> big; rm -f shut pipe; echo no > ok; rm odd*");
    const items = try b.undo(0);
    try testing.expectEqualStrings("large", did(items, "big"));
    try testing.expectEqualStrings("lost", did(items, "shut"));
    try testing.expectEqualStrings("back", did(items, "ok"));
    try b.user("test $(cat ok) = ok; test $(cat " ++ odd ++ ") = x");
}

test "undo: never through a link that stands where a folder was" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.createDirPath(io, "far");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "far/a", .data = "far\n" });
    try b.user("mkdir src; echo 1 > src/a; mkdir two; echo 1 > two/a");
    const before = try b.all();
    try b.run("rm -r src; ln -s ../far src; echo 2 > two/a");
    _ = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());
    try b.run("echo 2 > two/a");
    try b.user("rm -r two; ln -s ../far two"); // the user's link: what is behind it is not this chat's
    _ = try b.undo(0);
    try testing.expectEqualStrings("far\n", try b.tmp.dir.readFileAlloc(io, "far/a", b.a(), .limited(99)));
}

test "undo: stopped half way it goes on, also in another process; a torn line or a damaged copy stops nothing" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.user("mkdir src; for i in 1 2 3 4 5 6 7 8; do echo $i > src/f$i; done; echo k > k");
    const before = try b.all();
    try b.p.undo.named("c1");
    try b.run("for i in 1 2 3 4; do echo x >> src/f$i; done; rm src/f5 src/f6; mkdir n; echo n > n/n; mv src/f7 src/g7");
    const half = try @import("undo_apply.zig").plan(&b.p.undo, a, 0);
    _ = try @import("undo_apply.zig").apply(&b.p.undo, a, half[0 .. half.len / 2]); // and here the power goes
    b.p.deinit();
    b.p = try b.open();
    try b.p.undo.open("c1");
    try testing.expectEqual(@as(usize, 1), b.p.undo.steps.items.len);
    _ = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());

    b.p.undo.row = 2;
    try b.run("echo y > k; echo y > src/f1");
    b.p.deinit();
    const log = try std.fs.path.join(a, &.{ b.base, "c1/log" });
    const s = try std.Io.Dir.cwd().readFileAlloc(io, log, a, .limited(1 << 20));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = try std.mem.concat(a, u8, &.{ s, "{\"step\":{\"row\":4,\"cha" }) });
    b.p = try b.open();
    try b.p.undo.open("c1");
    const st = b.p.undo.steps.items;
    try testing.expectEqual(@as(usize, 1), st.len); // the first exchange stays undone
    const f = try std.Io.Dir.cwd().openFile(io, try std.fs.path.join(a, &.{ b.base, "c1/pack" }), .{ .mode = .read_write });
    for (st[0].changes) |c| if (std.mem.eql(u8, c.path, "k")) try f.writePositionalAll(io, "?", c.was.file.at.?);
    f.close(io);
    const items = try b.undo(2);
    try testing.expectEqualStrings("failed", did(items, "k"));
    try testing.expectEqualStrings("back", did(items, "src/f1"));
}

test "undo: git: a branch switched to stays with its files, the user's own change comes back; nothing in .git is touched" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.user(git ++ "mkdir s; for i in 1 2 3; do echo $i > s/f$i; done; echo 1 > a; echo 1 > mine; git add -A; git commit -qm one; git checkout -qb fix; for i in 1 2 3; do echo fix$i > s/f$i; done; echo n > only; git add -A; git commit -qm two; git checkout -q master 2>/dev/null || git checkout -q main; echo dirty > mine; sleep 0.02; git status >/dev/null");
    try b.run("echo 2 > a; git stash -q; git switch -q fix; echo 3 > a");
    const repo = "cd .git; find . -type f -not -name index | sort | xargs sha256sum; git ls-files -s; git for-each-ref";
    const git_before = (try std.process.run(a, io, .{ .argv = &.{ "bash", "-c", repo }, .cwd = .{ .dir = b.p.dir } })).stdout;
    const st = b.p.undo.steps.items[0];
    try testing.expectEqualStrings("checkout: moving from", st.stays[1].git.what[0..21]);
    try testing.expectEqual(@as(usize, 4), st.stays[1].git.files); // s/f1 to s/f3, only
    try testing.expect(st.stays[0] == .stash);
    const items = try b.undo(0);
    try testing.expectEqualStrings("back", did(items, "a"));
    try testing.expectEqualStrings("back", did(items, "mine"));
    try testing.expectEqualStrings("-", did(items, "s/f1"));
    try b.user("test $(cat a) = 1; test $(cat mine) = dirty; test $(cat s/f1) = fix1; test -e only; test $(git branch --show-current) = fix");
    try testing.expectEqualStrings(git_before, (try std.process.run(a, io, .{ .argv = &.{ "bash", "-c", repo }, .cwd = .{ .dir = b.p.dir } })).stdout);

    // without a move of the branch git's own changes to files are taken back like any other
    b.p.undo.row = 1;
    try b.user("git reset -q --hard; git switch -q -; echo again > mine; git add mine; echo more > mine");
    try b.run("git checkout -q fix -- s; git rm -q --cached a; git restore --staged --worktree mine");
    try testing.expect(b.p.undo.steps.items[0].stays[0] == .staged);
    _ = try b.undo(1);
    try b.user("test $(cat s/f1) = 1; test $(cat mine) = more; test -e a; test ! -e only");
}

test "undo: git: a worktree, a folder inside the repository, line ends and filters, SHA-256" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const Case = struct { name: []const u8, setup: []const u8, at: []const u8 };
    for ([_]Case{
        .{ .name = "worktree", .setup = "mkdir m; cd m; " ++ git ++ "echo 1 > a; echo x.log > .gitignore; git add -A; git commit -qm a; git worktree add -q ../w", .at = "w" },
        .{ .name = "sub", .setup = git ++ "mkdir -p sub/in; echo 1 > sub/a; echo 1 > sub/in/b; echo '*.log' > .gitignore; echo in/skip > sub/.gitignore; git add -A; git commit -qm a", .at = "sub" },
        .{ .name = "dots", .setup = git ++ "echo '*' > .gitignore; echo 1 > .rc; git add -f .rc; git commit -qm a; mkdir p; echo 1 > p/a", .at = "p" }, // dotfiles in HOME
        .{ .name = "crlf", .setup = git ++ "echo '* text eol=crlf' > .gitattributes; printf '1\\n' > a; git add -A; git commit -qm a; rm a; git checkout -q a; sleep 0.02; git status > /dev/null", .at = "." },
        .{ .name = "filter", .setup = git ++ "git config filter.up.clean 'tr A-Z a-z | sed s/^/clean-/'; git config filter.up.smudge 'sed s/^clean-// | tr a-z A-Z'; echo 'a filter=up' > .gitattributes; echo HELLO > a; git add -A; git commit -qm a; sleep 0.02; git status > /dev/null", .at = "." },
        .{ .name = "lfs", .setup = git ++ "git lfs install --local > /dev/null; git lfs track a > /dev/null; echo HELLO > a; git add -A; git commit -qm a; sleep 0.02; git status > /dev/null", .at = "." },
        .{ .name = "sha256", .setup = "git init -q --object-format=sha256; git config user.name t; git config commit.gpgsign false; git config user.email t@t; echo 1 > a; git add -A; git commit -qm a", .at = "." },
        .{ .name = "v4", .setup = git ++ "git config index.version 4; mkdir -p long/name; echo 1 > a; echo 1 > long/name/ab; echo 1 > long/name/ac; git add -A; git update-index --index-version 4; git commit -qm a", .at = "." },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.name});
        if (std.mem.eql(u8, c.name, "lfs")) b.user("git lfs version > /dev/null 2>&1") catch continue; // not everywhere
        try b.user(try std.fmt.allocPrint(b.a(), "mkdir {s}; cd {s}; {s}", .{ c.name, c.name, c.setup }));
        var p = try Project.open(testing.allocator, io, try b.p.dir.realPathFileAlloc(io, try std.fs.path.join(b.a(), &.{ c.name, c.at }), b.a()));
        p.undo.base = b.base;
        std.mem.swap(Project, &p, &b.p);
        defer {
            std.mem.swap(Project, &p, &b.p);
            p.deinit();
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        const l = try listing.take(b.a(), io, b.p.dir, try listing.Repo.find(b.a(), io, b.p.root), "", .{});
        for (l.all.items) |e| if (std.mem.eql(u8, e.path, "a")) try testing.expect(e.oid.len > 0 or std.mem.eql(u8, c.name, "dots")); // git holds it: no copy
        const before = try b.all();
        try b.run("printf '2\\n' > a; echo l > x.log; echo n > new; rm -rf in long");
        const items = try b.undo(0);
        errdefer for (items) |x| std.debug.print("{s} {t}\n", .{ x.path, x.did });
        try b.user("rm -f x.log");
        try testing.expectEqualStrings(before, try b.all());
    }
}

test "ignore: a random tree reads as it does to git" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    var rnd = std.Random.DefaultPrng.init(7);
    const r = rnd.random();
    const names = [_][]const u8{ "a", "b.o", "foo", "foo.txt", "bar", "x1", "log", "a b", "[z]", "deep", "Foo", ".hid" };
    const pats = [_][]const u8{ "a", "*.o", "/foo", "foo/", "!foo", "bar/*", "!bar/a", "**/log", "deep/**", "x[0-9]", "[!a-f]*1", "f*o", "f?o", "/bar/b.o", "a/foo", "**/foo/**", "a/**/x1", "!*.txt", "a\\ b", "\\[z\\]", "[[:upper:]]oo", "*", "!*/", "log/", "/*/bar", ".*", "foo.*  ", "deep/a/", "!/a/" };
    try b.user("git init -q");
    for (0..40) |round| {
        try b.user("find . -mindepth 1 -maxdepth 1 -not -name .git -exec rm -rf {} +");
        for (0..60) |_| {
            var path: std.ArrayList(u8) = .empty;
            for (0..1 + r.uintLessThan(usize, 4)) |i| {
                if (i > 0) try path.append(a, '/');
                try path.appendSlice(a, names[r.uintLessThan(usize, names.len)]);
            }
            if (std.fs.path.dirname(path.items)) |d| b.p.dir.createDirPath(io, d) catch continue;
            b.p.dir.writeFile(io, .{ .sub_path = path.items, .data = "x" }) catch continue;
        }
        for ([_][]const u8{ ".", "foo", "a", "deep/a" }, 0..) |d, k| {
            if (k > 0 and r.boolean()) continue;
            var dir = b.p.dir.openDir(io, d, .{}) catch continue;
            defer dir.close(io);
            var text: std.ArrayList(u8) = .empty;
            for (0..1 + r.uintLessThan(usize, 5)) |_| {
                try text.appendSlice(a, pats[r.uintLessThan(usize, pats.len)]);
                try text.append(a, '\n');
            }
            try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = text.items });
        }
        if (round % 4 == 3) try b.user("git add -f $(find . -name b.o -not -path './.git/*' | head -3) 2>/dev/null || true"); // some that git holds all the same
        const l = try listing.take(a, io, b.p.dir, try listing.Repo.find(a, io, b.p.root), "", .{ .ignored = 0 });
        var ours: std.ArrayList([]const u8) = .empty;
        for (l.all.items) |e| if (e.kind != .dir and e.out != .ignored) try ours.append(a, e.path);
        const x = try std.process.run(a, io, .{ .argv = &.{ "git", "ls-files", "-z", "--cached", "--others", "--exclude-per-directory=.gitignore" }, .cwd = .{ .dir = b.p.dir } });
        var theirs: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, x.stdout, 0);
        while (it.next()) |s| try theirs.append(a, s);
        for ([_]*std.ArrayList([]const u8){ &ours, &theirs }) |s| std.mem.sort([]const u8, s.items, {}, struct {
            fn less(_: void, p: []const u8, q: []const u8) bool {
                return std.mem.lessThan(u8, p, q);
            }
        }.less);
        errdefer b.user("git ls-files --cached --others --exclude-per-directory=.gitignore | sort > /dev/stderr; find . -name .gitignore -not -path './.git/*' -exec sh -c 'echo == {}; cat {}' \\; > /dev/stderr") catch {};
        try testing.expectEqualStrings(try std.mem.join(a, "\n", theirs.items), try std.mem.join(a, "\n", ours.items));
        try b.user("git rm -rqf --cached . 2>/dev/null || true");
    }
}

test "undo: two chats at once: a change belongs to the command that began last, a tool's to its tool" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.user("echo 1 > a; echo 1 > b; echo 1 > c; echo 1 > d");
    const w = (try watch.begin(&b.p.undo)).?;
    // the other chat, by its lines: another process that lives
    const other = std.c.getppid();
    const now = listing.clock(.REALTIME_COARSE);
    try b.user("echo ours > a");
    std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
    const s = listing.clock(.REALTIME_COARSE);
    try b.user("echo theirs > b; echo tool > c");
    const lanes = try std.fmt.allocPrint(a, "{s}/at-{x}", .{ b.base, std.hash.Wyhash.hash(0, b.p.root) });
    const f = try std.Io.Dir.cwd().openFile(io, lanes, .{ .mode = .read_write });
    const t = try std.fmt.allocPrint(a, "{{\"p\":{d},\"s\":{d}}}\n{{\"p\":{d},\"s\":{d},\"e\":{d}}}\n{{\"p\":{d},\"s\":{d},\"f\":\"c\"}}\n{{\"p\":{d},\"s\":{d},\"e\":0}}\n", .{ other, s, other, s, listing.clock(.REALTIME_COARSE), other, listing.clock(.REALTIME_COARSE), other, now - 3600 * std.time.ns_per_s });
    try f.writePositionalAll(io, t, try f.length(io));
    f.close(io);
    std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
    try b.user("echo ours > d");
    try watch.end(&b.p.undo, w, &.{});
    const items = try b.undo(0);
    for ([_][2][]const u8{ .{ "a", "back" }, .{ "b", "-" }, .{ "c", "-" }, .{ "d", "back" } }) |x| {
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], did(items, x[0]) });
        try testing.expectEqualStrings(x[1], did(items, x[0]));
    }
    try b.user("test $(cat b) = theirs; test $(cat c) = tool");
}

test "undo: what is kept has an end: by age, by size, and with the conversation" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    const now = std.Io.Clock.real.now(io).nanoseconds;
    const day = std.time.ns_per_day;
    const top = std.fs.path.dirname(b.base).?;
    const dead = try std.fmt.allocPrint(a, "new-{d}-1", .{2147483646});
    const live = try std.fmt.allocPrint(a, "new-{d}-1", .{std.c.getppid()});
    for ([_]struct { []const u8, i64, u64 }{ .{ "c1", 1, 300 << 20 }, .{ "c2", 13, 100 << 20 }, .{ "c3", 14, 200 << 20 }, .{ "c4", 15, 1 }, .{ "gone", 1, 1 }, .{ "c1@5", 1, 1 }, .{ "gone@5", 1, 1 }, .{ dead, 1, 1 }, .{ live, 1, 1 } }) |x| {
        const d = try std.fs.path.join(a, &.{ b.base, x[0] });
        try std.Io.Dir.cwd().createDirPath(io, d);
        for ([_][]const u8{ "log", "pack" }) |n| {
            const f = try std.Io.Dir.cwd().createFile(io, try std.fs.path.join(a, &.{ d, n }), .{});
            defer f.close(io);
            if (n[0] == 'p') try f.setLength(io, x[2]);
            try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = now - x[1] * day + std.time.ns_per_hour } } });
        }
        if (x[0][0] == 'c') {
            try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ top, "chats" }));
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/chats/{s}.jsonl", .{ top, x[0] }), .data = "" });
        }
    }
    try undo_zig.sweep(testing.allocator, io, b.base, try std.fs.path.join(a, &.{ top, "chats" }), now);
    var d = try std.Io.Dir.cwd().openDir(io, b.base, .{});
    defer d.close(io);
    for ([_]struct { []const u8, bool }{ .{ "c1", true }, .{ "c2", true }, .{ "c3", false }, .{ "c4", false }, .{ "gone", false }, .{ "c1@5", true }, .{ "gone@5", false }, .{ dead, false }, .{ live, true } }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try testing.expectEqual(x[1], if (d.access(io, x[0], .{})) true else |_| false);
    }
}

test "undo: the pack stays under its limit: the oldest contents go, and it is said" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    b.p.undo.max_pack = 100 << 10;
    try b.p.undo.named("c1");
    try b.user("for i in 0 1 2 3 4 5; do head -c 30000 /dev/zero | tr '\\0' $i > f$i; done");
    const before = try b.all();
    for (0..6) |i| {
        b.p.undo.row = i;
        try b.run(try std.fmt.allocPrint(b.a(), "echo > f{d}", .{i}));
        try testing.expect(b.p.undo.end <= 100 << 10);
    }
    b.p.deinit();
    b.p = try b.open();
    try b.p.undo.open("c1"); // as it was written anew
    const items = try b.undo(0);
    for ([_][2][]const u8{ .{ "f5", "back" }, .{ "f4", "back" }, .{ "f0", "old" } }) |w| try testing.expectEqualStrings(w[1], did(items, w[0]));
    try b.user("for i in 0 1 2 3 4 5; do test $(wc -c < f$i) = 30000 || head -c 30000 /dev/zero | tr '\\0' $i > f$i; done");
    try testing.expectEqualStrings(before, try b.all());

    b.p.undo.look.files = 3; // more files than it looks through
    b.p.undo.row = 7;
    try b.run("echo > f1");
    try testing.expect(b.p.undo.steps.items[0].stays[0].not_kept == .over);
}

test "undo: the same size and time is not the same file" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("for i in 1 2 3 4; do echo $i > f$i; done; touch -t 202401010000 f?");
    const before = try b.all();
    try b.run("cp -p f1 f2; mv f3 g3; cp -p f4 g3; chmod 600 f1");
    const items = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());
    try testing.expectEqualStrings("back", did(items, "f3"));
    try b.user("touch f1; chmod 600 f2; chmod 644 f2");
    try b.run("touch f1; chmod 600 f2; chmod 644 f2"); // nothing, in the end
    try testing.expectEqual(@as(usize, 0), b.p.undo.steps.items.len);
}

test "undo: chmod -R 644 shuts every folder: what is in them is found again" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("mkdir -p s/t/u; echo 1 > s/a; echo 1 > s/t/run; chmod 755 s/t/run; echo 1 > s/t/u/c; echo 1 > s/t/d");
    const before = try b.all();
    try b.run("echo 2 > s/a; rm s/t/d; chmod -R 644 s || true");
    const t = try b.p.takeBack(b.a(), 0);
    try testing.expectEqualStrings(before, try b.all());
    try b.p.bringBack(b.a(), t);
    try b.user("test $(stat -c %a s) = 644; chmod 755 s; test $(cat s/a) = 2; chmod 644 s");
    _ = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());
}

test "undo: random commands, undone, redone and undone again" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var seed: u64 = 1;
    var rounds: usize = 24;
    if (std.c.getenv("ZN_UNDO_ROUNDS")) |s| { // more, by hand
        rounds = try std.fmt.parseInt(usize, std.mem.span(s), 10);
        seed = @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(io).nanoseconds)));
    }
    var rnd = std.Random.DefaultPrng.init(seed);
    const r = rnd.random();
    const names = [_][]const u8{ "a", "b", "c", "d", "d/a", "d/b", "d/e", "d/e/a", "d/e/f/g", "h i", "h i/j", "k.txt" };
    const ops = [_][]const u8{
        "echo $RANDOM > '1'",     "echo $RANDOM >> '1'",                         "rm -rf '1'",                           "mv '1' '2'",         "mv -T '1' '2'",      "cp -r '1' '2'",
        "chmod 700 '1'",          "test -d '1' || chmod 640 '1'",                "ln -sf '2' '1'",                       "mkdir -p '1'",       "touch '1'",          "cp -p '1' '2'",
        "perl -pi -e s/1/7/ '1'", "ln '1' '2'",                                  "rmdir '1'",                            "printf x > '1'",     ": > '1'",            "mv '1' t0; mv '2' '1'; mv t0 '2'",
        "rm -rf '1'; echo > '1'", "mkdir -p \"$(dirname '1')\"; echo new > '1'", "mkdir -p '1/m/n'; echo m > '1/m/n/o'", "mv d d2; mv d2/e d", "truncate -s 20 '1'",
    };
    const git_ops = [_][]const u8{ "git add -A", "git checkout -q -- .", "git rm -rqf --cached .", "git mv '1' '2'", "git add -A; git commit -qm x" };
    for (0..rounds) |round| {
        var ar: std.heap.ArenaAllocator = .init(testing.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var log: std.ArrayList(u8) = .empty;
        errdefer std.debug.print("seed {d} round {d}\n{s}\n", .{ seed, round, log.items });
        const repo = r.boolean();
        try b.user("chmod -R u+rwX .; find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +");
        const Say = struct {
            fn script(al: std.mem.Allocator, rr: std.Random, n: usize, git_too: bool) ![]const u8 {
                var out: std.ArrayList(u8) = .empty;
                for (0..n) |_| {
                    const op = if (git_too and rr.uintLessThan(usize, 5) == 0) git_ops[rr.uintLessThan(usize, git_ops.len)] else ops[rr.uintLessThan(usize, ops.len)];
                    const one = try std.mem.replaceOwned(u8, al, op, "'1", try std.mem.concat(al, u8, &.{ "'", names[rr.uintLessThan(usize, names.len)] }));
                    try out.print(al, "{s}\n", .{try std.mem.replaceOwned(u8, al, one, "'2'", try std.mem.concat(al, u8, &.{ "'", names[rr.uintLessThan(usize, names.len)], "'" }))});
                }
                return out.items;
            }
        };
        b.p.undo.leave();
        b.p.undo.id_len = 0;
        const setup = try std.mem.concat(a, u8, &.{ if (repo and round % 3 == 0) "git init -q --object-format=sha256; git config user.name t; git config commit.gpgsign false; git config user.email t@t; " else if (repo) git else "", "( ", try Say.script(a, r, 25, false), if (repo) "git add -A; git commit -qm a\n" else "", try Say.script(a, r, 3, false), " ) >/dev/null 2>&1 || true" });
        try log.print(a, "-- before\n{s}\n", .{setup});
        try b.user(setup);
        const before = try b.all();
        for (0..1 + r.uintLessThan(usize, 4)) |i| {
            const cmd = try std.mem.concat(a, u8, &.{ "( ", try Say.script(a, r, 1 + r.uintLessThan(usize, 6), repo), " ) >/dev/null 2>&1 || true" });
            try log.print(a, "-- step {d}\n{s}\n", .{ i, cmd });
            std.Io.sleep(io, .fromMilliseconds(12), .awake) catch {};
            const w = (try watch.begin(&b.p.undo)).?;
            try b.user(cmd);
            try watch.end(&b.p.undo, w, &.{});
        }
        const after = try b.all();
        const t = try b.p.takeBack(b.a(), 0);
        errdefer for (t.items) |x| std.debug.print("{s}: {t} {any}\n", .{ x.path, x.did, x.err });
        try testing.expectEqualStrings(before, try b.all());
        try b.p.bringBack(b.a(), t);
        try testing.expectEqualStrings(after, try b.all());
        _ = try b.undo(0);
        try testing.expectEqualStrings(before, try b.all());
    }
}

test "undo: a filter that changes letters and not the size is asked for as git writes it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user(git ++ "git config filter.up.clean 'tr A-Z a-z'; git config filter.up.smudge 'tr a-z A-Z'; echo 'a filter=up' > .gitattributes; echo HELLO > a; echo hello > b; git add -A; git commit -qm a; sleep 0.02; git status > /dev/null");
    const before = try b.all();
    try b.run("rm a b; mv .gitattributes x; mv x .gitattributes");
    try testing.expect(b.p.undo.steps.items[0].changes[0].was.file.oid != null and b.p.undo.end == 0); // nothing copied
    _ = try b.undo(0);
    try testing.expectEqualStrings(before, try b.all());
    b.p.undo.row = 1;
    try b.user("sleep 0.02; git status > /dev/null"); // git looks at them again
    try b.run("echo gone > b; git add b; rm -f b");
    try b.user("git commit -qam b; git reflog expire --expire=now --all; git update-ref -d HEAD; rm -r .git/objects/ce"); // git lost it
    const items = try b.undo(1);
    try testing.expectEqualStrings("lost", did(items, "b"));
}

test "undo: a small file that git ignores comes back; a folder or a large one stays" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user(git ++ "printf '.env\\nbig\\nhid/\\n' > .gitignore; echo KEY=1 > .env; head -c 70000 /dev/zero > big; mkdir hid; echo 1 > hid/x; git add -A; git commit -qm a");
    try b.run("echo KEY=2 > .env; echo x >> big; echo 2 > hid/x");
    const items = try b.undo(0);
    try testing.expectEqualStrings("back", did(items, ".env"));
    try b.user("[ $(cat .env) = KEY=1 ]; [ $(stat -c %s big) = 70002 ]; [ $(cat hid/x) = 2 ]");
    try b.run("rm .env");
    _ = try b.undo(0);
    try b.user("[ $(cat .env) = KEY=1 ]");
}

test "undo: it says beforehand whether all of a delete comes back" {
    copies.no_clones = true;
    defer copies.no_clones = false;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user(git ++ "printf '.env\\n*.big\\nhid/\\n' > .gitignore; mkdir -p src/deep hid mix sub; echo 1 > src/a; echo 2 > src/deep/b; echo K > .env;" ++
        "head -c 70000 /dev/zero > mix/x.big; echo 1 > mix/ok; echo 1 > hid/x; git add -A; git commit -qm a; echo 2 > src/a; echo new > src/new; git -C sub init -q; echo 1 > sub/f; mkdir -p node_modules/x; echo n > node_modules/x/y; head -c 17000000 /dev/zero > huge");
    const u = &b.p.undo;
    for ([_]struct { []const u8, ?[]const u8, bool }{
        .{ "src", null, true },    .{ ".env", null, true },   .{ "src/new", null, true }, .{ "node_modules", null, true },
        .{ "mix/ok", null, true }, .{ "mix", "o*", true },    .{ "mix", "*", false },     .{ "mix", null, false },
        .{ "hid", null, false },   .{ "hid/x", null, false }, .{ "sub", null, false },    .{ "huge", null, false },
        .{ "", "*.txt", true },    .{ "", "*", false },
    }) |t| testing.expectEqual(t[2], try u.covers(try std.fs.path.join(b.a(), &.{ b.p.root, t[0] }), t[1])) catch |e| {
        std.debug.print("{s} {s}\n", .{ t[0], t[1] orelse "" });
        return e;
    };
    try testing.expect(!try u.covers("/etc/hosts", null));
    try b.run("rm -r src .env"); // and so it is
    _ = try b.undo(0);
    try b.user("[ $(cat src/a src/new src/deep/b .env | tr -d '\\n') = 2new2K ]");
    u.base = "";
    try testing.expect(!try u.covers(b.p.root, "*.txt"));
}

test "undo: a folder called out or build is the user's, unless git ignores it or a build left its mark" {
    const all_ = "mkdir -p out build/scripts dist coverage target/debug venv/bin; echo days > out/r.csv; echo mine > build/scripts/release.sh; echo a > dist/a; echo c > coverage/c; " ++
        "echo Signature > target/CACHEDIR.TAG; echo t > target/debug/t; echo home > venv/pyvenv.cfg; echo l > given.a; echo o > x.o; ";
    for ([_][]const u8{ "", git ++ "printf 'dist/\n/deep/coverage\n*.a\n' > .gitignore; git add .gitignore; git commit -qm a; " }) |repo| {
        var b: Box = undefined;
        try b.init();
        defer b.deinit();
        try b.user(all_ ++ "true");
        if (repo.len > 0) try b.user(repo);
        const own = [_][]const u8{ "out", "build", "coverage" };
        for (own) |d| try testing.expect(try b.p.undo.covers(try std.fs.path.join(b.a(), &.{ b.p.root, d }), null));
        for ([_]struct { []const u8, bool }{ .{ "out", false }, .{ "build", false }, .{ "coverage", false }, .{ "target", true }, .{ "venv", true }, .{ "node_modules", true }, .{ "src", false }, .{ "dist", repo.len > 0 } }) |x|
            testing.expectEqual(x[1], try listing.again(b.a(), io, b.p.root, "", x[0])) catch |e| {
                std.debug.print("{s} {s}\n", .{ x[0], repo });
                return e;
            };
        try b.run("rm -rf out build dist coverage target venv given.a x.o");
        _ = try b.undo(0);
        try b.user("[ $(cat out/r.csv build/scripts/release.sh coverage/c | tr -d '\\n') = daysminec ]; [ ! -e target ]; [ ! -e venv ]; [ ! -e x.o ]");
        try b.user(if (repo.len > 0) "[ ! -e dist ]" else "[ $(cat dist/a given.a | tr -d '\\n') = al ]");
    }
}

test "undo: all that was copied before a command comes back after it, with clones and without" {
    for ([_]bool{ true, false }) |no| {
        copies.no_clones = no;
        defer copies.no_clones = false;
        var b: Box = undefined;
        try b.init();
        defer b.deinit();
        try b.user("mkdir photos; for i in $(seq 40); do truncate -s 2300000 photos/$i; echo $i | dd of=photos/$i conv=notrunc status=none; done"); // 92 MB, all holes but for a block each
        const before = try b.all();
        try b.run("eval 'rm -r photos'");
        for (try b.undo(0)) |x| testing.expect(x.did == .back) catch |e| {
            std.debug.print("{s}: {s}\n", .{ x.path, if (x.did == .no_copy) @tagName(x.to.file.no) else @tagName(x.did) });
            return e;
        };
        try testing.expectEqualStrings(before, try b.all());
    }
}

/// A file of 20 MB that says `$1` at both its ends.
const big = "big() { truncate -s 20000000 $1; echo start $1 | dd of=$1 conv=notrunc status=none; echo end $1 >> $1; }; ";

test "undo: large files come back where the drive can clone: deleted, emptied, written over; again after /redo and a restart" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.p.undo.named("c1");
    try b.user(big ++ "big gone; big emptied; big over; big moved; big mode; big same; echo small > small; chmod 640 gone");
    const before = try b.all();
    const gone = try std.fs.path.join(a, &.{ b.p.root, "gone" });
    {
        copies.no_clones = true; // as on ext4: the small one is copied, the large ones are not
        defer copies.no_clones = false;
        try line.expect(@src(), try b.p.undo.covers(b.p.root, "sm*"));
        try line.expect(@src(), !try b.p.undo.covers(gone, null));
    }
    const has = try b.p.undo.covers(gone, null);
    if (!b.p.undo.copies.can) return error.SkipZigTest; // ext4
    try line.expect(@src(), has);
    try b.run("eval 'rm gone; : > emptied; mv small over; mv moved there; chmod 600 mode; cp -p same x; mv x same; head -c 20000000 /dev/zero > made'");
    const after = try b.all();
    for (0..2) |_| {
        const t = try b.p.takeBack(a, 0);
        for ([_][2][]const u8{ .{ "gone", "back" }, .{ "emptied", "back" }, .{ "over", "back" }, .{ "moved", "moved" }, .{ "mode", "back" }, .{ "made", "removed" } }) |w| testing.expectEqualStrings(w[1], did(t.items, w[0])) catch |e| {
            std.debug.print("{s}\n", .{w[0]});
            return e;
        };
        try testing.expectEqualStrings(before, try b.all());
        try b.p.bringBack(a, t);
        try testing.expectEqualStrings(after, try b.all());
    }
    b.p.deinit();
    b.p = try b.open();
    try b.p.undo.open("c1");
    b.p.undo.row = 1;
    try b.run("rm there");
    _ = try b.undo(1);
    try testing.expectEqualStrings(after, try b.all());
    try b.user("[ $(ls ../undo | grep -c clones) = 1 ]"); // of the one that is open
}

test "undo: clones have a limit, the oldest go first, and what is gone from the project holds no room" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    b.p.undo.max_big = 45_000_000;
    try b.p.undo.named("c1");
    try b.user(big ++ "for i in 1 2 3 4; do big b$i; done; echo x > x");
    for (1..4) |i| {
        b.p.undo.row = i;
        try b.run(try std.fmt.allocPrint(b.a(), "eval 'rm b{d}'", .{i}));
    }
    if (!b.p.undo.copies.can) return error.SkipZigTest;
    try b.user("[ $(ls ../undo/c1 | grep -c big-) = 2 ]");
    const items = try b.undo(0);
    for ([_][2][]const u8{ .{ "b1", "old" }, .{ "b2", "back" }, .{ "b3", "back" } }) |w| try testing.expectEqualStrings(w[1], did(items, w[0]));
    try b.user("rm b2 b3 b4"); // the user makes room
    b.p.undo.row = 5;
    try b.run("echo y > x");
    try b.user("[ $(ls ../undo/new-*-clones | wc -l) = 0 ]");
}

test "undo: with little room on the drive no clone is made or kept, and /undo says it has no copy" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    copies.low = false;
    try b.p.undo.named("c1");
    try b.user(big ++ "big b1; big b2; big b3; big b4; echo old > small");
    const at = struct {
        fn at(x: *Box, name: []const u8) ![]const u8 {
            return std.fs.path.join(x.a(), &.{ x.p.root, name });
        }
    }.at;
    try b.run("eval 'rm b1'");
    if (!b.p.undo.copies.can) return error.SkipZigTest;
    try b.user("[ $(ls ../undo/c1 | grep -c big-) = 1 ]");
    try testing.expect(try b.p.undo.covers(try at(&b, "b2"), null));
    copies.low = true; // now it is nearly full
    try testing.expect(!try b.p.undo.covers(try at(&b, "b2"), null)); // so a delete by its name asks
    b.p.undo.row = 1;
    try b.run("eval 'rm b2; echo new > small'");
    try b.user("[ $(ls ../undo/c1 | grep -c big-) = 0 ]; [ $(ls ../undo/new-*-clones | wc -l) = 0 ]");
    const items = try b.undo(0);
    for ([_][2][]const u8{ .{ "b1", "full" }, .{ "b2", "full" }, .{ "small", "back" } }) |w| try testing.expectEqualStrings(w[1], did(items, w[0])); // small files are kept as ever
    // a clone that went while the chat was closed: its log still names it
    copies.low = false;
    b.p.undo.row = 2;
    try b.run("eval 'rm b3'");
    b.p.deinit();
    const now = std.Io.Clock.real.now(io).nanoseconds;
    try undo_zig.sweep(testing.allocator, io, b.base, "", now + 6 * std.time.ns_per_day);
    try b.sh("[ $(ls undo/c1 | grep -c big-) = 1 ]");
    try undo_zig.sweep(testing.allocator, io, b.base, "", now + 8 * std.time.ns_per_day); // the log stays 14 days, a clone 7
    try b.sh("[ $(ls undo/c1 | grep -c big-) = 0 ]; [ -e undo/c1/log ]");
    b.p = try b.open();
    try b.p.undo.open("c1");
    try testing.expectEqualStrings("old", did(try b.undo(2), "b3"));
    // one that is larger than all that may be kept gets no clone
    b.p.undo.max_big = 10_000_000;
    try testing.expect(!try b.p.undo.covers(try at(&b, "b4"), null));
}

test "undo: all conversations together hold 4 GB of clones, the newest first; none when the drive is nearly full" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    copies.low = false;
    const now = std.Io.Clock.real.now(io).nanoseconds;
    for ([_][]const u8{ "c1", "c2", "c3" }, 1..) |n, age| { // sparse: they take no room
        const d = try std.fs.path.join(b.a(), &.{ b.base, n });
        try std.Io.Dir.cwd().createDirPath(io, d);
        for ([_][]const u8{ "log", "pack", "big-1" }) |x| {
            const f = try std.Io.Dir.cwd().createFile(io, try std.fs.path.join(b.a(), &.{ d, x }), .{});
            defer f.close(io);
            if (x[0] == 'b') try f.setLength(io, 1_900_000_000);
            try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = now - @as(i96, @intCast(age)) * std.time.ns_per_hour } } });
        }
    }
    try undo_zig.sweep(testing.allocator, io, b.base, "", now);
    try b.sh("[ \"$(cd undo; ls -d c?/big-1 | tr '\\n' ' ')\" = 'c1/big-1 c2/big-1 ' ]; [ -e undo/c3/log ]");
    copies.low = true;
    try undo_zig.sweep(testing.allocator, io, b.base, "", now);
    try b.sh("[ $(find undo -name 'big-*' | wc -l) = 0 ]; [ -e undo/c1/log ]");
}

test "undo: when the copies move to a new file, none is looked for at its old place" {
    copies.no_clones = true;
    defer copies.no_clones = false;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user("echo quiet > quiet; head -c 15000000 /dev/zero | tr '\\0' a > loud");
    for ("bcdefghijk") |c| try b.run(try std.fmt.allocPrint(b.a(), "head -c 15000000 /dev/zero | tr '\\0' {c} > loud", .{c}));
    b.p.undo.row = 1;
    try b.run("eval 'rm quiet'");
    _ = try b.undo(1);
    try b.user("[ $(cat quiet) = quiet ]");
}

test "undo: attributes stay with a file that is put back, and a second name that keeps the change is told" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.user("echo old > x; echo old > one; ln one ../elsewhere; echo old > p; ln p q; echo first > f; echo second > s");
    const f = try b.p.dir.openFile(io, "x", .{});
    defer f.close(io);
    const attrs = std.os.linux.errno(std.os.linux.fsetxattr(f.handle, "user.note", "mine", 4, 0)) == .SUCCESS;
    for ([_][]const u8{ "x", "one" }) |n| try testing.expect((try b.p.change(a, n, "old", "new")).ok);
    try b.run("echo new > p; ln -f f s"); // both names of the first are the project's; the second links two files that had nothing to do with each other
    const items = try b.undo(0);
    for (items) |x| try testing.expectEqual(std.mem.eql(u8, x.path, "one"), x.twin);
    try b.user("[ $(cat x one p q f s ../elsewhere | tr '\\n' ' ' | tr -d ' ') = oldoldoldoldfirstsecondnew ]");
    const g = try b.p.dir.openFile(io, "x", .{});
    defer g.close(io);
    var v: [16]u8 = undefined;
    if (attrs) try testing.expectEqualStrings("mine", v[0..std.os.linux.fgetxattr(g.handle, "user.note", &v, v.len)]);
}

test "undo: git starts no program outside the sandbox that the repository names; neither does the list of files" {
    if (mac) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    // each program leaves a file outside the project, if it is let out
    try b.user("for x in watch smudge; do printf '#!/bin/sh\\ntouch \"%s/%s\"\\n[ %s = smudge ] && tr a-z A-Z\\n' \"$PWD/..\" $x $x > ../$x.sh; chmod +x ../$x.sh; done; cp ../smudge.sh s.sh; " ++
        git ++ "echo 'a filter=x' > .gitattributes; echo ONE > a; git config filter.x.clean 'tr A-Z a-z'; git config filter.x.smudge \"$PWD/s.sh\"; git add -A; git commit -qm a; sleep 0.02; git update-index --untracked-cache; git status > /dev/null; " ++
        "git config core.fsmonitor \"$PWD/../watch.sh\"; git config core.fsmonitorHookVersion 1; git config core.untrackedCache true; rm -f ../watch ../smudge");
    const before = try b.all();
    try b.run("rm a");
    try testing.expect(b.p.undo.steps.items[0].changes[0].was.file.oid != null); // git is asked for it
    _ = try b.undo(0);
    if (@import("../../app/terminal_chat/typing/files.zig").gitFiles(io, testing.allocator, b.p.root)) |l| testing.allocator.free(l) else return error.TestUnexpectedResult;
    for ([_][]const u8{ "watch", "smudge" }) |x| if (b.tmp.dir.access(io, x, .{})) |_| {
        std.debug.print("started outside: {s}\n", .{x});
        return error.TestUnexpectedResult;
    } else |_| {};
    try b.user("git config --unset core.fsmonitor");
    try testing.expectEqualStrings(before, try b.all()); // and the filter ran all the same
}

test "undo: git: what a command does behind a new branch comes back, as without one" {
    for ([_][]const u8{
        "git checkout -q -b f && rm -r s && echo 2 > a",
        "git switch -q -c f && rm -r s && echo 2 > a && git add -A && git commit -qm x",
        "git checkout -q -b f && git checkout -q -b g && rm -r s && echo 2 > a",
        "git checkout -q -b f && echo 2 > a && git commit -qam x && git checkout -q - && rm -r s", // (and back)
    }) |cmd| {
        errdefer std.debug.print("{s}\n", .{cmd});
        var b: Box = undefined;
        try b.init();
        defer b.deinit();
        try b.user(git ++ "mkdir s; echo 1 > s/f; echo 1 > a; git add -A; git commit -qm one");
        const before = try b.all();
        try b.run(cmd);
        _ = try b.undo(0);
        try testing.expectEqualStrings(before, try b.all());
    }
}

test "undo: a 3D model that is not in git yet comes back; an .obj that git ignores is a build's" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.user(git ++ "echo 'win/*.obj' > .gitignore; mkdir win; echo 1 > win/main.obj; git add .gitignore; git commit -qm a; echo 'v 0 0 0' > ship.obj");
    try b.run("rm ship.obj win/main.obj");
    const items = try b.undo(0);
    try b.user("[ \"$(cat ship.obj)\" = 'v 0 0 0' ]");
    try testing.expectEqualStrings("-", did(items, "win/main.obj"));
}
