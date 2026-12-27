//! KWin (Plasma 6): the screen's pixels, the windows and the cursor, input's socket.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const dbus = @import("dbus.zig");
const Allocator = std.mem.Allocator;
const desk = @import("desk.zig");

const screenshot: dbus.At = .{ .to = "org.kde.KWin", .path = "/org/kde/KWin/ScreenShot2", .iface = "org.kde.KWin.ScreenShot2" };
const scripting: dbus.At = .{ .to = "org.kde.KWin", .path = "/Scripting", .iface = "org.kde.kwin.Scripting" };
const eis_at: dbus.At = .{ .to = "org.kde.KWin", .path = "/org/kde/KWin/EIS/RemoteDesktop", .iface = "org.kde.KWin.EIS.RemoteDesktop" };

/// Without OpenGL compositing KWin 6 crashes on a screenshot (seen in 6.8.4): never ask then.
pub fn drawsWithGl(a: Allocator, bus: dbus.Bus) !bool {
    var r = try bus.call(a, .{ .to = "org.kde.KWin", .path = "/Compositor", .iface = "org.freedesktop.DBus.Properties" }, "Get", &.{ .{ .s = "org.kde.kwin.Compositing" }, .{ .s = "compositingType" } });
    defer r.deinit();
    var v: dbus.Sub = .{};
    return std.mem.startsWith(u8, r.iter().into(&v).str(), "gl");
}

/// The whole workspace as RGB8, cursor drawn in.
pub fn capture(gpa: Allocator, bus: dbus.Bus) !desk.Shot {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p: [2]c_int = undefined;
    if (libc.pipe2(&p, .{ .CLOEXEC = true }) != 0) return error.NoPipe;
    defer _ = libc.close(p[0]);
    var r = blk: {
        defer _ = libc.close(p[1]); // (ours: the end of the pixels is the end of the file)
        break :blk try bus.call(a, screenshot, "CaptureWorkspace", &.{ .{ .opts = &.{ "include-cursor", "native-resolution" } }, .{ .h = p[1] } });
    };
    defer r.deinit();
    var w: usize = 0;
    var h: usize = 0;
    var stride: usize = 0;
    var format: i64 = 0;
    var arr_room: dbus.Sub = .{};
    const arr = r.iter().into(&arr_room);
    while (arr.kind() == 'e') : (arr.next()) {
        var e_room: dbus.Sub = .{};
        var v_room: dbus.Sub = .{};
        const e = arr.into(&e_room);
        const key = e.str();
        const v = e.into(&v_room);
        if (std.mem.eql(u8, key, "width")) w = @intCast(v.int()) else if (std.mem.eql(u8, key, "height")) h = @intCast(v.int()) else if (std.mem.eql(u8, key, "stride")) stride = @intCast(v.int()) else if (std.mem.eql(u8, key, "format")) format = v.int();
    }
    // QImage's: 4..6 are BGRA in memory, 16..18 RGBA
    const bgr = format >= 4 and format <= 6;
    if (!bgr and (format < 16 or format > 18)) return error.UnknownPixels;
    if (w == 0 or h == 0 or w > 16384 or h > 16384 or stride < w * 4 or stride > 16384 * 4) return error.UnknownPixels;
    const raw = try gpa.alloc(u8, stride * h);
    defer gpa.free(raw);
    var got: usize = 0;
    while (got < raw.len) {
        var fd = [_]libc.pollfd{.{ .fd = p[0], .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&fd, 1, 5000) <= 0) return error.NoPixels;
        const n = libc.read(p[0], raw[got..].ptr, raw.len - got);
        if (n <= 0) return error.NoPixels;
        got += @intCast(n);
    }
    const rgb = try gpa.alloc(u8, 3 * w * h);
    for (0..h) |y| for (0..w) |x| {
        const s = raw[y * stride + x * 4 ..][0..3];
        rgb[(y * w + x) * 3 ..][0..3].* = if (bgr) .{ s[2], s[1], s[0] } else s[0..3].*;
    };
    return .{ .rgb = rgb, .w = w, .h = h };
}

/// The script's words: what stands on the screen, sent back to us.
const view_js =
    \\var o={{c:[workspace.cursorPos.x,workspace.cursorPos.y],s:[workspace.virtualScreenSize.width,workspace.virtualScreenSize.height],w:[]}};
    \\var l=workspace.stackingOrder;
    \\for(var i=0;i<l.length;i++){{var w=l[i];if(w.deleted)continue;
    \\if(w.desktops.length&&w.desktops.indexOf(workspace.currentDesktop)<0)continue;
    \\var g=w.clientGeometry,f=w.frameGeometry;
    \\o.w.push({{id:""+w.internalId,min:w.minimized,pid:w.pid,app:""+w.resourceClass,title:""+w.caption,active:w===workspace.activeWindow,desktop:w.desktopWindow,
    \\x:g.x,y:g.y,w:g.width,h:g.height,fx:f.x,fy:f.y,fw:f.width,fh:f.height}});}}
    \\callDBus("{s}","/","zinc.Desk","desk_view",JSON.stringify(o));
;
const activate_js =
    \\var l=workspace.stackingOrder;for(var i=0;i<l.length;i++)if(""+l[i].internalId==={s}){{l[i].minimized=false;workspace.activeWindow=l[i];}}
;
const stop_js =
    \\registerShortcut("zinc-desk-stop","Zinc: stop using this computer","Esc",function(){{callDBus("{s}","/","zinc.Desk","desk_stop");}});
;

/// Load `js` into KWin and run it; `name` unloads it again.
pub fn script(a: Allocator, io: std.Io, bus: dbus.Bus, dir: []const u8, name: []const u8, js: []const u8) !void {
    const path = try std.fmt.allocPrint(a, "{s}/{s}.js", .{ dir, name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = js });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    unload(a, bus, name);
    var r = try bus.call(a, scripting, "loadScript", &.{ .{ .s = path }, .{ .s = name } });
    const id = r.iter().int();
    r.deinit();
    if (id < 0) return error.ScriptRefused;
    var run = try bus.call(a, scripting, "start", &.{});
    run.deinit();
}

pub fn unload(a: Allocator, bus: dbus.Bus, name: []const u8) void {
    var r = bus.call(a, scripting, "unloadScript", &.{.{ .s = name }}) catch return;
    r.deinit();
}

pub fn scriptName(a: Allocator, bus: dbus.Bus, what: []const u8) ![]const u8 {
    // (one of our own per connection: two chats must not unload each other's)
    return std.fmt.allocPrint(a, "zinc-desk-{s}-{s}", .{ what, bus.name()[1..] });
}

pub fn activate(a: Allocator, io: std.Io, bus: dbus.Bus, dir: []const u8, id: []const u8) !void {
    const name = try scriptName(a, bus, "activate");
    try script(a, io, bus, dir, name, try std.fmt.allocPrint(a, activate_js, .{try std.json.Stringify.valueAlloc(a, id, .{})}));
    defer unload(a, bus, name);
    const t: libc.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
    _ = libc.nanosleep(&t, null);
}

/// Esc stops: on while we hold the keys.
pub fn stopKey(a: Allocator, io: std.Io, bus: dbus.Bus, dir: []const u8, on: bool) !void {
    const name = try scriptName(a, bus, "stop");
    if (!on) return unload(a, bus, name);
    try script(a, io, bus, dir, name, try std.fmt.allocPrint(a, stop_js, .{bus.name()}));
}

/// The windows, bottom first, and the cursor. `stopped`: Esc was pressed meanwhile.
pub fn view(a: Allocator, io: std.Io, bus: dbus.Bus, dir: []const u8, stopped: *bool) !desk.View {
    const name = try scriptName(a, bus, "view");
    try script(a, io, bus, dir, name, try std.fmt.allocPrint(a, view_js, .{bus.name()}));
    defer unload(a, bus, name);
    while (bus.incoming(3000)) |got| {
        var r = got;
        defer r.deinit();
        if (std.mem.eql(u8, r.member(), "desk_stop")) {
            stopped.* = true;
            continue;
        }
        return parseView(a, r.iter().str());
    }
    return error.NoWindows;
}

pub fn parseView(a: Allocator, json: []const u8) !desk.View {
    const J = struct { c: [2]f64, s: [2]f64, w: []const desk.Window };
    const v = try std.json.parseFromSliceLeaky(J, a, try a.dupe(u8, json), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{ .cursor = v.c, .size = v.s, .windows = v.w };
}

/// The socket of an EIS server inside KWin, for keyboard, pointer and touch.
pub fn eisSocket(a: Allocator, bus: dbus.Bus) !c_int {
    var r = try bus.call(a, eis_at, "connectToEIS", &.{.{ .i = 1 | 2 }});
    defer r.deinit();
    const it = r.iter();
    if (it.kind() != 'h') return error.NoInput;
    return @intCast(it.int()); // libdbus gave us our own copy of it
}
