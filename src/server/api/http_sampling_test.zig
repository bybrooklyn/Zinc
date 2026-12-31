//! What a request sets counts for that request alone, and broken text stays whole or is refused.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const responses = @import("formats/responses.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const turn_mode = @import("agent/turn_mode.zig");
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const http = @import("http.zig");
const live_stream = @import("formats/live_stream.zig");
const request_settings = @import("request_settings.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const http_bounds_test = @import("http_bounds_test.zig");
const http_stream_test = @import("http_stream_test.zig");
pub const ServerConfig = http.ServerConfig;
pub const ignoreSigpipe = http.ignoreSigpipe;
const writeAll = http.writeAll;
pub const ReqGenParams = request_settings.ReqGenParams;
pub const applySample = request_settings.applySample;
pub const parseGenParams = request_settings.parseGenParams;
pub const Prompt = prompt_tokens_zig.Prompt;
pub const handleRequest = http.handleRequest;
pub const streamLiveResponses = live_stream.streamLiveResponses;
pub const streamLiveOpenAi = live_stream.streamLiveOpenAi;
pub const streamLiveAnthropic = live_stream.streamLiveAnthropic;
pub const connection = http.connection;
const expectConnection = http_bounds_test.expectConnection;
pub const expectSocketResponse = http_stream_test.expectSocketResponse;

pub fn fixtureTokenizer(alloc: std.mem.Allocator) !bpe.Tokenizer {
    return bpe.Tokenizer.loadHuggingFaceJson(alloc,
        \\{"added_tokens":[{"id":4,"content":"<|im_end|>","special":true}],
        \\ "model":{"type":"BPE","vocab":{"a":0,"b":1,"c":2,"hi":3},"merges":[]}}
    );
}

test "a client that leaves mid-stream ends generation and frees the model" {
    var previous: libc.Sigaction = undefined;
    try ignoreSigpipe(&previous);
    defer _ = libc.sigaction(.PIPE, &previous, null);
    const alloc = std.testing.allocator;
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const cfg: ServerConfig = .{ .io = std.testing.io, .loaded_model = &session, .tokenizer = &tok, .max_tokens = 4000, .default_sample = .{ .temperature = 0, .given = 1 } };
    const Peer = struct { // reads `limit` bytes of the reply, then hangs up
        fn run(fd: libc.fd_t, limit: usize) void {
            var buf: [256]u8 = undefined;
            var got: usize = 0;
            while (got < limit) {
                const n = libc.read(fd, &buf, buf.len);
                if (n <= 0) break;
                got += @intCast(n);
            }
            _ = libc.close(fd);
        }
    };
    const msgs = "\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]";
    for ([_][]const u8{
        "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true," ++ msgs ++ "}",
        "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true," ++ msgs ++ "}",
        "POST /v1/responses HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true,\"input\":\"abc\"}",
    }) |req| {
        var produced: [2]u64 = undefined; // whole reply, then cut short
        for ([_]usize{ std.math.maxInt(usize), 1500 }, &produced) |limit, *p| {
            var fds: [2]libc.fd_t = undefined;
            try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
            // a small send buffer: the reply cannot run ahead of the peer
            var small: c_int = 1;
            _ = libc.setsockopt(fds[0], libc.SOL.SOCKET, libc.SO.SNDBUF, &small, @sizeOf(c_int));
            // Windows: the pair is loopback TCP, whose autotuned receive window holds the whole reply
            if (@import("builtin").os.tag == .windows) _ = libc.setsockopt(fds[1], libc.SOL.SOCKET, libc.SO.RCVBUF, &small, @sizeOf(c_int));
            try writeAll(fds[1], req);
            _ = libc.shutdown(fds[1], libc.SHUT.WR);
            const peer = try std.Thread.spawn(.{}, Peer.run, .{ fds[1], limit });
            const before = session.tokens_generated;
            connection(alloc, cfg, fds[0]); // closes fds[0]
            peer.join();
            p.* = session.tokens_generated - before;
            try std.testing.expect(http.model_lock.tryLock()); // released
            http.model_lock.unlock(std.testing.io);
        }
        try std.testing.expect(produced[1] > 0 and produced[1] < produced[0]);
    }
    // and the next client is answered
    try expectConnection(cfg, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n", "200 OK");
}

test "a reply without a seed does not depend on earlier requests' sampling" {
    const alloc = std.testing.allocator;
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const Fixed = struct {
        var seed: u64 = 1;
        fn f(_: ?std.Io) u64 {
            return seed;
        }
    };
    const cfg: ServerConfig = .{ .loaded_model = &session, .tokenizer = &tok, .fresh_seed = Fixed.f };
    const req = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"temperature\":1.5,\"max_tokens\":24,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]}";
    // the tokens sampled (history: the prompt, then all but the last reply token)
    var replies: [3][]u32 = undefined;
    for (&replies, [_]u64{ 1, 0xdead, 1 }, [_]u64{ 7, 7, 99 }) |*out, before, fresh| {
        session.prng = .init(before); // what other clients' requests left behind
        Fixed.seed = fresh;
        const r = try handleRequest(alloc, cfg, req);
        alloc.free(r.body);
        try std.testing.expectEqualStrings("200 OK", r.status);
        out.* = try alloc.dupe(u32, session.history.items);
    }
    defer for (replies) |r| alloc.free(r);
    try std.testing.expectEqualSlices(u32, replies[0], replies[1]);
    try std.testing.expect(!std.mem.eql(u32, replies[0], replies[2])); // the seed matters
    // a request's `seed` decides it
    const seeded = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"seed\":99,\"temperature\":1.5,\"max_tokens\":24,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]}";
    Fixed.seed = 1;
    const r = try handleRequest(alloc, cfg, seeded);
    alloc.free(r.body);
    try std.testing.expectEqualSlices(u32, replies[2], session.history.items);
}

test "malformed UTF-8 in a request body is 400, never a panic" {
    const alloc = std.testing.allocator;
    var tok = try fixtureTokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    const bad = [_][]const u8{ "\xff", "a\xc3", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\x80", "\\ud800", "\\udc00", "\\ud800x" };
    const heads = [_][]const u8{
        "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{",
        "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{",
        "POST /v1/responses HTTP/1.1\r\nHost: localhost\r\n\r\n{",
    };
    for ([_]bool{ false, true }) |ascii_only| {
        const cfg: ServerConfig = .{ .loaded_model = &session, .tokenizer = &tok, .max_tokens = 2, .chat = .{ .ascii_only = ascii_only } };
        for (heads, 0..) |head, api| for (bad) |b| for ([_][]const u8{ "", "\"stream\":true," }) |stream| {
            const body = if (api == 2)
                try std.mem.concat(alloc, u8, &.{ head, stream, "\"input\":\"x", b, "\"}" })
            else
                try std.mem.concat(alloc, u8, &.{ head, stream, "\"messages\":[{\"role\":\"user\",\"content\":\"x", b, "\"}]}" });
            defer alloc.free(body);
            try expectSocketResponse(alloc, cfg, body, "400 Bad Request", "invalid_request_error");
        };
    }
}

test "a character split across tokens streams whole; a reply cut inside one stays valid UTF-8" {
    const alloc = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var ids = [_]u32{ 11, 22, 33, 44, 55 };
    const gen = try session.generate(alloc, &ids, 4, null, .{}); // greedy: the same each time
    defer alloc.free(gen);
    // the four reply tokens are the four bytes of one emoji
    const vocab = try alloc.alloc([]const u8, model.cfg.vocab_size);
    defer alloc.free(vocab);
    @memset(vocab, "Z");
    const emoji = "🙂";
    for (gen, 0..) |id, i| {
        try std.testing.expectEqualStrings("Z", vocab[id]); // distinct ids
        vocab[id] = emoji[i..][0..1];
    }
    var tok = try bpe.Tokenizer.init(alloc, vocab, &.{}, &.{});
    defer tok.deinit();
    const Run = struct {
        fn responses(fd: libc.fd_t, a: std.mem.Allocator, lm: *engine.Session, t: *const bpe.Tokenizer, p: Prompt, gp: ReqGenParams) !void {
            return streamLiveResponses(fd, a, lm, t, p, gp, &.{});
        }
    };
    inline for (.{ streamLiveOpenAi, streamLiveAnthropic, Run.responses }) |stream| {
        for ([_]usize{ 4, 2 }) |max| {
            var fds: [2]libc.fd_t = undefined;
            try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
            defer _ = libc.close(fds[1]);
            try stream(fds[0], alloc, &session, &tok, .{ .ids = &ids, .thinking = false }, .{ .max_tokens = max, .sample = .{} });
            _ = libc.close(fds[0]);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(alloc);
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = libc.read(fds[1], &buf, buf.len);
                if (n <= 0) break;
                try out.appendSlice(alloc, buf[0..@intCast(n)]);
            }
            try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
            var events = std.mem.splitSequence(u8, out.items, "\n\n");
            var whole = false;
            while (events.next()) |ev| {
                if (std.mem.indexOf(u8, ev, emoji) != null) whole = true;
                if (std.mem.indexOf(u8, ev, "data: ")) |d| if (!std.mem.eql(u8, ev[d + 6 ..], "[DONE]")) {
                    try std.testing.expect(std.json.validate(alloc, ev[d + 6 ..]) catch false);
                };
            }
            // whole in one event; cut after two bytes, the partial character becomes U+FFFD
            if (max == 4) try std.testing.expect(whole) else try std.testing.expect(std.mem.indexOf(u8, out.items, "\\ufffd") != null or std.mem.indexOf(u8, out.items, "\u{fffd}") != null);
        }
    }
}

test "sampling settings do not carry over between requests" {
    const alloc = std.testing.allocator;
    const defaults: sampler.SampleParams = .{ .temperature = 0.7, .top_p = 0.8, .top_k = 20, .given = sampler.SampleParams.given_temperature | sampler.SampleParams.given_top_p | sampler.SampleParams.given_top_k };
    const a = parseGenParams(alloc, "{\"temperature\":0.1,\"top_p\":0.5,\"top_k\":3,\"min_p\":0.2,\"seed\":5,\"max_tokens\":9}", 256, defaults);
    try std.testing.expectEqual(@as(?u64, 5), a.seed);
    try std.testing.expectEqual(@as(u32, 3), a.sample.top_k);
    const b = parseGenParams(alloc, "{}", 256, defaults);
    try std.testing.expectEqual(@as(f32, 0.7), b.sample.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), b.sample.top_p);
    try std.testing.expectEqual(@as(u32, 20), b.sample.top_k);
    try std.testing.expectEqual(@as(u32, 0), b.sample.given);
    try std.testing.expectEqual(@as(?u64, null), b.seed);
    try std.testing.expectEqual(@as(usize, 256), b.max_tokens);
    try std.testing.expectEqual(@as(usize, 0), b.stops.len);
    // no silent 16K cap; null means unset, not 0 (greedy) or a hidden fallback
    const c = parseGenParams(alloc, "{\"max_tokens\":null,\"max_completion_tokens\":32000,\"temperature\":null,\"top_p\":null}", 256, defaults);
    try std.testing.expectEqual(@as(usize, 32000), c.max_tokens);
    try std.testing.expectEqual(@as(f32, 0.7), c.sample.temperature);
    try std.testing.expectEqual(@as(u32, 0), c.sample.given);
    // /v1 rule through the real call site (applySample): any sampling field sent
    // -> no injected penalties/mode defaults; none sent -> default_sample over modes
    for ([_][]const u8{ "{}", "{\"zinc_once\":false}", "{\"zinc_once\":\"yes\"}", "{\"zinc_once\":true}" }, 0..) |x, i|
        try std.testing.expectEqual(i == 3, parseGenParams(alloc, x, 256, defaults).once);
    const d0 = parseGenParams(alloc, "{\"temperature\":0.3}", 256, defaults);
    const d = applySample(d0.sample, defaults, true, false, turn_mode.features(.{ .mode = .api }));
    try std.testing.expectEqual(@as(f32, 0.3), d.temperature);
    try std.testing.expectEqual(@as(f32, 1.0), d.top_p); // neutral base, not injected 0.95
    try std.testing.expectEqual(@as(f32, 0), d.presence_penalty);
    const e0 = parseGenParams(alloc, "{}", 256, defaults);
    const e = applySample(e0.sample, defaults, true, false, turn_mode.features(.{ .mode = .api }));
    try std.testing.expectEqual(@as(f32, 0.7), e.temperature); // default_sample wins
    try std.testing.expectEqual(@as(f32, 0), e.presence_penalty); // mode default, thinking on
    // harness turn through the same call site: unset fields fill from generation_config
    // over the mode defaults, presence 0 with tools — even though the client sent a field
    const h0 = parseGenParams(alloc, "{\"temperature\":0.3}", 256, defaults);
    const h = applySample(h0.sample, defaults, false, true, turn_mode.features(.{ .mode = .harness }));
    try std.testing.expectEqual(@as(f32, 0.3), h.temperature);
    try std.testing.expectEqual(@as(f32, 0), h.presence_penalty);
    try std.testing.expectEqual(@as(u32, 20), h.top_k);
}

test "--api-key: a remote peer needs the key as Bearer or x-api-key, on every route" {
    const alloc = std.testing.allocator;
    const cfg: ServerConfig = .{ .api_key = "s3cret", .test_peer = .other };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\r\n", "401 Unauthorized" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer s3cret\r\n\r\n", "200 OK" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nauthorization: bearer s3cret\r\n\r\n", "200 OK" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: s3cret\r\n\r\n", "200 OK" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: s3cre\r\n\r\n", "401 Unauthorized" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: s3cret\r\n\r\n", "401 Unauthorized" },
        .{ "GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer s3cretX\r\n\r\n", "401 Unauthorized" },
        .{ "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{}", "401 Unauthorized" },
        .{ "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n", "401 Unauthorized" },
        .{ "GET /health HTTP/1.1\r\nHost: 10.0.0.2\r\nx-api-key: s3cret\r\n\r\n", "200 OK" },
    };
    for (cases) |c| {
        const r = try handleRequest(alloc, cfg, c[0]);
        defer alloc.free(r.body);
        try std.testing.expectEqualStrings(c[1], r.status);
    }
    // loopback and Tailscale need no key; a remote peer with no key set is refused
    for ([_]ServerConfig{ .{ .api_key = "s3cret" }, .{ .api_key = "s3cret", .test_peer = .tailscale }, .{ .test_peer = .other } }, [_][]const u8{ "200 OK", "200 OK", "403 Forbidden" }) |c, want| {
        const r = try handleRequest(alloc, c, cases[0][0]);
        defer alloc.free(r.body);
        try std.testing.expectEqualStrings(want, r.status);
    }
    // a streaming request is refused before it reaches the model
    try expectSocketResponse(alloc, cfg, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true}", "401", "authentication_error");
}
