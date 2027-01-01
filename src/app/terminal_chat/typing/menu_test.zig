//! Tests of menu.zig.
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const Editor = @import("editor.zig").Editor;
const menu = @import("menu.zig");
const shown = menu.shown;
const Menu = menu.Menu;

const T = struct {
    fn names(m: *Menu, line: []const u8, buf: *[256]u8) []const u8 {
        m.follow(line, line.len);
        var n: usize = 0;
        for (m.rows()) |r| {
            const s = std.fmt.bufPrint(buf[n..], "{s}{s} ", .{ if (r.on) ">" else "", r.name }) catch break;
            n += s.len;
        }
        return std.mem.trimEnd(u8, buf[0..n], " ");
    }
};

test "a slash shows the common commands, letters the nearest, values after a command" {
    const a = std.testing.allocator;
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    var b: [256]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/", &b), ">/plan /undo "));
    try std.testing.expectEqual(@as(usize, shown + 1), m.rows().len); // and where in the list they are
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/th", &b), ">/think"));
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/rsme", &b), ">/resume")); // letters in order
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/tokens", &b), "/usage")); // by what it does: shown, not chosen
    try std.testing.expect(std.mem.indexOf(u8, T.names(&m, "/", &b), cmds.jobs) == null and m.hits.items.len == cmds.list.len + cmds.tasks.len - 1);
    m.jobs = true; // one runs now
    _ = T.names(&m, "", &b);
    _ = T.names(&m, "/", &b);
    try std.testing.expectEqual(cmds.list.len + cmds.tasks.len, m.hits.items.len);
    try std.testing.expectEqualStrings(">/history", T.names(&m, "/histo", &b)); // another name: once it is begun
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "?", &b), "Enter Shift+Enter ") and !m.marked() and m.rows().len == cmds.keys.len);
    try std.testing.expectEqualStrings(">high hide xhigh", T.names(&m, "/think hi", &b));
    for ([_][]const u8{ "", "hello", "//x", "/home/me/a.py", "/zzzz", "/think high", "a /x" }) |l| try std.testing.expectEqualStrings("", T.names(&m, l, &b));
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/think ", &b), "auto off ") and !m.marked()); // nothing is typed of it: Enter is for the line
    try std.testing.expectEqualStrings(">/think", T.names(&m, "/thnik", &b)); // a slip
    try std.testing.expectEqualStrings("", m.ghost());
    _ = T.names(&m, "/think xh", &b);
    try std.testing.expectEqualStrings("igh", m.ghost());
}

test "the arrows choose, Esc shuts, and the chosen one lands in the line" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    try ed.setLine("/");
    m.follow(ed.line(), ed.cur);
    m.move(1);
    m.follow(ed.line(), ed.cur); // nothing typed: the choice stays
    try std.testing.expect(m.choose(3) and std.mem.eql(u8, m.rows()[3].name, "/resume") and m.rows()[3].on and !m.choose(shown));
    try std.testing.expect(m.choose(1));
    m.turn(-3);
    try std.testing.expectEqual(@as(usize, 0), m.sel);
    m.turn(1);
    try std.testing.expect(try m.take(&ed));
    try std.testing.expectEqualStrings("/undo", ed.line());
    try ed.setLine("/ima");
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(!try m.take(&ed)); // it wants a path
    try std.testing.expectEqualStrings("/image ", ed.line());
    m.follow("/ima", 0); // the cursor before the slash
    try std.testing.expect(!m.open());
    try ed.setLine("/s");
    m.follow(ed.line(), ed.cur);
    m.shut = true;
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(!m.open());
    try ed.setLine("/co");
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(m.open());
    m.move(-1);
    try std.testing.expect(m.sel == m.hits.items.len - 1);
}

test "Enter runs what was named: no command by its description, and none that changes something on a guess" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    const skills = [_]cmds.Named{.{ .name = "/contract", .desc = "a skill" }};
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .skills = &skills };
    defer m.deinit();
    const Got = enum { none, line, run }; // nothing chosen; it lands in the line; it runs
    for ([_]struct { []const u8, Got, []const u8 }{
        .{ "/files", .none, "" }, .{ "/style", .none, "" }, .{ "/message", .none, "" }, .{ "/speed", .none, "" }, // in descriptions
        .{ "/undo", .run, "/undo" }, .{ "/un", .run, "/undo" }, .{ "/commit", .run, "/commit" }, .{ "/com", .line, "/commit" }, // (/compact begins so too)
        .{ "/co", .line, "/commit" }, .{ "/r", .run, "/resume" }, .{ "/red", .run, "/redo" }, .{ "/th", .run, "/think" }, .{ "/he", .run, "/help" }, // (a list to choose from changes nothing)
        .{ "/contr", .run, "/contract" }, .{ "/rsme", .line, "/resume" }, .{ "/d", .run, "/diff" }, .{ "/", .line, "/plan" }, // letters of the name
        .{ "/history", .run, "/history" }, .{ "/stats", .run, "/stats" }, .{ "/cost", .run, "/cost" }, .{ "/hist", .run, "/history" }, // other names
    }) |x| {
        try ed.setLine(x[0]);
        m.follow(ed.line(), ed.cur);
        errdefer std.debug.print("typed: {s}\n", .{x[0]});
        try std.testing.expect(m.open());
        try std.testing.expectEqual(x[1] != .none, m.marked());
        try std.testing.expectEqual(m.marked(), m.rows()[0].on);
        if (x[1] == .none) continue;
        try std.testing.expectEqual(x[1] == .run, try m.take(&ed));
        try std.testing.expectEqualStrings(x[2], ed.line());
        if (x[1] == .run) continue;
        m.follow(ed.line(), ed.cur); // it stands there in full now: Enter once more
        try std.testing.expect(m.marked() and try m.take(&ed));
        try std.testing.expectEqualStrings(x[2], ed.line());
    }
    try ed.setLine("/files"); // but the arrows choose any of them
    m.follow(ed.line(), ed.cur);
    m.move(1);
    try std.testing.expect(m.sel == 0 and m.rows()[0].on and try m.take(&ed));
    try std.testing.expectEqualStrings("/undo", ed.line());
}

test "menu: the first chosen row is where Up leaves the list; no row chosen, Up chooses the last" {
    const a = std.testing.allocator;
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    var b: [256]u8 = undefined;
    _ = T.names(&m, "/m", &b);
    try std.testing.expect(m.open() and m.marked() and m.atFirst());
    m.move(1);
    try std.testing.expect(!m.atFirst());
    m.move(-1);
    try std.testing.expect(m.atFirst());
    _ = T.names(&m, "/tokens", &b); // only what a description says: no row is chosen; /usage alone matches
    try std.testing.expect(m.open() and !m.marked() and !m.atFirst() and m.hits.items.len == 1);
    m.move(-1); // Up chooses the last row; with one row that is also the first, so the next Up leaves
    try std.testing.expect(m.sel == m.hits.items.len - 1 and m.atFirst());
    _ = T.names(&m, "", &b);
    try std.testing.expect(!m.atFirst());
}

test "files: the name counts more than the folders, and the rest of the line stays" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    m.kind = .file; // the listing below, not this folder's
    m.listing = try a.dupe(u8, "src/dock/old.zig\nsrc/app/terminal_chat/screen/dock.zig\nREADME.md\n");
    const l = "look at @dock please";
    try ed.setLine(l);
    ed.cur = "look at @dock".len;
    m.follow(ed.line(), ed.cur);
    try std.testing.expectEqualStrings("src/app/terminal_chat/screen/dock.zig", m.rows()[0].name);
    try std.testing.expect(!try m.take(&ed));
    try std.testing.expectEqualStrings("look at @src/app/terminal_chat/screen/dock.zig please", ed.line());
    try std.testing.expectEqual("look at @src/app/terminal_chat/screen/dock.zig ".len, ed.cur);
}

test "files: a name with other letters than English ones is found, and the Finder's own files come last" {
    const a = std.testing.allocator;
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    m.kind = .file; // the listing below, not this folder's
    m.listing = try a.dupe(u8, ".DS_Store\ngrund.txt\ngröße.txt\nsrc/.DS_Store\nsrc/a.py\n");
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings(">größe.txt", T.names(&m, "look at @grö", &b));
    a.free(m.listing);
    m.listing = try a.dupe(u8, "cafe\u{301}.md\ngrund.txt\n"); // as macOS names it
    try std.testing.expectEqualStrings(">cafe\u{301}.md", T.names(&m, "look at @café", &b));
    a.free(m.listing);
    m.listing = try a.dupe(u8, ".DS_Store\ngrund.txt\ngröße.txt\nsrc/.DS_Store\nsrc/a.py\n");
    try std.testing.expectEqualStrings(">grund.txt größe.txt src/a.py .DS_Store src/.DS_Store", T.names(&m, "look at @", &b));
}

const Held = struct { // the files, held up until `go`
    var go: std.atomic.Value(bool) = .init(true);
    var names: []const u8 = "";
    fn read(io: std.Io, gpa: std.mem.Allocator, _: bool) []u8 {
        while (!go.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch return &.{}; // (cancelled)
        return gpa.dupe(u8, names) catch &.{};
    }
    fn come(m: *Menu, s: []const u8) !void {
        names = s;
        go.store(true, .release);
        for (0..5000) |_| if (m.lister.here.load(.acquire)) break else try std.Io.sleep(m.io, .fromMilliseconds(1), .awake);
        try std.testing.expect(m.fill() and !m.fill());
        go.store(false, .release);
    }
};

test "files: the list opens at once and fills in, those of before show until then, and what was chosen stays chosen" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .lister = .{ .read = Held.read } };
    defer m.deinit(); // (with one on its way that never comes)
    var b: [256]u8 = undefined;
    Held.go.store(false, .release);
    defer Held.go.store(true, .release);
    _ = T.names(&m, "@", &b);
    try std.testing.expect(m.waits() and !m.open() and !m.fill());
    try std.testing.expectEqualStrings("reading the files", m.rows()[0].note);
    _ = T.names(&m, "@do", &b); // typed on meanwhile
    try Held.come(&m, "README.md\nsrc/dock.zig\n");
    try std.testing.expect(!m.waits());
    try std.testing.expectEqualStrings("src/dock.zig", m.rows()[0].name);
    _ = T.names(&m, "", &b);
    try std.testing.expectEqualStrings(">README.md src/dock.zig", T.names(&m, "@", &b)); // of before, at once
    m.move(1);
    try Held.come(&m, "README.md\na.md\nsrc/dock.zig\n");
    try std.testing.expect(m.sel == 2 and m.moved);
    try ed.setLine("@");
    try std.testing.expect(!try m.take(&ed));
    try std.testing.expectEqualStrings("@src/dock.zig ", ed.line());
    // a menu of something else is left alone, and leaving does not wait for the files
    _ = T.names(&m, "", &b);
    _ = T.names(&m, "@", &b);
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/", &b), ">/plan /undo "));
    Held.names = "new.md\n";
    Held.go.store(true, .release);
    for (0..5000) |_| if (m.lister.here.load(.acquire)) break else try std.Io.sleep(m.io, .fromMilliseconds(1), .awake);
    try std.testing.expect(!m.fill() and std.mem.startsWith(u8, m.rows()[0].name, "/plan"));
    Held.go.store(false, .release);
    _ = T.names(&m, "", &b);
    try std.testing.expectEqualStrings(">new.md", T.names(&m, "@", &b));
}

test "what comes after a command shows under it: Tab goes on to it, and a word that begins one names it" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    const skills = [_]cmds.Named{ .{ .name = "/ticket", .desc = "work on one", .arg = .optional, .hint = "[number]" }, .{ .name = "/tidy", .desc = "a skill", .arg = .optional } };
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .skills = &skills };
    defer m.deinit();
    var b: [256]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    const models = [_]cmds.Value{ .{ .name = "Qwen4", .put = "zinc", .note = "on this computer" }, .{ .name = "Claude Opus 5.6" }, .{ .name = "Claude Sonnet 5.6" }, .{ .name = "Claude Opus 5.6", .put = "x/opus" } };
    m.offers.models = &models;
    m.offers.files = &.{ .{ .name = "src/a.zig" }, .{ .name = "src/b.zig" } };
    try ed.setLine("/mo");
    m.follow(ed.line(), ed.cur);
    try m.tab(&ed);
    try eq("/model ", ed.line());
    try eq("Qwen4 Claude Opus 5.6 Claude Sonnet 5.6 Claude Opus 5.6", T.names(&m, ed.line(), &b));
    try std.testing.expect(!m.marked()); // Enter opens the screen, as it does without the space
    m.move(1);
    try std.testing.expect(try m.take(&ed));
    try eq("/model zinc", ed.line());
    // begun so far that only one can be meant, it runs; else it is written into the line
    for ([_]struct { []const u8, []const u8, bool, []const u8 }{ .{ "/model claude s", "/model Claude Sonnet 5.6", true, "onnet 5.6" }, .{ "/model claude", "/model Claude Opus 5.6", false, " Opus 5.6" }, .{ "/think hi", "/think high", true, "gh" } }) |x| {
        try ed.setLine(x[0]);
        m.follow(ed.line(), ed.cur);
        errdefer std.debug.print("{s}\n", .{x[0]});
        try eq(x[3], m.ghost());
        try std.testing.expect(m.marked());
        try std.testing.expectEqual(x[2], try m.take(&ed));
        try eq(x[1], ed.line());
        m.follow(ed.line(), ed.cur);
        try std.testing.expect(!m.open()); // all of it stands there
    }
    // a part of a path is an answer itself
    try eq("src/a.zig src/b.zig", T.names(&m, "/diff src", &b));
    try std.testing.expect(!m.marked() and m.ghost().len == 0);
    // what a skill says of its arguments is only to be read, until they are typed
    try eq("[number]", T.names(&m, "/ticket ", &b));
    m.move(1);
    try std.testing.expect(m.kind == .hint and !m.marked() and !m.choose(0) and std.mem.eql(u8, m.rows()[0].note, "work on one"));
    for ([_][]const u8{ "/ticket 1", "/tidy ", "/plan ", "/resume " }) |l| try eq("", T.names(&m, l, &b));
    try ed.setLine("/tick");
    m.follow(ed.line(), ed.cur);
    try m.tab(&ed);
    try eq("/ticket ", ed.line());
}
