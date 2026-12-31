//! /copy, and what is marked with the mouse: to the clipboard. wl-copy where there is Wayland
//! (it stays when the chat ends), pbcopy on macOS (its own Terminal knows no other way), the system's own calls on Windows, else the terminal's own way (OSC 52). Over ssh always that:
//! the clipboard wanted is the one of the computer in front of the user, not this one's. tmux
//! drops such a sequence unless its settings allow it, so it is asked by its own command too.
const std = @import("std");
const desktop = @import("../../../operating_systems/desktop.zig");
const Allocator = std.mem.Allocator;

pub const Block = struct { lang: []const u8, text: []const u8, first: []const u8, lines: usize };

/// The ``` and ~~~ blocks of a Markdown text, their indentation taken off.
pub fn codeBlocks(a: Allocator, s: []const u8) ![]const Block {
    var out: std.ArrayList(Block) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var fence: usize = 0;
    var sign: []const u8 = "`";
    var in: usize = 0; // the fence's own indentation
    var lang: []const u8 = "";
    var b: std.ArrayList(u8) = .empty;
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trimStart(u8, l, " ");
        if (fence == 0) sign = if (std.mem.startsWith(u8, t, "~")) "~" else "`";
        const n = std.mem.indexOfNone(u8, t, sign) orelse t.len;
        if (fence == 0) {
            if (n < 3 or (sign[0] == '`' and std.mem.indexOfScalar(u8, t[n..], '`') != null)) continue;
            fence = n;
            in = l.len - t.len;
            const w = std.mem.trim(u8, t[n..], " ");
            lang = w[0 .. std.mem.indexOfAny(u8, w, " {,") orelse w.len];
            b = .empty;
        } else if (n >= fence and n == t.len) {
            fence = 0;
            const text = std.mem.trimEnd(u8, b.items, "\n");
            if (text.len > 0) try out.append(a, .{ .lang = lang, .text = text, .first = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t"), .lines = std.mem.count(u8, text, "\n") + 1 });
        } else {
            const cut = @min(in, l.len - t.len);
            try b.print(a, "{s}\n", .{l[cut..]});
        }
    }
    return out.items;
}

/// `s` to the clipboard. What is left to do for it goes to `out`, the terminal itself: it is not
/// text, and nothing may come between its bytes.
pub fn copy(gpa: Allocator, io: std.Io, out: *std.Io.Writer, s: []const u8) !void {
    if (!@import("../screen/term.zig").far() and set("WAYLAND_DISPLAY") and feed(io, &.{"wl-copy"}, s)) return;
    if (@import("builtin").os.tag == .macos and !@import("../screen/term.zig").far() and feed(io, &.{"/usr/bin/pbcopy"}, s)) return;
    if (@import("builtin").os.tag == .windows and !@import("../screen/term.zig").far() and @import("win_clip.zig").put(gpa, s)) return; // (the old console knows no OSC 52)
    const here = set("TMUX"); // it runs on this computer
    if (here) _ = feed(io, &.{ "tmux", "load-buffer", "-w", "-" }, s); // (3.2 and newer: on to its terminal)
    const t = if (std.c.getenv("TERM")) |v| std.mem.span(v) else "";
    try osc(gpa, out, s, here or std.mem.startsWith(u8, t, "tmux"));
    try out.flush();
}

/// "ESC ] 52 ; c ; base64 BEL". `tmux`: also in its envelope for the terminal around it
/// (allow-passthrough), each ESC doubled. The bare one is for a tmux with `set-clipboard on`.
fn osc(gpa: Allocator, out: *std.Io.Writer, s: []const u8, tmux: bool) !void {
    const enc = std.base64.standard.Encoder;
    const b = try gpa.alloc(u8, enc.calcSize(s.len));
    defer gpa.free(b);
    const t = enc.encode(b, s);
    try out.print("\x1b]52;c;{s}\x07", .{t});
    if (tmux) try out.print("\x1bPtmux;\x1b\x1b]52;c;{s}\x07\x1b\\", .{t});
}

fn set(name: [*:0]const u8) bool {
    return if (std.c.getenv(name)) |v| v[0] != 0 else false;
}

/// `s` into a program's input. False: it is not there, or it failed.
fn feed(io: std.Io, argv: []const []const u8, s: []const u8) bool {
    var b: [desktop.most][]const u8 = undefined;
    var child = std.process.spawn(io, .{ .argv = desktop.may(&b, argv) orelse return false, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch return false;
    var ok = true;
    child.stdin.?.writeStreamingAll(io, s) catch {
        ok = false;
    };
    child.stdin.?.close(io);
    child.stdin = null;
    const t = child.wait(io) catch return false;
    return ok and t.success();
}

test "copy: the bytes for the terminal, long texts whole, and tmux's envelope" {
    const a = std.testing.allocator;
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try osc(a, &w.writer, "a\nö", false);
    try std.testing.expectEqualStrings("\x1b]52;c;YQrDtg==\x07", w.written());
    w.clearRetainingCapacity();
    try osc(a, &w.writer, "hi", true);
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x07" ++ "\x1bPtmux;\x1b\x1b]52;c;aGk=\x07\x1b\\", w.written());
    w.clearRetainingCapacity();
    const long = try a.alloc(u8, 300_000);
    defer a.free(long);
    for (long, 0..) |*c, i| c.* = @truncate(i *% 31);
    try osc(a, &w.writer, long, false);
    const got = w.written();
    const back = try a.alloc(u8, long.len);
    defer a.free(back);
    try std.base64.standard.Decoder.decode(back, got[7 .. got.len - 1]);
    try std.testing.expectEqualSlices(u8, long, back);
    // nothing here asks the terminal for the Shift key: Shift and dragging stay its own
    try std.testing.expect(std.mem.indexOf(u8, @import("../screen/screen.zig").enter, "\x1b[>") == null);
}

test "code blocks: the text as it was written, without the fence's indentation" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const l = try codeBlocks(ar.allocator(), "Do this:\n\n```python\ndef f():\n    return 1\n```\n1. then\n   ```sh\n   ls\n     -l\n   ```\n````\n```\n````\n```ls``` in a line\n~~~\n```\n~~~\n");
    try std.testing.expectEqual(@as(usize, 4), l.len);
    try std.testing.expectEqualStrings("```", l[3].text);
    try std.testing.expectEqualStrings("def f():\n    return 1", l[0].text);
    try std.testing.expect(std.mem.eql(u8, l[0].lang, "python") and l[0].lines == 2 and std.mem.eql(u8, l[0].first, "def f():"));
    try std.testing.expectEqualStrings("ls\n  -l", l[1].text);
    try std.testing.expectEqualStrings("```", l[2].text);
}
