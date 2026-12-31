const std = @import("std");

const isolation = "Cross-Origin-Embedder-Policy: require-corp\r\n" ++
    "Cross-Origin-Opener-Policy: same-origin\r\n" ++
    "X-Content-Type-Options: nosniff\r\n";
// No connect-src: it falls back to default-src 'self'. A UI configured (config.json,
// server-config.ts) to talk to another origin needs that origin added here.
const policy = "Content-Security-Policy: default-src 'self'; script-src 'self'";
const policy_rest = "; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' data: blob:; font-src 'self' data:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'\r\n";
/// preview.html shows HTML a model wrote, inline scripts and all: apart from the UI (an origin
/// of its own: no storage, no API) and without the network. Firefox puts a page without an origin
/// into a page isolated like ours only with this Resource-Policy; frame-ancestors says whose.
const preview = isolation ++ "Cross-Origin-Resource-Policy: cross-origin\r\n" ++
    "Content-Security-Policy: sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; frame-ancestors 'self'\r\n";

pub const headers = isolation ++ policy ++ policy_rest;
pub const headers_max = 8192;

/// The headers for the file `relative`; `html` is the index page as it is sent. Its policy
/// names the inline scripts it came with by hash, so one that gets into the page later (a hole
/// in the markdown, say) does not run.
pub fn headersFor(buf: *[headers_max]u8, relative: []const u8, html: ?[]const u8) []const u8 {
    if (std.mem.eql(u8, relative, "preview.html")) return preview;
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - policy_rest.len]);
    w.writeAll(isolation ++ policy) catch unreachable;
    var rest = html orelse return headers;
    while (std.mem.indexOf(u8, rest, "<script")) |at| {
        rest = rest[at + "<script".len ..];
        const tag = rest[0 .. std.mem.indexOfScalar(u8, rest, '>') orelse break];
        rest = rest[tag.len + 1 ..];
        const script = rest[0 .. std.mem.indexOf(u8, rest, "</script>") orelse break];
        rest = rest[script.len..];
        if (std.mem.indexOf(u8, tag, " src=") != null) continue;
        var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
        var lines = std.mem.splitSequence(u8, script, "\r\n"); // browsers hash it with \n
        sha.update(lines.first());
        while (lines.next()) |l| {
            sha.update("\n");
            sha.update(l);
        }
        const n = w.end;
        w.print(" 'sha256-{b64}'", .{&sha.finalResult()}) catch { // over a hundred scripts
            w.end = n;
            break;
        };
    }
    const n = w.end;
    @memcpy(buf[n..][0..policy_rest.len], policy_rest);
    return buf[0 .. n + policy_rest.len];
}

test "the index page's policy names its own inline scripts, and no other runs" {
    var buf: [headers_max]u8 = undefined;
    // 'sha256-...' of "a();\nb();": printf 'a();\nb();' | openssl dgst -sha256 -binary | base64
    const want = "script-src 'self' 'sha256-wrEMctykYIJXhAyfCKKphjLeSVuUKhNQ4uVZWiS2cTQ='; style-src";
    for ([_][]const u8{
        "<head><script>a();\nb();</script><script type=\"module\" src=\"./x.js\"></script></head>",
        "<head><script>a();\r\nb();</script></head>",
    }) |html| {
        const h = headersFor(&buf, "index.html", html);
        try std.testing.expect(std.mem.indexOf(u8, h, want) != null);
        try std.testing.expect(std.mem.endsWith(u8, h, "frame-ancestors 'none'\r\n"));
    }
    // no page of the UI allows scripts it did not come with
    for ([_][]const u8{ headersFor(&buf, "index.html", "<script>x"), headersFor(&buf, "app.js", null) }) |h|
        try std.testing.expect(std.mem.indexOf(u8, h, "script-src 'self'; style-src") != null);
    // more scripts than there is room for: still a whole policy
    var many: [300 * 18]u8 = undefined;
    for (0..300) |i| @memcpy(many[i * 18 ..][0..18], "<script>1</script>");
    try std.testing.expect(std.mem.endsWith(u8, headersFor(&buf, "index.html", &many), "'; style-src" ++ policy_rest["; style-src".len..]));
}

test "the preview page runs inline scripts, but on no origin and without the network" {
    var buf: [headers_max]u8 = undefined;
    const h = headersFor(&buf, "preview.html", null);
    for ([_][]const u8{ "sandbox allow-scripts;", "default-src 'none';", "frame-ancestors 'self'", "Resource-Policy: cross-origin\r\n" }) |x| try std.testing.expect(std.mem.indexOf(u8, h, x) != null);
    for ([_][]const u8{ "allow-same-origin", "connect-src" }) |x| try std.testing.expect(std.mem.indexOf(u8, h, x) == null);
}

/// Hashed build assets never change; everything else revalidates.
pub fn cacheControl(relative: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, relative, "_app/immutable/"))
        "Cache-Control: public, max-age=31536000, immutable\r\n"
    else
        "Cache-Control: no-cache\r\n";
}

/// SPA routes fall back to index.html; missing assets do not.
pub fn spaRoute(relative: []const u8) bool {
    return !std.mem.startsWith(u8, relative, "_app/") and
        std.fs.path.extension(std.mem.trimEnd(u8, relative, "/")).len == 0;
}

/// The pinned SvelteKit index infers its mount point from the request URL.
/// Pin its assets and API calls to the server root so fallback paths work.
pub fn rootIndex(alloc: std.mem.Allocator, data: []const u8) !?[]u8 {
    const bootstrap = "new URL('.', location).pathname.slice(0, -1)";
    if (std.mem.indexOf(u8, data, bootstrap) == null) return null;
    const rooted = try std.mem.replaceOwned(u8, alloc, data, bootstrap, "\"\"");
    defer alloc.free(rooted);
    const imports = try std.mem.replaceOwned(u8, alloc, rooted, "import(\"./_app/", "import(\"/_app/");
    defer alloc.free(imports);
    return try std.mem.replaceOwned(u8, alloc, imports, "<head>", "<head><base href=\"/\">");
}

/// Decode once. Only literal slashes may separate components.
pub fn path(target: []const u8, buffer: []u8) ![]const u8 {
    @setRuntimeSafety(true);
    const raw = std.mem.sliceTo(target, '?');
    if (raw.len == 0 or raw[0] != '/' or raw.len > buffer.len) return error.InvalidPath;
    var i: usize = 1;
    var n: usize = 0;
    while (i < raw.len) : (i += 1) {
        var c = raw[i];
        if (c == '%') {
            if (raw.len - i < 3) return error.InvalidPath;
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return error.InvalidPath;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return error.InvalidPath;
            c = hi * 16 + lo;
            if (c == '/') return error.InvalidPath;
            i += 2;
        }
        if (c < ' ' or c == 127 or c == '%' or c == '\\' or c == '?' or c == '#') return error.InvalidPath;
        buffer[n] = c;
        n += 1;
    }
    const relative = buffer[0..n];
    if (relative.len == 0) return "index.html";
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0 and parts.index == null) break; // allow a trailing slash on SPA routes
        if (part.len == 0 or part[0] == '.') return error.InvalidPath;
    }
    return relative;
}

pub const Asset = struct {
    file: std.Io.File,
    size: u64,
    mime: []const u8,
    index: bool,
};

fn open(io: std.Io, root: std.Io.Dir, relative: []const u8) !Asset {
    if (@import("builtin").os.tag == .windows) return openWin(io, root, relative);
    var parent = root.handle;
    defer if (parent != root.handle) {
        _ = std.c.close(parent);
    };
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return error.FileNotFound;
        var name: [256]u8 = undefined;
        if (part.len >= name.len) return error.InvalidPath;
        @memcpy(name[0..part.len], part);
        name[part.len] = 0;
        const intermediate = parts.peek() != null;
        const fd = std.c.openat(parent, name[0..part.len :0], .{
            .NOFOLLOW = true,
            .DIRECTORY = intermediate,
            .NONBLOCK = true,
            .CLOEXEC = true,
        });
        if (fd < 0) return if (std.c.errno(fd) == .NOENT) error.FileNotFound else error.InvalidAsset;
        if (intermediate) {
            if (parent != root.handle) _ = std.c.close(parent);
            parent = fd;
            continue;
        }
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind == .directory) return error.FileNotFound;
        if (stat.kind != .file) return error.InvalidAsset;
        return .{ .file = file, .size = stat.size, .mime = mimeType(relative), .index = std.mem.eql(u8, relative, "index.html") };
    }
    return error.FileNotFound;
}

// Windows: one component at a time, links (reparse points) refused
fn openWin(io: std.Io, root: std.Io.Dir, relative: []const u8) !Asset {
    var dir = root;
    defer if (dir.handle != root.handle) dir.close(io);
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.indexOfAny(u8, part, ":\\") != null) return error.FileNotFound;
        if (parts.peek() != null) {
            const sub = dir.openDir(io, part, .{ .follow_symlinks = false }) catch return error.FileNotFound;
            if (dir.handle != root.handle) dir.close(io);
            dir = sub;
            const st = (std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).stat(io) catch return error.InvalidAsset;
            if (st.kind != .directory) return error.InvalidAsset;
            continue;
        }
        const file = dir.openFile(io, part, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) e else error.InvalidAsset;
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind == .directory) return error.FileNotFound;
        if (stat.kind != .file) return error.InvalidAsset;
        return .{ .file = file, .size = stat.size, .mime = mimeType(relative), .index = std.mem.eql(u8, relative, "index.html") };
    }
    return error.FileNotFound;
}

pub fn resolve(io: std.Io, root: std.Io.Dir, relative: []const u8) !Asset {
    return open(io, root, relative) catch |err| switch (err) {
        error.FileNotFound => if (spaRoute(relative))
            open(io, root, "index.html")
        else
            err,
        else => return err,
    };
}

pub fn mimeType(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    var buf: [16]u8 = undefined;
    if (ext.len > buf.len) return "application/octet-stream";
    return mime_types.get(std.ascii.lowerString(&buf, ext)) orelse "application/octet-stream";
}

const mime_types = std.StaticStringMap([]const u8).initComptime(.{
    .{ ".html", "text/html; charset=utf-8" },         .{ ".css", "text/css; charset=utf-8" },
    .{ ".js", "text/javascript; charset=utf-8" },     .{ ".mjs", "text/javascript; charset=utf-8" },
    .{ ".json", "application/json" },                 .{ ".map", "application/json" },
    .{ ".webmanifest", "application/manifest+json" }, .{ ".wasm", "application/wasm" },
    .{ ".svg", "image/svg+xml" },                     .{ ".png", "image/png" },
    .{ ".ico", "image/x-icon" },                      .{ ".jpg", "image/jpeg" },
    .{ ".jpeg", "image/jpeg" },                       .{ ".webp", "image/webp" },
    .{ ".woff", "font/woff" },                        .{ ".woff2", "font/woff2" },
    .{ ".ttf", "font/ttf" },                          .{ ".txt", "text/plain; charset=utf-8" },
});

test "a file's type does not depend on the case of its extension" {
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", mimeType("APP.JS"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType("x.abcdefghijklmnopqrs"));
}
