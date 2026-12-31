//! Signs of life on a connection while a reply is not there yet, so that no client gives up on it.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const request_cancel = @import("status/request_cancel.zig");
const http = @import("http.zig");
pub const nowMs = http.nowMs;
pub const writeAll = http.writeAll;
pub const checkConnection = http.checkConnection;

/// Wire keep-alive state for the reply on this connection thread: after 15 s
/// without a byte, a buffered (non-stream) JSON reply sends its 200 headers
/// early (no Content-Length) and then whitespace bytes (legal leading JSON
/// whitespace) until the body; an SSE reply sends a comment/ping line. Fast
/// replies never tick, so their bytes are unchanged. Once the early headers
/// are out the status is committed: a later failure is reported as a 200
/// with the API's own error JSON as the body (a client that checks only the
/// status sees a 200), never a second status line. `sendHttp` is the single
/// choke point that enforces this. One request per connection thread, so the
/// state is this reply's; serveRequest clears it.
///
/// The early 200 commits the status, so it is off unless ZINC_EARLY_200=1:
/// a failure past the interval then arrives as a 200 with an error body and
/// SDKs like openai-python return an empty reply instead of raising/retrying
/// (owner decision 12-12). Unset or 0: no early headers, no whitespace, the
/// real status codes as before. SSE comments/pings are unaffected (they are
/// not headers), and neither runs until a scheduled request is admitted:
/// before admission it may still be refused for memory (503/529,
/// Retry-After), which must keep its real status; lane.zig reports admission
/// here, and direct (unscheduled) generation counts as admitted.
pub const keepalive_interval_ms: i64 = 15_000;

pub threadlocal var ka_fd: ?libc.fd_t = null;

pub threadlocal var ka_sent: bool = false;

threadlocal var ka_armed_ms: i64 = 0;

threadlocal var ka_last_ms: i64 = 0;

threadlocal var ka_interval_override: ?i64 = null;

threadlocal var ka_admitted: bool = true; // until lane.run says a ticket is queued

/// Tests only: the interval for every thread (a connection thread's own override cannot be
/// set from the test). null: the real interval.
pub var test_interval_ms: ?i64 = null;

/// Tests only: the ZINC_EARLY_200 flag for every thread. null: the real flag.
pub var test_early200: ?bool = null;

fn kaInterval() i64 {
    return ka_interval_override orelse test_interval_ms orelse keepalive_interval_ms;
}

fn early200On() bool {
    if (test_early200) |v| return v;
    const v = libc.getenv("ZINC_EARLY_200") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "1");
}

pub fn armWire(fd: libc.fd_t) void {
    // early headers out on fd: the status is committed for the rest of the reply (a tool
    // loop's next step arms again; re-arming here would let a second status line out)
    if (ka_sent and ka_fd != null and ka_fd.? == fd) return;
    ka_fd = fd;
    ka_sent = false;
    ka_armed_ms = nowMs();
    ka_last_ms = ka_armed_ms;
}

pub fn resetEarlyHeaders() void {
    ka_fd = null;
    ka_sent = false;
    ka_armed_ms = 0;
    ka_last_ms = 0;
    ka_interval_override = null;
    ka_admitted = true;
}

/// lane.zig: this thread's scheduled ticket was admitted (or not yet). Until
/// then tickJson/tickSse only check the connection and send nothing.
pub fn noteAdmitted(admitted: bool) void {
    ka_admitted = admitted;
}

pub fn earlyHeadersSent() bool {
    return ka_sent;
}

pub fn noteWire(fd: libc.fd_t) void {
    if (ka_fd != null and ka_fd.? == fd) ka_last_ms = nowMs();
}

/// Whether no byte went out on `fd` for at least the keep-alive interval.
pub fn wireDue(fd: libc.fd_t) bool {
    return ka_fd != null and ka_fd.? == fd and nowMs() - ka_last_ms >= kaInterval();
}

/// Send the early 200 JSON headers once `min_elapsed_ms` passed since arming
/// (0 in tests). Headers only: no Content-Length, Connection: close.
pub fn maybeEarlyHeaders(fd: libc.fd_t, min_elapsed_ms: i64) !void {
    if (ka_sent or !early200On() or !ka_admitted) return;
    if (ka_fd == null or ka_fd.? != fd) armWire(fd);
    if (min_elapsed_ms == 0) ka_interval_override = 0; // tests: due now
    if (nowMs() - ka_armed_ms < min_elapsed_ms) return;
    try checkConnection(fd);
    const rid = request_cancel.currentId();
    if (rid.len > 0) {
        var hdr_buf: [256]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Request-Id: {s}\r\nConnection: close\r\n\r\n", .{rid}) catch "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n";
        try writeAll(fd, hdr);
    } else {
        try writeAll(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
    }
    ka_sent = true;
}

/// One whitespace keep-alive byte for a buffered JSON reply whose early
/// headers are out and which has been silent for the interval.
pub fn maybeKeepAlive(fd: libc.fd_t) !void {
    if (!ka_sent or ka_fd == null or ka_fd.? != fd) return;
    if (!wireDue(fd)) return;
    try checkConnection(fd);
    try writeAll(fd, " ");
}

/// Buffered-reply tick (per token / prefill chunk): early headers after the
/// interval, then whitespace keep-alives. Sends nothing before the interval,
/// with ZINC_EARLY_200 off, or until the request is admitted -- but always
/// checks the connection first, as the pre-gate hooks did (a client that left
/// during a long prefill or a queued wait must still stop the work).
pub fn tickJson(fd: libc.fd_t) !void {
    try checkConnection(fd);
    if (!early200On() or !ka_admitted) return;
    if (ka_fd == null or ka_fd.? != fd) armWire(fd);
    if (!ka_sent) {
        if (nowMs() - ka_armed_ms >= kaInterval() or nowMs() - ka_last_ms >= kaInterval()) try maybeEarlyHeaders(fd, kaInterval());
        return;
    }
    try maybeKeepAlive(fd);
}

/// SSE tick during a silent stretch (tool-call body buffering, decode): a
/// comment line (OpenAI/Responses) or Anthropic's ping event. Throttled to
/// the interval since the last byte on the wire.
pub fn tickSse(fd: libc.fd_t, api: chat.Api) !void {
    if (shutdown.requested() or !ka_admitted) return; // callers end cleanly via shutdown checks
    if (!wireDue(fd)) return;
    try checkConnection(fd);
    try writeAll(fd, switch (api) {
        .anthropic => "event: ping\ndata: {\"type\":\"ping\"}\n\n",
        else => ": keep-alive\n\n",
    });
}
