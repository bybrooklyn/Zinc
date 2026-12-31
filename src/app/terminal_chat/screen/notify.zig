//! A word on the desktop when a long reply is there, or a question waits, and the window is not in
//! front: notify-send on a desktop session, osascript in macOS' own Terminal (it knows no other way),
//! else the terminal's own escape. With a title of its own (OSC 777) where it is known to have one,
//! else OSC 9; wrapped for tmux. The caller writes that one between its pictures: a terminal takes
//! what two writers send at once in pieces (macOS 1 KB at a time), and the notice was lost in it.
const std = @import("std");
const text = @import("text.zig");
const libc = @import("../../../operating_systems/pc.zig").c;

/// Replies quicker than this notify nobody.
pub const min_ms = 30_000;

pub const Env = struct {
    notify_send: ?[]const u8 = null, // its path, if on PATH
    desktop: bool = false, // DISPLAY or WAYLAND_DISPLAY set
    term: []const u8 = "",
    program: []const u8 = "", // TERM_PROGRAM
    tmux: bool = false,
};

pub const Plan = union(enum) {
    argv: []const []const u8,
    osc: []u8,
};

/// The script gets both as words, never as a part of itself.
const mac_script = "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run";

/// What to run or print for `title` and `body` (owned by `a`, an arena).
pub fn plan(a: std.mem.Allocator, env: Env, title: []const u8, body: []const u8) !Plan {
    const t = try clean(a, title);
    const b = try clean(a, body);
    if (env.notify_send) |p| if (env.desktop) return .{ .argv = try a.dupe([]const u8, &.{ p, "--app-name=Zinc", "--", t, b }) };
    if (env.desktop and std.mem.eql(u8, env.program, "Apple_Terminal")) return .{ .argv = try a.dupe([]const u8, &.{ "/usr/bin/osascript", "-e", mac_script, "--", t, b }) };
    const seven = for ([_][]const u8{ "ghostty", "foot", "rxvt" }) |x| {
        if (std.mem.indexOf(u8, env.term, x) != null or std.mem.eql(u8, env.program, x)) break true;
    } else false;
    const seq = if (seven)
        try std.fmt.allocPrint(a, "\x1b]777;notify;{s};{s}\x1b\\", .{ t, b })
    else
        try std.fmt.allocPrint(a, "\x1b]9;{s}. {s}\x1b\\", .{ t, b });
    if (!env.tmux) return .{ .osc = seq };
    // tmux passes a DCS through with its escapes doubled
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x1bPtmux;");
    for (seq) |c| {
        if (c == 0x1b) try out.append(a, 0x1b);
        try out.append(a, c);
    }
    try out.appendSlice(a, "\x1b\\");
    return .{ .osc = try out.toOwnedSlice(a) };
}

/// Text safe inside an escape: one line, no control bytes, no field separator.
fn clean(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const b = try a.alloc(u8, 1024);
    const out = b[0..@import("title.zig").clean(b, s, 160).len];
    std.mem.replaceScalar(u8, out, ';', ',');
    return out;
}

/// The first line of an answer that says something, without Markdown's marks.
pub fn words(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var it = std.mem.tokenizeAny(u8, s, "\r\n");
    while (it.next()) |l| {
        var o: std.ArrayList(u8) = .empty;
        for (std.mem.trimStart(u8, l, " \t#>-*")) |c| if (c != '*' and c != '`') try o.append(a, c);
        if (std.mem.startsWith(u8, std.mem.trim(u8, l, " "), "```")) continue;
        for (o.items) |c| if (std.ascii.isAlphanumeric(c) or c >= 0x80) return text.completePrefix(o.items[0..@min(o.items.len, 300)]);
    }
    return "";
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (libc.getenv(name)) |v| std.mem.span(v) else null;
}

/// (tests) What `current` finds.
pub var pretend: if (@import("builtin").is_test) ?Env else void = if (@import("builtin").is_test) null else {};

/// The environment as it is (notify-send looked up on PATH).
pub fn current(io: std.Io, a: std.mem.Allocator) Env {
    if (@import("builtin").is_test) if (pretend) |e| return e;
    var env: Env = .{
        // (over ssh the user sits at another computer than this one's desktop)
        .desktop = !@import("term.zig").far() and (@import("builtin").os.tag == .macos or getenv("DISPLAY") != null or getenv("WAYLAND_DISPLAY") != null),
        .term = getenv("TERM") orelse "",
        .program = getenv("TERM_PROGRAM") orelse "",
        .tmux = getenv("TMUX") != null,
    };
    if (@import("builtin").os.tag == .macos) return env; // (a notify-send there is somebody's own)
    var it = std.mem.tokenizeScalar(u8, getenv("PATH") orelse "", ':');
    while (it.next()) |dir| {
        const p = std.fmt.allocPrint(a, "{s}/notify-send", .{dir}) catch break;
        if (std.Io.Dir.cwd().access(io, p, .{ .execute = true })) |_| {
            env.notify_send = p;
            break;
        } else |_| a.free(p);
    }
    return env;
}

/// Tells the desktop. What it returns is for the terminal, for whoever writes to that (null: done,
/// or there is no way). `a`: an arena.
pub fn say(io: std.Io, a: std.mem.Allocator, title: []const u8, body: []const u8) ?[]const u8 {
    const argv = switch (plan(a, current(io, a), title, body) catch return null) {
        .osc => |seq| return seq,
        .argv => |x| x,
    };
    const desktop = @import("../../../operating_systems/desktop.zig");
    var b: [desktop.most][]const u8 = undefined;
    var child = std.process.spawn(io, .{ .argv = desktop.may(&b, argv) orelse return null, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return null;
    _ = child.wait(io) catch {};
    return null;
}

test "notify: notify-send on a desktop, osascript in Apple's Terminal, else the terminal's escape, cleaned" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = (try plan(a, .{ .notify_send = "/usr/bin/notify-send", .desktop = true }, "Zinc is done", "-rf, done")).argv;
    for ([_][]const u8{ "--", "Zinc is done", "-rf, done" }, p[2..]) |w, x| try std.testing.expectEqualStrings(w, x); // after --: never an option
    const m = (try plan(a, .{ .desktop = true, .term = "xterm-256color", .program = "Apple_Terminal" }, "t", "\" & do shell script \"x\"")).argv;
    try std.testing.expect(std.mem.eql(u8, m[2], mac_script) and std.mem.eql(u8, m[3], "--") and std.mem.eql(u8, m[5], "\" & do shell script \"x\""));
    // no desktop (ssh), or a terminal that can do it: the escape, with separators and controls gone
    for ([_]struct { Env, []const u8 }{
        .{ .{ .notify_send = "/usr/bin/notify-send", .term = "xterm-256color" }, "\x1b]9;Zinc is done. a,b c\x1b\\" },
        .{ .{ .desktop = true, .term = "xterm-ghostty", .program = "ghostty" }, "\x1b]777;notify;Zinc is done;a,b c\x1b\\" },
        .{ .{ .term = "xterm-ghostty" }, "\x1b]777;notify;Zinc is done;a,b c\x1b\\" }, // (over ssh)
        .{ .{ .term = "foot" }, "\x1b]777;notify;Zinc is done;a,b c\x1b\\" },
        .{ .{ .term = "tmux-256color", .program = "tmux", .tmux = true }, "\x1bPtmux;\x1b\x1b]9;Zinc is done. a,b c\x1b\x1b\\\x1b\\" },
    }) |x| try std.testing.expectEqualStrings(x[1], (try plan(a, x[0], "Zinc is done", "a;b\nc\x1b]52;c;eA==\x07")).osc);
    for ([_][2][]const u8{ .{ "\n## Two links are **dead**\n\nmore", "Two links are dead" }, .{ "```\n- `a.py` is fixed", "a.py is fixed" }, .{ "---\n\n", "" }, .{ "", "" } }) |x| try std.testing.expectEqualStrings(x[1], try words(a, x[0]));
}
