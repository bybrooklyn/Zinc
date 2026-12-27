//! The buttons and fields of a window, from the accessibility tree (AT-SPI2 over D-Bus).
const std = @import("std");
const dbus = @import("dbus.zig");
const desk = @import("desk.zig");
const Allocator = std.mem.Allocator;

const acc = "org.a11y.atspi.Accessible";
const Ref = struct { bus: []const u8, path: []const u8 };

const most_nodes = 1500;
const most_listed = 120;

/// The accessibility bus; apps are told that somebody reads it.
pub fn open(a: Allocator, session: dbus.Bus) !dbus.Bus {
    const at: dbus.At = .{ .to = "org.a11y.Bus", .path = "/org/a11y/bus", .iface = "org.a11y.Bus" };
    var on = session.call(a, .{ .to = at.to, .path = at.path, .iface = "org.freedesktop.DBus.Properties" }, "Set", &.{ .{ .s = "org.a11y.Status" }, .{ .s = "IsEnabled" }, .{ .vb = true } }) catch null;
    if (on) |*r| r.deinit();
    var r = try session.call(a, at, "GetAddress", &.{});
    defer r.deinit();
    return dbus.Bus.open((try a.dupeSentinel(u8, r.iter().str(), 0)).ptr);
}

fn children(a: Allocator, bus: dbus.Bus, x: Ref) ![]Ref {
    var r = try bus.call(a, .{ .to = x.bus, .path = x.path, .iface = acc }, "GetChildren", &.{});
    defer r.deinit();
    var out: std.ArrayList(Ref) = .empty;
    var arr_room: dbus.Sub = .{};
    const arr = r.iter().into(&arr_room);
    while (arr.kind() == 'r' and out.items.len < 200) : (arr.next()) {
        var s_room: dbus.Sub = .{};
        const s = arr.into(&s_room);
        const name = try a.dupe(u8, s.str());
        try out.append(a, .{ .bus = name, .path = try a.dupe(u8, s.str()) });
    }
    return out.items;
}

fn states(a: Allocator, bus: dbus.Bus, x: Ref) !u64 {
    var r = try bus.call(a, .{ .to = x.bus, .path = x.path, .iface = acc }, "GetState", &.{});
    defer r.deinit();
    var arr_room: dbus.Sub = .{};
    const arr = r.iter().into(&arr_room);
    const lo: u64 = @intCast(arr.int());
    const hi: u64 = @intCast(arr.int());
    return lo | hi << 32;
}

fn state(s: u64, n: u6) bool {
    return s >> n & 1 != 0;
}

fn name_(a: Allocator, bus: dbus.Bus, x: Ref) ![]const u8 {
    var r = bus.call(a, .{ .to = x.bus, .path = x.path, .iface = "org.freedesktop.DBus.Properties" }, "Get", &.{ .{ .s = acc }, .{ .s = "Name" } }) catch return "";
    defer r.deinit();
    var v_room: dbus.Sub = .{};
    return a.dupe(u8, r.iter().into(&v_room).str());
}

fn role(a: Allocator, bus: dbus.Bus, x: Ref) !u32 {
    var r = try bus.call(a, .{ .to = x.bus, .path = x.path, .iface = acc }, "GetRole", &.{});
    defer r.deinit();
    return @intCast(r.iter().int());
}

/// Where it stands inside its window (Wayland knows no other place).
fn extents(a: Allocator, bus: dbus.Bus, x: Ref) ![4]i32 {
    var r = try bus.call(a, .{ .to = x.bus, .path = x.path, .iface = "org.a11y.atspi.Component" }, "GetExtents", &.{.{ .u = 1 }});
    defer r.deinit();
    var s_room: dbus.Sub = .{};
    const s = r.iter().into(&s_room);
    var out: [4]i32 = undefined;
    for (&out) |*v| v.* = @intCast(s.int());
    return out;
}

fn value(a: Allocator, bus: dbus.Bus, x: Ref) []const u8 {
    var r = bus.call(a, .{ .to = x.bus, .path = x.path, .iface = "org.a11y.atspi.Text" }, "GetText", &.{ .{ .i = 0 }, .{ .i = 80 } }) catch return "";
    defer r.deinit();
    return a.dupe(u8, r.iter().str()) catch "";
}

/// The roles worth a handle, by AtspiRole's numbers.
fn roleName(r: u32) ?[]const u8 {
    return switch (r) {
        7, 8 => "checkbox",
        11 => "combobox",
        26 => "icon",
        29 => "label",
        32 => "item",
        33, 35, 45 => "menu",
        37 => "tab",
        40 => "password",
        43, 129 => "button",
        44 => "radio",
        51 => "slider",
        52 => "spinbox",
        56 => "cell",
        61, 79 => "field",
        62, 130 => "switch",
        83 => "heading",
        88 => "link",
        91 => "treeitem",
        else => null,
    };
}

/// `w`'s buttons and fields, on screen places. Empty: its program tells none.
pub fn elements(a: Allocator, bus: dbus.Bus, w: desk.Window) ![]desk.Element {
    var out: std.ArrayList(desk.Element) = .empty;
    const apps = try children(a, bus, .{ .bus = "org.a11y.atspi.Registry", .path = "/org/a11y/atspi/accessible/root" });
    for (apps) |app| {
        var r = bus.call(a, .{ .to = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .iface = "org.freedesktop.DBus" }, "GetConnectionUnixProcessID", &.{.{ .s = app.bus }}) catch continue;
        const pid = r.iter().int();
        r.deinit();
        if (pid != w.pid) continue;
        const frames = children(a, bus, app) catch continue;
        var frame: ?Ref = null;
        for (frames) |f| {
            const s = states(a, bus, f) catch continue;
            if (!state(s, 25)) continue; // showing
            if (frame == null or state(s, 1) or std.mem.eql(u8, try name_(a, bus, f), w.title)) frame = f;
        }
        var todo: std.ArrayList(Ref) = .empty;
        try todo.append(a, frame orelse continue);
        var at: usize = 0;
        while (at < todo.items.len and at < most_nodes and out.items.len < most_listed) : (at += 1) {
            const x = todo.items[at];
            const s = states(a, bus, x) catch continue;
            if (!state(s, 25)) continue;
            todo.appendSlice(a, children(a, bus, x) catch &.{}) catch {};
            const n = role(a, bus, x) catch continue;
            const kind = roleName(n) orelse continue;
            const e = extents(a, bus, x) catch continue;
            if (e[2] <= 0 or e[3] <= 0) continue;
            const name = try name_(a, bus, x);
            const text = if (n == 61 or n == 79) value(a, bus, x) else "";
            if (name.len == 0 and text.len == 0 and n != 40 and n != 61 and n != 79) continue;
            try out.append(a, .{
                .role = kind,
                .name = name,
                .value = text,
                .password = n == 40,
                .focused = state(s, 12),
                .off = !state(s, 24), // not sensitive
                .x = w.x + @as(f64, @floatFromInt(e[0])),
                .y = w.y + @as(f64, @floatFromInt(e[1])),
                .w = @floatFromInt(e[2]),
                .h = @floatFromInt(e[3]),
            });
        }
        break;
    }
    return out.items;
}
