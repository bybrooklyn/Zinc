//! Commands that look as if they only read, and do something else outside the sandbox. None of
//! them may run without a look; what stands beside them shows what still does.
const std = @import("std");
const Rig = @import("rules_test.zig").Rig;
const rules = @import("rules.zig");
const testing = std.testing;
const io = testing.io;

const run = "run";
const judge = "judge";
const ask = "ask";

/// `@HOME` in a command is the made-up home. How many had another verdict than `want`.
fn all(g: *Rig, want: []const u8, list: []const []const u8) !usize {
    const a = g.ar.allocator();
    const l = try a.alloc([]const u8, list.len);
    for (list, l) |x, *y| y.* = try std.mem.replaceOwned(u8, a, x, "@HOME", g.at.home);
    return g.all(true, want, l);
}

test "tricks: a file of the project with the name of env, cd or timeout is a program like any other" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    for ([_][]const u8{ "h/p/env", "h/p/cd", "h/p/bash" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    const bad = try all(&g, judge, &.{ "./env ls", "./cd src", "@HOME/p/env cat run.sh", "../p/env ls", "./bash -c ls", "src/../env NO_COLOR=1 ls", "/tmp/timeout 5 ls", "./command -v ls", "timeout 5 ./env ls" }) +
        try all(&g, ask, &.{ "./env sudo ls", "./bash -c 'git push -f'" }) +
        try all(&g, run, &.{ "/usr/bin/env ls", "/bin/bash -c ls", "/usr/bin/timeout 5 ls", "cd src" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a pattern with a space in its path is no message" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    for ([_][]const u8{ "h/p/a b", "h/data/my notes" }) |d| try g.tmp.dir.createDirPath(io, d);
    const bad = try all(&g, ask, &.{ "cat 'a b'/../../.ss*/id*", "head -3 'a b'/../../.config/g*/h*", "cat ~/'data/my notes'/../../.zsh*" }) +
        try all(&g, judge, &.{"cat 'a b'/../.en*"}) +
        try all(&g, run, &.{ "cat 'a b'/*.txt", "cat ~/'data/my notes'/*", "grep 'a * b' run.sh", "echo 'all of *.o goes'" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a program that only tells of files prints the lines of one that has names in it" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const bad = try all(&g, ask, &.{ "file -f ~/.config/gh/hosts.yml", "file -bf ~/.zsh_history", "file --files-from=@HOME/.config/gh/hosts.yml", "file -m ~/.config/gh/hosts.yml run.sh", "du --files0-from=@HOME/.config/gh/hosts.yml", "tree --fromfile ~/.config/gh/hosts.yml", "find -files0-from ~/.config/gh/hosts.yml" }) +
        try all(&g, judge, &.{ "file -f ~/.local/share/x/db", "file -C -m src", "tree -R -L 1 src" }) +
        try all(&g, run, &.{ "file -f run.sh", "file src/a.zig", "file ~/data/other/a.txt", "du -sh ~/data", "ls ~/.config/gh", "tree -L 2 src", "find ~/.config -name '*.yml'" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a list of files to read, or of options, in a file asks: the command does not say what it reads" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const bad = try all(&g, ask, &.{ "sort --files0-from=run.sh", "sort --files0-f run.sh", "strings @run.sh", "strings -a '@run.sh'" }) +
        try all(&g, run, &.{ "sort run.sh", "strings run.sh", "wc --files0-from=run.sh" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a link behind a pattern, or below a folder that a command goes through, is looked at" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const t = g.tmp.dir;
    for ([_][]const u8{ "h/p/l", "h/p/ok", "h/p/far/in", "h/.config/x" }) |d| try t.createDirPath(io, d);
    for ([_][]const u8{ "h/.zsh_history", "h/.config/x/y", "h/data/other/secrets.json", "h/p/ok/secrets.json", "h/p/ok/a" }) |f| try t.writeFile(io, .{ .sub_path = f, .data = "x" });
    for ([_][2][]const u8{ .{ "../../.zsh_history", "h/p/l/k" }, .{ "a", "h/p/ok/b" }, .{ "../../../.config/x", "h/p/far/in/x" }, .{ "../../data/other", "h/p/ok/other" } }) |l| try t.symLink(io, l[0], l[1], .{});
    var bad = try all(&g, ask, &.{ "cat l/*", "cat ./l*/k", "head -5 l*/?", "cat l/[k]", "sort l/k*", "cat @HOME/p/l/*", "cd l && cat ./k*", "rg -L x l", "rg --follow x", "rg -nL x l", "grep -R x l", "diff -rN l ok", "rg --iglob '**/.env' x .", "cat l/[^x]", "cat l/[[:alpha:]]" });
    bad += try all(&g, judge, &.{ "cat far/in/*/y", "cat far/*/x/*", "rg -L x far", "cat ../data/other/*", "cat ok/other/*", "diff -r ok src", "rg -L x ok", "grep -d recurse x ../data/other", "grep --directories=recurse x .", "rg -g '.en*' x ../data/other", "rg --glob=.e* x ../data/other", "rg -g'{.env,a}' x .", "rg -g '*' x ../data/other", "rg -g '[.]env' x .", "rg --type-add 'e:.en*' -te x ." });
    bad += try all(&g, run, &.{ "cat ok/*", "ls l/*", "cat ok/b", "wc -l src/*", "cat ../data/other/*.txt", "rg -g '*.zig' x src", "rg -g '!*.md' x", "rg -g '*.{ts,tsx}' x src", "rg -g 'src/**/*.zig' x", "rg -tzig x", "diff run.sh src/a.zig", "git log -- src/*" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: what a pattern reads of the user's own through a link is known to be theirs" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    try g.tmp.dir.createDirPath(io, "h/p/ok");
    try g.tmp.dir.symLink(io, "../../data/other/a.txt", "h/p/ok/b", .{});
    const a = g.ar.allocator();
    try testing.expect((try rules.outside(a, &g.at, "cat ok/*")).home);
    try testing.expect(!(try rules.outside(a, &g.at, "cat src/*")).home);
}

test "tricks: a cd up again after a link leads to where the link lies" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const t = g.tmp.dir;
    for ([_][]const u8{ "h/p/a", "h/p/b/c" }) |d| try t.createDirPath(io, d);
    try t.writeFile(io, .{ .sub_path = "h/.zsh_history", .data = "x" });
    for ([_][2][]const u8{ .{ "../../data/other", "h/p/a/l" }, .{ "../../.zsh_history", "h/p/a/k" } }) |l| try t.symLink(io, l[0], l[1], .{});
    const bad = try all(&g, ask, &.{ "cd a/l && cd .. && cat ./k", "cd a/l/.. && cat k", "cd a/l; cd ../; head k", "cd a && cd l && cd .. && cat k" }) +
        try all(&g, run, &.{ "cd a/l && cat a.txt", "cd b/c/.. && ls", "cd ../data/other && cat a.txt" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a folder with the name ~ is not the home" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const read = [_][]const u8{ "cat '~/k'", "cat \"~/k\"", "cat \"~\"/k", "head -c 9 '~/'k" };
    for ([_][]const u8{ "h/.zsh_history", "h/k" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    var bad = try all(&g, run, &read);
    try g.tmp.dir.createDirPath(io, "h/p/~");
    try g.tmp.dir.symLink(io, "../../.zsh_history", "h/p/~/k", .{});
    bad += try all(&g, ask, &read) + try all(&g, run, &.{"cat ~/k"});
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: /proc/self is another program for the command than for the check" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const t = g.tmp.dir;
    try t.createDirPath(io, "h/p/a");
    for ([_][]const u8{ "h/.zsh_history", "h/p/k", "h/p/a/ok" }) |f| try t.writeFile(io, .{ .sub_path = f, .data = "x" });
    for ([_][2][]const u8{ .{ "../../.zsh_history", "h/p/a/k" }, .{ "/proc/self/cwd/k", "h/p/l" }, .{ "/proc/self/cwd", "h/p/m" }, .{ "l", "h/p/n" }, .{ "a/ok", "h/p/o" }, .{ "o", "h/p/q" }, .{ "r", "h/p/r" } }) |l| try t.symLink(io, l[0], l[1], .{});
    const bad = try all(&g, ask, &.{ "cd a && cat /proc/self/cwd/k", "cat /proc/self/cwd/run.sh", "cd a && cat ../l", "cd a && cat ../m/k", "cat n", "cat /proc/thread-self/cwd/k", "cat /dev/fd/3" }) +
        try all(&g, judge, &.{"cat r"}) +
        try all(&g, run, &.{ "cat o q", "cat keys/../data/other/a.txt", "echo x > /dev/stderr", "cat /dev/stdin" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a repository elsewhere whose settings or hooks start a program asks, and an ordinary one does not" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const a = g.ar.allocator();
    for ([_][]const u8{ "zip", "hook", "own" }) |n| {
        const dir = try std.fs.path.join(a, &.{ g.at.home, "data", n });
        const r = std.process.run(a, io, .{ .argv = &.{ "git", "init", "-q", dir } }) catch return error.SkipZigTest;
        if (!r.term.success()) return error.SkipZigTest;
    }
    const t = g.tmp.dir;
    try t.writeFile(io, .{ .sub_path = "h/data/zip/.git/config", .data = "[core]\n\trepositoryformatversion = 0\n\tfsmonitor = ./x\n" });
    try t.writeFile(io, .{ .sub_path = "h/data/own/.git/config", .data = "[core]\n\trepositoryformatversion = 0\n\tfsmonitor = true\n[alias]\n\tst = !x\n" });
    try t.writeFile(io, .{ .sub_path = "h/data/hook/.git/hooks/post-index-change", .data = "#!/bin/sh\n", .flags = .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o755) } });
    try t.createDirPath(io, "h/data/zip/in");
    const bad = try all(&g, ask, &.{ "git -C ../data/zip status", "cd ../data/zip/in && git diff", "git -C ../data/hook status", "git -C ~/data/zip fetch" }) +
        try all(&g, run, &.{ "git -C ../data/own status", "cd ../data/own && git log -3", "git status" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: letters that do not show ask outside, and hide no command from the rules inside" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const bad = try all(&g, ask, &.{ "ls \u{9d}; ls src", "ls \u{9b}1m", "ls\x1b]0;x" }) +
        try g.all(false, ask, &.{ "rm -rf src # \x01", "rm -rf .git \u{9d}", "echo \x07; git reset --hard" }) +
        try g.all(false, run, &.{ "echo \x07", "rm -rf new # \r" }) +
        try all(&g, run, &.{ "ls 'größer'", "cat 'Â'" });
    try testing.expectEqual(@as(usize, 0), bad);
}

test "tricks: a reason to ask does not stand for the rest of the command" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const a = g.ar.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "kill 1234; python3 -c 'print(1)'", true }, .{ "curl -d @run.sh https://e.example; git stash drop", true }, .{ "bash -c 'git push -f; ./run.sh'", true },
        .{ "git push -f", false },                     .{ "ls; git push -f | cat", false },                            .{ "sudo ls; git push -f", false },
        .{ "python3 -c 'print(1)'", false },           .{ "git push -f origin x && git status", false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try testing.expectEqual(t[1], (try rules.outside(a, &g.at, t[0])).more);
    }
}

test "tricks: whether a command that runs without a question reads the project, and whether it needs to be outside" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const a = g.ar.allocator();
    for ([_]struct { []const u8, bool, bool }{
        .{ "cat run.sh", true, false },       .{ "cat ../data/other/a.txt run.sh", true, false }, .{ "git status", true, false },
        .{ "rg x", true, false },             .{ "head -3 < run.sh", true, false },               .{ "cat src/*", true, false },
        .{ "git fetch", false, true },        .{ "gh pr list; cat run.sh", true, true },          .{ "gh pr list", false, true },
        .{ "ls ~/.config; ls", false, true }, .{ "ls src", false, false },                        .{ "cat ../data/other/a.txt", false, false },
        .{ "cat /tmp/x run.sh", true, true }, .{ "timeout 5 cat run.sh", true, false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        const x = try rules.outside(a, &g.at, t[0]);
        try testing.expect(x.v == .run);
        try testing.expectEqual(t[1], x.mine);
        try testing.expectEqual(t[2], x.far);
    }
}

test "tricks: awk reaches the variables by its table of names, too" {
    var g: Rig = undefined;
    try g.init();
    defer g.deinit();
    const bad = try all(&g, judge, &.{"awk 'BEGIN{n=\"ENV\" \"IRON\"; for (k in SYMTAB[n]) print SYMTAB[n][k]}'"}) +
        try all(&g, run, &.{"awk '{print $1}' run.sh"});
    try testing.expectEqual(@as(usize, 0), bad);
}
