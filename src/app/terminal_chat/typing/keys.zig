//! Terminal bytes -> key events: a pure state machine (escape sequences, UTF-8, paste marks).
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const far_clip = @import("far_clip.zig");
const Clips = far_clip.Clips;

pub const Key = union(enum) {
    char: struct { b: [4]u8, n: u3 },
    enter,
    newline, // Alt+Enter
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    kill_end, // Ctrl+K
    kill_start, // Ctrl+U
    kill_word, // Ctrl+W, Alt+Backspace
    kill_next, // Alt+D, Ctrl+Delete
    clear_screen, // Ctrl+L
    tab,
    back_tab, // Shift+Tab
    newline_ctrl, // Ctrl+J
    background, // Ctrl+B: the running command goes on without the chat; with none, one to the left
    history_search, // Ctrl+R
    find, // Ctrl+F: search the chat; in the middle of a line one to the right
    stash, // Ctrl+S: what is typed is put away, or comes back
    edit, // Ctrl+G: the line in the user's editor
    expand_last, // Ctrl+O
    think_view, // Ctrl+T
    yank, // Ctrl+Y
    undo, // Ctrl+Z, Ctrl+_
    escape, // lone Esc
    interrupt, // Ctrl+C
    eof, // Ctrl+D
    paste, // Ctrl+V: a picture in the clipboard comes by no other key
    focus_in, // the window has the keyboard, or not
    focus_out,
    scheme, // the terminal went from dark to light, or back: its background has to be asked anew
    tone: [3]u8, // its answer
    paste_begin,
    paste_end,
    page_up,
    page_down,
    mouse: Mouse, // on a screen of its own (screen.zig)
    look, // Ctrl+X: the row that a right click opens (at_mouse.zig)
    clip, // a packet of the terminal's clipboard is whole (far_clip.zig)

    pub fn bytes(k: *const Key) []const u8 {
        return k.char.b[0..k.char.n];
    }
};

pub const Mouse = struct { what: enum { up, down, press, drag, release, move, menu }, x: u16, y: u16, shift: bool = false }; // up, down: the wheel; from 0

/// "<0;12;5" and M or m: the left button and the wheel.
fn mouse(p: []const u8, low: bool) ?Key {
    var n: [3]u16 = undefined;
    var it = std.mem.splitScalar(u8, p[1..], ';');
    for (&n) |*x| x.* = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    if (n[1] == 0 or n[2] == 0) return null;
    return .{
        .mouse = .{
            .x = n[1] - 1,
            .y = n[2] - 1,
            .shift = n[0] & 4 != 0, // (28: Shift, Alt, Ctrl: only Shift is kept)
            .what = if ((n[0] == 2 or n[0] == 16) and !low) .menu else switch (n[0] & ~@as(u16, 28)) {
                64 => .up,
                65 => .down,
                0 => if (low) .release else .press,
                32 => .drag,
                35 => .move, // (with nothing held; only where it was asked for: hand.zig)
                else => return null,
            },
        },
    };
}

pub const Parser = struct {
    state: enum { ground, esc, csi, ss3, utf8, osc, st } = .ground,
    params: [16]u8 = undefined,
    np: usize = 0,
    answer: bool = false, // "$" and the like in a sequence: the terminal's answer to a question, no key
    u: [4]u8 = undefined,
    un: u3 = 0,
    uneed: u3 = 0,
    said: [40]u8 = undefined, // an answer of the terminal's, as far as it matters
    said_n: usize = 0,
    clips: ?*Clips = null, // who takes the packets of the clipboard

    /// One byte in; a key out once a sequence completes.
    pub fn feed(p: *Parser, b: u8) ?Key {
        switch (p.state) {
            .ground => return p.ground(b),
            .utf8 => {
                if (b & 0xc0 != 0x80) { // broken sequence: drop it, read b afresh
                    p.state = .ground;
                    return p.ground(b);
                }
                p.u[p.un] = b;
                p.un += 1;
                if (p.un < p.uneed) return null;
                p.state = .ground;
                // overlong, surrogate, above U+10FFFF and C1 sequences are not typed characters
                if (!std.unicode.utf8ValidateSlice(p.u[0..p.un]) or (p.un == 2 and p.u[0] == 0xc2 and text.c1(p.u[1]))) return null;
                return .{ .char = .{ .b = p.u, .n = p.un } };
            },
            .esc => {
                p.state = .ground;
                return switch (b) {
                    '[' => blk: {
                        p.state = .csi;
                        p.np = 0;
                        p.answer = false;
                        break :blk null;
                    },
                    'O' => blk: {
                        p.state = .ss3;
                        break :blk null;
                    },
                    ']', '_', 'P', 'X', '^' => blk: { // the terminal's own answer, late
                        p.state = .osc;
                        p.said_n = 0;
                        p.keep(0x1b);
                        p.keep(b);
                        break :blk null;
                    },
                    0x1b => blk: {
                        p.state = .esc;
                        break :blk null;
                    },
                    else => withAlt(b),
                };
            },
            .osc => {
                const x = p.packet();
                if (b != 7 and b != 0x1b) {
                    if (x) |c| {
                        if (b > 0x20 and b < 0x7f) c.byte(b) else { // (its end was lost: this is a key)
                            p.state = .ground;
                            return p.ground(b);
                        }
                    }
                    p.keep(b);
                    return null;
                }
                p.state = if (b == 7) .ground else .st; // its end is BEL, or ESC \\
                if (x != null) return .clip;
                return if (theme.parse(p.said[0..p.said_n])) |c| .{ .tone = c } else null;
            },
            .st => { // (that ESC was no key, also when the rest of it comes late)
                p.state = if (b == '\\') .ground else .esc;
                return if (b == '\\') null else p.feed(b);
            },
            .ss3 => {
                p.state = .ground;
                return if (b == 'M') .enter else final(b, ""); // (Enter of the number pad)
            },
            .csi => {
                if (b >= 0x30 and b <= 0x3f) {
                    if (p.np < p.params.len) {
                        p.params[p.np] = b;
                        p.np += 1;
                    }
                    return null;
                }
                if (b >= 0x20 and b <= 0x2f) {
                    p.answer = true;
                    return null;
                }
                p.state = .ground;
                if (b < 0x20) return p.ground(b); // cut off: this is the next key
                if (b < 0x40 or b > 0x7e or p.answer) return null;
                return final(b, p.params[0..p.np]);
            },
        }
    }

    /// In a packet of the clipboard, which has more bytes than `said` keeps.
    pub fn packet(p: *const Parser) ?*Clips {
        return if (p.state == .osc and std.mem.startsWith(u8, p.said[0..p.said_n], far_clip.start)) p.clips else null;
    }

    fn keep(p: *Parser, b: u8) void {
        if (p.said_n == p.said.len) return; // (a picture's answer, or a long one that is none of ours)
        p.said[p.said_n] = b;
        p.said_n += 1;
    }

    /// A lone ESC in time: the Escape key.
    pub fn timeout(p: *Parser) ?Key {
        if (p.state == .esc) {
            p.state = .ground;
            return .escape;
        }
        if (p.state != .ground) { // Alt+[ / Alt+O or a cut sequence: give up, do not eat the next keys
            p.state = .ground;
            p.np = 0;
        }
        return null;
    }

    /// Whether `s`, read in one piece, is one key that the user pressed, and not a part of a paste
    /// or the rest of a sequence. A letter can be both: it is one after a pause.
    pub fn alone(p: *const Parser, s: []const u8, pause: bool) bool {
        if (s.len == 0) return false;
        var q: Parser = .{};
        for (s[0 .. s.len - 1]) |b| if (q.feed(b) != null) return false;
        const k = q.feed(s[s.len - 1]) orelse return false;
        if (k == .interrupt) return true; // Ctrl+C, always
        if (!pause) return false;
        if (s.len == 1 and (s[0] < 0x20 or s[0] == 0x7f)) return true;
        if (p.pending() and s[0] != 0x1b) return false; // (no sequence goes on with an ESC)
        return k != .paste_end and k != .mouse and k != .focus_in and k != .focus_out and k != .scheme and k != .tone and k != .clip;
    }

    pub fn pending(p: *const Parser) bool {
        return p.state != .ground;
    }

    fn ground(p: *Parser, b: u8) ?Key {
        return switch (b) {
            0x1b => blk: {
                p.state = .esc;
                break :blk null;
            },
            '\r' => .enter, // raw Enter; '\n' below is Ctrl+J (ICRNL off in term.Raw)
            0x0a => .newline_ctrl,
            0x7f, 0x08 => .backspace,
            0x01 => .home,
            0x05 => .end,
            0x02 => .background, // Ctrl+B
            0x06 => .find,
            0x07 => .edit,
            0x13 => .stash,
            0x10 => .up,
            0x0e => .down,
            0x0b => .kill_end,
            0x15 => .kill_start,
            0x17 => .kill_word,
            0x0c => .clear_screen,
            '\t' => .tab,
            0x12 => .history_search, // Ctrl+R
            0x0f => .expand_last,
            0x14 => .think_view,
            0x19 => .yank,
            0x1a, 0x1f => .undo,
            0x03 => .interrupt,
            0x04 => .eof,
            0x16 => .paste,
            0x18 => .look,
            0x00, 0x11, 0x1c...0x1e => null,
            0x20...0x7e => .{ .char = .{ .b = .{ b, 0, 0, 0 }, .n = 1 } },
            else => blk: {
                const need = text.seqLen(b);
                if (need < 2 or b & 0xc0 == 0x80) break :blk null;
                p.u[0] = b;
                p.un = 1;
                p.uneed = @intCast(need);
                p.state = .utf8;
                break :blk null;
            },
        };
    }

    fn final(b: u8, params: []const u8) ?Key {
        if (params.len > 1 and params[0] == '<') return if (b == 'M' or b == 'm') mouse(params, b == 'm') else null;
        if (b == 'n' and (std.mem.eql(u8, params, "?997;1") or std.mem.eql(u8, params, "?997;2"))) return .scheme;
        if (params.len > 0 and params[0] >= '<') return null; // "?1u": an answer
        var it = std.mem.splitScalar(u8, params, ';');
        const first = it.next() orelse "";
        const second = it.next() orelse "";
        if (std.mem.endsWith(u8, second, ":3")) return null; // it was let go
        const m = held(second);
        const jump = m & (ctrl | alt) != 0; // turns arrows into word jumps
        return switch (b) {
            'A' => .up,
            'B' => .down,
            'C' => if (m & cmd != 0) .end else if (jump) .word_right else .right,
            'D' => if (m & cmd != 0) .home else if (jump) .word_left else .left,
            'I' => if (params.len == 0) .focus_in else null,
            'O' => if (params.len == 0) .focus_out else null,
            'Z' => .back_tab,
            'H' => .home,
            'F' => .end,
            'u' => coded(first, m),
            '~' => switch (number(first) orelse return null) {
                1, 7 => .home,
                4, 8 => .end,
                3 => if (jump) .kill_next else .delete,
                5 => .page_up,
                6 => .page_down,
                27 => coded(it.next() orelse "", m),
                200 => .paste_begin,
                201 => .paste_end,
                else => null,
            },
            else => null,
        };
    }

    const shift = 1;
    const alt = 2;
    const ctrl = 4;
    const cmd = 8;

    /// What is held with a key: "5" is Ctrl, 1 and then the bits. Caps Lock and Num Lock do not count.
    fn held(s: []const u8) u32 {
        return ((number(s) orelse 1) -| 1) & 63;
    }

    /// "5:1" is 5.
    fn number(s: []const u8) ?u32 {
        return std.fmt.parseInt(u32, s[0 .. std.mem.indexOfScalar(u8, s, ':') orelse s.len], 10) catch null;
    }

    /// A key by its letter: "13;2u" is Shift+Enter (kitty's keyboard protocol, which Ghostty,
    /// foot, Alacritty and others speak too), "27;2;13~" the same from xterm and tmux. "1089::99"
    /// is the key that has a c on it in another alphabet.
    fn coded(s: []const u8, m: u32) ?Key {
        var it = std.mem.splitScalar(u8, s, ':');
        var c = number(it.next() orelse "") orelse return null;
        if (c > 0x7f and m & (ctrl | alt) != 0) {
            _ = it.next();
            c = number(it.next() orelse "") orelse c;
        }
        const jump = m & (ctrl | alt) != 0;
        switch (c) {
            13, 57414 => return if (m & (shift | alt | ctrl) != 0) .newline else .enter,
            27 => return .escape,
            9 => return if (m & shift != 0) .back_tab else if (m == 0) .tab else null,
            8, 127 => return if (m & cmd != 0) .kill_start else if (jump) .kill_word else .backspace,
            // the number pad
            57399...57408 => c = '0' + (c - 57399),
            57409...57413 => c = "./*-+"[c - 57409],
            57415 => c = '=',
            57417 => return if (jump) .word_left else .left,
            57418 => return if (jump) .word_right else .right,
            57419 => return .up,
            57420 => return .down,
            57421 => return .page_up,
            57422 => return .page_down,
            57423 => return .home,
            57424 => return .end,
            57426 => return if (jump) .kill_next else .delete,
            57344...57398, 57416, 57425, 57427...63743 => return null, // F13, volume and the like
            else => {},
        }
        if (m & cmd != 0) return null;
        if (m & ctrl != 0) {
            if (c == '-' or c == '_' or c == '/') return .undo;
            if (c == '[') return .escape;
            if (m & shift != 0 or c < 'a' or c > 'z') return null; // (Ctrl+Shift+C is the terminal's own)
            var p: Parser = .{};
            return p.ground(@intCast(c & 0x1f));
        }
        if (m & alt != 0) return if (c < 0x80) withAlt(@intCast(c)) else null;
        if (c < 0x20) return null;
        var k: Key = .{ .char = .{ .b = undefined, .n = 0 } };
        k.char.n = @intCast(std.unicode.utf8Encode(std.math.cast(u21, c) orelse return null, &k.char.b) catch return null);
        return k;
    }

    fn withAlt(b: u8) ?Key {
        return switch (b) {
            '\r', '\n' => .newline,
            'b', 'B' => .word_left,
            'f', 'F' => .word_right,
            'd', 'D' => .kill_next,
            0x7f, 0x08 => .kill_word,
            'v', 'V' => if (@import("builtin").os.tag == .windows) .paste else null, // (Windows Terminal keeps Ctrl+V, and brings only text by it)
            else => null,
        };
    }
};

fn keysOf(s: []const u8, out: []Key) []Key {
    var p: Parser = .{};
    var n: usize = 0;
    for (s) |b| if (p.feed(b)) |k| {
        out[n] = k;
        n += 1;
    };
    return out[0..n];
}

test "the mouse and the page keys" {
    var buf: [16]Key = undefined;
    const ks = keysOf("\x1b[<64;5;7M\x1b[<65;5;7M\x1b[<0;1;1M\x1b[<36;200;60M\x1b[<0;3;2m\x1b[<35;1;1M\x1b[<0;0;1M\x1b[5~\x1b[6~a", &buf);
    try std.testing.expectEqual(@as(usize, 9), ks.len);
    for ([_]Mouse{ .{ .what = .up, .x = 4, .y = 6 }, .{ .what = .down, .x = 4, .y = 6 }, .{ .what = .press, .x = 0, .y = 0 }, .{ .what = .drag, .x = 199, .y = 59, .shift = true }, .{ .what = .release, .x = 2, .y = 1 }, .{ .what = .move, .x = 0, .y = 0 } }, ks[0..6]) |w, k| try std.testing.expectEqual(w, k.mouse);
    var mb: [4]Key = undefined;
    const ms = keysOf("\x1b[<4;10;3M\x1b[<32;10;3M", &mb);
    try std.testing.expect(ms.len == 2 and ms[0].mouse.what == .press and ms[0].mouse.shift and !ms[1].mouse.shift); // Shift+click extends a selection (composer/mouse.zig)
    try std.testing.expect(ks[6] == .page_up and ks[7] == .page_down and ks[8] == .char);
}

test "escape sequences, UTF-8 and paste marks" {
    var buf: [16]Key = undefined;
    const ks = keysOf("\x1b[A\x1b[1;5C\x1bOH\x1b[3~\x1b\r\x1b[200~é\x1b[201~\x03", &buf);
    const want = [_]std.meta.Tag(Key){ .up, .word_right, .home, .delete, .newline, .paste_begin, .char, .paste_end, .interrupt };
    try std.testing.expectEqual(want.len, ks.len);
    for (want, ks) |w, k| try std.testing.expectEqual(w, std.meta.activeTag(k));
    try std.testing.expectEqualStrings("é", ks[6].bytes());
    // Shift+Enter in its two encodings is a new line, not a send
    const se = keysOf("\x1b[13;2u\x1b[27;2;13~\r", &buf);
    try std.testing.expectEqual(@as(usize, 3), se.len);
    try std.testing.expect(se[0] == .newline and se[1] == .newline and se[2] == .enter);
    var p: Parser = .{};
    try std.testing.expect(p.feed(0x1b) == null);
    try std.testing.expectEqual(Key.escape, p.timeout().?);
    try std.testing.expectEqualStrings("x", p.feed('x').?.bytes());
    // Ctrl+J / Ctrl+R / Ctrl+O are their own keys, not swallowed
    const extra = keysOf("\n\x12\x0f", &buf);
    try std.testing.expectEqual(@as(usize, 3), extra.len);
    try std.testing.expect(extra[0] == .newline_ctrl and extra[1] == .history_search and extra[2] == .expand_last);
    const late = keysOf("a\x1b_Gi=31;OK\x1b\\b\x16", &buf);
    try std.testing.expect(late.len == 3 and late[1].bytes()[0] == 'b' and late[2] == .paste);
}

test "every key means the same in the old encoding, in kitty's and in xterm's" {
    var b1: [4]Key = undefined;
    var b2: [4]Key = undefined;
    // as kitty 0.51 encodes them, without and with its protocol (flags 1 and 4)
    for ([_][2][]const u8{
        .{ "\r", "\x1b[57414u" },        .{ "\x1b\r", "\x1b[13;3u" },     .{ "\x1b\r", "\x1b[13;2u" },    .{ "\x1b\r", "\x1b[13;5u" },     .{ "\x1b\r", "\x1b[27;2;13~" },
        .{ "\x1b[Z", "\x1b[9;2u" },      .{ "\x7f", "\x1b[127;2u" },      .{ "\x1b\x7f", "\x1b[127;3u" }, .{ "\x1b\x7f", "\x1b[127;5u" },  .{ "\x1b[A", "\x1b[1;129A" },
        .{ "\x1b[1;5D", "\x1b[1;133D" }, .{ "\x1b[1;3C", "\x1b[1;5C" },   .{ "\x1b[D", "\x1b[57417u" },   .{ "\x1b[H", "\x1b[57423u" },    .{ "\x1b[3~", "\x1b[57426u" },
        .{ "\x03", "\x1b[99;5u" },       .{ "\x03", "\x1b[1089::99;5u" }, .{ "\x03", "\x1b[99;69u" },     .{ "\x03", "\x1b[27;5;99~" },    .{ "\x04", "\x1b[100;5u" },
        .{ "\x12", "\x1b[114;5u" },      .{ "\x15", "\x1b[117;5u" },      .{ "\x0f", "\x1b[111;5u" },     .{ "\x1a", "\x1b[122;5u" },      .{ "\x1f", "\x1b[45:95;6u" },
        .{ "\x1f", "\x1b[47;5u" },       .{ "\x16", "\x1b[118;5u" },      .{ "\x14", "\x1b[116;5u" },     .{ "\x0c", "\x1b[108;5u" },      .{ "\n", "\x1b[106;5u" },
        .{ "\x0b", "\x1b[107;5u" },      .{ "\x17", "\x1b[119;5u" },      .{ "\x01", "\x1b[97;5u" },      .{ "\x05", "\x1b[101;5u" },      .{ "\x02", "\x1b[98;5u" },
        .{ "\x13", "\x1b[115;5u" },      .{ "\x13", "\x1b[27;5;115~" },   .{ "\x19", "\x1b[121;5u" },     .{ "\x10", "\x1b[112;5u" },      .{ "\x0e", "\x1b[110;5u" },
        .{ "\x1bb", "\x1b[98;3u" },      .{ "\x1bF", "\x1b[102:70;4u" },  .{ "\x1bd", "\x1b[100;3u" },    .{ "\x1b[3;5~", "\x1b[3;133~" }, .{ "5", "\x1b[57404;129u" },
        .{ "+", "\x1b[57413u" },         .{ "\x1b[5~", "\x1b[5;2~" },
        .{ "é", "\x1b[233u" },
    }) |x| {
        errdefer std.debug.print("{f} {f}\n", .{ std.ascii.hexEscape(x[0], .lower), std.ascii.hexEscape(x[1], .lower) });
        const old = keysOf(x[0], &b1);
        const new = keysOf(x[1], &b2);
        try std.testing.expect(old.len == 1 and new.len == 1);
        try std.testing.expectEqual(std.meta.activeTag(old[0]), std.meta.activeTag(new[0]));
        if (old[0] == .char) try std.testing.expectEqualStrings(old[0].bytes(), new[0].bytes());
    }
    try std.testing.expect(keysOf("\x1b[27u", &b1)[0] == .escape and keysOf("\x1b[127;9u", &b2)[0] == .kill_start);
    // not ours: Ctrl+Shift+C, Cmd+C, Ctrl+Space, a key that was let go, F13, volume
    try std.testing.expectEqual(@as(usize, 0), keysOf("\x1b[99:67;6u\x1b[99;9u\x1b[32;5u\x1b[97;5:3u\x1b[57376u\x1b[57439u", &b1).len);
    var p: Parser = .{};
    try std.testing.expect(p.alone("\x1b[99;5u", false) and p.alone("\x1b[27u", true));
}

test "a late answer of the terminal is not typed, and a cut sequence does not eat the next key" {
    var buf: [16]Key = undefined;
    // (mode 2026, twice; its name; which keys it can tell apart; a colour, which is a key of its own) between a and b
    const ks = keysOf("a\x1b[?2026;2$y\x1b[?2026;0$y\x1bP>|zellij(1)\x1b\\\x1b[?1u\x1b[?62;22c\x1b]11;rgb:1/1/1\x1b\\b", &buf);
    try std.testing.expect(ks.len == 3 and ks[1] == .tone);
    try std.testing.expectEqualStrings("b", ks[2].bytes());
    const cut = keysOf("\x1b[1;5\r\x1b[20\x1b[A", &buf);
    try std.testing.expect(cut.len == 2 and cut[0] == .enter and cut[1] == .up);
}

test "the terminal turns dark or light: it says so, and its answer comes as one, never as typed text" {
    var buf: [16]Key = undefined;
    const st = "\x1b]11;rgb:ffff/fefe/fdfd";
    const ks = keysOf("\x1b[?997;2na" ++ st ++ "\x1b\\b" ++ st ++ "\x07c\x1b[?997;1n\x1b[?997;3n\x1b]11;rgb:zz\x07\x1b]12;rgb:1/1/1\x07\x1b_Gi=1;" ++ @as([200]u8, @splat('x')) ++ "\x1b\\d", &buf);
    const want = [_]std.meta.Tag(Key){ .scheme, .char, .tone, .char, .tone, .char, .scheme, .char };
    try std.testing.expectEqual(want.len, ks.len);
    for (want, ks) |w, k| try std.testing.expectEqual(w, std.meta.activeTag(k));
    for ([_]usize{ 2, 4 }) |i| try std.testing.expectEqual([3]u8{ 255, 254, 253 }, ks[i].tone);
    // in two parts, as it can come over ssh
    var p: Parser = .{};
    for (st[0..9]) |b| try std.testing.expect(p.feed(b) == null);
    try std.testing.expect(p.pending());
    for (st[9..]) |b| try std.testing.expect(p.feed(b) == null);
    try std.testing.expect(p.feed(7).? == .tone and !p.pending());
    // it is no key of the user's
    for ([_][]const u8{ st ++ "\x07", st ++ "\x1b\\", "\x1b[?997;1n" }) |x| try std.testing.expect(!(Parser{}).alone(x, true));
}

test "one key by itself is told from the rest of a paste" {
    var p: Parser = .{};
    for ([_][]const u8{ "\r", "\x7f", "\x1b[D", "x", "é" }) |k| try std.testing.expect(p.alone(k, true) and !p.alone(k, false));
    try std.testing.expect(p.alone("\x03", false));
    for ([_][]const u8{ "", "\x1b", "\x1b[201~", "\x1b[20", "ab", "\r\r", "a\r", "\x1b[<64;5;7M" }) |k| try std.testing.expect(!p.alone(k, true));
    for ("\x1b[20") |b| _ = p.feed(b);
    try std.testing.expect(!p.alone("1", true) and p.alone("\r", true)); // "1~" ends the paste's mark
}

test "invalid UTF-8 and C1 sequences are not typed characters; a cut Alt+[ does not eat the next key" {
    var p: Parser = .{};
    for ([_]u8{ 0xe0, 0x80, 0x80 }) |b| try std.testing.expect(p.feed(b) == null); // overlong
    for ([_]u8{ 0xed, 0xa0, 0x80 }) |b| try std.testing.expect(p.feed(b) == null); // surrogate
    for ([_]u8{ 0xc2, 0x9b }) |b| try std.testing.expect(p.feed(b) == null); // C1 CSI
    try std.testing.expect(p.feed('h').? == .char);
    for ([_]u8{ 0xe6, 0x97, 0xa5 }) |b| _ = p.feed(b); // 日 still types
    try std.testing.expect(p.feed(0x1b) == null);
    try std.testing.expect(p.feed('[') == null);
    try std.testing.expect(p.timeout() == null);
    try std.testing.expect(!p.pending());
    try std.testing.expect(p.feed('h').? == .char);
}
