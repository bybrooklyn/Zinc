//! KDE on Wayland: KWin for pixels, windows and input, AT-SPI for buttons and fields.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const desk = @import("desk.zig");
const dbus = @import("dbus.zig");
const kwin = @import("kwin.zig");
const atspi = @import("atspi.zig");
const ei = @import("ei.zig");
const keys = @import("keys.zig");
const Allocator = std.mem.Allocator;

pub const Linux = struct {
    gpa: Allocator,
    io: std.Io,
    dir: []const u8, // for KWin's scripts
    bus: dbus.Bus,
    a11y: ?dbus.Bus,
    input: ei.Input,
    layout: keys.Layout,
    esc_on: bool = false,

    /// `dir`: a folder of this chat's own; `home`: the user's.
    pub fn open(gpa: Allocator, io: std.Io, dir: []const u8, home: []const u8) !*Linux {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const bus = dbus.Bus.open(null) catch return error.NoSessionBus;
        errdefer bus.close();
        if (!(kwin.drawsWithGl(a, bus) catch return error.NotKWin)) return error.NoOpenGl;
        allowPictures(a, io, home) catch {};
        const fd = kwin.eisSocket(a, bus) catch return error.NotKWin;
        var input = try ei.Input.open(fd);
        errdefer input.close();
        const layout = try keys.Layout.open(try input.keymap(a));
        const l = try gpa.create(Linux);
        l.* = .{ .gpa = gpa, .io = io, .dir = try gpa.dupe(u8, dir), .bus = bus, .a11y = atspi.open(a, bus) catch null, .input = input, .layout = layout };
        return l;
    }

    pub fn close(l: *Linux) void {
        esc(l, false);
        l.layout.close();
        l.input.close();
        if (l.a11y) |b| b.close();
        l.bus.close();
        l.gpa.free(l.dir);
        l.gpa.destroy(l);
    }

    /// KWin gives pictures only to a program that a .desktop file names for it.
    fn allowPictures(a: Allocator, io: std.Io, home: []const u8) !void {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe = buf[0..try std.process.executablePath(io, &buf)];
        const dir = try std.fmt.allocPrint(a, "{s}/.local/share/applications", .{home});
        const path = try std.fmt.allocPrint(a, "{s}/zinc-desk.desktop", .{dir});
        const want = try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName=Zinc (screen)\nExec=\"{s}\"\nNoDisplay=true\nX-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2\n", .{exe});
        const cwd = std.Io.Dir.cwd();
        const have = cwd.readFileAlloc(io, path, a, .limited(1 << 16)) catch "";
        if (std.mem.eql(u8, have, want)) return;
        try cwd.createDirPath(io, dir);
        try cwd.writeFile(io, .{ .sub_path = path, .data = want });
    }

    pub fn os(l: *Linux) desk.Os {
        return .{ .ctx = l, .vt = &.{ .capture = capture, .view = view, .elements = elements, .move = move, .button = button, .scroll = scroll, .key = key, .stroke = stroke, .esc = esc, .pause = pause, .activate = activate } };
    }

    fn of(p: *anyopaque) *Linux {
        return @ptrCast(@alignCast(p));
    }
    fn capture(p: *anyopaque, a: Allocator) anyerror!desk.Shot {
        return kwin.capture(a, of(p).bus);
    }
    fn view(p: *anyopaque, a: Allocator, stopped: *bool) anyerror!desk.View {
        const l = of(p);
        return kwin.view(a, l.io, l.bus, l.dir, stopped);
    }
    fn elements(p: *anyopaque, a: Allocator, w: desk.Window) anyerror![]desk.Element {
        const l = of(p);
        return atspi.elements(a, l.a11y orelse return &.{}, w);
    }
    fn move(p: *anyopaque, x: f64, y: f64) anyerror!void {
        return of(p).input.move(x, y);
    }
    fn button(p: *anyopaque, code: u32, down: bool) anyerror!void {
        return of(p).input.button(code, down);
    }
    fn scroll(p: *anyopaque, dx: i32, dy: i32) anyerror!void {
        return of(p).input.scroll(dx, dy);
    }
    fn key(p: *anyopaque, code: u32, down: bool) anyerror!void {
        return of(p).input.key(code, down);
    }
    fn stroke(p: *anyopaque, c: u21) anyerror!?keys.Stroke {
        return of(p).layout.stroke(c);
    }
    fn esc(p: *anyopaque, on: bool) void {
        const l = of(p);
        if (l.esc_on == on) return;
        var arena: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena.deinit();
        kwin.stopKey(arena.allocator(), l.io, l.bus, l.dir, on) catch return;
        l.esc_on = on;
    }
    fn activate(p: *anyopaque, id: []const u8) anyerror!void {
        const l = of(p);
        var arena: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena.deinit();
        return kwin.activate(arena.allocator(), l.io, l.bus, l.dir, id);
    }
    /// Whether Esc was pressed since the last look.
    pub fn escPressed(l: *Linux) bool {
        if (!l.esc_on) return false;
        while (l.bus.incoming(0)) |got| {
            var r = got;
            defer r.deinit();
            if (std.mem.eql(u8, r.member(), "desk_stop")) return true;
        }
        return false;
    }
    fn pause(_: *anyopaque, ms: u32) void {
        const t: libc.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        _ = libc.nanosleep(&t, null);
    }
};

/// This process and its parents: the chat's own terminal is among their windows.
pub fn ancestors(a: Allocator, io: std.Io) ![]i32 {
    var out: std.ArrayList(i32) = .empty;
    var pid: i32 = @intCast(libc.getpid());
    var buf: [64]u8 = undefined;
    while (pid > 1 and out.items.len < 64) {
        try out.append(a, pid);
        const path = try std.fmt.bufPrint(&buf, "/proc/{d}/stat", .{pid});
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096)) catch break;
        const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse break;
        var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
        _ = it.next(); // the state
        pid = std.fmt.parseInt(i32, it.next() orelse break, 10) catch break;
    }
    return out.items;
}
