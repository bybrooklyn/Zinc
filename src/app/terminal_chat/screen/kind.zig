//! Which terminal it is, by its own answer (XTVERSION): some know sequences that others print, or take
//! for a notice. It answers over ssh too, where its variables do not come along.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;

pub const ask = "\x1b[>0q";

pub const Kind = struct {
    name: enum { other, ghostty, kitty, iterm, windows, conemu } = .other,
    v: [3]u16 = .{ 0, 0, 0 },

    fn since(k: Kind, a: u16, b: u16, c: u16) bool {
        for (k.v, [_]u16{ a, b, c }) |x, y| if (x != y) return x > y;
        return true;
    }

    /// A progress bar of its own, OSC 9;4. (To an older iTerm2 or kitty that is a notice to show.)
    pub fn bar(k: Kind) bool {
        return switch (k.name) {
            .ghostty => k.since(1, 2, 0),
            .kitty => k.since(0, 47, 0),
            .iterm => k.since(3, 6, 6),
            .windows, .conemu => true,
            .other => false,
        };
    }

    /// The mouse pointer takes another shape, OSC 22.
    pub fn pointer(k: Kind) bool {
        return switch (k.name) {
            .ghostty => k.since(1, 4, 0),
            .kitty => k.since(0, 31, 0),
            else => false,
        };
    }
};

/// "ESC P > | ghostty 1.4.0-arch2.1 ESC \", "kitty(0.51.1)", "iTerm2 3.6.6". tmux and screen show the
/// text of one terminal in another, and answer for themselves or not at all: they count as unknown.
pub fn of(answers: []const u8, get: *const fn ([*:0]const u8) []const u8) Kind {
    const t = get("TERM");
    for ([_][*:0]const u8{ "TMUX", "STY", "ZELLIJ" }) |x| if (get(x).len > 0) return .{};
    if (std.mem.startsWith(u8, t, "tmux") or std.mem.startsWith(u8, t, "screen")) return .{};
    const key = "\x1bP>|";
    if (std.mem.indexOf(u8, answers, key)) |at| {
        const from = answers[at + key.len ..];
        const s = from[0 .. std.mem.indexOfScalar(u8, from, 0x1b) orelse return .{}];
        const n = std.mem.indexOfAny(u8, s, " (") orelse return .{};
        inline for (.{ .{ "ghostty", .ghostty }, .{ "kitty", .kitty }, .{ "iTerm2", .iterm } }) |x| if (std.mem.eql(u8, s[0..n], x[0])) return .{ .name = x[1], .v = version(s[n + 1 ..]) };
        return .{};
    }
    if (get("WT_SESSION").len > 0) return .{ .name = .windows };
    if (std.mem.eql(u8, get("ConEmuANSI"), "ON")) return .{ .name = .conemu };
    return .{};
}

fn version(s: []const u8) [3]u16 {
    var v: [3]u16 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s[0 .. std.mem.indexOfNone(u8, s, "0123456789.") orelse s.len], '.');
    for (&v) |*x| x.* = std.fmt.parseInt(u16, it.next() orelse break, 10) catch 0;
    return v;
}

pub fn env(name: [*:0]const u8) []const u8 {
    return std.mem.span(libc.getenv(name) orelse return "");
}

test "the terminal's own answer says what it is, and an unknown one is sent nothing that it could print" {
    const T = struct {
        fn none(_: [*:0]const u8) []const u8 {
            return "";
        }
        fn tmux(n: [*:0]const u8) []const u8 {
            return if (std.mem.eql(u8, std.mem.span(n), "TMUX")) "/tmp/tmux-1000/default,1,0" else "";
        }
        fn wt(n: [*:0]const u8) []const u8 {
            return if (std.mem.eql(u8, std.mem.span(n), "WT_SESSION")) "1c2e" else "";
        }
    };
    // the answer, a bar, a pointer
    for ([_]struct { []const u8, bool, bool }{
        .{ "ghostty 1.4.0-arch2.1", true, true },
        .{ "ghostty 1.3.1", true, false },
        .{ "ghostty 1.1.3", false, false },
        .{ "kitty(0.51.1)", true, true },
        .{ "kitty(0.46.2)", false, true },
        .{ "iTerm2 3.6.6", true, false },
        .{ "iTerm2 3.6.5", false, false },
        .{ "tmux 3.6a", false, false },
        .{ "WezTerm 20240203", false, false },
        .{ "foot(1.25.0)", false, false },
        .{ "ghostty", false, false },
        .{ "", false, false },
    }) |x| {
        var b: [80]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "\x1b[?0u\x1bP>|{s}\x1b\\\x1b[?62;c", .{x[0]});
        errdefer std.debug.print("{s}\n", .{x[0]});
        const k = of(s, T.none);
        try std.testing.expect(k.bar() == x[1] and k.pointer() == x[2]);
        try std.testing.expect(!of(s, T.tmux).bar() and !of(s, T.tmux).pointer());
    }
    try std.testing.expect(!of("\x1b[?62;c", T.none).bar() and of("\x1b[?62;c", T.wt).bar() and !of("\x1bP>|ghostty 1.4", T.none).bar());
}
