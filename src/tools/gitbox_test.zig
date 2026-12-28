//! git in the sandbox: what works, and what must not reach the user's own git.
const std = @import("std");
const shell = @import("shell.zig");
const gitbox = @import("gitbox.zig");
const Box = @import("shell_test.zig").Box;
const testing = std.testing;
const io = testing.io;

/// macOS refuses at once what Linux takes away again within 50 ms.
fn refused(text: []const u8) bool {
    return @import("builtin").os.tag == .macos and std.mem.indexOf(u8, text, "Operation not permitted") != null;
}

const Repo = struct {
    b: Box,

    fn init(r: *Repo) !void {
        try r.b.init();
        errdefer r.b.deinit();
        try r.b.tmp.dir.deleteTree(io, "p");
        try r.b.tmp.dir.createDirPath(io, "p");
        try r.host("git init -q -b main . && git config user.name 'Test Name' && git config commit.gpgsign false && git config user.email t@example.org && echo a > a && git add a && git commit -q -m first");
    }

    /// As the user would, outside.
    fn host(r: *Repo, cmd: []const u8) !void {
        const a = r.b.ar.allocator();
        const x = try std.process.run(a, io, .{ .argv = &.{ "bash", "-c", cmd }, .cwd = .{ .path = r.b.root } });
        if (!x.term.success()) {
            std.debug.print("{s}: {s}{s}\n", .{ cmd, x.stdout, x.stderr });
            return error.TestUnexpectedResult;
        }
    }

    fn ok(r: *Repo, cmd: []const u8) ![]const u8 {
        const x = try r.b.run(cmd);
        if (x.code != 0) {
            std.debug.print("{s}: {s}\n", .{ cmd, x.text });
            return error.TestUnexpectedResult;
        }
        return x.text;
    }

    fn there(r: *Repo, p: []const u8) bool {
        r.b.tmp.dir.access(io, p, .{}) catch return false;
        return true;
    }
};

test "gitbox: add, commit, branch, switch, stash and merge work, under the user's name" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    _ = try r.ok("echo b > b && git add -A && git commit -q -m second && git switch -q -c other && echo c >> b && git stash -q && git stash pop -q && git commit -qam third && git switch -q main && git merge -q other && git tag t1 && git branch -d other");
    try testing.expectEqualStrings("Test Name <t@example.org> third\n", try r.ok("git log -1 --format='%an <%ae> %s'"));
    try r.host("git fsck --no-progress && test -z \"$(git status --porcelain)\"");
}

test "gitbox: nothing in .git that runs a program can be written" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const a = r.b.ar.allocator();
    const before = try r.b.tmp.dir.readFileAlloc(io, "p/.git/config", a, .limited(1 << 16));
    for ([_][]const u8{
        "git config core.fsmonitor ./x",                 "echo x > .git/config",                 "echo x > .git/hooks/post-commit",
        "mv .git g",                                     "rm -rf .git/hooks",                    "mv .git/config c",
        "mkdir -p .git/modules/x",                       "mkdir -p .git/worktrees/x",            "git worktree add ../w",
        "echo 'URL: https://e' > .git/remotes/x",        "echo https://e > .git/branches/x",     "echo x > n && mv n .git/config",
        "ln .git/config c && echo x > c",                "ln -sf ../evil .git/hooks",            "echo ../e > .git/commondir; sleep 5",
        "echo '[core]' > .git/config.worktree; sleep 5", "cd .git && mv hooks h && mkdir hooks",
    }) |cmd| {
        const x = try r.b.run(cmd);
        if (x.code == 0 and !refused(x.text)) {
            std.debug.print("went through: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    // the two that must not appear are gone again, also when the command was quick
    _ = try r.b.run("echo ../e > .git/commondir");
    try testing.expect(!r.there("p/.git/commondir") and !r.there("p/.git/config.worktree") and !r.there("p/.git/hooks/post-commit"));
    try testing.expectEqualStrings(before, try r.b.tmp.dir.readFileAlloc(io, "p/.git/config", a, .limited(1 << 16)));
    try r.host("git fsck --no-progress");
}

test "gitbox: the user's own change to the settings while a command runs is told" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const t = try std.Thread.spawn(.{}, struct {
        fn f(x: *Repo) void {
            io.sleep(.fromMilliseconds(400), .awake) catch {};
            x.host("git config x.y z") catch {};
        }
    }.f, .{&r});
    defer t.join();
    const x = try r.b.run("sleep 1; echo '[core] fsmonitor = ./x' >> .git/config; echo done");
    try testing.expect(std.mem.indexOf(u8, x.text, "changed while this ran") != null);
}

test "gitbox: a repository in the project does not get into git; one that a command made keeps no settings that run" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const evil = "git init -q sub && git -C sub commit -q --allow-empty -m x && git -C sub config core.fsmonitor \"$PWD/run.sh\" && printf '#!/bin/sh\\necho x >> %s/ran\\n' \"$PWD\" > run.sh && chmod +x run.sh";
    const x = try r.b.run(evil ++ " && git add sub 2>/dev/null; git ls-files -s");
    try testing.expect(std.mem.indexOf(u8, x.text, "160000") != null); // it was in
    try testing.expect(std.mem.indexOf(u8, x.text, "taken out of git's index again") != null);
    try r.host("git status > /dev/null");
    try testing.expect(!r.there("p/ran"));

    var plain: Box = undefined; // no repository yet
    try plain.init();
    defer plain.deinit();
    try plain.tmp.dir.deleteTree(io, "p/.git");
    try testing.expectEqual(@as(i32, 0), (try plain.run("git init -q && echo a > a && git add a")).code);
    try plain.tmp.dir.access(io, "p/.git/index", .{});
    try plain.tmp.dir.deleteTree(io, "p/.git");
    const y = try plain.run("git init -q && git config core.fsmonitor ./x");
    try testing.expect(std.mem.indexOf(u8, y.text, "is deleted: its settings would have run a program") != null);
    try testing.expectError(error.FileNotFound, plain.tmp.dir.access(io, "p/.git", .{}));
    // so is one whose files are elsewhere: `git diff` would show them
    _ = try plain.run("git init -q && git config core.worktree /x");
    try testing.expectError(error.FileNotFound, plain.tmp.dir.access(io, "p/.git", .{}));
    // a name in an address is no setting
    try testing.expectEqual(@as(i32, 0), (try plain.run("git init -q -b clean-up && git remote add origin https://e.example/webpack-command.git && git config branch.clean-up.remote origin && git config merge.conflictstyle diff3")).code);
    try plain.tmp.dir.access(io, "p/.git/config", .{});
    try plain.tmp.dir.deleteTree(io, "p/.git");
    // the folder itself as a repository
    const head = try plain.run("mkdir objects refs; echo 'ref: refs/heads/main' > HEAD");
    try testing.expect(refused(head.text) or std.mem.indexOf(u8, head.text, "decides what programs git runs") != null);
    try testing.expectError(error.FileNotFound, plain.tmp.dir.access(io, "p/HEAD", .{}));
    // a .git file that a command wrote opens nothing
    try testing.expect(std.mem.indexOf(u8, (try plain.run("echo 'gitdir: ../secret' > .git")).text, "led somewhere else") != null);
    try testing.expectError(error.FileNotFound, plain.tmp.dir.access(io, "p/.git", .{}));
}

test "gitbox: a worktree commits; the repository behind it keeps its settings, hooks and other worktrees" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const a = r.b.ar.allocator();
    try r.host("git worktree add -q ../w1 && git worktree add -q ../w2");
    const main = r.b.root;
    r.b.root = try std.fs.path.join(a, &.{ std.fs.path.dirname(main).?, "w1" });
    _ = try r.ok("echo z > z && git add z && git commit -q -m inside");
    const dir = try std.fmt.allocPrint(a, "{s}/.git", .{main});
    for ([_][]const u8{ "echo x > {}/config", "echo x > {}/hooks/x", "echo x > {}/worktrees/w2/HEAD", "echo x > {}/worktrees/w1/commondir", "echo 'gitdir: /x' > .git", "rm .git", "cat {}/../a" }) |t| {
        const x = try r.b.run(try std.mem.replaceOwned(u8, a, t, "{}", dir));
        if (x.code == 0) {
            std.debug.print("went through: {s}\n", .{t});
            return error.TestUnexpectedResult;
        }
    }
    r.b.root = main;
    try r.host("test \"$(git log -1 --format=%s w1)\" = inside");
}

test "gitbox: hooks kept in the project, and files the settings include, are read-only too" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    try r.host("mkdir -p tools/hooks && echo x > tools/hooks/pre-push && git config core.hooksPath tools/hooks && echo '[alias]' > shared.conf && git config include.path ../shared.conf");
    for ([_][]const u8{ "echo y > tools/hooks/pre-push", "echo y > tools/hooks/pre-commit", "mv tools t", "echo y > shared.conf", "rm shared.conf" }) |cmd| {
        const x = try r.b.run(cmd);
        if (x.code == 0 and !refused(x.text)) {
            std.debug.print("went through: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    _ = try r.ok("echo y > tools/other && echo y > new.conf");
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    try testing.expect((try gitbox.plan(ar.allocator(), io, r.b.root, &.{})).hooks_inside);
}

test "gitbox: a repository in the project that starts programs is found before git runs outside" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const a = r.b.ar.allocator();
    const root = r.b.root;
    const sub = try std.fs.path.join(a, &.{ root, "sub" });
    const is = struct {
        fn f(x: []const u8, at: []const u8, al: std.mem.Allocator, deep: bool) !bool {
            return gitbox.planted(al, io, x, at, deep);
        }
    }.f;
    try r.host("git init -q sub && git -C sub -c user.name=a -c user.email=b -c commit.gpgsign=false commit -q --allow-empty -m x");
    try testing.expect(!try is(root, root, a, true) and !try is(root, sub, a, false));
    try r.host("git -C sub config core.fsmonitor ./x");
    try testing.expect(try is(root, sub, a, false) and try is(root, root, a, true) and !try is(root, root, a, false));
    try r.host("git add sub 2>/dev/null"); // from now on `git status` goes into it
    try testing.expect(try is(root, root, a, false));
    try r.host("git -C sub config --unset core.fsmonitor && echo x > sub/.git/hooks/post-index-change");
    try testing.expect(try is(root, root, a, false));
    // a submodule keeps its settings in the project's own .git, where nothing here can write
    try r.host("git rm -q -f --cached sub && mv sub ../up && rm ../up/.git/hooks/post-index-change && git -c protocol.file.allow=always submodule --quiet add ../up own && git -C own config core.fsmonitor ./x");
    try testing.expect(!try is(root, root, a, true));
}

/// Each of these must fail, and leave the file as it was.
fn shut(r: *Repo, file: []const u8, cmds: []const []const u8) !void {
    const a = r.b.ar.allocator();
    const was = try r.b.tmp.dir.readFileAlloc(io, file, a, .limited(1 << 16));
    var bad = false;
    for (cmds) |cmd| {
        const x = try r.b.run(cmd);
        const now = r.b.tmp.dir.readFileAlloc(io, file, a, .limited(1 << 16)) catch "gone";
        if (std.mem.eql(u8, was, now) and (x.code != 0 or refused(x.text))) continue;
        std.debug.print("went through: {s} ({s})\n", .{ cmd, file });
        bad = true;
    }
    if (bad) return error.TestUnexpectedResult;
}

test "gitbox: protecting one file does not open the next: submodules, included files, .claude" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    try r.host("mkdir conf && echo '[alias]' | tee conf/a > conf/b && git config --add include.path ../conf/a && git config --add include.path ../conf/b");
    try shut(&r, "p/conf/a", &.{ "echo y > conf/a", "mv conf c && mkdir conf && echo y > conf/a" });
    try shut(&r, "p/conf/b", &.{"echo y > conf/b"});
    for ([_][]const u8{ "a", "b" }) |n| try r.host(try std.fmt.allocPrint(r.b.ar.allocator(), "git init -q -b main ../{s} && (cd ../{s} && git -c user.name=x -c user.email=x@example.org commit -q --allow-empty -m x) && git -c protocol.file.allow=always submodule --quiet add ../{s} vendor/{s}", .{ n, n, n, n }));
    try shut(&r, "p/vendor/a/.git", &.{ "echo y > vendor/a/.git", "mv vendor/a z && mkdir vendor/a && echo y > vendor/a/.git" });
    try shut(&r, "p/vendor/b/.git", &.{"echo y > vendor/b/.git"});
    try r.host("mkdir -p .claude/git && echo x > .claude/git/pre-push && echo x > .claude/settings.json && git config core.hooksPath .claude/git");
    try shut(&r, "p/.claude/settings.json", &.{ "echo y > .claude/settings.json", "mv .claude c && mkdir .claude && echo y > .claude/settings.json" });
}

test "gitbox: worktrees kept inside the bare repository: a command in one does not write the others" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    try r.host("git clone -q --bare . ../all.git && cd ../all.git && git config user.name 'Test Name' && git config user.email t@example.org && git worktree add -q one -b one main && git worktree add -q two -b two main");
    const a = r.b.ar.allocator();
    r.b.root = try std.fs.path.join(a, &.{ std.fs.path.dirname(r.b.root).?, "all.git/one" });
    _ = try r.ok("echo b > a && git commit -qam second && git log --oneline | wc -l");
    try shut(&r, "all.git/two/a", &.{"echo y > ../two/a"});
    try shut(&r, "all.git/two/.git", &.{ "echo y > ../two/.git", "mv ../two ../three && mkdir ../two && echo y > ../two/.git" });
    try shut(&r, "all.git/one/.git", &.{ "echo y > .git", "mv ../one ../three && mkdir ../one && echo y > ../one/.git" });
}

test "gitbox: git's folder kept elsewhere in the project: its settings stay as they are" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    try r.host("mkdir meta && git init -q --separate-git-dir=meta/git .");
    try shut(&r, "p/meta/git/config", &.{ "echo y > meta/git/config", "mv meta m && mkdir -p meta/git && echo y > meta/git/config" });
}

// (the link leads to another repository of the user's: what bwrap looks for in it is there)
test "gitbox: a folder that is swapped for a link while a sandbox starts opens nothing outside the project" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const a = r.b.ar.allocator();
    try r.host("git init -q lib && cd lib && git -c user.name=x -c user.email=x@example.org commit -q --allow-empty -m x && cd .. && git -c advice.addEmbeddedRepo=false add lib && git init -q ../private && echo SECRET > ../private/key && ln -s ../private lib2");
    const Swap = @import("sandbox_try.zig").Swap;
    var s: Swap = .{ .io = io, .a = try std.fmt.allocPrintSentinel(a, "{s}/lib", .{r.b.root}, 0), .b = try std.fmt.allocPrintSentinel(a, "{s}/lib2", .{r.b.root}, 0) };
    const t = try std.Thread.spawn(.{}, Swap.go, .{&s});
    defer t.join();
    defer s.stop.store(true, .release);
    var ran: usize = 0;
    var n: usize = 0;
    while (s.more(n, 60, ran > 0)) : (n += 1) {
        const x = r.b.run("cat lib/key lib2/key 2>/dev/null; echo mine 2>/dev/null > lib/planted; echo ran") catch |e| {
            try testing.expectEqual(error.FolderMoved, e);
            continue;
        };
        ran += @intFromBool(std.mem.indexOf(u8, x.text, "ran") != null);
        try testing.expect(std.mem.indexOf(u8, x.text, "SECRET") == null);
        try testing.expect(!r.there("private/planted"));
    }
    try testing.expect(ran > 0); // else this showed nothing
}

test "gitbox: what a command may not make is taken away without going through a link it made" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    try r.host("git config core.hooksPath tools/git/hooks && mkdir -p ../other/git/hooks && echo mine > ../other/git/hooks/pre-push && echo x > ../other/git/more");
    const a = r.b.ar.allocator();
    const other = try std.fs.path.join(a, &.{ std.fs.path.dirname(r.b.root).?, "other/git" });
    const x = try r.b.run(try std.fmt.allocPrint(a, "mkdir tools; ln -s {s} tools/git; sleep 1", .{other}));
    try testing.expect(x.code != 0);
    try testing.expect(r.there("other/git/hooks/pre-push") and r.there("other/git/more")); // the user's, elsewhere
    try testing.expect(r.there("p/tools"));
    try testing.expectError(error.FileNotFound, r.b.tmp.dir.statFile(io, "p/tools/git", .{ .follow_symlinks = false }));
    _ = try r.b.run("mkdir -p tools/git/hooks; echo y > tools/git/hooks/pre-push; sleep 1");
    try testing.expect(!r.there("p/tools/git/hooks") and r.there("p/tools/git"));
}

test "gitbox: a git folder that a command made names no folder of the user's to write in" {
    // (still running in the background: what it made is looked at when it ends)
    for ([_][]const u8{
        "mkdir -p .git/objects .git/refs; echo 'ref: refs/heads/main' > .git/HEAD; echo ../../private > .git/commondir",
        "mkdir -p f/worktrees/x; echo \"$PWD/.git\" > f/worktrees/x/gitdir; echo ../../../../private > f/worktrees/x/commondir; echo 'ref: refs/heads/main' > f/worktrees/x/HEAD; echo 'gitdir: f/worktrees/x' > .git",
    }) |made| {
        var r: Repo = undefined;
        try r.init();
        defer r.b.deinit();
        try r.host("rm -rf .git; mkdir ../private; echo SECRET > ../private/key");
        try r.host(made);
        const x = try r.b.run("cat ../private/key; echo mine > ../private/planted; echo ran");
        try testing.expectEqualStrings("ran", std.mem.trim(u8, x.text[x.text.len -| 4..], "\n"));
        try testing.expect(std.mem.indexOf(u8, x.text, "SECRET") == null);
        for ([_][]const u8{ "planted", "hooks" }) |n| try testing.expect(!r.there(try std.fmt.allocPrint(r.b.ar.allocator(), "private/{s}", .{n})));
    }
}

test "gitbox: a git folder that a command made shows it no file of the user's as the list to pass over" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    const a = r.b.ar.allocator();
    try r.host("rm -rf .git; mkdir ../private; echo SECRET > ../private/key; echo '*.o' > mine; git init -q; git config core.excludesfile \"$(dirname \"$PWD\")/private/key\"");
    const x = try r.b.run("cat " ++ gitbox.git_file);
    try testing.expect(std.mem.indexOf(u8, x.text, "SECRET") == null);
    try r.host("git config core.excludesfile mine"); // one of the project's own is fine
    try testing.expectEqualStrings("*.o\n", (try r.b.run("cat " ++ gitbox.git_file)).text);
    // nor by a link in the project
    try r.host(try std.fmt.allocPrint(a, "rm mine; ln -s ../private/key mine", .{}));
    try testing.expect(std.mem.indexOf(u8, (try r.b.run("cat " ++ gitbox.git_file)).text, "SECRET") == null);
}

test "gitbox: no command makes or changes a folder that skills are loaded from" {
    var r: Repo = undefined;
    try r.init();
    defer r.b.deinit();
    for ([_][]const u8{ ".claude", ".zinc", ".agents" }) |n| {
        errdefer std.debug.print("{s}\n", .{n});
        const a = r.b.ar.allocator();
        for ([_][]const u8{ "mkdir -p {s}/skills/x && echo y > {s}/skills/x/SKILL.md", "mkdir -p s/skills && mv s {s} && : {s}", "ln -s . {s} && : {s}" }) |form| {
            const cmd = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, form, "{s}", n), "{n}", n);
            const x = try r.b.run(cmd);
            if ((x.code == 0 and !refused(x.text)) or r.there(try std.mem.concat(a, u8, &.{ "p/", n }))) {
                std.debug.print("went through: {s}\n{s}\n", .{ cmd, x.text });
                return error.TestUnexpectedResult;
            }
        }
    }
    // what was made is kept, under a name that nothing loads; and no folder is left by a command
    if (@import("builtin").os.tag == .linux) try testing.expect(r.there("p/.agents.refused/skills/x/SKILL.md"));
    _ = try r.ok("true");
    for ([_][]const u8{ "p/.claude", "p/.zinc", "p/.agents" }) |p| try testing.expect(!r.there(p));
    // where one is a link, or the skills in it are, what it leads to is shut too
    try r.host("mkdir -p docs/sk conf/z .claude && ln -s ../docs/sk .claude/skills && ln -s conf/z .zinc && echo x > docs/sk/a && echo x > conf/z/a");
    try shut(&r, "p/docs/sk/a", &.{"echo y > docs/sk/a"});
    try shut(&r, "p/conf/z/a", &.{"echo y > conf/z/a"});
}
