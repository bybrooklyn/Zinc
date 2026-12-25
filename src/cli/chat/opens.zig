//! A click on a file that the chat names ("shelf/store.py:25") opens it where the user edits, at that
//! line: $VISUAL or $EDITOR when that is a program with a window, else what the system opens for it.
//! An editor of the terminal would come over the chat, so it is not started. What names the file can
//! be a page's words: only a file that is there counts, in the project or where Zinc may read, and
//! none is opened by a program that would run it. Of such a one only the folder is shown.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../sys/pc.zig").c;
const places = @import("places.zig");
const desktop = @import("../../sys/desktop.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Found = struct {
    path: []const u8, // absolute, links followed
    shown: []const u8, // as the chat has it
    line: usize = 0, // 0: none was named
    col: usize = 0,
};

/// The file whose name stands at `i` in `line`; null: there is none.
pub fn named(a: Allocator, at: *const places.Places, line: []const u8, i: usize) !?Found {
    if (i >= line.len or line.len > 16 << 10) return null;
    for ([_][]const u8{ " \t<>\"'`|", " \t<>\"'`|()[]{},;=" }) |stop| {
        const w = wordAt(line, i, stop) orelse return null;
        if (try exists(a, at, line[w[0]..w[1]])) |f| return f;
    }
    // a name with spaces in it: with some of the words around, the longest that is there
    var from: [5]usize = undefined;
    var to: [5]usize = undefined;
    const w = wordAt(line, i, " ") orelse return null;
    from[0] = w[0];
    to[0] = w[1];
    var nf: usize = 1;
    while (nf < from.len) : (nf += 1) from[nf] = (wordAt(line, std.math.sub(usize, from[nf - 1], 2) catch break, " ") orelse break)[0];
    var nt: usize = 1;
    while (nt < to.len) : (nt += 1) to[nt] = (wordAt(line, to[nt - 1] + 1, " ") orelse break)[1];
    var n = nf + nt - 2;
    while (n > 0) : (n -= 1) for (0..nf) |x| if (n >= x and n - x < nt) if (try exists(a, at, line[from[x]..to[n - x]])) |f| return f;
    return null;
}

fn wordAt(s: []const u8, i: usize, stop: []const u8) ?[2]usize {
    if (i >= s.len or std.mem.indexOfScalar(u8, stop, s[i]) != null) return null;
    return .{ if (std.mem.lastIndexOfAny(u8, s[0..i], stop)) |x| x + 1 else 0, std.mem.indexOfAnyPos(u8, s, i, stop) orelse s.len };
}

fn exists(a: Allocator, at: *const places.Places, word: []const u8) !?Found {
    var s = std.mem.trimStart(u8, std.mem.trimEnd(u8, word, " \t.,;:!?*_"), "*@(\"'`");
    s = std.mem.trimEnd(u8, s, "\"'`");
    if (s.len > 0 and s[s.len - 1] == ')' and std.mem.indexOfScalar(u8, s, '(') == null) s = s[0 .. s.len - 1];
    var f: Found = .{ .path = "", .shown = s };
    // store.py:25, :25:3, :25-40, #L25
    for (0..2) |_| {
        const c = std.mem.lastIndexOfAny(u8, f.shown, ":#") orelse break;
        const num = std.mem.trimStart(u8, f.shown[c + 1 ..], "L");
        const end = std.mem.indexOfNone(u8, num, "0123456789") orelse num.len;
        if (end == 0 or (end < num.len and num[end] != '-') or c == 0) break;
        f.col = f.line;
        f.line = std.fmt.parseInt(u31, num[0..end], 10) catch break;
        f.shown = f.shown[0..c];
    }
    if (f.shown.len == 0 or f.shown.len > 1024) return null;
    // a word of the text can be a file's name, too
    if (f.line == 0 and std.mem.indexOfAny(u8, f.shown, "./") == null and !std.ascii.isUpper(f.shown[0])) return null;
    for ([_][]const u8{ f.shown, if (std.mem.startsWith(u8, f.shown, "a/") or std.mem.startsWith(u8, f.shown, "b/")) f.shown[2..] else "" }) |p| {
        if (p.len == 0) continue;
        const full = if (p[0] == '~' and p.len > 1 and p[1] == '/') try std.mem.concat(a, u8, &.{ at.home, p[1..] }) else p;
        const real = try at.real(a, at.root, full) orelse continue;
        const st = std.Io.Dir.cwd().statFile(at.io, real, .{}) catch continue;
        if (st.kind != .file) continue;
        switch (try at.of(a, at.root, full)) {
            .inside, .plain => {},
            else => return null, // logins and what is hidden stay out of it
        }
        f.path = real;
        return f;
    }
    return null;
}

const Way = enum { goto, colon, l, plus, line, bare };
const editors = [_]struct { Way, []const u8 }{
    .{ .goto, "code code-insiders codium vscodium cursor windsurf positron" }, // -g file:line:col
    .{ .colon, "zed zeditor subl sublime_text" }, // file:line:col
    .{ .l, "mate xed kate kwrite" }, // -l line file
    .{ .plus, "bbedit gvim mvim gedit" }, // +line file
    .{ .line, "idea pycharm webstorm clion goland phpstorm rubymine rider rustrover charm" }, // --line line file
};

/// The command for $VISUAL or $EDITOR; null: neither has a window that is known.
fn edit(a: Allocator, vars: [2][]const u8, f: Found) !?[]const []const u8 {
    for (vars) |v| {
        const words = try @import("attach.zig").split(a, v);
        if (words.len == 0 or words.len > 5) continue;
        const name = std.fs.path.basename(words[0]);
        const way: Way = for (editors) |e| {
            if (has(e[1], name)) break e[0];
        } else if (eql(u8, name, "open") and words.len > 1 and eql(u8, words[1], "-a")) .bare else continue;
        var l: std.ArrayList([]const u8) = .empty;
        for (words) |w| if (!eql(u8, w, "--wait") and !eql(u8, w, "-w") and !eql(u8, w, "-W")) try l.append(a, w); // (nobody waits for it)
        const at = if (f.line == 0) f.path else if (f.col > 0) try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ f.path, f.line, f.col }) else try std.fmt.allocPrint(a, "{s}:{d}", .{ f.path, f.line });
        const n = try std.fmt.allocPrint(a, "{d}", .{f.line});
        switch (way) {
            .goto => try l.appendSlice(a, &.{ "-g", at }),
            .colon => try l.append(a, at),
            else => {
                if (f.line > 0) switch (way) {
                    .l => try l.appendSlice(a, &.{ "-l", n }),
                    .line => try l.appendSlice(a, &.{ "--line", n }),
                    .plus => try l.append(a, try std.mem.concat(a, u8, &.{ "+", n })),
                    else => {},
                };
                try l.append(a, f.path);
            },
        }
        return l.items;
    }
    return null;
}

fn has(all: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, all, ' ');
    while (it.next()) |x| if (eql(u8, x, name)) return true;
    return false;
}

const Kind = enum { text, picture, runs };

/// What the system would do with it. Whatever is not known to be only looked at counts as run.
fn kind(io: std.Io, path: []const u8) Kind {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".pdf" }) |x| if (std.ascii.eqlIgnoreCase(ext, x)) return .picture;
    const run = ".command .tool .terminal .workflow .action .scpt .scptd .applescript .inetloc .webloc .fileloc .mobileconfig " ++
        ".desktop .appimage .run .jar .exe .com .bat .cmd .ps1 .vbs .vbe .jse .wsf .hta .msi .lnk .url .reg .scr .pif";
    var low: [16]u8 = undefined;
    if (ext.len > 0 and ext.len <= low.len and has(run ++ if (builtin.os.tag == .windows) " .js" else "", std.ascii.lowerString(&low, ext))) return .runs;
    var b: [4096]u8 = undefined;
    const s = std.Io.Dir.cwd().readFile(io, path, &b) catch |e| if (e == error.StreamTooLong) b[0..] else return .runs;
    if (std.mem.indexOfScalar(u8, s, 0) != null) return .runs;
    if (builtin.os.tag == .macos) return .text; // (`open -t` starts the text editor, whatever the file is)
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .runs;
    if (builtin.os.tag != .windows and st.permissions.toMode() & 0o111 != 0) return .runs;
    return if (std.mem.startsWith(u8, s, "#!")) .runs else .text;
}

fn system(a: Allocator, os: std.Target.Os.Tag, k: Kind, path: []const u8) ![]const []const u8 {
    const dir = std.fs.path.dirname(path) orelse path;
    return a.dupe([]const u8, switch (os) {
        .macos => switch (k) {
            .text => &.{ "open", "-t", path },
            .picture => &.{ "open", path },
            .runs => &.{ "open", "-R", path }, // in the Finder, marked
        },
        .windows => switch (k) {
            .text => &.{ "notepad.exe", path },
            .picture => &.{ "rundll32", "url.dll,FileProtocolHandler", path },
            .runs => &.{ "explorer.exe", try std.mem.concat(a, u8, &.{ "/select,", path }) },
        },
        else => &.{ "xdg-open", if (k == .runs) dir else path },
    });
}

pub const How = enum { opened, folder, none };

/// Open it. The program has a life of its own then. `a`: an arena.
pub fn open(a: Allocator, io: std.Io, f: Found) !How {
    if (builtin.os.tag == .linux and !builtin.is_test and env("DISPLAY").len == 0 and env("WAYLAND_DISPLAY").len == 0) return .none;
    if (try edit(a, .{ env("VISUAL"), env("EDITOR") }, f)) |argv| if (start(io, argv)) return .opened;
    const k = kind(io, f.path);
    return if (!start(io, try system(a, builtin.os.tag, k, f.path))) .none else if (k == .runs) .folder else .opened;
}

fn env(name: [*:0]const u8) []const u8 {
    return if (libc.getenv(name)) |v| std.mem.span(v) else "";
}

fn start(io: std.Io, argv: []const []const u8) bool {
    var b: [desktop.most][]const u8 = undefined;
    var p = std.process.spawn(io, .{ .argv = desktop.may(&b, argv) orelse return false, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
    const t = std.Thread.spawn(.{}, reap, .{ io, p }) catch {
        _ = p.wait(io) catch {};
        return true;
    };
    t.detach();
    return true;
}

fn reap(io: std.Io, p_: std.process.Child) void {
    var p = p_;
    _ = p.wait(io) catch {};
}

const testing = std.testing;

test "opens: a file that is named is found, with its line; what is not there, hidden or a login is not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "h/p/shelf", "h/p/app/(group)/[id]", "h/other", "h/.ssh", "h/.config/x" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "h/p/shelf/store.py", "h/p/app/(group)/[id]/page.tsx", "h/p/my own notes.md", "h/p/größe.txt", "h/p/Makefile", "h/p/build", "h/p/.env", "h/other/x.md", "h/.ssh/config", "h/.config/x/y.toml" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x\n" });
    try tmp.dir.symLink(io, "../.ssh/config", "h/p/link.txt", .{});
    const home = try tmp.dir.realPathFileAlloc(io, "h", a);
    const at: places.Places = .{ .io = io, .root = try std.fs.path.join(a, &.{ home, "p" }), .home = home };
    const Try = struct { []const u8, []const u8, ?[]const u8, usize, usize }; // the line, what in it is clicked, the file, line, column
    for ([_]Try{
        .{ "● Read shelf/store.py, 40 lines", "store.py", "p/shelf/store.py", 0, 0 },
        .{ "The bug is in shelf/store.py:25.", ":25", "p/shelf/store.py", 25, 0 },
        .{ "(see `shelf/store.py:25:7`)", "shelf", "p/shelf/store.py", 25, 7 },
        .{ "shelf/store.py:25-40, then more", "shelf", "p/shelf/store.py", 25, 0 },
        .{ "**shelf/store.py#L9**: here", "store", "p/shelf/store.py", 9, 0 },
        .{ "+++ b/shelf/store.py", "b/", "p/shelf/store.py", 0, 0 },
        .{ "● Changed shelf/store.py   +1 -1", "+1", null, 0, 0 },
        .{ "in app/(group)/[id]/page.tsx:3 it says", "page", "p/app/(group)/[id]/page.tsx", 3, 0 },
        .{ "● Read my own notes.md, 1 line", "own", "p/my own notes.md", 0, 0 },
        .{ "größe.txt has it", "ö", "p/größe.txt", 0, 0 },
        .{ "the Makefile builds it", "Make", "p/Makefile", 0, 0 },
        .{ "then build it again", "build", null, 0, 0 }, // a word of the sentence, though there is such a file
        .{ "~/other/x.md is yours", "x.md", "other/x.md", 0, 0 },
        .{ "no/such.py:3", "such", null, 0, 0 },
        .{ "shelf/ is a folder", "shelf", null, 0, 0 },
        .{ "look at .env and link.txt", ".env", null, 0, 0 },
        .{ "look at .env and link.txt", "link", null, 0, 0 }, // it leads to a login
        .{ "~/.ssh/config, ~/.config/x/y.toml", "ssh", null, 0, 0 },
        .{ "~/.ssh/config, ~/.config/x/y.toml", "toml", null, 0, 0 },
        .{ "two  spaces", " ", null, 0, 0 },
    }) |x| {
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], x[1] });
        const got = try named(a, &at, x[0], std.mem.indexOf(u8, x[0], x[1]).?);
        if (x[2]) |want| {
            try testing.expectEqualStrings(try std.fs.path.join(a, &.{ home, want }), got.?.path);
            try testing.expect(got.?.line == x[3] and got.?.col == x[4]);
        } else try testing.expect(got == null);
    }
}

test "opens: each editor with a window has its own way to name a line, one of the terminal is not started" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const f: Found = .{ .path = "/p/a b.py", .shown = "a b.py", .line = 25 };
    for ([_][3][]const u8{
        .{ "", "code --wait", "code|-g|/p/a b.py:25" },
        .{ "", "/usr/local/bin/cursor -w -n", "/usr/local/bin/cursor|-n|-g|/p/a b.py:25" },
        .{ "zed", "vim", "zed|/p/a b.py:25" },
        .{ "vim", "subl", "subl|/p/a b.py:25" },
        .{ "", "mate -w", "mate|-l|25|/p/a b.py" },
        .{ "", "mvim", "mvim|+25|/p/a b.py" },
        .{ "", "'/opt/My IDE/idea'", "/opt/My IDE/idea|--line|25|/p/a b.py" },
        .{ "", "open -a TextEdit -W", "open|-a|TextEdit|/p/a b.py" },
        .{ "vim", "nano", "" },
        .{ "", "", "" },
        .{ "", "code; rm -rf x", "" }, // (nothing of it goes through a shell)
    }) |x| {
        errdefer std.debug.print("{s} {s}\n", .{ x[0], x[1] });
        const got = try edit(a, .{ x[0], x[1] }, f);
        try testing.expectEqualStrings(x[2], if (got) |g| try std.mem.join(a, "|", g) else "");
    }
    try testing.expectEqualStrings("code|-g|/p/a b.py", try std.mem.join(a, "|", (try edit(a, .{ "code", "" }, .{ .path = "/p/a b.py", .shown = "" })).?));
    try testing.expectEqualStrings("zed|/p/x:3:4", try std.mem.join(a, "|", (try edit(a, .{ "zed", "" }, .{ .path = "/p/x", .shown = "", .line = 3, .col = 4 })).?));
}

test "opens: what would run is not opened by the system, only its folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const mac = builtin.os.tag == .macos;
    for ([_]struct { []const u8, []const u8, u32, Kind }{
        .{ "a.py", "print(1)\n", 0o644, .text },
        .{ "x.command", "echo hi\n", 0o644, .runs },
        .{ "X.DESKTOP", "[Desktop Entry]\n", 0o644, .runs },
        .{ "go.sh", "#!/bin/sh\n", 0o644, if (mac) .text else .runs },
        .{ "tool", "echo hi\n", 0o755, if (mac) .text else .runs },
        .{ "bin", "\x7fELF\x00\x01", 0o644, .runs },
        .{ "p.PNG", "\x89PNG\x00", 0o644, .picture },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try tmp.dir.writeFile(io, .{ .sub_path = x[0], .data = x[1], .flags = .{ .permissions = .fromMode(@intCast(x[2])) } });
        try testing.expectEqual(x[3], kind(io, try std.fs.path.join(a, &.{ top, x[0] })));
    }
    for ([_]struct { std.Target.Os.Tag, Kind, []const u8 }{ .{ .macos, .text, "open|-t|/p/x" }, .{ .macos, .runs, "open|-R|/p/x" }, .{ .linux, .runs, "xdg-open|/p" }, .{ .linux, .text, "xdg-open|/p/x" }, .{ .windows, .runs, "explorer.exe|/select,/p/x" } }) |x|
        try testing.expectEqualStrings(x[2], try std.mem.join(a, "|", try system(a, x[0], x[1], "/p/x")));
}
