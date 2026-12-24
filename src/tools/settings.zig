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

/// ZINC_ERRORS=1: a failed command's long output is shortened to its errors (errors.zig), and a
/// changed file is checked at once (chat/check.zig). Off until it is measured on real tasks.
pub fn errors() bool {
    const v = @import("../sys/pc.zig").c.getenv("ZINC_ERRORS") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}
