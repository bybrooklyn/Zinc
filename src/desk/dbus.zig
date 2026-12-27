//! D-Bus through libdbus-1: method calls, reading the replies, calls made to us.
const std = @import("std");
const lib = @import("lib.zig");
const Allocator = std.mem.Allocator;

const Conn = *opaque {};
const Msg = *opaque {};
/// DBusMessageIter and DBusError, opaque and larger than either.
const Raw = extern struct { _: [16]usize = @splat(0) };

const Api = struct {
    dbus_error_init: *const fn (*Raw) callconv(.c) void,
    dbus_bus_get_private: *const fn (c_int, *Raw) callconv(.c) ?Conn,
    dbus_connection_open_private: *const fn ([*:0]const u8, *Raw) callconv(.c) ?Conn,
    dbus_bus_register: *const fn (Conn, *Raw) callconv(.c) c_uint,
    dbus_connection_set_exit_on_disconnect: *const fn (Conn, c_uint) callconv(.c) void,
    dbus_bus_get_unique_name: *const fn (Conn) callconv(.c) [*:0]const u8,
    dbus_connection_send_with_reply_and_block: *const fn (Conn, Msg, c_int, *Raw) callconv(.c) ?Msg,
    dbus_connection_send: *const fn (Conn, Msg, ?*u32) callconv(.c) c_uint,
    dbus_connection_flush: *const fn (Conn) callconv(.c) void,
    dbus_connection_read_write: *const fn (Conn, c_int) callconv(.c) c_uint,
    dbus_connection_pop_message: *const fn (Conn) callconv(.c) ?Msg,
    dbus_connection_close: *const fn (Conn) callconv(.c) void,
    dbus_connection_unref: *const fn (Conn) callconv(.c) void,
    dbus_message_new_method_call: *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) ?Msg,
    dbus_message_new_method_return: *const fn (Msg) callconv(.c) ?Msg,
    dbus_message_get_member: *const fn (Msg) callconv(.c) ?[*:0]const u8,
    dbus_message_unref: *const fn (Msg) callconv(.c) void,
    dbus_message_iter_init_append: *const fn (Msg, *Raw) callconv(.c) void,
    dbus_message_iter_append_basic: *const fn (*Raw, c_int, *const anyopaque) callconv(.c) c_uint,
    dbus_message_iter_open_container: *const fn (*Raw, c_int, ?[*:0]const u8, *Raw) callconv(.c) c_uint,
    dbus_message_iter_close_container: *const fn (*Raw, *Raw) callconv(.c) c_uint,
    dbus_message_iter_init: *const fn (Msg, *Raw) callconv(.c) c_uint,
    dbus_message_iter_get_arg_type: *const fn (*Raw) callconv(.c) c_int,
    dbus_message_iter_get_basic: *const fn (*Raw, *anyopaque) callconv(.c) void,
    dbus_message_iter_recurse: *const fn (*Raw, *Raw) callconv(.c) void,
    dbus_message_iter_next: *const fn (*Raw) callconv(.c) c_uint,
};

var api: Api = undefined;

pub const Arg = union(enum) {
    s: []const u8,
    i: i32,
    u: u32,
    /// An object path.
    o: []const u8,
    /// A file descriptor.
    h: c_int,
    /// A variant holding a boolean.
    vb: bool,
    /// a{sv} of booleans.
    opts: []const []const u8,
};

/// Where a method is called.
pub const At = struct { to: []const u8, path: []const u8, iface: []const u8 };

/// A reply or a call to us, read from front to back.
pub const Reply = struct {
    msg: Msg,
    it: Raw,

    pub fn deinit(r: *Reply) void {
        api.dbus_message_unref(r.msg);
    }
    pub fn iter(r: *Reply) Iter {
        return .{ .it = &r.it };
    }
    pub fn member(r: *Reply) []const u8 {
        return std.mem.span(api.dbus_message_get_member(r.msg) orelse return "");
    }
};

pub const Iter = struct {
    it: *Raw,

    pub fn kind(i: Iter) u8 {
        return @intCast(api.dbus_message_iter_get_arg_type(i.it));
    }
    pub fn next(i: Iter) void {
        _ = api.dbus_message_iter_next(i.it);
    }
    /// Into a container (array, struct, variant, dict entry); `sub` is the caller's room.
    pub fn into(i: Iter, sub: *Raw) Iter {
        api.dbus_message_iter_recurse(i.it, sub);
        return .{ .it = sub };
    }
    /// A string or path, then on. "" for another type.
    pub fn str(i: Iter) []const u8 {
        defer i.next();
        if (i.kind() != 's' and i.kind() != 'o') return "";
        var p: [*:0]const u8 = "";
        api.dbus_message_iter_get_basic(i.it, @ptrCast(&p));
        return std.mem.span(p);
    }
    /// A number of any width or a file descriptor, then on. 0 for another type.
    pub fn int(i: Iter) i64 {
        defer i.next();
        var v: extern union { i: i32, u: u32, x: i64 } = .{ .x = 0 };
        switch (i.kind()) {
            'i', 'u', 'h', 'b', 'x', 't' => |k| {
                api.dbus_message_iter_get_basic(i.it, @ptrCast(&v));
                return switch (k) {
                    'u', 'b' => v.u,
                    'x', 't' => v.x,
                    else => v.i,
                };
            },
            else => return 0,
        }
    }
};
pub const Sub = Raw;

pub const Bus = struct {
    conn: Conn,

    /// The session bus, or the one at `address` (the accessibility bus).
    pub fn open(address: ?[*:0]const u8) !Bus {
        api = lib.load(Api, "libdbus-1.so.3") orelse return error.NoDbus;
        var err: Raw = .{};
        api.dbus_error_init(&err);
        const conn = (if (address) |x| api.dbus_connection_open_private(x, &err) else api.dbus_bus_get_private(0, &err)) orelse return error.NoBus;
        if (address != null and api.dbus_bus_register(conn, &err) == 0) return error.NoBus;
        api.dbus_connection_set_exit_on_disconnect(conn, 0);
        return .{ .conn = conn };
    }

    pub fn close(b: Bus) void {
        api.dbus_connection_close(b.conn);
        api.dbus_connection_unref(b.conn);
    }

    pub fn name(b: Bus) []const u8 {
        return std.mem.span(api.dbus_bus_get_unique_name(b.conn));
    }

    pub fn call(b: Bus, a: Allocator, at: At, method: []const u8, args: []const Arg) !Reply {
        const m = api.dbus_message_new_method_call(
            (try a.dupeSentinel(u8, at.to, 0)).ptr,
            (try a.dupeSentinel(u8, at.path, 0)).ptr,
            (try a.dupeSentinel(u8, at.iface, 0)).ptr,
            (try a.dupeSentinel(u8, method, 0)).ptr,
        ) orelse return error.OutOfMemory;
        defer api.dbus_message_unref(m);
        var it: Raw = .{};
        api.dbus_message_iter_init_append(m, &it);
        for (args) |x| try put(a, &it, x);
        var err: Raw = .{};
        api.dbus_error_init(&err);
        const got = api.dbus_connection_send_with_reply_and_block(b.conn, m, 5000, &err) orelse return error.CallFailed;
        var r: Reply = .{ .msg = got, .it = .{} };
        _ = api.dbus_message_iter_init(got, &r.it);
        return r;
    }

    fn basic(it: *Raw, kind: u8, v: *const anyopaque) !void {
        if (api.dbus_message_iter_append_basic(it, kind, v) == 0) return error.OutOfMemory;
    }

    fn put(a: Allocator, it: *Raw, x: Arg) !void {
        switch (x) {
            .s, .o => |s| {
                const z = try a.dupeSentinel(u8, s, 0);
                try basic(it, if (x == .s) 's' else 'o', @ptrCast(&z.ptr));
            },
            .i => |v| try basic(it, 'i', &v),
            .u => |v| try basic(it, 'u', &v),
            .h => |v| try basic(it, 'h', &v),
            .vb => |v| {
                var sub: Raw = .{};
                _ = api.dbus_message_iter_open_container(it, 'v', "b", &sub);
                const b: u32 = @intFromBool(v);
                try basic(&sub, 'b', &b);
                _ = api.dbus_message_iter_close_container(it, &sub);
            },
            .opts => |names| {
                var arr: Raw = .{};
                _ = api.dbus_message_iter_open_container(it, 'a', "{sv}", &arr);
                for (names) |n| {
                    var e: Raw = .{};
                    _ = api.dbus_message_iter_open_container(&arr, 'e', null, &e);
                    try put(a, &e, .{ .s = n });
                    try put(a, &e, .{ .vb = true });
                    _ = api.dbus_message_iter_close_container(&arr, &e);
                }
                _ = api.dbus_message_iter_close_container(it, &arr);
            },
        }
    }

    /// The next method call made to us within `ms`, answered with nothing.
    pub fn incoming(b: Bus, ms: c_int) ?Reply {
        var left = ms;
        _ = api.dbus_connection_read_write(b.conn, 0);
        while (true) {
            while (api.dbus_connection_pop_message(b.conn)) |m| {
                const member = api.dbus_message_get_member(m);
                // (signals of the bus itself come too: only our own names count)
                if (member == null or !std.mem.startsWith(u8, std.mem.span(member.?), "desk_")) {
                    api.dbus_message_unref(m);
                    continue;
                }
                if (api.dbus_message_new_method_return(m)) |r| {
                    _ = api.dbus_connection_send(b.conn, r, null);
                    api.dbus_connection_flush(b.conn);
                    api.dbus_message_unref(r);
                }
                var out: Reply = .{ .msg = m, .it = .{} };
                _ = api.dbus_message_iter_init(m, &out.it);
                return out;
            }
            if (left <= 0) return null;
            const step: c_int = @min(left, 20);
            if (api.dbus_connection_read_write(b.conn, step) == 0) return null;
            left -= step;
        }
    }
};
