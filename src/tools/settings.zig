//! Tool settings as the loop reads them. The settings store (/zinc/settings) sets `source`;
//! until then: tools on, auto mode (docs/29).
const std = @import("std");

pub const Mode = enum { auto, manual };
pub const Settings = struct { enabled: bool = true, mode: Mode = .auto };

pub fn defaults() Settings {
    return .{};
}

pub var source: *const fn () Settings = defaults;

pub fn get() Settings {
    return source();
}

/// ZINC_OUTLINE=1: a file over 24 KB that is asked for without lines comes as its outline first
/// (outline.zig); ZINC_OUTLINE=32: over 32 KB. The bytes; 0: off, until it is measured on real tasks.
pub fn outline() usize {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_OUTLINE") orelse return 0;
    const n = std.fmt.parseInt(usize, std.mem.span(v), 10) catch return 0;
    return (if (n == 1) 24 else @min(n, 1 << 20)) << 10;
}

/// ZINC_ERRORS=1: a failed command's long output is shortened to its errors (errors.zig), and a
/// changed file is checked at once (chat/check.zig). Off until it is measured on real tasks.
pub fn errors() bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_ERRORS") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_SCREEN=1: run_command can give a program a screen, press keys and read it (screen.zig; Linux).
/// Off until it is compared on real tasks.
pub fn screen() bool {
    if (@import("builtin").os.tag != .linux) return false;
    const v = @import("../sys/pc.zig").c.getenv("ZINC_SCREEN") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_PAGE=1: the tool `browser`, to look at web pages the model built (chat/browser.zig). Off
/// until it is compared on real tasks.
pub fn page() bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_PAGE") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_STALL=1: a command that waits for a key nobody can press is stopped, and one that does nothing
/// goes to the background early (stall.zig; Linux). Off until it is compared on real tasks.
pub fn stall() bool {
    if (@import("builtin").os.tag != .linux) return false;
    const v = @import("../sys/pc.zig").c.getenv("ZINC_STALL") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_CHECK=1: the check after a change (diagnose.zig) gets 300 ms a run and parses shell scripts
/// too. Off until it is compared on real tasks.
pub fn check() bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_CHECK") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_LSP=1: the user's language servers look at what is changed (lsp.zig, chat/servers.zig), 0: they
/// do not, whatever /config says. Null: that has the say. Off there until it is compared on real tasks.
pub fn lsp() ?bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_LSP") orelse return null;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

/// ZINC_TERSE=1: what nobody reads in the long output of a command that went well is only counted
/// (terse.zig). Off until it is compared on real tasks.
pub fn terse() bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_TERSE") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}
