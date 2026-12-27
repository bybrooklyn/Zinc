//! Pointer, buttons, scroll and keys through libei, on the socket the compositor gave.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const lib = @import("lib.zig");

const Ei = *opaque {};
const Event = *opaque {};
const Seat = *opaque {};
const Device = *opaque {};
const Keymap = *opaque {};

const Api = struct {
    ei_new_sender: *const fn (?*anyopaque) callconv(.c) ?Ei,
    ei_configure_name: *const fn (Ei, [*:0]const u8) callconv(.c) void,
    ei_setup_backend_fd: *const fn (Ei, c_int) callconv(.c) c_int,
    ei_get_fd: *const fn (Ei) callconv(.c) c_int,
    ei_dispatch: *const fn (Ei) callconv(.c) void,
    ei_get_event: *const fn (Ei) callconv(.c) ?Event,
    ei_event_get_type: *const fn (Event) callconv(.c) c_int,
    ei_event_get_seat: *const fn (Event) callconv(.c) Seat,
    ei_event_get_device: *const fn (Event) callconv(.c) Device,
    ei_event_unref: *const fn (Event) callconv(.c) ?Event,
    ei_seat_bind_capabilities: *const fn (Seat, ...) callconv(.c) void,
    ei_device_has_capability: *const fn (Device, c_int) callconv(.c) bool,
    ei_device_ref: *const fn (Device) callconv(.c) Device,
    ei_device_keyboard_get_keymap: *const fn (Device) callconv(.c) ?Keymap,
    ei_keymap_get_fd: *const fn (Keymap) callconv(.c) c_int,
    ei_keymap_get_size: *const fn (Keymap) callconv(.c) usize,
    ei_device_start_emulating: *const fn (Device, u32) callconv(.c) void,
    ei_device_frame: *const fn (Device, u64) callconv(.c) void,
    ei_device_pointer_motion_absolute: *const fn (Device, f64, f64) callconv(.c) void,
    ei_device_button_button: *const fn (Device, u32, bool) callconv(.c) void,
    ei_device_scroll_discrete: *const fn (Device, i32, i32) callconv(.c) void,
    ei_device_keyboard_key: *const fn (Device, u32, bool) callconv(.c) void,
    ei_now: *const fn (Ei) callconv(.c) u64,
    ei_unref: *const fn (Ei) callconv(.c) ?Ei,
};

const cap_absolute: c_int = 1 << 1;
const cap_keyboard: c_int = 1 << 2;
const cap_scroll: c_int = 1 << 4;
const cap_button: c_int = 1 << 5;

pub const Input = struct {
    api: Api,
    ei: Ei,
    pointer: ?Device = null, // absolute motion, buttons, scroll
    keyboard: ?Device = null,

    /// Takes over `fd`.
    pub fn open(fd: c_int) !Input {
        const api = lib.load(Api, "libei.so.1") orelse return error.NoLibei;
        const ei = api.ei_new_sender(null) orelse return error.NoInput;
        api.ei_configure_name(ei, "Zinc");
        if (api.ei_setup_backend_fd(ei, fd) != 0) return error.NoInput;
        var in: Input = .{ .api = api, .ei = ei };
        var waited: usize = 0;
        while ((in.pointer == null or in.keyboard == null) and waited < 100) : (waited += 1) in.pump(20);
        if (in.pointer == null or in.keyboard == null) return error.NoInput;
        return in;
    }

    pub fn close(in: *Input) void {
        _ = in.api.ei_unref(in.ei);
    }

    pub fn pump(in: *Input, ms: c_int) void {
        var p = [_]libc.pollfd{.{ .fd = in.api.ei_get_fd(in.ei), .events = libc.POLL.IN, .revents = 0 }};
        _ = libc.poll(&p, 1, ms);
        in.api.ei_dispatch(in.ei);
        while (in.api.ei_get_event(in.ei)) |e| {
            defer _ = in.api.ei_event_unref(e);
            switch (in.api.ei_event_get_type(e)) {
                2 => { // disconnected
                    in.pointer = null;
                    in.keyboard = null;
                },
                3 => in.api.ei_seat_bind_capabilities(in.api.ei_event_get_seat(e), @as(c_int, 1), cap_absolute, cap_keyboard, cap_scroll, cap_button, @as(?*anyopaque, null)),
                8 => { // resumed: it may be used
                    const d = in.api.ei_event_get_device(e);
                    if (in.api.ei_device_has_capability(d, cap_absolute)) {
                        in.pointer = in.api.ei_device_ref(d);
                        in.api.ei_device_start_emulating(d, 1);
                    }
                    if (in.api.ei_device_has_capability(d, cap_keyboard)) {
                        in.keyboard = in.api.ei_device_ref(d);
                        in.api.ei_device_start_emulating(d, 2);
                    }
                },
                else => {},
            }
        }
    }

    fn frame(in: *Input, d: Device) void {
        in.api.ei_device_frame(d, in.api.ei_now(in.ei));
        in.pump(8);
    }

    pub fn move(in: *Input, x: f64, y: f64) !void {
        const d = in.pointer orelse return error.NoInput;
        in.api.ei_device_pointer_motion_absolute(d, x, y);
        in.frame(d);
    }

    pub fn button(in: *Input, code: u32, down: bool) !void {
        const d = in.pointer orelse return error.NoInput;
        in.api.ei_device_button_button(d, code, down);
        in.frame(d);
    }

    /// Wheel notches, down and right positive.
    pub fn scroll(in: *Input, dx: i32, dy: i32) !void {
        const d = in.pointer orelse return error.NoInput;
        in.api.ei_device_scroll_discrete(d, dx * 120, dy * 120);
        in.frame(d);
    }

    pub fn key(in: *Input, code: u32, down: bool) !void {
        const d = in.keyboard orelse return error.NoInput;
        in.api.ei_device_keyboard_key(d, code, down);
        in.frame(d);
    }

    /// The compositor's keyboard layout as text (xkb), to find the keys of letters.
    pub fn keymap(in: *Input, a: std.mem.Allocator) ![:0]u8 {
        const k = in.api.ei_device_keyboard_get_keymap(in.keyboard orelse return error.NoInput) orelse return error.NoKeymap;
        const n = in.api.ei_keymap_get_size(k);
        if (n == 0 or n > 1 << 22) return error.NoKeymap;
        const buf = try a.allocSentinel(u8, n, 0);
        var got: usize = 0;
        while (got < n) {
            const r = libc.pread(in.api.ei_keymap_get_fd(k), buf[got..].ptr, n - got, @intCast(got));
            if (r <= 0) return error.NoKeymap;
            got += @intCast(r);
        }
        return buf;
    }
};
