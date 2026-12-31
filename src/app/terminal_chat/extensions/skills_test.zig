//! Finding skills, what the model is told of them, and running them in a project chat.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const skills = @import("skills.zig");
const rig = @import("../coding/coder_test.zig");
const dots = @import("../permissions/dots.zig");
const agent_dirs = @import("../../../agent_tools/permissions/agent_dirs.zig");
const testing = std.testing;
const io = testing.io;

/// A home and a repository, each with skills.
const Place = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    root: []const u8 = "",

    fn init(p: *Place) !void {
        p.tmp = testing.tmpDir(.{});
        p.ar = .init(testing.allocator);
        p.root = try p.tmp.dir.realPathFileAlloc(io, ".", p.ar.allocator());
        try p.tmp.dir.createDirPath(io, "repo/.git");
        try p.tmp.dir.createDirPath(io, "home");
    }

    fn deinit(p: *Place) void {
        p.ar.deinit();
        p.tmp.cleanup();
    }

    fn put(p: *Place, path: []const u8, data: []const u8) !void {
        try p.tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try p.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn at(p: *Place, sub: []const u8) ![]const u8 {
        return std.fs.path.join(p.ar.allocator(), &.{ p.root, sub });
    }

    fn find(p: *Place, cwd: []const u8) !skills.Skills {
        return skills.find(p.ar.allocator(), io, try p.at("home"), try p.at(cwd));
    }
};

test "skills: the nearest wins, the project's before the user's; the list has one line of each" {
    if (win) return error.SkipZigTest; // links
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.put("repo/.claude/skills/review/SKILL.md", "---\ndescription: the root's\n---\nroot");
    try p.put("repo/sub/.agents/skills/review/SKILL.md", "---\ndescription: the nearest\n---\nnear");
    try p.put("repo/.zinc/skills/x/SKILL.md", "---\nname: My tool!\ndisable-model-invocation: true\ndescription: by hand\n---\n");
    try p.put("home/.claude/skills/review/SKILL.md", "---\ndescription: the user's\n---\nmine");
    try p.put("home/.claude/skills/help/SKILL.md", "---\ndescription: helps\n---\n");
    try p.put("home/.claude/skills/quiet/SKILL.md", "---\nuser-invocable: false\ndescription: background\n---\n");
    try p.put("home/.claude/skills/.trash/SKILL.md", "gone");
    try p.put("home/.claude/skills/notes.md", "no skill");
    try p.put("home/.claude/skills/empty/README.md", "no skill");
    try p.put("home/dev/linked/SKILL.md", "---\ndescription: by a link\n---\n");
    try p.tmp.dir.symLink(io, "../../dev/linked", "home/.claude/skills/linked", .{});
    try p.tmp.dir.createDirPath(io, "home/.agents/skills");
    try p.tmp.dir.symLink(io, "../../dev/linked", "home/.agents/skills/again", .{}); // the same folder
    try p.tmp.dir.symLink(io, "nowhere", "home/.agents/skills/dead", .{});

    const s = try p.find("repo/sub");
    var names: std.ArrayList(u8) = .empty;
    for (s.all) |k| try names.print(p.ar.allocator(), "{s}{s} ", .{ if (k.project) "+" else "", k.name });
    try testing.expectEqualStrings("+My-tool +review help linked quiet ", names.items);
    try testing.expectEqualStrings("the nearest", s.all[s.find("review").?].about);
    try testing.expect(s.fromProject());
    try rig.has(s.rules, "\n- review: the nearest\n- help: helps\n- linked: by a link\n- quiet: background");
    try testing.expect(std.mem.indexOf(u8, s.rules, "My-tool") == null);
    // "/" offers what the user can run: not a command's name, not the model's own
    try testing.expectEqual(@as(usize, 3), s.menu.len);
    try testing.expectEqualStrings("/My-tool", s.menu[0].name);

    // outside a repository only the user's are left, and in HOME they are not a project's
    try p.put("home/plain/a", "");
    try testing.expect(!(try p.find("home/plain")).fromProject());
    const home = try p.find("home");
    try testing.expect(!home.fromProject());
    try testing.expectEqual(@as(usize, 4), home.all.len);
}

test "skills: a repository's cannot lead out of it" {
    if (win) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.put("secret/SKILL.md", "private");
    try p.put("repo/dev/ok/SKILL.md", "inside");
    try p.tmp.dir.createDirPath(io, "repo/.claude/skills/file");
    try p.tmp.dir.symLink(io, "../../../secret", "repo/.claude/skills/dir", .{});
    try p.tmp.dir.symLink(io, "../../../../secret/SKILL.md", "repo/.claude/skills/file/SKILL.md", .{});
    try p.tmp.dir.symLink(io, "../../dev/ok", "repo/.claude/skills/ok", .{});
    const s = try p.find("repo");
    try testing.expectEqual(@as(usize, 1), s.all.len);
    try testing.expectEqualStrings("ok", s.all[0].name);
}

test "skills: however many and long, the list stays under its cap and whole" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const a = p.ar.allocator();
    const long = "Does a thing that takes many words to say, with every case in which it could be of use, one after the other, and then says all of it again in other words so that nobody can miss when to load it.";
    for (0..20) |i| try p.put(try std.fmt.allocPrint(a, "repo/.claude/skills/skill-number-{d}/SKILL.md", .{i}), "---\ndescription: " ++ long ++ "\n---\n");
    const twenty = try p.find("repo");
    try testing.expect(twenty.rules.len < 3700 and std.mem.count(u8, twenty.rules, "\n- ") == 20);
    try rig.has(twenty.rules, "…\n- ");
    for (20..150) |i| try p.put(try std.fmt.allocPrint(a, "repo/.claude/skills/skill-number-{d}/SKILL.md", .{i}), "---\ndescription: " ++ long ++ "\n---\n");
    const many = try p.find("repo");
    try testing.expectEqual(@as(usize, 150), many.all.len);
    try testing.expect(many.rules.len < 3700 and many.rules.len > 3000 and std.mem.endsWith(u8, many.rules, "…"));
    try testing.expectEqualStrings(many.rules, (try p.find("repo")).rules); // the same bytes each time
}

test "skills: of the user's many only those that fit the project are described, the others are named" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const a = p.ar.allocator();
    const long = "Does a thing for other work that takes many words to say, with every case in which it could be of use, one after the other, and then all of it again.";
    for (0..12) |i| try p.put(try std.fmt.allocPrint(a, "home/.claude/skills/other-{d}/SKILL.md", .{i}), "---\ndescription: " ++ long ++ "\n---\n");
    try p.put("home/.claude/skills/decompile/SKILL.md", "---\ndescription: Take a Godot game apart and read its scenes. Use it when a game was updated.\n---\n");
    try p.put("repo/.claude/skills/ship/SKILL.md", "---\ndescription: how this project ships\n---\n");
    try p.put("repo/README.md", "# Mod\n\nA loader for mods of a Godot game: it adds scenes of its own.\n");
    const s = try p.find("repo");
    try testing.expectEqual(@as(usize, 14), s.all.len);
    try rig.has(s.rules, "\n- ship: how this project ships\n- decompile: Take a Godot game apart and read its scenes. Use it when a game was updated.\nAlso there, mostly for other work: other-0, other-1, other-10, ");
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s.rules, "\n- "));
    // and with hundreds the names have an end too
    for (12..190) |i| try p.put(try std.fmt.allocPrint(a, "home/.claude/skills/other-{d}/SKILL.md", .{i}), "---\ndescription: " ++ long ++ "\n---\n");
    const all = try p.find("repo");
    try testing.expect(all.rules.len < 3700);
}

/// A chat in a repository beside the skills of `p`'s home.
fn start(g: *rig.Rig, p: *Place) !void {
    try g.tmp.dir.createDirPath(io, ".git");
    g.c.skills = try skills.find(p.ar.allocator(), io, try p.at("home"), g.k.project.root);
    g.c.useProject(&g.k, "RULES");
    try g.c.setSystemText("");
}

test "skills: the model loads one, then reads and runs what is in its folder, and nothing else" {
    if (win) return error.SkipZigTest;
    const boxed = @import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) == null;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.put("home/dev/count/SKILL.md", "---\nname: count\ndescription: counts lines\n---\nRead notes.md. $ARGUMENTS");
    try p.put("home/dev/count/notes.md", "the notes\n");
    try p.put("home/dev/count/c.sh", "echo counted; echo x >> \"$0\"");
    try p.put("home/dev/other/SKILL.md", "---\ndisable-model-invocation: true\n---\nx");
    try p.put("home/secret", "private");
    try p.tmp.dir.createDirPath(io, "home/.claude/skills");
    for ([_][]const u8{ "count", "other" }) |n| {
        var b: [2][64]u8 = undefined;
        try p.tmp.dir.symLink(io, try std.fmt.bufPrint(&b[0], "../../dev/{s}", .{n}), try std.fmt.bufPrint(&b[1], "home/.claude/skills/{s}", .{n}), .{});
    }
    try p.tmp.dir.symLink(io, "../../secret", "home/dev/count/leak", .{});
    const dir = try p.at("home/dev/count");
    const a = p.ar.allocator();
    const read = "{\\\"path\\\":\\\"";
    const steps = comptime rig.calls(&.{
        .{ "read_file", read ++ "@/notes.md\\\"}" }, // not loaded yet
        .{ "skill", "{\\\"name\\\":\\\"nope\\\"}" },
        .{ "skill", "{\\\"name\\\":\\\"other\\\"}" },
        .{ "skill", "{\\\"name\\\":\\\"count\\\"}" },
        .{ "read_file", read ++ "@/notes.md\\\"}" },
        .{ "read_file", read ++ "~/.claude/skills/count/notes.md\\\",\\\"limit\\\":1}" },
        .{ "read_file", read ++ "@/../../secret\\\"}" },
        .{ "read_file", read ++ "@/leak\\\"}" },
        .{ "write_file", read ++ "@/notes.md\\\",\\\"content\\\":\\\"x\\\"}" },
        .{ "run_command", "{\\\"command\\\":\\\"sh @/c.sh; ls @/../..\\\"}" },
    });
    var g: rig.Rig = undefined;
    try g.init(&.{ try std.mem.replaceOwned(u8, a, steps, "@", dir), rig.says("ok") });
    defer g.deinit();
    if (boxed) g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.k.mode = .auto;
    g.k.home = try p.at("home"); // the folder over it all is no ordinary one
    try start(&g, &p);
    try g.c.send("count");
    const first = g.s.seen.items[0];
    for ([_][]const u8{ "\"name\":\"skill\"", "\\n- count: counts lines" }) |x| try rig.has(first, x);
    const V = struct { messages: []struct { role: []const u8, content: []const u8 = "" } };
    const got = (try std.json.parseFromSliceLeaky(V, a, g.s.seen.items[1], .{ .ignore_unknown_fields = true })).messages;
    const want = [_][]const u8{
        "which is not loaded in this chat", "there is no skill of that name",
        "only the user can run that one",   "Read notes.md. ",
        "notes.md, 1 line:\nthe notes\n",   "notes.md, 1 line:\nthe notes\n",
        "read_file",                        "leak",
        "write", if (boxed) "counted\n" else if (@import("builtin").os.tag == .macos) "there are no commands" else "no sandbox", // (`boxed` asks for bwrap)
    };
    const results = got[got.len - want.len ..];
    for (results, want, 0..) |r, w, i| if (i != 6 and i != 8) try rig.has(r.content, w);
    try rig.has(results[3].content, try std.fmt.allocPrint(a, "from {s}. The files it names", .{dir}));
    for (results) |r| try testing.expect(std.mem.indexOf(u8, r.content, "private") == null);
    if (boxed) try testing.expect(std.mem.indexOf(u8, results[9].content, "secret") == null); // only that folder is there
    // read-only for the file tools and the script alike
    try testing.expectEqualStrings("the notes\n", try p.tmp.dir.readFileAlloc(io, "home/dev/count/notes.md", a, .limited(100)));
    try testing.expectEqualStrings("echo counted; echo x >> \"$0\"", try p.tmp.dir.readFileAlloc(io, "home/dev/count/c.sh", a, .limited(100)));
    try rig.has(g.out.written(), "Read 5 files, loaded 3 skills, tried 1 change, ");
    // another chat has not seen it
    _ = try g.c.run(.clear);
    try testing.expect(!g.c.skills.open[g.c.skills.find("count").?]);
}

test "skills: /name arguments sends the typed line and the text; commands come first" {
    if (win) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.put("home/.claude/skills/fix/SKILL.md", "---\ndisable-model-invocation: true\n---\nFix $0, then $1.");
    try p.put("home/.claude/skills/clear/SKILL.md", "Not run.");
    try p.put("home/.claude/skills/quiet/SKILL.md", "---\nuser-invocable: false\n---\nx");
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.says("ok"), rig.says("ok") });
    defer g.deinit();
    try start(&g, &p);
    var store: @import("../../../server/chat_history/conv_store.zig").Store = .{ .io = io, .dir = try p.at("store") };
    g.c.store = &store;
    try testing.expect(try g.c.line("/fix \"a b\" c"));
    var v = try store.load(testing.allocator, g.c.conv_id.?);
    defer v.deinit();
    try testing.expectEqualStrings("/fix \"a b\" c", v.title);
    try rig.has(g.s.seen.items[0], "/fix \\\"a b\\\" c\\n\\n[The skill, as it is written]\\nThe skill \\\"fix\\\", from ");
    try rig.has(g.s.seen.items[0], "Fix a b, then c.");
    try testing.expect(try g.c.line("/clear"));
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
    for ([_][]const u8{ "/quiet", "/nope", "/fixx" }) |l| _ = try g.c.line(l);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, g.out.written(), "No /"));
    try rig.has(g.out.written(), "No /fixx. Did you mean /fix?");
    _ = try g.c.line("/skills");
    for ([_][]const u8{ "/fix, yours, only you can run it: Fix $0, then $1.", "the name is a command's here", "/quiet, yours, only the model can load it: x" }) |x| try rig.has(g.out.written(), x);
    _ = try g.c.line("//fix it"); // a message that starts with a slash
    try testing.expectEqualStrings("/fix it", g.c.convo.msgs.items[0].content);
}

test "skills: one that is named in the middle of a message goes along, once, and a path, a pasted text or a command names none" {
    if (win) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.put("home/.claude/skills/tdd/SKILL.md", "---\ndescription: tests first\nargument-hint: [what]  # free\n---\nWrite the test first.");
    try p.put("home/.claude/skills/fix/SKILL.md", "Fix this: $ARGUMENTS");
    try p.put("home/.claude/skills/quiet/SKILL.md", "---\nuser-invocable: false\n---\nnot yours");
    var g: rig.Rig = undefined;
    const one = comptime rig.says("done");
    try g.init(&.{ one, one, one, one });
    defer g.deinit();
    g.c.skills = try p.find("repo");
    try testing.expectEqualStrings("[what]", g.c.skills.menu[1].hint);
    g.c.names_skills = true;
    const ask = "the cart is off, use /tdd and /fix, /tdd!";
    try testing.expect(try g.c.line(ask));
    const m = g.c.convo.msgs.items[0];
    try testing.expectEqualStrings(ask, m.request());
    try testing.expectEqualStrings(ask, m.said());
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, m.content, "Write the test first."));
    try rig.has(m.content, "Fix this: the cart is off, use /tdd and , /tdd!");
    try testing.expect(std.mem.indexOf(u8, m.content, "ARGUMENTS: ") == null); // the message stands over it
    const pasted = "a log: /tdd failed";
    try g.c.pasted.note(testing.allocator, &.{pasted});
    for ([_][]const u8{ "look into /tdd/x and and/tdd and /home /quiet /diff", "why? " ++ pasted }) |l| {
        try testing.expect(try g.c.line(l));
        try testing.expectEqualStrings(l, g.c.convo.msgs.items[g.c.convo.msgs.items.len - 2].content);
    }
    g.c.names_skills = false; // a script's message is taken as it is
    try testing.expect(try g.c.line("now with /tdd"));
    try testing.expectEqualStrings("now with /tdd", g.c.convo.msgs.items[g.c.convo.msgs.items.len - 2].content);
}

test "skills: every place they are loaded from is one that the guards hold shut" {
    for (skills.places) |p| {
        const f = try std.mem.concat(testing.allocator, u8, &.{ "/h/", p, "/x/SKILL.md" });
        defer testing.allocator.free(f);
        errdefer std.debug.print("unguarded: {s}\n", .{p});
        const top = std.mem.sliceTo(p, '/'); // the sandbox shuts these, and dots.zig never covers them
        for (agent_dirs.names) |n| {
            if (std.mem.eql(u8, n, top)) break;
        } else return error.TestUnexpectedResult;
        try testing.expect(agent_dirs.of(f)); // rules_auto.zig and coder.zig
        try testing.expectEqual(dots.Own.words, dots.own("/h", f));
        try testing.expectEqual(dots.Kind.no, dots.kindOf("/h", f));
    }
}

test "skills: write_file and edit_file ask before they change what is loaded, by any way there" {
    if (win) return error.SkipZigTest; // links
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const write = struct {
        fn f(comptime path: []const u8) [2][]const u8 {
            return .{ "write_file", "{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"x\\\"}" };
        }
    }.f;
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime rig.calls(&.{
        write(".agents/skills/x/SKILL.md"), write(".Claude/skills/y/SKILL.md"), write("sub/.zinc/skills/z/SKILL.md"),
        write("mine/w/SKILL.md"),           write("docs/sk/v/SKILL.md"),        .{ "edit_file", "{\\\"path\\\":\\\"notes/per/SKILL.md\\\",\\\"old\\\":\\\"as it was\\\",\\\"new\\\":\\\"x\\\"}" },
        write("plain.txt"),
    }), rig.says("done") });
    defer g.deinit();
    for ([_][]const u8{ ".agents/skills", ".claude", ".zinc/skills", "docs/sk", "notes/per" }) |d| try g.tmp.dir.createDirPath(io, d);
    try g.tmp.dir.writeFile(io, .{ .sub_path = "notes/per/SKILL.md", .data = "as it was" });
    try g.tmp.dir.symLink(io, ".agents/skills", "mine", .{});
    try g.tmp.dir.symLink(io, "../docs/sk", ".claude/skills", .{ .is_directory = true });
    try g.tmp.dir.symLink(io, "../../notes/per", ".zinc/skills/per", .{ .is_directory = true });
    try start(&g, &p);
    g.k.mode = .auto;
    g.answers = &.{ "n", "n", "n", "n", "n", "n" };
    try g.c.send("go");
    for ([_][]const u8{ ".agents/skills/x/SKILL.md", ".Claude/skills/y/SKILL.md", "sub/.zinc/skills/z/SKILL.md", ".agents/skills/w/SKILL.md", "docs/sk/v/SKILL.md" }) |f| {
        errdefer std.debug.print("written without a yes: {s}\n", .{f});
        try testing.expectError(error.FileNotFound, g.tmp.dir.access(io, f, .{}));
    }
    try testing.expectEqualStrings("as it was", try g.file("notes/per/SKILL.md"));
    try testing.expectEqualStrings("x", try g.file("plain.txt")); // no question for this one
    try testing.expectEqual(@as(usize, 0), g.answers.len);
}
