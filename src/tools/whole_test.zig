//! whole.zig, through the tools that write (project.zig).
const std = @import("std");
const builtin = @import("builtin");
const whole = @import("whole.zig");
const Project = @import("project.zig").Project;
const linux = std.os.linux;
const testing = std.testing;
const io = testing.io;

const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    p: Project,

    fn init(b: *Box) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        try b.tmp.dir.createDirPath(io, "p");
        const top = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.p = try Project.open(testing.allocator, io, try std.fs.path.join(b.ar.allocator(), &.{ top, "p" }));
        b.p.undo.base = try std.fs.path.join(b.ar.allocator(), &.{ top, "undo" });
    }

    fn deinit(b: *Box) void {
        b.p.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    fn sh(b: *Box, cmd: []const u8) ![]const u8 {
        const r = try std.process.run(b.ar.allocator(), io, .{ .argv = &.{ "bash", "-ec", cmd }, .cwd = .{ .dir = b.p.dir } });
        if (!r.term.success()) {
            std.debug.print("{s}\n{s}\n", .{ cmd, r.stderr });
            return error.TestUnexpectedResult;
        }
        return r.stdout;
    }

    fn expect(b: *Box, want: []const u8, cmd: []const u8) !void {
        try testing.expectEqualStrings(want, try b.sh(cmd));
    }
};

/// Files of this process cannot get longer than `max`: a write past it fails half way, as on a
/// full drive.
const Full = struct {
    was: std.posix.rlimit,

    fn begin(max: u64) !Full {
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.XFSZ, &act, null);
        const was = try std.posix.getrlimit(.FSIZE);
        try std.posix.setrlimit(.FSIZE, .{ .cur = max, .max = was.max });
        return .{ .was = was };
    }

    fn end(f: Full) void {
        std.posix.setrlimit(.FSIZE, f.was) catch {};
    }
};

fn times(a: std.mem.Allocator, s: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, s.len * n);
    for (out, 0..) |*c, i| c.* = s[i % s.len];
    return out;
}

test "whole: a change that does not fit on the drive leaves the file as it was, and nothing beside it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const old = try times(a, "the user wrote this\n", 100); // 2,000 bytes
    try b.p.dir.writeFile(io, .{ .sub_path = "a.txt", .data = old });
    _ = try b.sh("cp a.txt b.txt; ln b.txt second.txt");
    const long = try times(a, "more\n", 1000);
    for ([_]@TypeOf(whole.drive){ .good, .named, .poor, .good, .named }, 0..) |drive, i| {
        whole.drive = drive;
        defer whole.drive = .good;
        whole.ordered_test = i > 2; // also where the wait for the drive comes after the answer
        defer whole.ordered_test = null;
        const f = try Full.begin(4000);
        defer f.end();
        for ([_][]const u8{ "a.txt", "b.txt" }) |path| { // the second has two names: it is written in place
            const r = try b.p.change2(a, path, &.{.{ .old = old, .new = long }});
            try testing.expect(!r.ok);
        }
        try testing.expect(!(try b.p.write(a, "new.txt", long)).ok);
    }
    for ([_][]const u8{ "a.txt", "b.txt", "second.txt" }) |path| try testing.expectEqualStrings(old, try b.p.dir.readFileAlloc(io, path, a, .limited(1 << 20)));
    try b.expect("a.txt\nb.txt\nsecond.txt\n", "ls -A");
    for ((try b.p.takeBack(a, 0)).items) |x| try testing.expect(x.did == .nothing); // and /undo has nothing to say
}

test "whole: mode, owner, attributes, links and second names stay" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    _ = try b.sh("mkdir -p d; for f in x two d/in; do echo old > $f; done; chmod 751 x; ln two two2; ln -s x lx; ln -s d ld; umask 077; echo old > shut; echo old > ro; chmod 444 ro");
    const f = try b.p.dir.openFile(io, "x", .{});
    defer f.close(io);
    // an ACL as setfacl -m u:65534:r writes it; the drive may have none
    const acl = [_]u8{ 2, 0, 0, 0, 1, 0, 7, 0, 255, 255, 255, 255, 2, 0, 4, 0, 254, 255, 0, 0, 4, 0, 5, 0, 255, 255, 255, 255, 16, 0, 5, 0, 255, 255, 255, 255, 32, 0, 1, 0, 255, 255, 255, 255 };
    const attrs = linux.errno(linux.fsetxattr(f.handle, "user.note", "mine", 4, 0)) == .SUCCESS;
    const acls = linux.errno(linux.fsetxattr(f.handle, "system.posix_acl_access", &acl, acl.len, 0)) == .SUCCESS;
    for ([_]@TypeOf(whole.drive){ .good, .named, .poor }, [_][]const u8{ "new", "newer", "newest" }, [_][]const u8{ "old", "new", "newer" }) |drive, new, old| {
        whole.drive = drive;
        defer whole.drive = .good;
        try testing.expect((try b.p.write(a, "made/one", new)).ok); // a new file, then the same again
        try testing.expect((try b.p.write(a, "made/one", old)).ok);
        try testing.expectError(error.PathAlreadyExists, whole.put(io, b.p.dir, "made/one", null, "x"));
        try b.expect("644 one\n", "stat -c '%a %n' made/one | sed s,made/,,; ls -A made | grep -v one || true");
        _ = try b.sh("rm -r made");
        for ([_][]const u8{ "lx", "two", "ld/in", "shut" }) |path| {
            const r = try b.p.change(a, path, old, new);
            testing.expect(r.ok) catch |e| {
                std.debug.print("{s}: {s}\n", .{ path, r.text });
                return e;
            };
        }
        try b.expect(try std.fmt.allocPrint(a, "{0s}\n{0s}\n{0s}\n{0s}\n{0s}\n", .{new}), "cat x two two2 d/in shut");
        try b.expect("751 1\n644 2\n644 2\n600 1\n", "stat -c '%a %h' x two two2 shut");
        try b.expect("x d\n", "echo $(readlink lx ld)");
        const g = try b.p.dir.openFile(io, "x", .{});
        defer g.close(io);
        var v: [64]u8 = undefined;
        if (attrs) try testing.expectEqualStrings("mine", v[0..linux.fgetxattr(g.handle, "user.note", &v, v.len)]);
        if (acls) try testing.expectEqualSlices(u8, &acl, v[0..linux.fgetxattr(g.handle, "system.posix_acl_access", &v, v.len)]);
    }
    if (linux.geteuid() != 0) try testing.expect(!(try b.p.change(a, "ro", "old", "new")).ok); // nobody may write to it
    try b.expect("old\n", "cat ro");
    try b.expect("d ld lx ro shut two two2 x\n", "echo $(ls -A)");
}

test "whole: through a link that leads to nothing yet the file is made there, but not in .git" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    _ = try b.sh("mkdir -p .git/hooks sub; ln -s ../real sub/l; ln -s .git/commondir c; ln -s .git/hooks/new h; ln -s ../out o; ln -s r1 r2; ln -s r2 r1; ln -s .git/none n");
    try testing.expect((try b.p.write(a, "sub/l", "x\n")).ok);
    try b.expect("x\n../real\n", "cat real; readlink sub/l");
    for ([_][]const u8{ "c", "h", "o", "r1", "n/deep" }) |path| try testing.expect(!(try b.p.write(a, path, "x\n")).ok);
    try b.expect("hooks\n", "ls -A .git; ls -A .git/hooks; test ! -e ../out");
    for ((try b.p.takeBack(a, 0)).items) |x| if (std.mem.eql(u8, x.path, "real")) try testing.expect(x.did == .removed);
    try b.expect("../real\n", "test ! -e real; readlink sub/l");
}

test "whole: a file that was written half way comes back with /undo" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try b.p.dir.writeFile(io, .{ .sub_path = "a", .data = "old text\n" });
    try b.p.undo.edit("a", "old text\n", "new text\n");
    try b.p.dir.writeFile(io, .{ .sub_path = "a", .data = "new t" });
    try b.p.undo.torn("a");
    _ = try b.p.takeBack(a, 0);
    try b.expect("old text\n", "cat a");
}

test "whole: where the drive keeps the order the answer does not wait for it, and the file is whole at once" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    whole.ordered_test = true;
    defer whole.ordered_test = null;
    _ = try b.sh("echo 0 > a; chmod 640 a");
    for (0..30) |i| {
        const old = try std.fmt.allocPrint(a, "{d}\n", .{i});
        const new = try std.fmt.allocPrint(a, "{d}\n", .{i + 1});
        try testing.expect((try b.p.change(a, "a", old, new)).ok);
        try b.expect(new, "cat a");
    }
    try b.expect("a\n640\n", "ls -A; stat -c %a a");
    for (0..2000) |_| { // the waits end by themselves
        if (whole.waiting.load(.acquire) == 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    _ = try b.p.takeBack(a, 0);
    try b.expect("0\n", "cat a");
}

test "whole: a folder that becomes a link between the check and the write leads nowhere" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const made = "mkdir -p .git/hooks inc d/in ../out; echo '# x' > d/f; echo '# x' > .git/hooks/f; echo '# x' > inc/f; echo '# x' > ../out/f; git init -q; git config include.path ../inc/f";
    const swaps = [_][]const u8{ ".git/hooks", "inc", "../out" };
    for (swaps) |to| {
        // the file, then a new one, checked while d is a folder
        for ([_][]const u8{ "d/f", "d/in/deep/new" }) |path| {
            _ = try b.sh(made);
            const plan = if (path.len == 3) try b.p.planEdit(a, path, "# x", "# y") else try b.p.planWrite(a, path, "y\n");
            _ = try b.sh(try std.fmt.allocPrint(a, "mv d away; ln -s {s} d", .{to}));
            const r = try b.p.commit(a, plan.plan);
            testing.expect(!r.ok) catch |e| {
                std.debug.print("{s} by {s}: {s}\n", .{ path, to, r.text });
                return e;
            };
            try testing.expect(std.mem.indexOf(u8, r.text, if (to[0] == '.' and to[1] == '.') "outside the project" else "changed meanwhile") != null);
            try b.expect("# x\n# x\n# x\n# x\n", "cat away/f .git/hooks/f inc/f ../out/f");
            try b.expect("", "ls -d .git/hooks/in inc/in ../out/in 2>/dev/null || true");
            _ = try b.sh("rm d; rm -rf away inc .git ../out");
        }
        // and in the last moment, after the name was looked at once more
        _ = try b.sh(try std.fmt.allocPrint(a, "{s}; mv d away; ln -s {s} d", .{ made, to }));
        try testing.expectError(error.AccessDenied, whole.put(io, b.p.dir, "d/f", "# x\n", "# y\n"));
        try testing.expectError(error.AccessDenied, whole.put(io, b.p.dir, "d/in/deep/new", null, "y\n"));
        try b.expect("# x\n# x\n# x\n# x\n", "cat away/f .git/hooks/f inc/f ../out/f");
        try b.expect("", "ls -d .git/hooks/in inc/in ../out/in 2>/dev/null || true");
        _ = try b.sh("rm d; rm -rf away inc .git ../out");
    }
}
