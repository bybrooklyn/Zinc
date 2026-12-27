//! What the headless browser may load: http(s) and ws(s) on this computer's loopback, files inside the
//! project (links followed), and what a page makes itself (data:, blob:, about:). Everything else is
//! refused. Loopback is exactly localhost, 127.0.0.1 and [::1]; other spellings are refused, and Chrome
//! has written its own ones (127.1, 0x7f000001) as 127.0.0.1 before a request reaches this.
const std = @import("std");
const places = @import("../cli/chat/places.zig");
const Allocator = std.mem.Allocator;

pub const Rules = struct {
    root: []const u8 = "", // the project, links followed; "": no files
    zinc_port: u16 = 0, // Zinc's own server answers the owner there: never for a page
    ports: []const u16 = &.{}, // the loopback ones that were opened: the rest are other programs'
};

/// Null: it may load. Else why not.
pub fn refused(a: Allocator, io: std.Io, r: Rules, url: []const u8) !?[]const u8 {
    for (url) |c| if (c < 0x20 or c == 0x7f) return "a control character in the address";
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return "not an address";
    const scheme = url[0..colon];
    for ([_][]const u8{ "data", "blob", "about" }) |s| if (std.ascii.eqlIgnoreCase(scheme, s)) return null;
    if (std.ascii.eqlIgnoreCase(scheme, "file")) return file(a, io, r, url[colon + 1 ..]);
    for ([_][]const u8{ "http", "https", "ws", "wss" }) |s| {
        if (std.ascii.eqlIgnoreCase(scheme, s)) return net(r, url[colon + 1 ..], if (std.ascii.endsWithIgnoreCase(s, "s")) 443 else 80);
    }
    return "only http on this computer and files of the project";
}

const outside = "not on this computer";

fn net(r: Rules, rest: []const u8, usual: u16) ?[]const u8 {
    const n = loopback(rest, usual) orelse return outside;
    if (r.zinc_port != 0 and n == r.zinc_port) return "that is Zinc's own server";
    return if (std.mem.indexOfScalar(u16, r.ports, n) == null) "another program's port; open it to allow it" else null;
}

/// The port of an address that means this computer's loopback; `rest` is what follows `http:`.
fn loopback(rest: []const u8, usual: u16) ?u16 {
    if (!std.mem.startsWith(u8, rest, "//")) return null;
    const s = rest[2..];
    var host = s[0 .. std.mem.indexOfAny(u8, s, "/?#") orelse s.len];
    // (a browser reads \ as /, so what is behind it is not the host that a plain reading finds)
    if (std.mem.indexOfAny(u8, host, "\\% ") != null) return null;
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |i| host = host[i + 1 ..];
    var port: []const u8 = "";
    if (std.mem.startsWith(u8, host, "[")) {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return null;
        port = host[end + 1 ..];
        host = host[0 .. end + 1];
    } else if (std.mem.indexOfScalar(u8, host, ':')) |i| {
        port = host[i..];
        host = host[0..i];
    }
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |h| {
        if (std.ascii.eqlIgnoreCase(host, h)) break;
    } else return null;
    if (port.len == 0) return usual;
    if (port[0] != ':') return null;
    return if (port.len == 1) usual else std.fmt.parseInt(u16, port[1..], 10) catch null;
}

/// The loopback port that an http address asks for; null: it is none of those.
pub fn portOf(url: []const u8) ?u16 {
    for ([_]struct { []const u8, u16 }{ .{ "http:", 80 }, .{ "https:", 443 }, .{ "ws:", 80 }, .{ "wss:", 443 } }) |x| {
        if (std.ascii.startsWithIgnoreCase(url, x[0])) return loopback(url[x[0].len..], x[1]);
    }
    return null;
}

fn file(a: Allocator, io: std.Io, r: Rules, rest: []const u8) !?[]const u8 {
    const no = "a file outside the project";
    if (r.root.len == 0) return no;
    var s = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
    if (std.mem.startsWith(u8, s, "//")) {
        s = s[2..];
        if (std.ascii.startsWithIgnoreCase(s, "localhost/")) s = s["localhost".len..];
    }
    if (!std.mem.startsWith(u8, s, "/") or std.mem.startsWith(u8, s, "//")) return no; // another host's
    const path = std.Uri.percentDecodeInPlace(try a.dupe(u8, s));
    if (std.mem.indexOfScalar(u8, path, 0) != null) return no;
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, path, a) catch return "no such file";
    if (!places.within(real, r.root)) return no;
    return if (places.isSecret(real)) "a file that holds a login" else null;
}

test "browser policy: only the three loopback names, however the address is dressed" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r: Rules = .{ .zinc_port = 8080, .ports = &.{ 80, 443, 3000, 5173, 8443, 8080 } };
    for ([_][]const u8{
        "http://localhost/",          "http://LOCALHOST:3000/a?b#c", "http://127.0.0.1:5173/x",    "http://[::1]:3000/",
        "https://localhost:8443/",    "ws://localhost:3000/live",    "http://u:p@localhost:3000/", "data:text/html,<p>x",
        "blob:http://localhost/1234", "about:blank",
    }) |u| try std.testing.expectEqual(null, try refused(a, std.testing.io, r, u));
    for ([_][]const u8{
        "http://example.com/",              "http://localhost.example.com/", "http://localhost@example.com/", "http://example.com\\@localhost/",
        "http://127.0.0.1.example.com/",    "http://127.1/",                 "http://2130706433/",            "http://0.0.0.0:3000/",
        "http://127.0.0.2/",                "http://[::ffff:127.0.0.1]/",    "http://192.168.1.1/",           "http://169.254.169.254/",
        "http://%6c%6f%63alhost/",          "http://localhost.:3000/",       "ws://93.184.216.34/x",          "ftp://localhost/",
        "chrome://settings",                "javascript:alert(1)",           "view-source:http://localhost/", "http:localhost",
        "http://localhost:8080/zinc/admin", "http://[::1]:8080/",            "http://[::1]x/",                "http://localhost:99999/",
        "file:///etc/passwd",
    }) |u| {
        errdefer std.debug.print("loaded: {s}\n", .{u});
        try std.testing.expect(try refused(a, std.testing.io, r, u) != null);
    }
}

test "browser policy: only the ports that were opened, and never Zinc's" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r: Rules = .{ .zinc_port = 8080, .ports = &.{ 3000, 8080 } };
    try std.testing.expectEqual(null, try refused(a, std.testing.io, r, "ws://127.0.0.1:3000/x"));
    for ([_][]const u8{ "http://localhost:5432/", "ws://localhost:5432/", "http://[::1]:2375/x", "http://localhost/" }) |u| {
        try std.testing.expectEqualStrings("another program's port; open it to allow it", (try refused(a, std.testing.io, r, u)).?);
    }
    try std.testing.expectEqualStrings("that is Zinc's own server", (try refused(a, std.testing.io, r, "http://localhost:8080/")).?);
    try std.testing.expectEqual(443, portOf("https://localhost/").?);
    try std.testing.expectEqual(null, portOf("file:///a"));
    try std.testing.expectEqual(null, portOf("http://example.com:3000/"));
}

test "browser policy: files of the project, by their real place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDirPath(io, "p/sub");
    try t.dir.writeFile(io, .{ .sub_path = "p/a page.html", .data = "x" });
    try t.dir.writeFile(io, .{ .sub_path = "p/.env", .data = "x" });
    try t.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "x" });
    try t.dir.symLink(io, "../secret.txt", "p/link.txt", .{});
    try t.dir.symLink(io, "..", "p/up", .{ .is_directory = true });
    const base = try t.dir.realPathFileAlloc(io, ".", a);
    const r: Rules = .{ .root = try std.fs.path.join(a, &.{ base, "p" }) };
    const T = struct { []const u8, bool };
    for ([_]T{
        .{ "a%20page.html", true },  .{ "a page.html?v=2#top", true }, .{ "sub/../a%20page.html", true },
        .{ "../secret.txt", false }, .{ "%2e%2e/secret.txt", false },  .{ "sub%2f..%2f..%2fsecret.txt", false },
        .{ "link.txt", false },      .{ "up/secret.txt", false },      .{ ".env", false },
        .{ "nothing.html", false },  .{ "a%00.html", false },
    }) |x| {
        errdefer std.debug.print("case: {s}\n", .{x[0]});
        const u = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ r.root, x[0] });
        try std.testing.expectEqual(x[1], try refused(a, io, r, u) == null);
    }
    try std.testing.expect(try refused(a, io, r, try std.fmt.allocPrint(a, "file://host{s}/a%20page.html", .{r.root})) != null);
    try std.testing.expect(try refused(a, io, .{}, try std.fmt.allocPrint(a, "file://{s}/a%20page.html", .{r.root})) != null);
    // a folder that only begins like the project is not in it
    try t.dir.createDirPath(io, "p2");
    try t.dir.writeFile(io, .{ .sub_path = "p2/x", .data = "x" });
    try std.testing.expect(try refused(a, io, r, try std.fmt.allocPrint(a, "file://{s}2/x", .{r.root})) != null);
}
