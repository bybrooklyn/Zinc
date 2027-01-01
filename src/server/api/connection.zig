//! One connection: taken, bounded, read, answered.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const chat = @import("../../engine/tokenizer/chat.zig");
const ledger = @import("../../engine/memory_planner/mem.zig");
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const peer_uid = @import("../access/peer_uid.zig");
const access = @import("../access/access.zig");
const tenant = @import("../../engine/tenant.zig");
const conv_turn = @import("../chat_history/conv_turn.zig");
const request_cancel = @import("status/request_cancel.zig");
const http = @import("http.zig");
const headers = @import("headers.zig");
const routes_zig = @import("routes.zig");
pub const verdict = http.verdict;
pub const ChatFailure = http.ChatFailure;
pub const maxValues = http.maxValues;
pub const jsonShape = http.jsonShape;
pub const waitForModel = http.waitForModel;
const ServerConfig = http.ServerConfig;
const nowMs = http.nowMs;
const ownerOf = http.ownerOf;
const isEmbedPost = http.isEmbedPost;
const refuse = http.refuse;
pub const hasHeader = headers.hasHeader;
pub const headerValue = headers.headerValue;
pub const headerValueIs = headers.headerValueIs;
const parseContentLength = headers.parseContentLength;
const writeAll = http.writeAll;
const sendHttp = http.sendHttp;
const sendHttpWith = http.sendHttpWith;
const halfClosed = http.halfClosed;
pub const requestPath = headers.requestPath;
pub const chatApi = routes_zig.chatApi;
const max_connections = http.max_connections;
pub const serveRequest = routes_zig.serveRequest;

/// Of those, the last 16 only loopback may take: idle remote connections cannot keep this
/// machine's own clients (zn status, the UI on localhost) out.
const loopback_reserve = 16;

/// Answer `cfd` on its own thread, or 503 and close it when max_connections are open
/// (for a peer other than loopback, max_connections - loopback_reserve).
pub fn dispatch(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    const cap: usize = if ((cfg.test_peer orelse access.ofFd(cfd)) == .loopback) max_connections else max_connections - loopback_reserve;
    if (http.open_connections.fetchAdd(1, .acq_rel) >= cap) {
        _ = http.open_connections.fetchSub(1, .acq_rel);
        sendHttp(cfd, "503 Service Unavailable", "application/json", "{\"error\":{\"type\":\"overloaded\",\"message\":\"too many connections\"}}");
        _ = libc.close(cfd);
        return;
    }
    if (std.Thread.spawn(.{}, connectionThread, .{ alloc, cfg, cfd })) |t| {
        t.detach();
    } else |err| {
        // never answered here: a chat request would wait for the model on the accept loop,
        // and nothing else, not even /v1/models, would be accepted meanwhile
        _ = http.open_connections.fetchSub(1, .acq_rel);
        const n = no_thread.fetchAdd(1, .monotonic) + 1;
        if (n & (n - 1) == 0) std.debug.print("zn serve: cannot start a connection thread ({s}): 503 ({d} so far)\n", .{ @errorName(err), n });
        sendHttpWith(cfd, "503 Service Unavailable", "application/json", "Retry-After: 1\r\n", "{\"error\":{\"type\":\"overloaded\",\"message\":\"no thread for this connection (out of memory or threads); retry\"}}");
        _ = libc.close(cfd);
    }
}

/// Connections refused because no thread could be started (logged at 1, 2, 4, 8, ...).
var no_thread: std.atomic.Value(u64) = .init(0);

fn connectionThread(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    defer _ = http.open_connections.fetchSub(1, .acq_rel);
    connection(alloc, cfg, cfd);
}

/// Read one request from `cfd`, answer it, close it.
pub fn connection(alloc: std.mem.Allocator, cfg: ServerConfig, cfd: libc.fd_t) void {
    @setRuntimeSafety(true);
    defer _ = libc.close(cfd);
    http.program = peer_uid.of(cfd); // now: once the client closes, nobody can say
    tenant.current = 0;
    defer tenant.current = 0;
    const max_req_bytes: usize = 16 * 1024 * 1024;
    const max_header_bytes: usize = 64 * 1024;
    var tmp: [8192]u8 = undefined;

    // 30s socket read/write timeout to block slowloris stalls
    var tv: libc.timeval = .{ .sec = 30, .usec = 0 };
    _ = libc.setsockopt(cfd, libc.SOL.SOCKET, libc.SO.RCVTIMEO, &tv, @sizeOf(libc.timeval));
    _ = libc.setsockopt(cfd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));

    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(alloc);
    var ledgered: usize = 0; // req_buf's capacity in the ledger's `requests` (mem.zig)
    defer ledger.ram.getPtr(.requests).resize(ledgered, 0);
    var hdr_end: ?usize = null;
    var expected_total: usize = 0;
    var cl_given = false;
    var saw_eof = false;
    var cancel_guard: ?request_cancel.Guard = null;
    defer if (cancel_guard) |g| g.end();
    // a client that drips bytes passes the per-read timeout; this bounds the whole read
    const deadline = nowMs() + cfg.read_timeout_ms;

    while (req_buf.items.len < max_req_bytes) {
        if (request_cancel.isCancelled()) {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        }
        const left = deadline - nowMs();
        var pfd = [_]libc.pollfd{ .{ .fd = cfd, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 } };
        const poll_cap: i64 = if (cancel_guard != null) 50 else 30_000;
        const ready = if (left > 0) libc.poll(&pfd, pfd.len, @intCast(@min(left, poll_cap))) else 0;
        if (ready < 0 and libc.errno(ready) == .INTR) continue;
        if (shutdown.requested()) return sendShuttingDown(cfd, chatApi(req_buf.items) orelse .openai);
        if (request_cancel.isCancelled()) {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        }
        if (ready == 0) {
            if (deadline - nowMs() > 0) continue;
            // how much came, so a stalled client (or socket layer) can be told from a slow one
            var mb: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&mb, "{{\"error\":{{\"message\":\"request not received in time: {d} bytes of {d} in {d} ms\"}}}}", .{ req_buf.items.len, expected_total, cfg.read_timeout_ms }) catch "{\"error\":{\"message\":\"request not received in time\"}}";
            std.debug.print("zn serve: a request was not received in time: {d} bytes of {d} in {d} ms\n", .{ req_buf.items.len, expected_total, cfg.read_timeout_ms });
            sendHttp(cfd, "408 Request Timeout", "application/json", msg);
            return;
        }
        const n = libc.read(cfd, &tmp, tmp.len);
        saw_eof = n == 0;
        if (n <= 0) break;
        req_buf.appendSlice(alloc, tmp[0..@intCast(n)]) catch break;
        ledger.ram.getPtr(.requests).resize(ledgered, req_buf.capacity);
        ledgered = req_buf.capacity;
        if (hdr_end == null) {
            // only the new bytes (and 3 before them) can complete the blank line
            const from = req_buf.items.len - @min(req_buf.items.len, @as(usize, @intCast(n)) + 3);
            if (std.mem.indexOfPos(u8, req_buf.items, from, "\r\n\r\n")) |p| {
                hdr_end = p + 4;
                if (p > max_header_bytes) return sendHttp(cfd, "431 Request Header Fields Too Large", "application/json", "{\"error\":{\"message\":\"headers exceed 64 KiB\"}}");
                // who may ask is decided on the request line and headers alone: a refused
                // peer's body is never read, let alone parsed (JSON costs ~350x its size)
                const v = verdict(cfg, req_buf.items[0..hdr_end.?], cfd);
                if (v != .ok) return refuse(cfd, v, req_buf.items[0..hdr_end.?]);
                // whose cache this request may use (engine/tenant.zig)
                tenant.current = access.tenantOf(ownerOf(cfg, req_buf.items[0..hdr_end.?], cfd), peer_uid.last_uid);
                // bodies are read by Content-Length only: a chunked one would be cut wrong
                if (hasHeader(req_buf.items[0..p], "Transfer-Encoding")) {
                    sendHttp(cfd, "411 Length Required", "application/json", "{\"error\":{\"message\":\"Transfer-Encoding is not supported; send Content-Length\"}}");
                    return;
                }
                const cl = parseContentLength(req_buf.items[0..p]) catch |err| switch (err) {
                    error.BadLength => {
                        sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"invalid Content-Length\"}}");
                        return;
                    },
                    error.TooLarge => max_req_bytes,
                };
                cl_given = hasHeader(req_buf.items[0..p], "Content-Length");
                expected_total = std.math.add(usize, hdr_end.?, cl) catch max_req_bytes + 1;
                if (expected_total > max_req_bytes) {
                    sendHttp(cfd, "413 Payload Too Large", "application/json", "{\"error\":{\"message\":\"request exceeds 16 MiB limit\"}}");
                    return;
                }
                // register X-Request-Id right after headers pass auth so cancel works even during slow body upload
                const hdr_slice = req_buf.items[0..hdr_end.?];
                if (chatApi(hdr_slice) != null or isEmbedPost(hdr_slice)) {
                    const raw_rid = headerValue(req_buf.items[0..p], "X-Request-Id");
                    cancel_guard = request_cancel.begin(ownerOf(cfg, hdr_slice, cfd), raw_rid) catch |err| {
                        var extra_buf: [200]u8 = undefined;
                        const trimmed_rid = if (raw_rid) |r| std.mem.trim(u8, r, " \t") else "";
                        const rid_hdr = if (request_cancel.isValidId(trimmed_rid))
                            (std.fmt.bufPrint(&extra_buf, "X-Request-Id: {s}\r\n", .{trimmed_rid}) catch "")
                        else
                            "";
                        switch (err) {
                            error.DuplicateRequestId => sendHttpWith(cfd, "409 Conflict", "application/json", rid_hdr, "{\"error\":{\"type\":\"conflict\",\"message\":\"request id is already active\"}}"),
                            error.RegistryFull => {
                                var full_buf: [240]u8 = undefined;
                                const extra = std.fmt.bufPrint(&full_buf, "{s}Retry-After: 1\r\n", .{rid_hdr}) catch "Retry-After: 1\r\n";
                                sendHttpWith(cfd, "503 Service Unavailable", "application/json", extra, "{\"error\":{\"type\":\"overloaded\",\"message\":\"too many active tracked requests\"}}");
                            },
                        }
                        return;
                    };
                }
                // B10: a client waiting on Expect: 100-continue must not stall; refusals
                // above have already returned, so they never get this interim reply
                if (std.mem.endsWith(u8, std.mem.sliceTo(req_buf.items[0..p], '\r'), "HTTP/1.1") and
                    headerValueIs(req_buf.items[0..p], "Expect", "100-continue") and
                    req_buf.items.len < expected_total)
                {
                    writeAll(cfd, "HTTP/1.1 100 Continue\r\n\r\n") catch {};
                }
            } else if (req_buf.items.len > max_header_bytes) {
                return sendHttp(cfd, "431 Request Header Fields Too Large", "application/json", "{\"error\":{\"message\":\"headers exceed 64 KiB\"}}");
            }
        }
        if (hdr_end != null and req_buf.items.len >= expected_total) break;
    }
    if (req_buf.items.len == 0) return;
    // Trim to Content-Length when present. Otherwise accept a body already read with the headers.
    if (cl_given and hdr_end != null and req_buf.items.len >= expected_total) req_buf.shrinkRetainingCapacity(expected_total);
    if (hdr_end == null or req_buf.items.len < expected_total) {
        sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"the request ended before its headers or Content-Length\"}}");
        return;
    }
    // a recording's body is audio bytes, not JSON (asr.zig; /zinc/files uploads likewise)
    const binary_body = std.mem.startsWith(u8, requestPath(req_buf.items), "/zinc/files") or std.mem.eql(u8, requestPath(req_buf.items), "/zinc/transcribe");
    if (!binary_body) switch (jsonShape(req_buf.items[hdr_end.?..], maxValues(req_buf.items))) {
        .ok => {},
        .deep => return sendHttp(cfd, "400 Bad Request", "application/json", "{\"error\":{\"message\":\"JSON nested deeper than 256 levels\"}}"),
        .many => return sendHttp(cfd, "413 Payload Too Large", "application/json", "{\"error\":{\"message\":\"the JSON body holds too many values (262144 at most; 2097152 for an import)\"}}"),
    };
    // from here an EOF is a client that left, unless it had half-closed by now
    http.eof_means_gone = !(saw_eof or halfClosed(cfd));
    defer http.eof_means_gone = false;
    // generation is one at a time; everything else answers at once
    const api = chatApi(req_buf.items);
    const locked = cfg.io != null and (api != null or conv_turn.route(req_buf.items) != null);
    if (locked) switch (waitForModel(cfg, cfd)) {
        .locked => {},
        .gone => return,
        .cancelled => {
            sendHttp(cfd, "499 Client Closed Request", "application/json", "{\"error\":{\"type\":\"cancelled\",\"message\":\"request cancelled\"}}");
            return;
        },
        .shutdown => return sendShuttingDown(cfd, api orelse .openai), // a conversation turn has no api
        .timeout => {
            const route = api orelse { // a conversation turn
                sendHttpWith(cfd, "503 Service Unavailable", "application/json", "Retry-After: 10\r\n", "{\"error\":{\"type\":\"overloaded\",\"message\":\"the model is busy; retry later\"}}");
                return;
            };
            const f = if (route == .anthropic)
                ChatFailure.init(.anthropic, "529 Overloaded", "", "overloaded_error", "the model is busy; retry later")
            else
                ChatFailure.init(route, "503 Service Unavailable", "overloaded", "", "the model is busy; retry later");
            sendHttpWith(cfd, f.status, "application/json", "Retry-After: 10\r\n", f.body);
            return;
        },
    };
    defer if (locked) {
        if (cfg.scheduler) |s| s.unseat() else http.model_lock.unlock(cfg.io.?);
    };
    if (api != null and shutdown.requested()) return sendShuttingDown(cfd, api.?);
    serveRequest(alloc, cfg, req_buf.items, cfd);
}

fn sendShuttingDown(fd: libc.fd_t, api: chat.Api) void {
    const f = ChatFailure.shuttingDown(api);
    sendHttp(fd, f.status, "application/json", f.body);
}
