//! `zinc mcp-server --http`, and the keys and folders that go with it (http.zig). Nothing is
//! open by itself: it takes a key, a folder and this command, each from the user's own hand.
const std = @import("std");
const config = @import("../../config.zig");
const keyring = @import("../../server/access/keyring.zig");
const access = @import("../../server/access/access.zig");
const places = @import("../terminal_chat/permissions/places.zig");
const coder = @import("../terminal_chat/coding/coder.zig");
const text = @import("../terminal_chat/screen/text.zig");
const headless = @import("../terminal_chat/headless.zig");
const open = @import("open.zig");
const http = @import("http.zig");
const work = @import("work.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const port = 8391;

pub const Files = struct {
    keys: []const u8,
    folders: []const u8,

    pub fn of(a: Allocator, io: std.Io, home: []const u8) !Files {
        const d = try std.fs.path.join(a, &.{ home, config.dataDirName(io, home) });
        return .{ .keys = try std.fs.path.join(a, &.{ d, "keys.json" }), .folders = try std.fs.path.join(a, &.{ d, "mcp-server-folders" }) };
    }
};

const Said = struct { code: u8 = 0, text: []const u8 };

/// `key add|list|remove`, `folder add|list|remove`. Null: neither.
pub fn command(a: Allocator, io: std.Io, home: []const u8, args: []const []const u8) !?Said {
    if (args.len < 2 or args.len > 3) return null;
    const f = try Files.of(a, io, home);
    const what = args[1];
    const x: ?[]const u8 = if (args.len == 3) args[2] else null;
    if (eql(u8, args[0], "key")) return key(a, io, f.keys, what, x);
    if (eql(u8, args[0], "folder")) return folder(a, io, home, f.folders, what, x);
    return null;
}

fn p(a: Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(a, fmt, args);
}

fn key(a: Allocator, io: std.Io, file: []const u8, what: []const u8, name: ?[]const u8) !?Said {
    if (eql(u8, what, "list") and name == null) {
        var s: std.ArrayList(u8) = .empty;
        const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        for (try keyring.list(a, io, file)) |k| if (eql(u8, k.right, "mcp")) try s.print(a, "{s}, made {d} days ago\n", .{ k.name, @divTrunc(@max(0, now - k.made), 86_400) });
        return .{ .text = if (s.items.len > 0) s.items else "No keys. zinc mcp-server key add NAME makes one, for one computer.\n" };
    }
    const n = name orelse return null;
    if (eql(u8, what, "add")) {
        const k = keyring.make(a, io, file, n, "mcp") catch |e| return switch (e) {
            error.BadName => .{ .code = 1, .text = "A key's name has letters, digits, - and _, at most 40. Name it after the computer that gets it.\n" },
            error.Taken => .{ .code = 1, .text = try p(a, "There is a key {s} already. zinc mcp-server key remove {s} takes it back.\n", .{ n, n }) },
            else => e,
        };
        return .{ .text = try p(a,
            \\{s}
            \\
            \\This is the only time the key can be seen. Whoever has it can let Zinc change files and
            \\run commands in the folders you open, as long as zinc mcp-server --http runs.
            \\zinc mcp-server key remove {s} takes it back at once.
            \\
        , .{ k, n }) };
    }
    if (eql(u8, what, "remove")) return if (try keyring.remove(a, io, file, n)) .{ .text = try p(a, "The key {s} opens nothing any more. A task of its that runs is stopped.\n", .{n}) } else .{ .code = 1, .text = "There is no key of that name.\n" };
    return null;
}

fn folder(a: Allocator, io: std.Io, home: []const u8, file: []const u8, what: []const u8, path: ?[]const u8) !?Said {
    if (eql(u8, what, "list") and path == null) {
        const l = try open.list(a, io, file);
        return .{ .text = if (l.len > 0) try std.mem.concat(a, u8, &.{ try text.utf8Clean(a, try std.mem.join(a, "\n", l)), "\n" }) else "No folder is open to the network. zinc mcp-server folder add PATH opens one, with all in it.\n" };
    }
    const given = path orelse return null;
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, given, a) catch given;
    if (eql(u8, what, "remove")) return if (try open.remove(a, io, file, real) or try open.remove(a, io, file, given)) .{ .text = "It is closed to the network again. A task in it that runs is stopped.\n" } else .{ .code = 1, .text = "That folder was not open.\n" };
    if (!eql(u8, what, "add")) return null;
    const at: places.Places = .{ .io = io, .root = "/dev/null/none", .home = std.Io.Dir.cwd().realPathFileAlloc(io, home, a) catch home };
    const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch return .{ .code = 1, .text = "There is no such folder.\n" };
    if (st.kind != .directory or std.mem.indexOfAny(u8, real, "\r\n") != null) return .{ .code = 1, .text = "That is no folder.\n" };
    const kind = try at.of(a, "/", real);
    if (!coder.isProject(real, at.home) or (kind != .plain and kind != .inside)) return .{ .code = 1, .text = "Not this one: it is your home folder, one above it, or a place of logins and settings.\n" };
    try open.add(a, io, file, real);
    return .{ .text = try p(a, "{s} is open to every key now, with all in it.\n", .{try text.utf8Clean(a, real)}) };
}

pub const Listen = struct { tailscale: bool = false, port: u16 = port };

/// Listen until Ctrl+C.
pub fn serve(io: std.Io, gpa: Allocator, a: Allocator, home: []const u8, o: Listen, limit_s: u32, out: *std.Io.Writer) !u8 {
    const f = try Files.of(a, io, home);
    const no = struct {
        fn say(w: *std.Io.Writer, s: []const u8) !u8 {
            try w.writeAll(s);
            try w.flush();
            return 1;
        }
    }.say;
    const any = for (try keyring.list(a, io, f.keys)) |k| {
        if (eql(u8, k.right, "mcp")) break true;
    } else false;
    if (!any) return no(out, "Nobody could use it yet: there is no key. zinc mcp-server key add NAME makes one.\n");
    const l = try open.list(a, io, f.folders);
    if (l.len == 0) return no(out, "Nobody could use it yet: no folder is open. zinc mcp-server folder add PATH opens one.\n");
    const addr: [4]u8 = if (o.tailscale) access.tailscaleAddr() orelse return no(out, "This computer has no Tailscale address now.\n") else .{ 127, 0, 0, 1 };
    if (o.tailscale) access.learnName();
    _ = headless.useSavedTools(io, home);
    var s = http.Server.listen(.{ .env = .{ .gpa = gpa, .io = io, .home = home, .limit_s = limit_s }, .addr = addr, .port = o.port, .peer = if (o.tailscale) .tailscale else .loopback, .keys = f.keys, .folders = f.folders }) catch |e| return if (e == error.AddressInUse) no(out, try p(a, "Port {d} is taken. --port N picks another.\n", .{o.port})) else e;
    try out.print(
        \\Zinc takes work at http://{d}.{d}.{d}.{d}:{d}/mcp from whoever has a key. Ctrl+C ends it.
        \\Open to them: {s}
        \\On the other computer:
        \\  claude mcp add --transport http zinc http://{d}.{d}.{d}.{d}:{d}/mcp --header "Authorization: Bearer KEY"
        \\
    , .{ addr[0], addr[1], addr[2], addr[3], s.port, try text.utf8Clean(a, try std.mem.join(a, ", ", l)), addr[0], addr[1], addr[2], addr[3], s.port });
    try out.flush();
    if (!try s.run()) std.process.exit(0);
    return 0;
}
