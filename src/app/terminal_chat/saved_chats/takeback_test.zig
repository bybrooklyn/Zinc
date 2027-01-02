//! /undo and /redo against a scripted server (coder_test.zig), with real commands.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const win = @import("builtin").os.tag == .windows;
const t_ = @import("../coding/coder_test.zig");
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Project = @import("../../../agent_tools/files/project.zig").Project;
const saved = @import("saved.zig");
const calls = t_.calls;
const says = t_.says;
const has = t_.has;
const testing = std.testing;
const io = testing.io;

/// The rig with a store and a place for the undo outside the project.
pub const Rig = struct {
    g: t_.Rig,
    out: std.testing.TmpDir,
    store: Store,

    pub fn init(r: *Rig, replies: []const []const u8) !void {
        if (win) return error.SkipZigTest;
        try r.g.init(replies);
        const g = &r.g;
        r.out = testing.tmpDir(.{});
        const a = g.ar.allocator();
        const top = try r.out.dir.realPathFileAlloc(io, ".", a);
        r.store = .{ .io = io, .dir = try std.fs.path.join(a, &.{ top, "conversations" }) };
        g.c.store = &r.store;
        g.k.project.undo.base = try std.fs.path.join(a, &.{ top, "undo" });
        g.k.mode = .auto;
        if (linux and @import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) == null) g.k.cache = try std.fs.path.join(a, &.{ top, "home" });
    }

    pub fn deinit(r: *Rig) void {
        r.g.deinit();
        r.out.cleanup();
    }

    fn said(r: *Rig) []const u8 {
        return r.g.out.written();
    }

    fn sh(r: *Rig, cmd: []const u8) !void {
        const x = try std.process.run(r.g.ar.allocator(), io, .{ .argv = &.{ "bash", "-ec", cmd }, .cwd = .{ .dir = r.g.tmp.dir } });
        try testing.expect(x.term.success());
    }

    fn msgs(r: *Rig) usize {
        return r.g.c.convo.msgs.items.len;
    }

    /// The chat ends and another process goes on with it.
    pub fn again(r: *Rig) !void {
        const g = &r.g;
        const a = g.ar.allocator();
        const id = try a.dupe(u8, g.c.conv_id.?);
        const base = g.k.project.undo.base;
        const pen = g.k.project.undo.pen;
        const root = try a.dupe(u8, g.k.project.root);
        g.c.newConversation();
        try g.c.convo.clear();
        g.k.project.free();
        g.k.project = try Project.onHeap(testing.allocator, io, root);
        g.k.project.undo.base = base;
        g.k.project.undo.pen = pen;
        try saved.resumeFrom(&g.c, id);
    }
};

const run = struct {
    fn f(comptime cmd: []const u8) []const u8 {
        return calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ cmd ++ "\\\"}" }});
    }
}.f;
const write = struct {
    fn f(comptime path: []const u8, comptime text: []const u8) []const u8 {
        return calls(&.{.{ "write_file", "{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"" ++ text ++ "\\\"}" }});
    }
}.f;

fn needsSandbox(r: *const Rig) !void {
    if (r.g.k.cache == null) return error.SkipZigTest;
}

test "takeback: in the home folder /undo reaches the projects below, after a restart too" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("utils/a", "1"), says("one"), comptime write("utils/a", "2"), comptime write("site/b", "3"), says("two") });
    defer r.deinit();
    if (!linux) return error.SkipZigTest;
    const g = &r.g;
    const a = g.ar.allocator();
    try r.sh("mkdir -p utils/.git site/.git");
    const near = @import("../permissions/near.zig");
    const Ground = @import("../permissions/ground.zig").Ground;
    const root = try a.dupe(u8, g.k.project.root);
    var ground: Ground = .init(testing.allocator, root, try near.look(a, io, root, root));
    g.k.home = root;
    g.k.ground = &ground;
    try g.c.send("write into utils");
    try g.c.send("and into my utils and the site");
    try testing.expectEqualStrings("2", try g.file("utils/a"));
    try testing.expectEqualStrings("3", try g.file("site/b"));
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "Put back: ~/utils/a\n");
    try has(r.said(), "Removed: ~/site/b\n");
    try testing.expectEqualStrings("1", try g.file("utils/a"));
    try testing.expectError(error.FileNotFound, g.file("site/b"));
    try testing.expect(try g.c.line("/redo"));
    try has(r.said(), "Changed again: ~/utils/a\n");
    try testing.expectEqualStrings("2", try g.file("utils/a"));
    // another process goes on with it, and knows of no room yet
    ground.deinit();
    ground = .init(testing.allocator, root, try near.look(a, io, root, root));
    try r.again();
    try testing.expectEqual(@as(usize, 2), ground.rooms.items.len);
    const from = r.said().len;
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("utils/a"));
    try testing.expectError(error.FileNotFound, g.file("site/b"));
    try testing.expect(std.mem.indexOf(u8, r.said()[from..], "stays") == null);
}

test "takeback: twice goes back two exchanges, and /redo comes forward again" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime run("echo 2 > a; echo n > b"), says("two") });
    defer r.deinit();
    try needsSandbox(&r);
    const g = &r.g;
    try g.c.send("make a");
    try g.c.send("change a\nand more");
    try testing.expectEqualStrings("2\n", try g.file("a"));
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "Took back: \"change a\"\nPut back: a\nRemoved: b\n");
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expectEqual(@as(usize, 4), r.msgs());
    try testing.expect(try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("a"));
    try testing.expectEqual(@as(usize, 0), r.msgs());
    try testing.expect(try g.c.line("/redo") and try g.c.line("/redo"));
    try has(r.said(), "Brought back: \"change a\"\nChanged again: a, b\n");
    try testing.expectEqualStrings("2\n", try g.file("a"));
    try testing.expectEqual(@as(usize, 8), r.msgs());
    try testing.expect(try g.c.line("/redo"));
    try has(r.said(), "Nothing to redo.");
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "takeback: after a restart too, and only this user can read what is kept" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "new"), says("one"), comptime run("rm b"), says("two") });
    defer r.deinit();
    try needsSandbox(&r);
    const g = &r.g;
    try r.sh("echo old > a; echo keep > b");
    _ = try g.k.project.read(g.ar.allocator(), "a", 1, 100);
    g.k.mode = .manual; // `rm` of an old file asks
    g.answers = &.{ "y", "y" };
    try g.c.send("one");
    try g.c.send("two");
    try r.again();
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("keep\n", try g.file("b"));
    try testing.expectEqualStrings("new", try g.file("a"));
    try r.again();
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("old\n", try g.file("a"));
    if (win) return;
    const p = try std.fmt.allocPrint(g.ar.allocator(), "undo/{s}/pack", .{g.c.conv_id.?});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try r.out.dir.statFile(io, p, .{})).permissions.toMode() & 0o777)));
}

test "takeback: /clear is undone, then the exchange before it" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), says("other") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("make a");
    try testing.expect(try g.c.line("/clear"));
    try testing.expectEqual(@as(usize, 0), r.msgs());
    try g.c.send("something else");
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    try has(r.said(), "The last chat is back: 2 messages.");
    try testing.expectEqualStrings("Created a, 1 line.", g.c.convo.msgs.items[2].content); // with what the tools said
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expect(try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("a"));
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "Nothing to undo.");
}

const account = "a holds 1 and b holds 2; what is left is to write c and then to say so in a line.";
const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000

test "takeback: a conversation cut in the middle of an exchange: all of the exchange goes, then the one before" {
    for ([_]bool{ false, true }) |restart| {
        var r: Rig = undefined;
        try r.init(&.{ comptime write("a", "1"), says("one"), full ++ comptime write("b", "2"), says(account), comptime write("c", "3"), says("done") });
        defer r.deinit();
        const g = &r.g;
        try g.c.send("make a");
        g.r.n_ctx = 1000;
        try g.c.send("make b and c");
        try has(r.said(), "Shortened: ");
        try testing.expectEqualStrings("3", try g.file("c"));
        if (restart) try r.again();
        try testing.expect(try g.c.line("/undo"));
        for ([_][]const u8{ "b", "c" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
        try testing.expectEqualStrings("1", try g.file("a"));
        if (restart) try r.again();
        try testing.expect(try g.c.line("/undo"));
        try testing.expectError(error.FileNotFound, g.file("a"));
        try testing.expectEqual(@as(usize, 0), r.msgs());
    }
}

test "takeback: what stays is named: a commit, a push, a command outside, what git ignores" {
    var r: Rig = undefined;
    try r.init(&.{
        comptime run("echo 2 > a; echo x > .env; mkdir hid; echo x > hid/x; mkdir -p zig-out; echo o > zig-out/o; git commit -qam 'Say two'"),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"git push -q\\\",\\\"outside\\\":true}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"touch ../made-by-test && rm ../made-by-test\\\",\\\"outside\\\":true}" }}),
        says("ok"),
    });
    defer r.deinit();
    try needsSandbox(&r);
    const g = &r.g;
    try r.sh("git init -q -b main; git config user.name t; git config commit.gpgsign false; git config user.email t@t; echo 1 > a; printf '.env\\nhid/\\n' > .gitignore; git add -A; git commit -qm a");
    try r.sh(try std.fmt.allocPrint(g.ar.allocator(), "git init -q --bare '{s}/../far'; git remote add origin '{s}/../far'; git push -qu origin main", .{ r.store.dir, r.store.dir }));
    g.k.mode = .manual; // else the push goes to the judge
    g.answers = &.{ "y", "y", "y" };
    try g.c.send("go");
    try testing.expect(try g.c.line("/undo"));
    errdefer std.debug.print("{s}\n", .{r.said()});
    try testing.expectEqualStrings("1\n", try g.file("a"));
    for ([_][]const u8{ "Put back: a\n", "Removed: .env\n", "git ignores it and no copy is kept: hid/\n", "a build makes it again: zig-out/\n", "It also committed ", " \"Say two\"; that stays.\n", "It also pushed to origin; that stays.\n", "What touch ../made-by-test && rm ../made-by-test did outside the project stays." }) |w| try has(r.said(), w);
    try testing.expect(std.mem.indexOf(u8, r.said(), "What git") == null);
}

test "takeback: /undo puts the typed message back in the line, with the files as they were" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("a", "2"), says("two") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("make a");
    try g.c.send("change it\nplease");
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("change it\nplease", g.c.refill.?); // to be changed and sent again
    try testing.expectEqual(@as(usize, 4), r.msgs()); // the exchange is out of the chat: the model forgets it
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("make a", g.c.refill.?);
    try testing.expectEqual(@as(usize, 0), r.msgs());
    try testing.expectError(error.FileNotFound, g.file("a"));
    g.c.failed = .{ .held = "never sent" }; // a hook held it: it never reached the chat
    try testing.expect(try g.c.line("/undo"));
    try testing.expectEqualStrings("never sent", g.c.refill.?);
}

test "takeback: edits made since the turn are the user's and stay; what the turn made goes" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "model-a"), comptime write("made/f", "turn"), comptime write("c", "model-c"), says("ok") });
    defer r.deinit();
    const g = &r.g;
    const a = g.ar.allocator();
    try r.sh("echo old-a > a; echo old-c > c");
    _ = try g.k.project.read(a, "a", 1, 100);
    _ = try g.k.project.read(a, "c", 1, 100);
    try g.c.send("make it");
    try r.sh("printf 'mine-a' > a; printf 'mine-c' > c; echo mine > made/mine; echo brand > newfile"); // the user's own, meanwhile
    try testing.expect(try g.c.line("/undo"));
    errdefer std.debug.print("{s}\n", .{r.said()});
    try has(r.said(), "Left alone, changed since by somebody else: a, c");
    try testing.expectEqualStrings("mine-a", try g.file("a"));
    try testing.expectEqualStrings("mine-c", try g.file("c"));
    try testing.expectError(error.FileNotFound, g.file("made/f")); // the turn's file goes
    try testing.expectEqualStrings("mine\n", try g.file("made/mine")); // the user's, in the turn's folder, stays
    try testing.expectEqualStrings("brand\n", try g.file("newfile"));
    try testing.expectEqualStrings("make it", g.c.refill.?);
}

test "takeback: what a --whole-machine command did stays, and /undo says so plainly" {
    if (!linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), comptime run("cp src.txt whole-in.txt"), says("ok") });
    defer r.deinit();
    const g = &r.g;
    g.k.whole = true;
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{r.store.dir});
    try r.sh("echo seed > src.txt");
    try g.c.send("go whole");
    try testing.expectEqualStrings("seed\n", try g.file("whole-in.txt"));
    try testing.expect(try g.c.line("/undo"));
    errdefer std.debug.print("{s}\n", .{r.said()});
    try has(r.said(), "What cp src.txt whole-in.txt did outside the project stays.");
    try testing.expectError(error.FileNotFound, g.file("a")); // what the tools did in the project goes back
    try testing.expectEqualStrings("seed\n", try g.file("whole-in.txt")); // what the command did on this machine stays
    try testing.expectEqualStrings("go whole", g.c.refill.?);
}

test "takeback: /retry starts from the files as they were" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("b", "2"), says("two") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("make it");
    try testing.expect(try g.c.line("/retry"));
    try testing.expectError(error.FileNotFound, g.file("a"));
    try testing.expectEqualStrings("2", try g.file("b"));
    try testing.expectEqual(@as(usize, 4), r.msgs());
    try testing.expect(try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("b"));
}

test "takeback: an account that is gone, or open in another chat, is said, not passed over" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("a", "2"), says("two") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("one");
    try g.c.send("two");
    const id = try g.ar.allocator().dupe(u8, g.c.conv_id.?);
    const dir = try std.fs.path.join(g.ar.allocator(), &.{ g.k.project.undo.base, id });
    var other = try Project.open(testing.allocator, io, g.k.project.root); // the other chat
    defer other.deinit();
    other.undo.base = g.k.project.undo.base;
    g.k.project.undo.leave();
    try other.undo.open(id);
    try r.again();
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "open in another terminal");
    try testing.expectEqualStrings("2", try g.file("a"));
    other.undo.leave();
    try std.Io.Dir.cwd().deleteTree(io, dir);
    try r.again();
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "kept for 14 days");
}

test "takeback: /clear twice, and a chat undone to nothing before it" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("b", "1"), says("two"), comptime write("c", "1"), says("three") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("make a");
    try testing.expect(try g.c.line("/clear"));
    try g.c.send("make b");
    try testing.expect(try g.c.line("/undo") and try g.c.line("/clear") and try g.c.line("/clear"));
    try g.c.send("make c"); // its account is its own
    try r.again();
    try testing.expect(try g.c.line("/undo"));
    for ([_][]const u8{ "b", "c" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "The last chat is back: 2 messages.");
    try testing.expect(try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("a"));
}

test "takeback: Auto deletes without a question what /undo brings back, and asks for the rest" {
    var r: Rig = undefined;
    try r.init(&.{ comptime run("rm old.txt .env"), says("ok"), comptime run("rm -r hid"), says("no") });
    defer r.deinit();
    try needsSandbox(&r);
    const g = &r.g;
    try r.sh("git init -q -b main; git config user.name t; git config commit.gpgsign false; git config user.email t@t; printf '.env\\nhid/\\n' > .gitignore; echo 1 > old.txt; echo K > .env; mkdir hid; echo 1 > hid/x; sleep 0.1");
    g.k.mode = .auto;
    g.answers = &.{"n"};
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 1), g.answers.len); // nobody was asked
    try testing.expectError(error.FileNotFound, g.file("old.txt"));
    try g.c.send("and the other");
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try testing.expectEqualStrings("1\n", try g.file("hid/x"));
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    errdefer std.debug.print("{s}\n", .{r.said()});
    try testing.expectEqualStrings("1\n", try g.file("old.txt"));
    try testing.expectEqualStrings("K\n", try g.file(".env"));
}

test "takeback: a chat that goes on shows where it was, knows its steps, and takes the next message" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("Wrote a."), says("ok") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("make a");
    const id = try testing.allocator.dupe(u8, g.c.conv_id.?);
    defer testing.allocator.free(id);
    try @import("saved.zig").resumeFrom(&g.c, id);
    g.c.disp.color = true;
    const was = g.out.written().len;
    try @import("replay.zig").all(&g.c);
    const again = g.out.written()[was..];
    for ([_][]const u8{ "make a", "Created", "Wrote a." }) |p| try testing.expect(std.mem.indexOf(u8, again, p) != null);
    try testing.expect(std.mem.indexOf(u8, again, "Created").? < std.mem.indexOf(u8, again, "Wrote a.").?);
    try testing.expect(try g.c.line("go on"));
    const last = g.s.seen.items[g.s.seen.items.len - 1];
    for ([_][]const u8{ "\"tool_calls\"", "Created a, 1 line." }) |p| try has(last, p); // the step is whole (sent.zig)
    try testing.expectEqualStrings("ok", g.c.convo.last().?.content);
    // a chat that has only what is stored: a line for each step
    const dir = g.c.store.?.dir;
    try std.Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(g.ar.allocator(), "{s}/{s}.sent", .{ dir, id }));
    g.c.newConversation();
    try @import("saved.zig").resumeFrom(&g.c, id);
    const m = &g.c.convo.msgs.items[1];
    for ([_][]const u8{ "My steps in this answer", "- write_file: " }) |p| try has(m.sent(), p);
    try testing.expectEqualStrings("Wrote a.", m.content); // what is saved has no list in it
}

test "takeback: what followed from a job that ended goes with the user's message, by its words" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("It runs."), comptime write("b", "2"), says("It is done."), comptime write("c", "3"), says("yes") });
    defer r.deinit();
    const g = &r.g;
    try g.c.send("start the server");
    try g.c.send("[Job 1 ended, exit 0 after 2 s: make. All it printed: read_file /tmp/job-1.txt.]");
    try testing.expect(try g.c.line("/undo"));
    try has(r.said(), "Took back: \"start the server\"");
    for ([_][]const u8{ "a", "b" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
    try testing.expectEqual(@as(usize, 0), r.msgs());
    try testing.expect(try g.c.line("/redo"));
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ "1", "2" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
    try testing.expectEqual(@as(usize, 8), r.msgs());
}

test "takeback: /redo brings back what was undone before Zinc was closed, the files too, until the chat goes on" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("a", "2"), says("two"), says("three") });
    defer r.deinit();
    const g = &r.g;
    var pen: @import("../../../operating_systems/pen.zig").Pen = .{ .gpa = testing.allocator, .io = io }; // as in the program
    r.store.pen = &pen;
    g.k.project.undo.pen = &pen;
    const a = g.ar.allocator();
    try g.c.send("make it 1");
    const one = try g.c.convo.toJson(a);
    try g.c.send("make it 2");
    const two = try g.c.convo.toJson(a);
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    try testing.expectError(error.FileNotFound, g.file("a"));
    pen.rest();
    const file = try std.fmt.allocPrint(a, "conversations/{s}.redo", .{g.c.conv_id.?});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try r.out.dir.statFile(io, file, .{})).permissions.toMode() & 0o777)));
    try r.again();
    try testing.expectEqualStrings("/redo still brings back \"make it 1\".", g.c.returns);
    try testing.expect(try g.c.line("/redo"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expectEqualStrings(one, try g.c.convo.toJson(a));
    try r.again(); // closed between the two
    try testing.expectEqualStrings("/redo still brings back \"make it 2\".", g.c.returns);
    try testing.expect(try g.c.line("/redo") and try g.c.line("/redo"));
    try testing.expectEqualStrings("2", try g.file("a"));
    try testing.expectEqualStrings(two, try g.c.convo.toJson(a));
    try has(r.said(), "Nothing to redo");
    pen.rest();
    try testing.expectError(error.FileNotFound, r.out.dir.access(io, file, .{}));
    try testing.expect(try g.c.line("/undo")); // and it can go again
    try testing.expectEqualStrings("1", try g.file("a"));
    try r.again();
    try g.c.send("go on");
    pen.rest();
    try testing.expectError(error.FileNotFound, r.out.dir.access(io, file, .{}));
    try r.again();
    try testing.expectEqualStrings("", g.c.returns);
    try testing.expect(try g.c.line("/redo"));
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "takeback: /rewind goes back to before a message, which is in the line again, and /redo comes forward" {
    var r: Rig = undefined;
    try r.init(&.{ comptime write("a", "1"), says("one"), comptime write("b", "2"), says("two"), comptime write("c", "3"), says("three") });
    defer r.deinit();
    const g = &r.g;
    const Pick = struct {
        at: usize,
        saw: usize = 0,
        fn f(ctx: *anyopaque, p: *@import("../screen/panel.zig").Panel) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.saw = p.qs[0].choices.len;
            p.cur[0] = s.at;
            p.state = .done;
        }
    };
    var pick: Pick = .{ .at = 1 }; // the newest comes first
    g.c.disp.panel = .{ .ctx = &pick, .f = Pick.f };
    try testing.expect(try g.c.line("/rewind"));
    try has(r.said(), "Nothing to go back to.");
    for ([_][]const u8{ "make a", "make b", "make c" }) |m| try g.c.send(m);
    try testing.expect(try g.c.line("/rewind"));
    try testing.expectEqual(@as(usize, 3), pick.saw);
    try has(r.said(), "Took back: \"make b\" and the message after it");
    try testing.expectEqualStrings("make b", g.c.refill.?);
    try testing.expectEqualStrings("1", try g.file("a"));
    for ([_][]const u8{ "b", "c" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
    try testing.expect(try g.c.line("/redo"));
    try has(r.said(), "Brought back: \"make b\" and the message after it");
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "1", "2", "3" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
}

test "takeback: /diff shows what is different since the chat began, not each step to it" {
    var r: Rig = undefined;
    const edit = struct {
        fn f(comptime old: []const u8, comptime new: []const u8) []const u8 {
            return calls(&.{.{ "edit_file", "{\\\"path\\\":\\\"long.txt\\\",\\\"old\\\":\\\"" ++ old ++ "\\\",\\\"new\\\":\\\"" ++ new ++ "\\\"}" }});
        }
    }.f;
    try r.init(&.{ comptime edit("l2x", "TWO"), comptime edit("l30x", "thirty"), says("x"), comptime edit("TWO", "2"), comptime write("new.txt", "hello"), comptime write("gone.txt", "x"), says("y") });
    defer r.deinit();
    const g = &r.g;
    try r.sh("for i in $(seq 1 40); do echo l${i}x; done > long.txt; echo mine > other.txt");
    try testing.expect(try g.c.line("/diff"));
    try has(r.said(), "No changes since this chat began.");
    try g.c.send("change it");
    try g.c.send("and again");
    try r.sh("rm gone.txt; echo more >> other.txt"); // (the user's own)
    g.out.clearRetainingCapacity();
    try testing.expect(try g.c.line("/diff"));
    try has(r.said(), "Changed long.txt   +2 -2");
    try has(r.said(), "   2 - l2x\n");
    try has(r.said(), "   2 + 2\n");
    try has(r.said(), "  30 + thirty\n");
    try has(r.said(), "Created new.txt   +1\n");
    try has(r.said(), "2 files, +3 -2");
    for ([_][]const u8{ "TWO", "gone.txt", "other.txt", "l15x" }) |no| try testing.expect(std.mem.indexOf(u8, r.said(), no) == null);
    g.out.clearRetainingCapacity();
    try testing.expect(try g.c.line("/diff new"));
    try testing.expect(std.mem.indexOf(u8, r.said(), "long.txt") == null and std.mem.indexOf(u8, r.said(), "+ hello") != null);
}
