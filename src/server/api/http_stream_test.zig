//! Replies while they are written: clients that take turns, leave, or break off.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const bpe = @import("../../engine/tokenizer/bpe.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const http = @import("http.zig");
const live_stream = @import("formats/live_stream.zig");
const request_settings = @import("request_settings.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const failure_zig = @import("status/failure.zig");
const http_sampling_test = @import("http_sampling_test.zig");
pub const ServerConfig = http.ServerConfig;
pub const ignoreSigpipe = http.ignoreSigpipe;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const Prompt = prompt_tokens_zig.Prompt;
pub const reportChatFailure = failure_zig.reportChatFailure;
pub const handleRequest = http.handleRequest;
pub const streamLiveResponses = live_stream.streamLiveResponses;
pub const streamLiveOpenAi = live_stream.streamLiveOpenAi;
pub const streamLiveAnthropic = live_stream.streamLiveAnthropic;
pub const serveRequest = http.serveRequest;
pub const fixtureTokenizer = http_sampling_test.fixtureTokenizer;

test "GET / serves the web UI" {
    const alloc = std.testing.allocator;
    const r = try handleRequest(alloc, .{}, "GET / HTTP/1.1\r\nHost: localhost:8080\r\n\r\n");
    defer alloc.free(r.body);
    try std.testing.expectEqualStrings("200 OK", r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.content_type, "text/html"));
    try std.testing.expect(std.mem.indexOf(u8, r.body, "/v1/chat/completions") != null);
}

pub fn expectSocketResponse(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, status: []const u8, body_fragment: []const u8) !void {
    return expectSocketResponseWithout(alloc, cfg, req, status, body_fragment, null);
}

pub fn expectSocketResponseWithout(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8, status: []const u8, body_fragment: []const u8, absent: ?[]const u8) !void {
    const response = try socketResponse(alloc, cfg, req);
    defer alloc.free(response);
    try std.testing.expectStringStartsWith(response, "HTTP/1.1 ");
    try std.testing.expectStringStartsWith(response["HTTP/1.1 ".len..], status);
    try std.testing.expect(std.mem.indexOf(u8, response, body_fragment) != null);
    if (absent) |fragment| try std.testing.expect(std.mem.indexOf(u8, response, fragment) == null);
}

pub fn socketResponse(alloc: std.mem.Allocator, cfg: ServerConfig, req: []const u8) ![]u8 {
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    // read while the server writes: a reply larger than the socket buffer (~208 KB) used to
    // block serveRequest forever, since nothing read until it returned (gates hung 12-12)
    const Drain = struct {
        fd: libc.fd_t,
        out: std.ArrayList(u8) = .empty,
        failed: bool = false,
        fn run(d: *@This()) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = libc.read(d.fd, &buf, buf.len);
                if (n == 0) return;
                if (n < 0) {
                    d.failed = true;
                    return;
                }
                d.out.appendSlice(std.heap.page_allocator, buf[0..@intCast(n)]) catch {
                    d.failed = true;
                    return;
                };
            }
        }
    };
    var d: Drain = .{ .fd = fds[1] };
    defer d.out.deinit(std.heap.page_allocator);
    const th = try std.Thread.spawn(.{}, Drain.run, .{&d});
    serveRequest(alloc, cfg, req, fds[0]);
    _ = libc.close(fds[0]);
    th.join();
    if (d.failed) return error.SocketReadFailed;
    return alloc.dupe(u8, d.out.items);
}

/// The slot the last request ran on (`active` is null again once it has finished).
fn lastSlot(sl: anytype) usize {
    for (sl.stats, 0..) |st, i| if (st.used == sl.clock) return i;
    unreachable;
}

test "two clients taking turns each keep their own session, as /health shows" {
    const alloc = std.testing.allocator;
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var sl = try Slots.init(alloc, &model, .{}, 3, std.math.maxInt(usize));
    defer sl.deinit();
    const cfg: ServerConfig = .{ .slots = &sl, .tokenizer = &tok, .max_tokens = 2 };
    const head = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{\"messages\":[";
    const turns = [_][]const u8{
        "{\"role\":\"user\",\"content\":\"abc\"}]}",
        "{\"role\":\"user\",\"content\":\"hi hi\"}]}",
        "{\"role\":\"user\",\"content\":\"abc\"},{\"role\":\"assistant\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]}",
        "{\"role\":\"user\",\"content\":\"hi hi\"},{\"role\":\"assistant\",\"content\":\"c\"},{\"role\":\"user\",\"content\":\"a\"}]}",
    };
    for (turns, 0..) |t, i| {
        const req = try std.mem.concat(alloc, u8, &.{ head, t });
        defer alloc.free(req);
        const r = try handleRequest(alloc, cfg, req);
        defer alloc.free(r.body);
        try std.testing.expectEqualStrings("200 OK", r.status);
        // the second turn of each conversation starts from its first turn's prompt
        if (i >= 2) try std.testing.expect(sl.sessions[lastSlot(&sl)].?.reused_tokens > 0);
    }
    try std.testing.expectEqual(@as(u64, 0), sl.evictions);
    const h = try handleRequest(alloc, cfg, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(h.body);
    try std.testing.expect(std.mem.indexOf(u8, h.body, "\"slot\":1,\"live\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.body, "\"slot\":2,\"live\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.body, "\"prefix_reuses\":2,") != null);
    (try std.json.parseFromSlice(std.json.Value, alloc, h.body, .{})).deinit();
}

test "streamed turns of one conversation come back to its slot" {
    const alloc = std.testing.allocator;
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var sl = try Slots.init(alloc, &model, .{}, 2, std.math.maxInt(usize));
    defer sl.deinit();
    const cfg: ServerConfig = .{ .slots = &sl, .tokenizer = &tok, .max_tokens = 2 };
    const head = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true,\"messages\":[";
    const turns = [_][]const u8{
        "{\"role\":\"user\",\"content\":\"abc\"}]}",
        "{\"role\":\"user\",\"content\":\"hi\"}]}",
        "{\"role\":\"user\",\"content\":\"abc\"},{\"role\":\"assistant\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]}",
    };
    for (turns) |t| {
        const req = try std.mem.concat(alloc, u8, &.{ head, t });
        defer alloc.free(req);
        try expectSocketResponse(alloc, cfg, req, "200 OK", "event: message_stop");
    }
    const i = lastSlot(&sl);
    try std.testing.expect(sl.sessions[i].?.reused_tokens > 0);
    try std.testing.expectEqual(@as(u64, 2), sl.stats[i].requests);
    try std.testing.expectEqual(@as(u64, 0), sl.evictions);
}

test "Ctrl+C mid-stream: each API's stream says that it broke off" {
    var previous: libc.Sigaction = undefined;
    try ignoreSigpipe(&previous);
    defer _ = libc.sigaction(.PIPE, &previous, null);
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{});
    defer tok.deinit();
    const Peer = struct { // asks for the stop at the first token, then reads to the end
        fn run(fd: libc.fd_t, got: *std.ArrayList(u8)) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = libc.read(fd, &buf, buf.len);
                if (n <= 0) return;
                got.appendSlice(std.testing.allocator, buf[0..@intCast(n)]) catch return;
                if (std.mem.indexOfScalar(u8, buf[0..@intCast(n)], 'Z') != null) shutdown.request();
            }
        }
    };
    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gp: ReqGenParams = .{ .max_tokens = 4000, .sample = .{} };
    // before 12-24 they got their normal end, and a client took half an answer for a whole one
    inline for (.{ streamLiveOpenAi, streamLiveAnthropic, streamLiveResponsesNoNs }, .{ .openai, .anthropic, .responses }, .{ "finish_reason\":\"stop", "message_stop", "completed" }, .{ "server_shutting_down", "event: error", "response.failed" }) |stream, api, end, broke| {
        defer shutdown.reset();
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(alloc);
        const peer = try std.Thread.spawn(.{}, Peer.run, .{ fds[1], &got });
        const before = session.tokens_generated;
        const result = stream(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = false }, gp);
        result catch |e| reportChatFailure(fds[0], api, e, true, null); // (as serveRequestInner)
        _ = libc.close(fds[0]);
        peer.join();
        _ = libc.close(fds[1]);
        try std.testing.expectError(error.ShuttingDown, result);
        try std.testing.expect(session.tokens_generated - before < gp.max_tokens);
        try std.testing.expect(std.mem.indexOf(u8, got.items, end) == null);
        try std.testing.expect(std.mem.indexOf(u8, got.items, broke) != null);
    }
}

test "one live OpenAI stream carries one id, timings and usage chunks too" {
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{});
    defer tok.deinit();
    var outs: [2][]u8 = undefined;
    for (&outs) |*o| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        var ids = [_]u32{ 11, 22, 33, 44, 55 };
        const gp: ReqGenParams = .{ .max_tokens = 6, .sample = .{}, .include_usage = true, .timings_per_token = true };
        try streamLiveOpenAi(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = false }, gp);
        _ = libc.close(fds[0]);
        var got: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = libc.read(fds[1], &buf, buf.len);
            if (n <= 0) break;
            try got.appendSlice(alloc, buf[0..@intCast(n)]);
        }
        o.* = try got.toOwnedSlice(alloc);
    }
    defer for (outs) |o| alloc.free(o);
    var first: [2][]const u8 = undefined;
    for (outs, 0..) |o, k| {
        var n: usize = 0;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, o, at, "\"id\":\"")) |i| {
            const st = i + 6;
            const end = std.mem.indexOfScalarPos(u8, o, st, '"').?;
            if (n == 0) first[k] = o[st..end] else try std.testing.expectEqualStrings(first[k], o[st..end]);
            n += 1;
            at = end;
        }
        try std.testing.expect(n >= 4); // role, deltas, finish, usage
        try std.testing.expect(std.mem.startsWith(u8, first[k], "chatcmpl-zinc-"));
    }
    try std.testing.expect(!std.mem.eql(u8, first[0], first[1]));
}

test "Anthropic live stream: usage in message_start, the matched stop_sequence at the end" {
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{});
    defer tok.deinit();
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gp: ReqGenParams = .{ .max_tokens = 8, .sample = .{}, .stops = &.{"ZZ"} };
    try streamLiveAnthropic(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = false }, gp);
    _ = libc.close(fds[0]);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = libc.read(fds[1], &buf, buf.len);
        if (n <= 0) break;
        try got.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    try std.testing.expect(std.mem.indexOf(u8, got.items, "\"stop_sequence\":null,\"usage\":{\"input_tokens\":0,\"output_tokens\":0}") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.items, "\"stop_reason\":\"stop_sequence\",\"stop_sequence\":\"ZZ\"") != null);
}

fn streamLiveResponsesNoNs(fd: libc.fd_t, alloc: std.mem.Allocator, lm: *engine.Session, tok: *const bpe.Tokenizer, prompt: Prompt, gp: ReqGenParams) !void {
    return streamLiveResponses(fd, alloc, lm, tok, prompt, gp, &.{});
}

test "live streams stop on peer close and the fixture session can generate again" {
    var previous: libc.Sigaction = undefined;
    try ignoreSigpipe(&previous);
    defer _ = libc.sigaction(.PIPE, &previous, null);

    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();

    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gp: ReqGenParams = .{ .max_tokens = 6, .sample = .{} };
    const expected = try session.generate(alloc, &ids, gp.max_tokens, null, gp.sample);
    defer alloc.free(expected);
    try std.testing.expectEqual(gp.max_tokens, expected.len);

    // Make the first token larger than the default socket send buffer.
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    const chunk: [512 * 1024]u8 = @splat('Z');
    vocab[expected[0]] = &chunk;
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{});
    defer tok.deinit();

    const Peer = struct {
        fn closeOnContent(fd: libc.fd_t, saw_content: *bool) void {
            defer _ = libc.close(fd);
            var buf: [1024]u8 = undefined;
            while (true) {
                const n = libc.read(fd, &buf, buf.len);
                if (n <= 0) return;
                if (std.mem.indexOfScalar(u8, buf[0..@intCast(n)], 'Z') != null) {
                    saw_content.* = true;
                    return;
                }
            }
        }
    };

    inline for (.{ streamLiveOpenAi, streamLiveAnthropic }) |stream| {
        // Seed a prefix so the aborted request has cached state to drop.
        const seed = try session.generate(alloc, ids[0..2], 0, null, gp.sample);
        alloc.free(seed);
        const before = session.tokens_generated;
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        var saw_content = false;
        const peer = std.Thread.spawn(.{}, Peer.closeOnContent, .{ fds[1], &saw_content }) catch |err| {
            _ = libc.close(fds[0]);
            _ = libc.close(fds[1]);
            return err;
        };
        const result = stream(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = false }, gp);
        _ = libc.close(fds[0]);
        peer.join();

        try std.testing.expect(saw_content);
        if (@import("builtin").os.tag == .windows) {
            // loopback TCP: the close resets the pair, and the poll may see that before a write fails
            if (result) |_| return error.TestUnexpectedResult else |e| try std.testing.expect(e == error.SocketWriteFailed or e == error.ClientDisconnected);
        } else try std.testing.expectError(error.SocketWriteFailed, result);
        try std.testing.expect(session.tokens_generated - before < gp.max_tokens);
        try std.testing.expectEqual(0, session.history.items.len);
        try std.testing.expectEqual(0, session.reused_tokens);
        const actual = try session.generate(alloc, &ids, gp.max_tokens, null, gp.sample);
        defer alloc.free(actual);
        try std.testing.expectEqualSlices(u32, expected, actual);
    }
}
