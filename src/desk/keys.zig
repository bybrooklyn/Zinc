//! Which keys give which letter in the compositor's layout (libxkbcommon), and key names.
const std = @import("std");
const lib = @import("lib.zig");

const Ctx = *opaque {};
const Map = *opaque {};

const Api = struct {
    xkb_context_new: *const fn (c_int) callconv(.c) ?Ctx,
    xkb_context_unref: *const fn (Ctx) callconv(.c) void,
    xkb_keymap_new_from_string: *const fn (Ctx, [*:0]const u8, c_int, c_int) callconv(.c) ?Map,
    xkb_keymap_unref: *const fn (Map) callconv(.c) void,
    xkb_keymap_min_keycode: *const fn (Map) callconv(.c) u32,
    xkb_keymap_max_keycode: *const fn (Map) callconv(.c) u32,
    xkb_keymap_key_get_syms_by_level: *const fn (Map, u32, u32, u32, *?[*]const u32) callconv(.c) c_int,
    xkb_keysym_to_utf32: *const fn (u32) callconv(.c) u32,
};

/// evdev codes.
pub const shift: u32 = 42;
const altgr: u32 = 100;

pub const Stroke = struct { code: u32, mods: [2]u32 = .{ 0, 0 } };

pub const Layout = struct {
    api: Api,
    ctx: Ctx,
    map: Map,

    pub fn open(text: [:0]const u8) !Layout {
        const api = lib.load(Api, "libxkbcommon.so.0") orelse return error.NoXkb;
        const ctx = api.xkb_context_new(0) orelse return error.NoXkb;
        const map = api.xkb_keymap_new_from_string(ctx, text.ptr, 1, 0) orelse return error.NoXkb;
        return .{ .api = api, .ctx = ctx, .map = map };
    }

    pub fn close(l: Layout) void {
        l.api.xkb_keymap_unref(l.map);
        l.api.xkb_context_unref(l.ctx);
    }

    /// The keys that write `c`, null: this layout has none. First layout, plain, Shift, AltGr.
    pub fn stroke(l: Layout, c: u21) ?Stroke {
        if (c == '\n') return .{ .code = 28 };
        if (c == '\t') return .{ .code = 15 };
        for (0..3) |level| {
            var k = l.api.xkb_keymap_min_keycode(l.map);
            while (k <= l.api.xkb_keymap_max_keycode(l.map)) : (k += 1) {
                var syms: ?[*]const u32 = null;
                if (l.api.xkb_keymap_key_get_syms_by_level(l.map, k, 0, @intCast(level), &syms) != 1) continue;
                if (l.api.xkb_keysym_to_utf32(syms.?[0]) != c or k < 8) continue;
                return .{ .code = k - 8, .mods = switch (level) {
                    0 => .{ 0, 0 },
                    1 => .{ shift, 0 },
                    else => .{ altgr, 0 },
                } };
            }
        }
        return null;
    }
};

const named = [_]struct { []const u8, u32 }{
    .{ "ctrl", 29 },      .{ "shift", shift }, .{ "alt", 56 },       .{ "meta", 125 },    .{ "super", 125 },
    .{ "enter", 28 },     .{ "return", 28 },   .{ "esc", 1 },        .{ "escape", 1 },    .{ "tab", 15 },
    .{ "space", 57 },     .{ "backspace", 14 }, .{ "delete", 111 },  .{ "insert", 110 },  .{ "home", 102 },
    .{ "end", 107 },      .{ "pageup", 104 },  .{ "pagedown", 109 }, .{ "up", 103 },      .{ "down", 108 },
    .{ "left", 105 },     .{ "right", 106 },   .{ "f1", 59 },        .{ "f2", 60 },       .{ "f3", 61 },
    .{ "f4", 62 },        .{ "f5", 63 },       .{ "f6", 64 },        .{ "f7", 65 },       .{ "f8", 66 },
    .{ "f9", 67 },        .{ "f10", 68 },      .{ "f11", 87 },       .{ "f12", 88 },      .{ "menu", 127 },
};

pub fn code(name: []const u8) ?u32 {
    for (named) |n| if (std.ascii.eqlIgnoreCase(n[0], name)) return n[1];
    return null;
}

test "desk keys: names" {
    try std.testing.expectEqual(29, code("Ctrl").?);
    try std.testing.expectEqual(null, code("s"));
}
