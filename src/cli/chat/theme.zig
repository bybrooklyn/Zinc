//! The chat's colours. The terminal is asked for its background, so a code block and your
//! own message can stand on a tone a little off it, dark or light; unknown: no tones.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const term = @import("term.zig");
const pictures = @import("pictures.zig");

// ---- the one table: every colour and mark of the terminal has its name here, and one meaning ----

pub const reset = "\x1b[0m";
pub const off_dim = "\x1b[0;2m";
pub const dim = "\x1b[2m"; // what steps back. Our own grey where the background is known (cells.zig)
pub const bold = "\x1b[1m";
pub const italic = "\x1b[3m";
pub const link = "\x1b[4m";
pub const struck = "\x1b[9m";
pub const live = "\x1b[1;93m"; // what goes on now, a question, a mode that is not the usual one
pub const cool = "\x1b[1;2m"; // a step that has just begun: our grey, but bold,
pub const hot = "\x1b[1;38;5;208m"; // and one that takes long: orange, as cells.zig sends it
pub const picked = "\x1b[1m"; // the row that Enter takes
pub const code = "\x1b[94m"; // in prose, a file or folder that a click opens: the terminal's bright blue
pub const good = "\x1b[32m"; // came in, went well
pub const bad = "\x1b[31m"; // went out, failed
pub const warn = "\x1b[33m"; // look at this
pub const kw = "\x1b[1m"; // a keyword in code,
pub const note = "\x1b[2;3m"; // and a comment; the model's thinking
pub const invert = "\x1b[7m";
pub const invert_off = "\x1b[27m";

pub const dot = "●"; // before the model's words, and a change
pub const pick = "›"; // before yours, and what is chosen
pub const spin = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// The live line heats up: how long the step that runs has been running shows in its colour. Three
/// fixed steps, nothing in between, and never red: that is for errors.
pub fn heat(ms: i64) []const u8 {
    return if (ms < 10_000) cool else if (ms < 60_000) live else hot;
}

test "theme: a step is grey, yellow after 10 seconds, orange after a minute" {
    for ([_]struct { i64, []const u8 }{ .{ 0, cool }, .{ 9_000, cool }, .{ 11_000, live }, .{ 59_000, live }, .{ 61_000, hot }, .{ 3_600_000, hot } }) |x| try std.testing.expectEqualStrings(x[1], heat(x[0]));
}

pub const Theme = struct {
    /// backgrounds, as SGR sequences ("" on an unknown terminal)
    panel: Tone = .{},
    user: Tone = .{},
    add: Tone = .{},
    del: Tone = .{},
    add_word: Tone = .{}, // the words that changed
    del_word: Tone = .{},
    grey: u32 = 0, // `dim`, as cells.zig has colours; 0: the terminal's own
    warm: u32 = 0, // `live` on a light ground, the same way
    glow: u32 = 0, // and `hot`; 0: it stays yellow
    few: bool = false, // the terminal has only 16 colours
    rule: Tone = .{ .b = [_]u8{ 0x1b, '[', '2', 'm' } ++ @as([36]u8, @splat(0)), .n = 4 }, // lines across
    bg: ?[3]u8 = null,
    full: bool = false, // 24-bit colour
    pictures: bool = false, // the terminal draws them (pictures.zig)
    keys: bool = false, // it can tell Shift+Enter from Enter, and more (kitty's keyboard protocol)
    sync: bool = false, // it can hold a picture back until all of it is there (mode 2026)

    pub const Tone = struct {
        b: [40]u8 = undefined,
        n: usize = 0,

        pub fn of(s: []const u8) Tone {
            var t: Tone = .{ .n = s.len };
            @memcpy(t.b[0..s.len], s);
            return t;
        }

        pub fn seq(t: *const Tone) []const u8 {
            return t.b[0..t.n];
        }
    };

    /// What stands here for a tone of `old`, the theme before; null: `e` is none of its tones.
    pub fn now(t: *const Theme, old: *const Theme, e: []const u8) ?[]const u8 {
        inline for (.{ "user", "add", "del", "add_word", "del_word", "rule", "panel" }) |k| {
            if (@field(old, k).n > 0 and std.mem.eql(u8, @field(old, k).seq(), e)) return @field(t, k).seq();
        }
        return null;
    }
};

const Rgb = [3]u8;

/// The tones for a background. `full`: the terminal has 24-bit colour.
pub fn from(bg: Rgb, full: bool) Theme {
    const light = @as(u32, bg[0]) * 3 + @as(u32, bg[1]) * 6 + bg[2] > 1280;
    // (yours: well off a black ground, less off a grey one, or the grey on it cannot be read)
    const user: u32 = if (light) 7 else @max(8, 19 -| @max(bg[0], bg[1], bg[2]) / 5);
    var t: Theme = .{ .bg = bg, .full = full, .panel = tone(bg, light, 6, full), .user = tone(bg, light, user, full) };
    const green: Rgb, const red: Rgb = if (light) .{ .{ 0, 170, 40 }, .{ 225, 40, 40 } } else .{ .{ 40, 200, 90 }, .{ 232, 60, 58 } };
    t.add = mix(bg, green, if (light) 13 else 16, full);
    t.del = mix(bg, red, if (light) 13 else 18, full);
    t.add_word = mix(bg, green, if (light) 29 else 37, full);
    t.del_word = mix(bg, red, if (light) 29 else 40, full);
    // greys that can be read on it: 4.5 to 1 and more
    const g: u8 = if (light) 0x6b else 0xa6;
    const l: u8 = if (light) 0xa8 else 0x70;
    t.grey = if (full) 3 << 24 | @as(u32, g) << 16 | @as(u32, g) << 8 | g else 2 << 24 | @as(u32, if (light) 242 else 248);
    t.glow = if (full) 3 << 24 | @as(u32, if (light) 0xc04000 else 0xff8018) else 2 << 24 | @as(u32, if (light) 130 else 208);
    if (light) t.warm = if (full) 3 << 24 | 0x884900 else 2 << 24 | 94;
    var b: [40]u8 = undefined;
    t.rule = .of(if (full) std.fmt.bufPrint(&b, "\x1b[38;2;{d};{d};{d}m", .{ l, l, l }) catch unreachable else if (light) "\x1b[38;5;248m" else "\x1b[38;5;242m");
    return t;
}

/// `bg` moved `pct` % towards white, or towards black on a light one.
fn tone(bg: Rgb, light: bool, pct: u32, full: bool) Theme.Tone {
    return mix(bg, if (light) .{ 0, 0, 0 } else .{ 255, 255, 255 }, pct, full);
}

fn mix(bg: Rgb, to: Rgb, pct: u32, full: bool) Theme.Tone {
    var c: Rgb = undefined;
    for (bg, to, &c) |v, x, *o| o.* = @intCast((@as(u32, v) * (100 - pct) + @as(u32, x) * pct) / 100);
    var b: [40]u8 = undefined;
    if (!full and !(to[0] == to[1] and to[1] == to[2])) return .{}; // no such tone in 256 colours
    const s = if (full)
        std.fmt.bufPrint(&b, "\x1b[48;2;{d};{d};{d}m", .{ c[0], c[1], c[2] }) catch unreachable
    else // the grey ramp: 232 is 8, each step 10
        std.fmt.bufPrint(&b, "\x1b[48;5;{d}m", .{232 + @as(u32, @min(23, ((@as(u32, c[0]) + c[1] + c[2]) / 3 -| 3) / 10))}) catch unreachable;
    return .of(s);
}

/// "ESC ] 11 ; rgb:1a1a/1b1b/2626 ST": the background in an answer; null when it has none.
pub fn parse(s: []const u8) ?Rgb {
    const at = std.mem.indexOf(u8, s, "\x1b]11;rgb") orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, s, at, ':') orelse return null;
    var it = std.mem.splitScalar(u8, s[colon + 1 ..], '/');
    var c: Rgb = undefined;
    for (&c) |*o| {
        const part = it.next() orelse return null;
        const n = std.mem.indexOfNone(u8, part, "0123456789abcdefABCDEF") orelse part.len;
        if (n < 1 or n > 4) return null;
        const v = std.fmt.parseInt(u32, part[0..n], 16) catch return null;
        o.* = @intCast(v * 255 / ((@as(u32, 1) << @intCast(4 * n)) - 1));
    }
    return c;
}

/// Ask (raw mode is on). A request every terminal answers goes along, so one that does not
/// know its colours costs no wait. What was typed meanwhile goes to `keys`.
pub fn ask(gpa: std.mem.Allocator, out: *std.Io.Writer, keys: *std.ArrayList(u8)) Theme {
    out.writeAll("\x1b]11;?\x1b\\") catch return .{};
    const pics = !pictures.wrapped();
    if (pics) out.writeAll(pictures.ask) catch return .{};
    // (a terminal that does not know such a question may print its last letter)
    out.writeAll("\x1b[?u" ++ "\x1b[?2026$p\r\x1b[K" ++ "\x1b[c") catch return .{};
    out.flush() catch return .{};
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    const t0 = term.nowMs();
    const most: i64 = if (term.far()) 1500 else 300; // the answers have a way to go
    while (n < buf.len and term.nowMs() - t0 < most) {
        var eof = false;
        n += term.readSome(0, buf[n..], 100, &eof);
        if (eof or deviceEnd(buf[0..n]) != null) break;
    }
    const s = buf[0..n];
    const bg = parse(s);
    rest(gpa, s, keys);
    const full = fullColour(env("COLORTERM"), env("TERM"));
    var t: Theme = if (bg) |c| from(c, full) else .{};
    t.few = !full and std.mem.indexOf(u8, env("TERM"), "256") == null;
    if (t.few) t.glow = 0;
    t.sync = synced(s);
    t.keys = tellsKeys(s);
    t.pictures = pics and pictures.answered(s, pictures.known_name());
    return t;
}

/// The next "ESC [ ? ..." from `i` on.
fn private(s: []const u8, i: usize) ?[]const u8 {
    const at = std.mem.indexOfPos(u8, s, i, "\x1b[?") orelse return null;
    for (s[at + 3 ..], at + 4..) |c, e| if (c >= 0x40 and c <= 0x7e) return s[at..e];
    return null;
}

/// Where "ESC [ ? ... c", the answer to the last question, ends in `s`.
fn deviceEnd(s: []const u8) ?usize {
    var i: usize = 0;
    while (private(s, i)) |x| {
        i = @intFromPtr(x.ptr) - @intFromPtr(s.ptr) + x.len;
        if (x[x.len - 1] == 'c') return i;
    }
    return null;
}

/// "ESC [ ? 2026 ; 2 $ y": it knows mode 2026 (0: it does not, 4: it never holds back).
fn synced(s: []const u8) bool {
    const key = "\x1b[?2026;";
    const at = (std.mem.indexOf(u8, s, key) orelse return false) + key.len;
    return at < s.len and s[at] >= '1' and s[at] <= '3';
}

/// "ESC [ ? 0 u": it answers with the keys it tells apart already, so it knows the protocol.
fn tellsKeys(s: []const u8) bool {
    var i: usize = 0;
    while (private(s, i)) |x| {
        i = @intFromPtr(x.ptr) - @intFromPtr(s.ptr) + x.len;
        if (x[x.len - 1] == 'u') return true;
    }
    return false;
}

/// `s` without the answers.
fn rest(gpa: std.mem.Allocator, s: []const u8, keys: *std.ArrayList(u8)) void {
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "\x1b]11;") or std.mem.startsWith(u8, s[i..], "\x1b_G")) {
            const bel = std.mem.indexOfScalarPos(u8, s, i, 7) orelse s.len;
            const st = std.mem.indexOfPos(u8, s, i, "\x1b\\") orelse s.len;
            i = if (st < bel) st + 2 else @min(bel + 1, s.len);
        } else if (std.mem.startsWith(u8, s[i..], "\x1b[?")) {
            i += (private(s[i..], 0) orelse s[i..]).len;
        } else {
            keys.append(gpa, s[i]) catch {};
            i += 1;
        }
    }
}

test "chat theme: the terminal's answer is read, and typed keys around it are kept" {
    const a = std.testing.allocator;
    const s = "he\x1b]11;rgb:1a1a/1b1b/2626\x1b\\l\x1b[?62;22cp";
    try std.testing.expectEqual(Rgb{ 0x1a, 0x1b, 0x26 }, parse(s).?);
    try std.testing.expectEqual(Rgb{ 255, 255, 255 }, parse("\x1b]11;rgb:ff/ff/ff\x07").?);
    try std.testing.expect(parse("\x1b[?62c") == null and parse("\x1b]11;rgb:zz/1/1\x07") == null);
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(a);
    rest(a, s, &keys);
    try std.testing.expectEqualStrings("help", keys.items);
    keys.clearRetainingCapacity();
    const all = "a\x1b]11;rgb:1/1/1\x1b\\\x1b_Gi=31;OK\x1b\\b\x1b_Gi=32,e=T,U=1;OK\x1b\\\x1b[?2026;2$yc\x1b[?0u\x1b[?62cd";
    rest(a, all, &keys);
    try std.testing.expectEqualStrings("abcd", keys.items);
    try std.testing.expectEqual(all.len - 1, deviceEnd(all).?);
    try std.testing.expect(deviceEnd("\x1b[?2026;2$yc") == null);
    try std.testing.expect(tellsKeys(all) and !tellsKeys("\x1b[?62;4c\x1b[?2026;2$y"));
    try std.testing.expect(synced(all) and !synced("\x1b[?2026;0$y") and !synced("\x1b[?62c"));
}

test "chat theme: tones move off the background, to both sides, in both colour depths" {
    try std.testing.expectEqualStrings("\x1b[48;2;24;24;24m", from(.{ 10, 10, 10 }, true).panel.seq());
    try std.testing.expectEqualStrings("\x1b[48;2;48;48;48m", from(.{ 0, 0, 0 }, true).user.seq());
    try std.testing.expectEqualStrings("\x1b[48;2;6;32;14m", from(.{ 0, 0, 0 }, true).add.seq());
    try std.testing.expectEqualStrings("\x1b[48;2;239;239;239m", from(.{ 255, 255, 255 }, true).panel.seq());
    try std.testing.expect(std.mem.startsWith(u8, from(.{ 10, 10, 10 }, false).panel.seq(), "\x1b[48;5;23"));
    try std.testing.expectEqualStrings("", (Theme{}).panel.seq());
}

test "chat theme: grey can be read on every background, 4.5 to 1" {
    const T = struct {
        fn light(c: [3]u8) f64 {
            var s: f64 = 0;
            for (c, [_]f64{ 0.2126, 0.7152, 0.0722 }) |x, k| {
                const v = @as(f64, @floatFromInt(x)) / 255;
                s += k * if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
            }
            return s;
        }
        fn contrast(x: [3]u8, y: [3]u8) f64 {
            const p = light(x);
            const q = light(y);
            return (@max(p, q) + 0.05) / (@min(p, q) + 0.05);
        }
        /// The three numbers at the end of "ESC [ 48;2;r;g;b m".
        fn rgb(s: []const u8) ![3]u8 {
            var c: [3]u8 = undefined;
            var it = std.mem.splitScalar(u8, s[7 .. s.len - 1], ';');
            for (&c) |*x| x.* = try std.fmt.parseInt(u8, it.next().?, 10);
            return c;
        }
    };
    for ([_]Rgb{ .{ 0, 0, 0 }, .{ 13, 14, 20 }, .{ 40, 42, 54 }, .{ 255, 255, 255 }, .{ 250, 248, 240 } }) |bg| {
        const t = from(bg, true);
        const g: [3]u8 = @splat(@truncate(t.grey));
        try std.testing.expect(T.contrast(g, bg) >= 4.5);
        if (t.warm != 0) try std.testing.expect(T.contrast(.{ @truncate(t.warm >> 16), @truncate(t.warm >> 8), @truncate(t.warm) }, bg) >= 4.5);
        try std.testing.expect(T.contrast(g, try T.rgb(t.user.seq())) >= 4.0); // the mark before your own words
        try std.testing.expect(T.contrast(.{ @truncate(t.glow >> 16), @truncate(t.glow >> 8), @truncate(t.glow) }, bg) >= 4.5);
    }
}

fn env(k: [*:0]const u8) []const u8 {
    return if (libc.getenv(k)) |v| std.mem.span(v) else "";
}

/// 24-bit colour: said by COLORTERM, which ssh does not take along, or known of the terminal.
fn fullColour(colorterm: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, colorterm, "truecolor") or std.mem.eql(u8, colorterm, "24bit")) return true;
    for ([_][]const u8{ "ghostty", "kitty", "alacritty", "wezterm", "foot", "contour", "-direct" }) |t| if (std.mem.indexOf(u8, name, t) != null) return true;
    return false;
}

test "24-bit colour over ssh, where COLORTERM is not set" {
    try std.testing.expect(fullColour("", "xterm-ghostty") and fullColour("truecolor", "xterm-256color"));
    try std.testing.expect(!fullColour("", "xterm-256color") and !fullColour("", ""));
}

test {
    _ = @import("theme_test.zig");
}
