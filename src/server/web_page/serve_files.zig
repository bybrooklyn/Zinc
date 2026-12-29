//! The web page's files, from the program itself or a folder, and what a tool made for download.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const tools_mod = @import("../../agent_tools/tools.zig");
const beneath = @import("../../agent_tools/files/beneath.zig");
const tools_http = @import("../api/agent/tools_http.zig");
const access = @import("../access/access.zig");
const static_ui = @import("static_ui.zig");
const ui_embed = @import("ui_embed.zig");
const http = @import("../api/http.zig");
const reply_json = @import("../api/formats/reply_json.zig");
const http_stream_test = @import("../api/http_stream_test.zig");
const ServerConfig = http.ServerConfig;
pub const verdict = reply_json.verdict;
const refusal = http.refusal;
const writeAll = http.writeAll;
const sendHttp = http.sendHttp;
const requestTarget = http.requestTarget;
const requestPath = http.requestPath;
const serveRequest = http.serveRequest;
const expectSocketResponse = http_stream_test.expectSocketResponse;
const socketResponse = http_stream_test.socketResponse;

pub fn serveStatic(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: libc.fd_t) bool {
    if (cfg.ui_dir == null and cfg.ui_bundle == null) return false;
    const head = std.mem.startsWith(u8, req, "HEAD ");
    if ((!head and !std.mem.startsWith(u8, req, "GET ")) or verdict(cfg, req, fd) != .ok) return false;
    const route = requestPath(req);
    const first = std.mem.sliceTo(std.mem.trimStart(u8, route, "/"), '/');
    if (std.mem.startsWith(u8, route, "/models/") and !std.mem.eql(u8, route, "/models/")) return false;
    if (static_api_names.has(first)) return false;

    var path_buf: [4096]u8 = undefined;
    const relative = static_ui.path(requestTarget(req), &path_buf) catch {
        sendHttp(fd, "400 Bad Request", "text/plain", "");
        return true;
    };
    // Encoded aliases cannot resolve to a file or fallback on an API route.
    if (static_api_names.has(std.mem.sliceTo(relative, '/'))) {
        sendHttp(fd, "404 Not Found", "text/plain", "");
        return true;
    }
    if (cfg.ui_dir) |root| {
        const io = cfg.io orelse return false;
        serveDisk(alloc, io, root, relative, head, fd);
    } else serveEmbedded(alloc, cfg.ui_bundle.?, req, relative, head, fd);
    return true;
}

fn serveDisk(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir, relative: []const u8, head: bool, fd: libc.fd_t) void {
    const asset = static_ui.resolve(io, root, relative) catch {
        sendHttp(fd, "404 Not Found", "text/plain", "");
        return;
    };
    defer asset.file.close(io);

    var rewritten: ?[]u8 = null;
    defer if (rewritten) |html| alloc.free(html);
    if (asset.index and asset.size <= 16 << 20) {
        rewritten = rootSpaIndex(alloc, io, asset) catch return;
    }

    var guard_buf: [static_ui.headers_max]u8 = undefined;
    var header_buf: [static_ui.headers_max + 1024]u8 = undefined;
    const size = if (rewritten) |html| html.len else asset.size;
    const header = std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}Connection: close\r\n\r\n", .{
        asset.mime, size, static_ui.headersFor(&guard_buf, relative, rewritten), static_ui.cacheControl(if (asset.index) "index.html" else relative),
    }) catch return;
    writeAll(fd, header) catch return;
    if (head) return;
    if (rewritten) |html| {
        writeAll(fd, html) catch {};
        return;
    }
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const n = asset.file.readPositionalAll(io, buffer[0..@min(buffer.len, size - offset)], offset) catch break;
        if (n == 0) break;
        writeAll(fd, buffer[0..n]) catch break;
        offset += n;
    }
}

/// Sends the stored gzip as is when the client takes it, else inflates on the way out.
fn serveEmbedded(alloc: std.mem.Allocator, bundle: *const ui_embed.Bundle, req: []const u8, relative: []const u8, head: bool, fd: libc.fd_t) void {
    const e = bundle.resolve(relative) orelse {
        sendHttp(fd, "404 Not Found", "text/plain", "");
        return;
    };
    const gz = e.gzipped and ui_embed.acceptsGzip(req);
    const html: ?[]u8 = if (std.mem.eql(u8, e.path, "index.html")) ui_embed.plain(e, alloc) catch return else null;
    defer if (html) |h| alloc.free(h);
    var guard_buf: [static_ui.headers_max]u8 = undefined;
    var header_buf: [static_ui.headers_max + 1024]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}{s}{s}Connection: close\r\n\r\n", .{
        e.mime,                                         if (gz) e.bytes.len else e.size,
        if (gz) "Content-Encoding: gzip\r\n" else "",   if (e.gzipped) "Vary: Accept-Encoding\r\n" else "",
        static_ui.headersFor(&guard_buf, e.path, html), static_ui.cacheControl(e.path),
    }) catch return;
    writeAll(fd, header) catch return;
    if (head) return;
    if (gz or !e.gzipped) return writeAll(fd, e.bytes) catch {};
    const z = alloc.create(ui_embed.Inflater) catch return;
    defer alloc.destroy(z);
    z.init(e.bytes);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = z.read(&buf) catch return;
        if (n == 0) return;
        writeAll(fd, buf[0..n]) catch return;
    }
}

/// Stream a `GET /zinc/files/...` download (B7/C9): a workspace file or an upload's
/// `data`, sent in 64 KiB pieces like serveDisk. Returns false when `req` is not one
/// (the buffered route in tools_http.zig handles the rest). Gate: the access verdict.
pub fn serveFileDownload(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, fd: libc.fd_t) bool {
    @setRuntimeSafety(true);
    if (!std.mem.startsWith(u8, req, "GET ")) return false;
    const target = requestPath(req);
    if (!std.mem.startsWith(u8, target, "/zinc/files")) return false;
    const io = cfg.io orelse return false;
    const store = (cfg.tools orelse return false).env.store orelse return false;
    if (verdict(cfg, req, fd) != .ok) {
        const r = refusal(verdict(cfg, req, fd), req);
        sendHttp(fd, r.status, "application/json", r.body);
        return true;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const rest = target["/zinc/files".len..];
    var file: std.Io.File = undefined;
    var dir: std.Io.Dir = undefined;
    var mime_name: []const u8 = "file";
    if (std.mem.startsWith(u8, rest, "/w/")) {
        const p = rest[3..];
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        const decoded = tools_http.percentDecode(a, p[slash + 1 ..]) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        const clean = tools_mod.files.cleanPath(a, decoded) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        mime_name = clean;
        const ws_path = store.workspace(a, p[0..slash]) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        dir = std.Io.Dir.cwd().openDir(io, ws_path, .{}) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        defer dir.close(io);
        file = beneath.openRead(io, dir, clean) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
    } else {
        if (rest.len < 2 or rest[0] != '/') return false;
        const id = rest[1..];
        tools_mod.files.checkId(id) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        const info = store.info(a, id) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
        mime_name = info.name;
        const data_path = std.fmt.allocPrint(a, "{s}/files/{s}/data", .{ store.root, id }) catch return true;
        file = std.Io.Dir.cwd().openFile(io, data_path, .{}) catch {
            sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
            return true;
        };
    }
    defer file.close(io);
    const st = file.stat(io) catch {
        sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
        return true;
    };
    if (st.kind != .file) {
        sendHttp(fd, "404 Not Found", "application/json", "{\"error\":{\"message\":\"not found\"}}");
        return true;
    }
    var header_buf: [512]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ tools_http.mimeType(mime_name), st.size }) catch return true;
    writeAll(fd, header) catch return true;
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < st.size) {
        const n = file.readPositionalAll(io, buffer[0..@min(buffer.len, st.size - offset)], offset) catch break;
        if (n == 0) break;
        writeAll(fd, buffer[0..n]) catch break;
        offset += n;
    }
    return true;
}

const static_api_names = access.api_roots;

fn rootSpaIndex(alloc: std.mem.Allocator, io: std.Io, asset: static_ui.Asset) ![]u8 {
    const data = try alloc.alloc(u8, @intCast(asset.size));
    defer alloc.free(data);
    const n = try asset.file.readPositionalAll(io, data, 0);
    return try static_ui.rootIndex(alloc, data[0..n]) orelse try alloc.dupe(u8, data[0..n]);
}

test "external UI serves assets and SPA fallback without exposing paths or bypassing API auth" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: symlinks need privilege
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "ui", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.js", .data = "private" });
    var root = try tmp.dir.openDir(io, "ui", .{});
    defer root.close(io);
    try root.writeFile(io, .{
        .sub_path = "index.html",
        .data = "<head></head><script>base: new URL('.', location).pathname.slice(0, -1); import(\"./_app/start.js\")</script>",
    });
    try root.writeFile(io, .{ .sub_path = "app.js", .data = "console.log(1);" });

    const cfg: ServerConfig = .{ .io = io, .ui_dir = root, .api_key = "test-key" };
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "GET /chat/saved?x=1", "200", "import(\"/_app/start.js\")" },
        .{ "GET /chat/saved/", "200", "<base href=\"/\">" },
        .{ "GET /app.js?v=1", "200", "Content-Type: text/javascript" },
        .{ "GET /%61pp.js", "200", "console.log(1);" },
        .{ "HEAD /app.js", "200", "Content-Length: 15\r\n" },
        .{ "GET /", "200", "Cross-Origin-Embedder-Policy: require-corp" },
        .{ "GET /", "200", "Content-Security-Policy: default-src 'self'" },
        .{ "GET /", "200", "img-src 'self' data: blob:" },
        .{ "GET /", "200", "script-src 'self' 'sha256-OZs6Qf+sET2M/ahS8LgYYRSsX9fZx3gKROsAJUAdHlQ='; " }, // the script as it is sent, rooted
        .{ "GET /chat/saved", "200", "script-src 'self' 'sha256-OZs6Qf+sET2M/ahS8LgYYRSsX9fZx3gKROsAJUAdHlQ='; " },
        .{ "GET /app.js", "200", "script-src 'self'; " },
        .{ "GET /missing.js", "404", "" },
        .{ "GET /../outside.js", "400", "" },
        .{ "GET /%2e%2e/outside.js", "400", "" },
        .{ "GET /%2e%2e%2foutside.js", "400", "" },
        .{ "GET /%252e%252e/outside.js", "400", "" },
        .{ "GET /..%5coutside.js", "400", "" },
        .{ "GET /app.js%00", "400", "" },
        .{ "GET //outside.js", "400", "" },
        .{ "GET /%+1.js", "400", "" },
        .{ "GET /%76%31/models", "404", "" },
    };
    for (cases) |case| {
        const req = try std.fmt.allocPrint(alloc, "{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{case[0]});
        defer alloc.free(req);
        try expectSocketResponse(alloc, cfg, req, case[1], case[2]);
    }
    try expectSocketResponse(alloc, cfg, "GET /app.js HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.com\r\n\r\n", "403", "forbidden");
    // a remote peer needs the key for the API and the UI alike
    var remote = cfg;
    remote.test_peer = .other;
    for ([_][]const u8{ "/props?model=x", "/slots", "/v1/streams/lookup", "/app.js", "/" }) |path| {
        const req = try std.fmt.allocPrint(alloc, "GET {s} HTTP/1.1\r\nHost: 10.1.2.3\r\n\r\n", .{path});
        defer alloc.free(req);
        try expectSocketResponse(alloc, remote, req, "401", "authentication_error");
    }
    try expectSocketResponse(alloc, remote, "GET /app.js HTTP/1.1\r\nHost: 10.1.2.3\r\nAuthorization: Bearer test-key\r\n\r\n", "200", "console.log(1);");

    try std.testing.expectEqual(0, libc.symlinkat("../outside.js", root.handle, "link.js"));
    try std.testing.expectEqual(0, libc.symlinkat("..", root.handle, "parent"));
    try expectSocketResponse(alloc, cfg, "GET /link.js HTTP/1.1\r\nHost: localhost\r\n\r\n", "404", "");
    try expectSocketResponse(alloc, cfg, "GET /parent/outside.js HTTP/1.1\r\nHost: localhost\r\n\r\n", "404", "");
}

test "external UI sends an asset larger than the socket and file buffers" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try alloc.alloc(u8, 384 * 1024);
    defer alloc.free(data);
    for (data, 0..) |*byte, i| byte.* = @truncate(i % 251);
    try tmp.dir.writeFile(io, .{ .sub_path = "large.wasm", .data = data });

    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    const thread = try std.Thread.spawn(.{}, struct {
        fn send(dir: std.Io.Dir, fd: libc.fd_t) void {
            defer _ = libc.close(fd);
            serveRequest(std.heap.page_allocator, .{ .io = std.testing.io, .ui_dir = dir }, "GET /large.wasm HTTP/1.1\r\nHost: localhost\r\n\r\n", fd);
        }
    }.send, .{ tmp.dir, fds[0] });
    defer thread.join();

    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(alloc);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = libc.read(fds[1], &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.SocketReadFailed;
        try response.appendSlice(alloc, chunk[0..@intCast(n)]);
    }
    const boundary = std.mem.indexOf(u8, response.items, "\r\n\r\n") orelse return error.MissingHeaders;
    try std.testing.expect(std.mem.indexOf(u8, response.items[0..boundary], "Content-Type: application/wasm") != null);
    try std.testing.expectEqualSlices(u8, data, response.items[boundary + 4 ..]);
}

test "embedded UI: gzip when accepted, inflated otherwise, SPA fallback, caching, --ui override" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const cfg: ServerConfig = .{ .io = io, .ui_bundle = &ui_embed.test_bundle, .api_key = "k" };
    const js = @embedFile("../../tests/testdata/ui/_app/immutable/app.abc123.js");
    const app = ui_embed.test_bundle.get("_app/immutable/app.abc123.js").?;
    const get = "GET /_app/immutable/app.abc123.js HTTP/1.1\r\nHost: localhost\r\n";

    const gz = try socketResponse(alloc, cfg, get ++ "Accept-Encoding: gzip, br\r\n\r\n");
    defer alloc.free(gz);
    const gz_body = gz[(std.mem.indexOf(u8, gz, "\r\n\r\n") orelse return error.MissingHeaders) + 4 ..];
    try std.testing.expect(std.mem.indexOf(u8, gz, "Content-Encoding: gzip\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gz, "Vary: Accept-Encoding\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gz, "Content-Type: text/javascript") != null);
    try std.testing.expect(std.mem.indexOf(u8, gz, "immutable") != null);
    try std.testing.expectEqualSlices(u8, app.bytes, gz_body);

    const plain = try socketResponse(alloc, cfg, get ++ "\r\n");
    defer alloc.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Content-Encoding") == null);
    try std.testing.expectStringEndsWith(plain, js);
    var len_buf: [64]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, plain, try std.fmt.bufPrint(&len_buf, "Content-Length: {d}\r\n", .{js.len})) != null);

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "GET /", "200", "<base href=\"/\">" },
        .{ "GET /", "200", "Content-Security-Policy: default-src 'self'" },
        .{ "GET /", "200", "img-src 'self' data: blob:" },
        .{ "GET /", "200", "script-src 'self' 'sha256-d2IjYtT3DHR7eB3Lvbx8gx256pOW68piX1bcVK05Mfg='; " },
        .{ "GET /chat/abc?x=1", "200", "Cache-Control: no-cache" },
        .{ "GET /licenses/llama-ui.txt", "200", "MIT License" },
        .{ "HEAD /licenses/llama-ui.txt", "200", "Content-Length: 24\r\n" },
        .{ "GET /_app/immutable/missing.js", "404", "" },
        .{ "GET /../x", "400", "" },
        .{ "GET /props", "200", "" },
    };
    for (cases) |case| {
        const req = try std.fmt.allocPrint(alloc, "{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{case[0]});
        defer alloc.free(req);
        try expectSocketResponse(alloc, cfg, req, case[1], case[2]);
    }

    // a directory (--ui) wins over the bundle
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<p>from disk</p>" });
    var with_dir = cfg;
    with_dir.ui_dir = tmp.dir;
    try expectSocketResponse(alloc, with_dir, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", "200", "from disk");
    try expectSocketResponse(alloc, with_dir, "GET /licenses/llama-ui.txt HTTP/1.1\r\nHost: localhost\r\n\r\n", "404", "");
}
