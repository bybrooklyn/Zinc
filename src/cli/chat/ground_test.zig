//! A chat in the home folder: what it reads, searches and runs there, and the projects below.
//! The home here is a folder of the test's own, but bash knows only the real one. So no command here
//! names ~ (shell.zig, ofTest, refuses it), and what must not run is put to the rules for a verdict,
//! never started.
const std = @import("std");
const builtin = @import("builtin");
const coder = @import("coder.zig");
const near = @import("near.zig");
const rules = @import("rules.zig");
const Ground = @import("ground.zig").Ground;
const Project = @import("../../tools/project.zig").Project;
const Convo = @import("convo.zig").Convo;
const testing = std.testing;
const io = testing.io;

const quiet = struct {
    fn text(_: *anyopaque, _: []const u8) !void {}
    fn stop(_: *anyopaque) bool {
        return false;
    }
};

/// A home with two projects, notes and a login in it.
pub const House = struct {
    tmp: testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    k: coder.Coder,
    g: Ground,
    cv: Convo,
    pasted: @import("convo.zig").Pasted = .{},
    home: []const u8,
    answers: []const []const u8 = &.{},
    asked: usize = 0,
    diffs: std.ArrayList([]const u8) = .empty,

    pub fn init(h: *House) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        h.* = .{ .tmp = testing.tmpDir(.{}), .ar = .init(std.heap.page_allocator), .k = undefined, .g = undefined, .cv = .init(testing.allocator), .home = "" };
        const a = h.ar.allocator();
        for ([_][]const u8{ "h/utils/.git", "h/site/.git", "h/site/src", "h/notes", "h/.config/app", "h/.config/gh", "cache" }) |d| try h.tmp.dir.createDirPath(io, d);
        for ([_][2][]const u8{
            .{ "h/utils/AGENTS.md", "Utils rule: be kind.\n" }, .{ "h/utils/zshrc", "alias a=b\n" },          .{ "h/site/src/a.txt", "needle one\n" },
            .{ "h/notes/n.txt", "needle two\n" },               .{ "h/notes/id.pem", "needle KEY\n" },        .{ "h/.zshrc", "SECRETISH\n" },
            .{ "h/.config/app/x.conf", "SECRETISH\n" },         .{ "h/.config/gh/hosts.yml", "SECRETISH\n" },
        }) |f| try h.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        const top = try h.tmp.dir.realPathFileAlloc(io, ".", a);
        h.home = try std.fs.path.join(a, &.{ top, "h" });
        const stand = try near.look(a, io, h.home, h.home);
        try testing.expect(stand.ground);
        h.g = .init(testing.allocator, h.home, stand);
        h.k = .{ .project = try Project.onHeap(testing.allocator, io, h.home), .home = h.home, .ground = &h.g, .mode = .auto };
        h.k.since = std.Io.Clock.real.now(io).nanoseconds + std.time.ns_per_s; // what is here now was here before the chat
        h.k.project.undo.base = try std.fs.path.join(a, &.{ top, "undo" });
        h.k.chat = .{ .convo = &h.cv, .server = .{ .port = 1 }, .slots = 1, .pasted = &h.pasted };
        if (@import("../../tools/shell.zig").check(testing.allocator, io) == null) h.k.cache = try std.fs.path.join(a, &.{ top, "cache" });
    }

    pub fn deinit(h: *House) void {
        h.k.deinit();
        h.cv.deinit();
        h.ar.deinit();
        h.tmp.cleanup();
    }

    fn approve(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror![]const u8 {
        const h: *House = @ptrCast(@alignCast(ctx));
        h.asked += 1;
        if (h.answers.len == 0) return "deny";
        defer h.answers = h.answers[1..];
        return h.answers[0];
    }

    fn diff(ctx: *anyopaque, what: []const u8, _: []const u8) !void {
        const h: *House = @ptrCast(@alignCast(ctx));
        try h.diffs.append(h.ar.allocator(), try h.ar.allocator().dupe(u8, what));
    }

    pub fn says(h: *House, text: []const u8) !void {
        try h.cv.add(.{ .role = .user, .content = text });
    }

    pub fn do(h: *House, name: []const u8, args: anytype) ![]const u8 {
        const a = h.ar.allocator();
        h.k.again = 0;
        h.k.last = 0;
        const r = try h.k.call(a, .{ .id = "1", .name = name, .args = try std.json.Stringify.valueAlloc(a, args, .{ .emit_null_optional_fields = false }) }, .{ .ctx = h, .thinking = quiet.text, .text = quiet.text, .stop = quiet.stop, .approve = approve, .diff = diff });
        return r.text;
    }

    /// `cd` to a folder of this home, written out: see above.
    pub fn to(h: *House, rel: []const u8, rest: []const u8) ![]const u8 {
        return h.do("run_command", .{ .command = try std.fmt.allocPrint(h.ar.allocator(), "cd {s}/{s}{s}", .{ h.home, rel, rest }) });
    }
};

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
        return error.TestUnexpectedResult;
    }
}

fn hasNot(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) != null) {
        std.debug.print("\"{s}\" in: {s}\n", .{ part, s });
        return error.TestUnexpectedResult;
    }
}

test "ground: in the home folder ordinary files are read, and names listed, but no login or setting" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    try has(try h.do("read_file", .{ .path = "~/notes/n.txt" }), "needle two");
    try has(try h.do("read_file", .{ .path = "notes/n.txt" }), "needle two");
    try has(try h.do("read_file", .{ .path = "utils/zshrc" }), "alias a=b");
    try has(try h.do("read_file", .{ .paths = &[_][]const u8{ "~/notes/n.txt", "~/site/src/a.txt:1-1" } }), "needle one");
    for ([_][]const u8{ ".", "~", h.home }) |p| {
        const s = try h.do("read_file", .{ .path = p });
        try has(s, "notes/");
        try has(s, ".zshrc");
    }
    try has(try h.do("read_file", .{ .path = "~/.config" }), "app/");
    for ([_][]const u8{ ".zshrc", "~/.zshrc", "~/.config/app/x.conf", "~/.config/gh/hosts.yml", "~/notes/id.pem", "notes/../.zshrc", "" }) |p| {
        const s = try h.do("read_file", .{ .path = p });
        for ([_][]const u8{ "SECRETISH", "KEY" }) |x| try hasNot(s, x);
    }
    try testing.expectEqual(@as(usize, 0), h.asked);
}

test "ground: the first screen's line, and what the model is told of the place" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    var b: [400]u8 = undefined;
    const l = h.g.line(&b);
    try has(l, "your home folder with 2 projects in it: ");
    try has(l, "site");
    const s = try coder.systemOn(h.ar.allocator(), &h.g, h.home, true, true);
    try has(s, "~/utils");
    try has(s, "That is no project of its own.");
    try has(s, "the user's home folder");
    try hasNot(s, "The project is");
    h.g.stand.below = &.{ .{ .path = "a" }, .{ .path = "b" }, .{ .path = "c" }, .{ .path = "d" }, .{ .path = "e" }, .{ .path = "f" } };
    h.g.stand.more = 3;
    try testing.expectEqualStrings("your home folder with 9 projects in it: a, b, c, d, e, ...", h.g.line(&b));
    h.g.stand.below = &.{};
    h.g.stand.more = 0;
    try testing.expectEqualStrings("your home folder", h.g.line(&b));
}

test "ground: a search wants a folder, says which projects there are, and leaves keys out" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    for ([_]?[]const u8{ null, "~", ".", "/" }) |p| {
        const s = try h.do("search", .{ .pattern = "needle", .path = p });
        try has(s, "~/utils");
        try has(s, "~/site");
        try hasNot(s, "needle two");
    }
    const s = try h.do("search", .{ .pattern = "needle", .path = "~/notes" });
    try has(s, "~/notes/n.txt\n1: needle two");
    try hasNot(s, "KEY");
    try has(try h.do("search", .{ .pattern = "needle", .path = "notes", .around = 2 }), "In ~/notes:");
    try has(try h.do("search", .{ .glob = "*.txt", .path = "~/site" }), "~/site/src/a.txt");
    try has(try h.do("search", .{ .pattern = "needle", .path = "~/site/src/a.txt" }), "needle one");
    try hasNot(try h.do("search", .{ .pattern = "SECRETISH", .path = "~/.config" }), "x.conf");
}

test "ground: cd to a project makes it the one that is worked in, with its rules, and cd leads back" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    if (h.k.cache == null) return error.SkipZigTest;
    try h.says("tidy up my utils repo");
    var s = try h.to("utils", " && ls && touch made.txt");
    try has(s, "zshrc");
    try has(s, "You are in the project ~/utils now");
    try has(s, "Utils rule: be kind.");
    try has(try h.do("run_command", .{ .command = "ls" }), "made.txt");
    s = try h.do("edit_file", .{ .path = "zshrc", .old = "a=b", .new = "a=c" });
    try has(s, "Changed zshrc");
    try hasNot(s, "Utils rule"); // once
    try has(try h.do("search", .{ .pattern = "a=c" }), "zshrc\n1: alias a=c");
    // from in there: a file elsewhere, and one said as from the home
    try has(try h.do("read_file", .{ .path = "~/notes/n.txt" }), "needle two");
    try has(try h.do("read_file", .{ .path = "utils/zshrc" }), "alias a=c");
    try has(try h.to("notes", " && cat n.txt"), "needle two");
    try testing.expect(h.g.now != null);
    try has(try h.to("", ""), "You are in ~ again");
    try testing.expect(h.g.now == null);
    try testing.expectEqual(@as(usize, 0), h.asked); // she named it
    // what was changed there is in that project's /undo, nothing in the home's
    try testing.expectEqual(@as(usize, 0), h.k.project.undo.steps.items.len);
    try testing.expectEqual(@as(usize, 2), h.g.rooms.items[0].project.undo.steps.items.len);
}

test "ground: a project the user did not name is looked at freely, and changed after one yes" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    if (h.k.cache == null) return error.SkipZigTest;
    try h.says("make it nicer");
    try has(try h.to("site", " && cat src/a.txt"), "needle one");
    try testing.expectEqual(@as(usize, 0), h.asked);
    try has(try h.do("write_file", .{ .path = "new.txt", .content = "x" }), "The user said no");
    try has(try h.do("run_command", .{ .command = "touch new.txt" }), "The user said no");
    try testing.expectError(error.FileNotFound, h.tmp.dir.access(io, "h/site/new.txt", .{}));
    try testing.expectEqual(@as(usize, 2), h.asked);
    try has(h.diffs.items[0], "Work in ~/site");
    h.answers = &.{"allow"};
    _ = try h.do("run_command", .{ .command = "touch new.txt" });
    try has(try h.do("write_file", .{ .path = "~/site/other.txt", .content = "x" }), "Created other.txt");
    _ = try h.to("", "");
    try has(try h.do("write_file", .{ .path = "site/third.txt", .content = "x" }), "Created ~/site/third.txt");
    try h.tmp.dir.access(io, "h/site/new.txt", .{});
    try h.tmp.dir.access(io, "h/site/other.txt", .{});
    try testing.expectEqual(@as(usize, 3), h.asked);
}

test "ground: commands in the home see what they name, and change nothing" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    if (h.k.cache == null) return error.SkipZigTest;
    try has(try h.do("run_command", .{ .command = "ls" }), "notes");
    try has(try h.do("run_command", .{ .command = "cat notes/n.txt" }), "needle two");
    // not only reading: in the sandbox, where the home is empty but for what is named
    const s = try h.do("run_command", .{ .command = "python3 -c 'import os; print(sorted(os.listdir(\".\")), open(\"notes/n.txt\").read())' notes; cat notes/id.pem .zshrc; touch notes/new; echo x > out.txt" });
    try has(s, "['notes']");
    try has(s, "needle two");
    for ([_][]const u8{ "SECRETISH", "KEY" }) |x| try hasNot(s, x);
    for ([_][]const u8{ "h/notes/new", "h/out.txt" }) |p| try testing.expectError(error.FileNotFound, h.tmp.dir.access(io, p, .{}));
    try testing.expectEqual(@as(usize, 0), h.asked);
    try has(try h.do("write_file", .{ .path = "~/notes/new.txt", .content = "x" }), "is in no project");
}

test "ground: what the rules say of commands for the whole home, and of its logins" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    const a = h.ar.allocator();
    const T = struct { []const u8, std.meta.Tag(rules.Verdict) };
    for ([_]T{
        .{ "ls", .run },
        .{ "cat notes/n.txt", .run },
        .{ "rg needle notes", .run },
        .{ "rg SECRETISH", .ask },
        .{ "grep -rn SECRETISH", .ask },
        .{ "grep -r SECRETISH .", .ask },
        .{ "cat .zshrc", .judge },
        .{ "cat .config/gh/hosts.yml", .ask },
        .{ "cat ~/.config/gh/hosts.yml", .ask },
        .{ "touch .zshrc", .ask },
        .{ "tar cf x.tar ~", .ask },
        .{ "rm -r notes", .ask },
    }) |t| {
        const v = (try rules.outside(a, &h.k.where(false), t[0])).v; // (a verdict: nothing is started)
        errdefer std.debug.print("{s}: {s}\n", .{ t[0], @tagName(v) });
        try testing.expectEqual(t[1], std.meta.activeTag(v));
    }
}

test "ground: a .git that appears in the home while a command runs there stays" {
    var h: House = undefined;
    try h.init();
    defer h.deinit();
    if (h.k.cache == null) return error.SkipZigTest;
    const shell = @import("../../tools/shell.zig");
    const T = struct {
        fn make(d: std.Io.Dir) void {
            std.Io.sleep(io, .fromMilliseconds(150), .awake) catch {};
            d.createDirPath(io, "h/.git/hooks") catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, T.make, .{h.tmp.dir});
    const r = try shell.run(h.ar.allocator(), io, .{ .root = h.home, .ground = true, .command = "sleep 0.5; echo done", .cache = h.k.cache.? });
    t.join();
    try has(r.text, "done");
    try h.tmp.dir.access(io, "h/.git/hooks", .{});
}
