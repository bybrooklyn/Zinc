//! The chat's colours. The terminal is asked for its background, so a code block and your
//! own message can stand on a tone a little off it, dark or light; unknown: no tones.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const term = @import("term.zig");
const pictures = @import("pictures.zig");

pub const reset = "\x1b[0m";
pub const dim = "\x1b[2m";
pub const accent = "\x1b[36m";
pub const strong = "\x1b[1;36m";

pub const Theme = struct {
    /// backgrounds, as SGR sequences ("" on an unknown terminal)
    panel: Tone = .{},
    user: Tone = .{},
    add: Tone = .{},
    del: Tone = .{},
    /// inline code: its background and colour
    code: Tone = .of("\x1b[36m"),
    bg: ?[3]u8 = null,
    pictures: bool = false, // the terminal draws them (pictures.zig)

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
};

const Rgb = [3]u8;

/// The tones for a background. `full`: the terminal has 24-bit colour.
pub fn from(bg: Rgb, full: bool) Theme {
    const light = @as(u32, bg[0]) * 3 + @as(u32, bg[1]) * 6 + bg[2] > 1280;
    var t: Theme = .{ .panel = tone(bg, light, 6, full), .user = tone(bg, light, 11, full), .code = tone(bg, light, 13, full) };
    t.add = mix(bg, if (light) .{ 0, 160, 60 } else .{ 40, 200, 90 }, 16, full);
    t.del = mix(bg, if (light) .{ 220, 30, 30 } else .{ 230, 60, 60 }, 16, full);
    const ink = if (light) "\x1b[38;5;94m" else "\x1b[38;5;223m";
    @memcpy(t.code.b[t.code.n..][0..ink.len], ink);
    t.code.n += ink.len;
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
    out.writeAll("\x1b[c") catch return .{};
    out.flush() catch return .{};
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    const t0 = term.nowMs();
    while (n < buf.len and term.nowMs() - t0 < 300) {
        var eof = false;
        n += term.readSome(0, buf[n..], 100, &eof);
        if (eof or deviceEnd(buf[0..n]) != null) break;
    }
    const s = buf[0..n];
    const bg = parse(s);
    rest(gpa, s, keys);
    const full = if (libc.getenv("COLORTERM")) |v| std.mem.eql(u8, std.mem.span(v), "truecolor") or std.mem.eql(u8, std.mem.span(v), "24bit") else false;
    var t: Theme = if (bg) |c| from(c, full) else .{};
    t.bg = bg;
    t.pictures = pics and pictures.answered(s, pictures.known_name());
    return t;
}

/// Where "ESC [ ? … c" ends in `s`.
fn deviceEnd(s: []const u8) ?usize {
    const at = std.mem.indexOf(u8, s, "\x1b[?") orelse return null;
    const c = std.mem.indexOfScalarPos(u8, s, at, 'c') orelse return null;
    return c + 1;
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
            i += deviceEnd(s[i..]) orelse s.len - i;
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
    rest(a, "a\x1b]11;rgb:1/1/1\x1b\\\x1b_Gi=31;OK\x1b\\b\x1b_Gi=32,e=T,U=1;OK\x1b\\\x1b[?62cc", &keys);
    try std.testing.expectEqualStrings("abc", keys.items);
}

test "chat theme: tones move off the background, to both sides, in both colour depths" {
    try std.testing.expectEqualStrings("\x1b[48;2;24;24;24m", from(.{ 10, 10, 10 }, true).panel.seq());
    try std.testing.expectEqualStrings("\x1b[48;2;239;239;239m", from(.{ 255, 255, 255 }, true).panel.seq());
    try std.testing.expect(std.mem.startsWith(u8, from(.{ 10, 10, 10 }, false).panel.seq(), "\x1b[48;5;23"));
    try std.testing.expectEqualStrings("", (Theme{}).panel.seq());
}
