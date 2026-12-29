//! The terminal lent to a program of the user's: the editor for a long message (Ctrl+G), and the
//! pager, which searches the chat (Ctrl+F): on a screen of its own the terminal's search cannot.
const std = @import("std");
const private = @import("../../../operating_systems/private.zig");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const leaving = @import("../saved_chats/leaving.zig");
const win = @import("builtin").os.tag == .windows;

/// $VISUAL or $EDITOR, words and all ("code --wait"), or what there is. "$1" is the file.
pub const editor =
    \\ed=${VISUAL:-$EDITOR}
    \\for x in nano vim vi; do [ -n "$ed" ] || ed=$(command -v $x); done
    \\[ -n "$ed" ] || exit 127
    \\eval "exec $ed \"\$1\""
;

/// $PAGER, or less, at the end of the chat and with its colours.
pub const pager =
    \\p=${PAGER:-less}
    \\case $p in cat|more) p=less;; esac
    \\command -v ${p%% *} >/dev/null || exit 127
    \\case $p in less*) p="$p -R +G";; esac
    \\eval "exec $p \"\$1\""
;

/// Runs `script` on a file that holds `s`, and waits for its end. What the file holds then, or null
/// with why not in `code` (127: there is no such program). The caller has let go of the terminal.
pub fn run(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, script: []const u8, s: []const u8, code: *u8) !?[]u8 {
    return runUntil(gpa, io, dir, script, s, code, if (script.ptr == editor.ptr) lost else wanted);
}

/// The terminal is gone, or the chat is told to end: no program has it any longer.
fn lost() bool {
    return shutdown.requested() or leaving.seen(false) == .lost;
}

/// Or another terminal waits for this chat: a pager that was left open does not hold it. (An editor
/// does: there is text in it that is saved nowhere.)
fn wanted() bool {
    return shutdown.requested() or leaving.seen(false) != .stay;
}

/// Ends the program when it has to: whoever would see that waits for it.
const Watch = struct {
    pid: std.c.pid_t,
    ends: *const fn () bool,
    over: std.atomic.Value(bool) = .init(false),

    fn run(w: *Watch) void {
        while (!w.over.load(.acquire)) {
            if (w.ends()) {
                _ = std.c.kill(w.pid, .TERM);
                return;
            }
            const ts: std.c.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&ts, null);
        }
    }
};

fn runUntil(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, script: []const u8, s: []const u8, code: *u8, ends: *const fn () bool) !?[]u8 {
    var b: [1100]u8 = undefined;
    const file = try std.fmt.bufPrint(&b, "{s}/message-{d}.md", .{ dir, @import("../../../operating_systems/pc.zig").c.getpid() });
    private.dirPath(io, dir) catch {};
    try private.write(io, file, s);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteFile(io, file) catch {};
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const argv: []const []const u8 = if (win) try onWindows(ar.allocator(), &.{ "VISUAL", "EDITOR" }, file) else &.{ "/bin/sh", "-c", script, "zinc", file };
    // (our own stderr goes to a log: what it has to say belongs on the screen)
    var child = std.process.spawn(io, .{ .argv = argv, .stderr = .{ .file = .stdout() } }) catch |e| {
        if (e != error.FileNotFound) return e;
        code.* = 127;
        return null;
    };
    var w: Watch = undefined;
    const th = if (win) null else th: {
        w = .{ .pid = child.id.?, .ends = ends };
        break :th std.Thread.spawn(.{}, Watch.run, .{&w}) catch null;
    };
    const end = blk: {
        defer if (!win) {
            w.over.store(true, .release);
            if (th) |t| t.join();
        };
        break :blk try child.wait(io);
    };
    code.* = if (end == .exited) end.exited else 255;
    if (code.* != 0) return null;
    return try cwd.readFileAlloc(io, file, gpa, .limited(16 << 20));
}

/// There is no sh there, and no pager is asked for: only the editor. The first of `names` that is
/// set, words and all, or the Notepad.
fn onWindows(a: std.mem.Allocator, names: []const [*:0]const u8, file: []const u8) ![]const []const u8 {
    for (names) |n| {
        const v = std.mem.span(@import("../../../operating_systems/pc.zig").c.getenv(n) orelse continue);
        const words = try @import("attach.zig").split(a, v);
        if (words.len > 0) return std.mem.concat(a, []const u8, &.{ words, &.{file} });
    }
    return a.dupe([]const u8, &.{ "notepad.exe", file });
}

/// Text from a file for the line: no control bytes, and a tab as a paste has it.
pub fn clean(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    const all = try @import("../screen/text.zig").utf8Clean(gpa, s);
    defer if (all.ptr != s.ptr) gpa.free(all);
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(gpa);
    for (std.mem.trimEnd(u8, all, " \r\n")) |c| switch (c) {
        '\t' => try o.appendSlice(gpa, "    "),
        0...8, 11...31, 127 => {},
        else => try o.append(gpa, c),
    };
    return o.toOwnedSlice(gpa);
}

test "outside: a program left open ends when the chat has to" {
    if (win) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const yes = struct {
        fn f() bool {
            return true;
        }
    }.f;
    var code: u8 = 0;
    const t0 = @import("../screen/term.zig").nowMs();
    try std.testing.expect(try runUntil(a, io, dir, "exec sleep 60", "x", &code, yes) == null and code == 255);
    try std.testing.expect(@import("../screen/term.zig").nowMs() - t0 < 30_000);
}

test "outside: the message comes back as the editor left it, and a missing program is told" {
    if (win) {
        var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer ar.deinit();
        const pc = @import("../../../operating_systems/pc.zig");
        defer _ = pc.unsetenv("ZINC_TRY_EDITOR");
        for ([_][2][:0]const u8{ .{ "\"C:\\a b\\code.cmd\" --wait", "C:\\a b\\code.cmd|--wait|C:\\x y.md" }, .{ "", "notepad.exe|C:\\x y.md" } }) |t| {
            _ = pc.setenv("ZINC_TRY_EDITOR", t[0], 1);
            try std.testing.expectEqualStrings(t[1], try std.mem.join(ar.allocator(), "|", try onWindows(ar.allocator(), &.{"ZINC_TRY_EDITOR"}, "C:\\x y.md")));
        }
        return;
    }
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{ .iterate = true });
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var code: u8 = 9;
    const got = (try run(a, io, dir, "printf 'and\\ttwo\\r\\n\\n' >> \"$1\"", "one\n", &code)).?;
    defer a.free(got);
    const line = try clean(a, got);
    defer a.free(line);
    try std.testing.expectEqualStrings("one\nand    two", line);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(try run(a, io, dir, "exit 127", "", &code) == null and code == 127);
    var it = t.dir.iterate();
    try std.testing.expect(try it.next(io) == null); // no copy of the message stays
    const env = "EDITOR='printf %s,%s: --wait' VISUAL=; "; // words in $EDITOR, and a file name in one piece
    const shown = try std.process.run(a, io, .{ .argv = &.{ "/bin/sh", "-c", env ++ editor, "zinc", "/a b/x.md" } });
    defer a.free(shown.stdout);
    defer a.free(shown.stderr);
    try std.testing.expectEqualStrings("--wait,/a b/x.md:", shown.stdout);
}
