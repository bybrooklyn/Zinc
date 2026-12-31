//! Images through `zn serve` as the llama.cpp web UI sends them: a large PNG screenshot as a
//! data URL in an OpenAI stream with return_progress, on the tiny model and a tiny encoder.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const http = @import("http.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");

/// An RGB PNG (stored deflate: no compression).
fn png(a: std.mem.Allocator, w: usize, h: usize, rgb: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (0..h) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, rgb[y * w * 3 ..][0 .. w * 3]);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.items.len) {
        const n = @min(65535, raw.items.len - off);
        const last = off + n == raw.items.len;
        try z.append(a, @intFromBool(last));
        const len: u16 = @intCast(n);
        try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
        try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
        try z.appendSlice(a, raw.items[off..][0..n]);
        off += n;
    }
    try z.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, std.hash.Adler32.hash(raw.items))));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 };
    for ([_]struct { t: []const u8, d: []const u8 }{ .{ .t = "IHDR", .d = &ihdr }, .{ .t = "IDAT", .d = z.items }, .{ .t = "IEND", .d = "" } }) |ch| {
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(ch.d.len))));
        try out.appendSlice(a, ch.t);
        try out.appendSlice(a, ch.d);
        var crc = std.hash.Crc32.init();
        crc.update(ch.t);
        crc.update(ch.d);
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, crc.final())));
    }
    return out.toOwnedSlice(a);
}

/// A w x h "screenshot" (bands and a gradient) as a base64 PNG.
fn screenshot(a: std.mem.Allocator, w: usize, h: usize) ![]u8 {
    const rgb = try a.alloc(u8, w * h * 3);
    defer a.free(rgb);
    for (0..h) |y| for (0..w) |x| {
        const p = rgb[(y * w + x) * 3 ..][0..3];
        p.* = .{ @truncate(x), @truncate(y), if ((y / 40) % 2 == 0) 230 else 40 };
    };
    const bytes = try png(a, w, h, rgb);
    defer a.free(bytes);
    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}

/// The UI's request: OpenAI messages with a text part and an image_url part, streamed.
fn uiRequest(a: std.mem.Allocator, b64: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(a,
        \\{{"messages":[{{"role":"user","content":[{{"type":"text","text":"is vision working"}},{{"type":"image_url","image_url":{{"url":"data:image/png;base64,{s}"}}}}]}}],"stream":true,"return_progress":true,"sse_ping_interval":1,"timings_per_token":true,"reasoning_format":"auto","max_tokens":3}}
    , .{b64});
    defer a.free(body);
    return std.fmt.allocPrint(a, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost:8080\r\nOrigin: http://localhost:8080\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// zn chat's request after its read_file opened a picture: it stands in the tool's result.
fn toolRequest(a: std.mem.Allocator, b64: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(a,
        \\{{"messages":[{{"role":"user","content":"look"}},{{"role":"assistant","content":"","tool_calls":[{{"id":"c0","type":"function","function":{{"name":"read_file","arguments":"{{\"path\":\"a.webp\"}}"}}}}]}},{{"role":"tool","content":[{{"type":"image_url","image_url":{{"url":"data:image/webp;base64,{s}"}}}},{{"type":"text","text":"a.webp"}}],"tool_call_id":"c0"}}],"stream":true,"return_progress":true,"max_tokens":3}}
    , .{b64});
    defer a.free(body);
    return std.fmt.allocPrint(a, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost:8080\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

const tok_json =
    \\{"added_tokens":[{"id":4,"content":"<|im_end|>","special":true},{"id":5,"content":"<|im_start|>","special":true},
    \\ {"id":8,"content":"<|vision_start|>","special":true},{"id":9,"content":"<|image_pad|>","special":true},
    \\ {"id":10,"content":"<|vision_end|>","special":true}],
    \\ "model":{"type":"BPE","vocab":{"a":0,"b":1,"c":2,"hi":3},"merges":[]}}
;

/// One connection: the request written from a thread (it is larger than the socket buffer).
fn exchange(a: std.mem.Allocator, cfg: http.ServerConfig, in: []const u8) ![]u8 {
    var fds: [2]libc.fd_t = undefined;
    if (libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds) != 0) return error.Socket;
    defer _ = libc.close(fds[1]);
    const W = struct {
        fn run(fd: libc.fd_t, bytes: []const u8) void {
            var off: usize = 0;
            while (off < bytes.len) {
                const n = libc.write(fd, bytes[off..].ptr, bytes.len - off);
                if (n <= 0) return;
                off += @intCast(n);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, W.run, .{ fds[1], in });
    var reply: std.ArrayList(u8) = .empty;
    errdefer reply.deinit(a);
    const R = struct {
        fn run(fd: libc.fd_t, out: *std.ArrayList(u8), al: std.mem.Allocator) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = libc.read(fd, &buf, buf.len);
                if (n <= 0) return;
                out.appendSlice(al, buf[0..@intCast(n)]) catch return;
            }
        }
    };
    const r = try std.Thread.spawn(.{}, R.run, .{ fds[1], &reply, a });
    http.connection(a, cfg, fds[0]); // closes fds[0]
    t.join();
    r.join();
    return reply.toOwnedSlice(a);
}

fn count(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

test "a UI-shaped screenshot request streams progress, then a reply; a cached resend skips the encode" {
    const gpa = std.testing.allocator;
    try http.ignoreSigpipe(null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, tok_json);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(gpa, &model, null);
    defer session.deinit();
    const vc: engine.vision.VConfig = .{ .depth = 2, .hidden = 16, .heads = 2, .inter = 24, .out = model.cfg.hidden_size, .pos_side = 4 };
    const v = try engine.vision_rand.make(arena.allocator(), 4, vc, .f32, false);
    var cache: engine.vision_input.Cache = .{ .a = gpa };
    defer cache.deinit();
    // the smallest budget keeps the debug-build encode short; the budget test covers the default
    const cfg: http.ServerConfig = .{ .loaded_model = &session, .tokenizer = &tok, .max_tokens = 3, .vision = &v, .image_max_pixels = engine.image.min_pixels, .image_cache = &cache };

    const b64 = try screenshot(gpa, 1700, 1100);
    defer gpa.free(b64);
    const req = try uiRequest(gpa, b64);
    defer gpa.free(req);
    const r1 = try exchange(gpa, cfg, req);
    defer gpa.free(r1);
    try std.testing.expectStringStartsWith(r1, "HTTP/1.1 200 OK");
    try std.testing.expectEqual(1, count(r1, "HTTP/1.1"));
    // a progress record at once, then one per layer, then the reply
    try std.testing.expectEqual(1 + vc.depth, count(r1, "\"prompt_progress\""));
    try std.testing.expect(std.mem.indexOf(u8, r1, "\"processed\":2,") != null);
    const first_delta = std.mem.indexOf(u8, r1, "\"delta\"") orelse return error.NoReply;
    try std.testing.expect(std.mem.lastIndexOf(u8, r1, "prompt_progress").? < first_delta);
    try std.testing.expect(std.mem.endsWith(u8, r1, "data: [DONE]\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, r1, "\"error\"") == null);

    // the UI resends the image next turn: from the cache, no encode and no progress
    const r2 = try exchange(gpa, cfg, req);
    defer gpa.free(r2);
    try std.testing.expectStringStartsWith(r2, "HTTP/1.1 200 OK");
    try std.testing.expectEqual(0, count(r2, "\"prompt_progress\""));
    try std.testing.expect(std.mem.endsWith(u8, r2, "data: [DONE]\n\n"));

    // counted for Anthropic's clients as the picture is then read, and without an encode
    const ant = "{{\"max_tokens\":2,\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}]}}";
    var small: [2]usize = undefined;
    for ([_][]const u8{ "/count_tokens", "" }, &small) |tail, *n| {
        const b = try std.fmt.allocPrint(gpa, "POST /v1/messages{s} HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ ant, .{ tail, b64 });
        defer gpa.free(b);
        const r = try http.handleRequest(gpa, cfg, b);
        defer gpa.free(r.body);
        n.* = 0;
        for ([_][]const u8{ "\"input_tokens\":", "\"cache_read_input_tokens\":" }) |k| { // (held from the chat above)
            const at = std.mem.indexOf(u8, r.body, k) orelse continue;
            n.* += try std.fmt.parseInt(usize, std.mem.sliceTo(std.mem.sliceTo(r.body[at + k.len ..], ','), '}'), 10);
        }
    }
    try std.testing.expect(small[0] >= 64);
    try std.testing.expectEqual(small[0], small[1]);

    // an image that does not decode is a 400 before any stream starts
    const bad = try uiRequest(gpa, "iVBORw0KGgoAAAAA");
    defer gpa.free(bad);
    const r3 = try exchange(gpa, cfg, bad);
    defer gpa.free(r3);
    try std.testing.expectStringStartsWith(r3, "HTTP/1.1 400");
    try std.testing.expect(std.mem.indexOf(u8, r3, "could not be decoded") != null);

    // a picture in a tool's result, a WebP one: encoded like a user's, and refused like it
    var wb: [512]u8 = undefined;
    const webp = std.base64.standard.Encoder.encode(&wb, @embedFile("../../engine/vision/testdata/grad16.webp"));
    for ([_][]const u8{ webp, "iVBORw0KGgoAAAAA" }, [_][]const u8{ "HTTP/1.1 200 OK", "HTTP/1.1 400" }) |x, want| {
        const q = try toolRequest(gpa, x);
        defer gpa.free(q);
        const r = try exchange(gpa, cfg, q);
        defer gpa.free(r);
        try std.testing.expectStringStartsWith(r, want);
        try std.testing.expectEqual(x.ptr == webp.ptr, count(r, "\"prompt_progress\"") == 1 + vc.depth);
    }

    // image tokens past the context: a 400 too, not an error inside a started stream
    session.max_context = 64;
    const r4 = try exchange(gpa, cfg, req);
    defer gpa.free(r4);
    try std.testing.expectStringStartsWith(r4, "HTTP/1.1 400");
    try std.testing.expect(std.mem.indexOf(u8, r4, "context limit") != null);
}

const tiny_tower: engine.vision.VConfig = .{ .depth = 1, .hidden = 8, .heads = 2, .inter = 8, .out = 8, .pos_side = 2 };

test "picture sizes: the CPU's 1024 tokens without a GPU, the native limit when asked for" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try engine.vision_rand.make(arena.allocator(), 1, tiny_tower, .f32, false);
    const b64 = try screenshot(gpa, 1700, 1100);
    defer gpa.free(b64);
    const pad = 9;
    const vi = engine.vision_input;
    // 1700 x 1100 whole is 1696 x 1088: 1802 tokens
    for ([_]?usize{ engine.image.cpu_max_pixels / 2, null, engine.image.max_pixels }, [_]usize{ 504, 975, 1802 }) |px, want| {
        var p = try vi.plan(gpa, &v, &.{pad}, pad, &.{b64}, .{ .max_pixels = px });
        defer p.deinit(gpa);
        try std.testing.expect(vi.tokens(p, &v) <= want and vi.tokens(p, &v) > want * 9 / 10);
        try std.testing.expectEqual(vi.Small.no, p.small); // there is no card to be short of
    }
}

test "picture sizes: a chat's text grows and its pictures stay as they are, a step down only where they must" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try engine.vision_rand.make(arena.allocator(), 1, tiny_tower, .f32, false);
    const b64 = try screenshot(gpa, 1920, 1080);
    defer gpa.free(b64);
    const vi = engine.vision_input;
    const k = 3;
    const pads: [k]u32 = @splat(9);
    const pics: [k][]const u8 = @splat(b64);
    var last: usize = 1 << 20;
    var changes: usize = 0;
    var room: usize = 4000;
    while (room >= 200) : (room -|= 760) { // 760 tokens more text a turn
        var p = try vi.plan(gpa, &v, &pads, 9, &pics, .{ .room = room });
        defer p.deinit(gpa);
        const n = vi.tokens(p, &v);
        try std.testing.expect(n <= room and n % k == 0 and n <= last);
        changes += @intFromBool(n != last);
        last = n;
    }
    try std.testing.expect(changes <= 5); // 1008 tokens a picture, 512, 256, 128, 64: not one a turn
    try std.testing.expect(last / k <= 64);
}

test "a chat's pictures keep the size they were read at and are not encoded again" {
    const gpa = std.testing.allocator;
    try http.ignoreSigpipe(null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, tok_json);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var slots = try @import("../../engine/text_generation/many_chats/slots.zig").Slots.init(gpa, &model, .{ .max_context = 4096 }, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try @import("../../engine/text_generation/many_chats/scheduler.zig").Scheduler.create(gpa, std.testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    const vc: engine.vision.VConfig = .{ .depth = 2, .hidden = 16, .heads = 2, .inter = 24, .out = model.cfg.hidden_size, .pos_side = 4 };
    const v = try engine.vision_rand.make(arena.allocator(), 4, vc, .f32, false);
    const b64 = try screenshot(gpa, 640, 400); // 240 tokens whole
    defer gpa.free(b64);
    // turn 1 while VRAM was short (here: a small limit); no cache of encoded pictures
    var cfg: http.ServerConfig = .{ .slots = &slots, .scheduler = s, .tokenizer = &tok, .max_tokens = 3, .vision = &v, .image_max_pixels = engine.image.min_pixels };
    const q1 = try uiRequest(gpa, b64);
    defer gpa.free(q1);
    const r1 = try exchange(gpa, cfg, q1);
    defer gpa.free(r1);
    try std.testing.expect(std.mem.endsWith(u8, r1, "data: [DONE]\n\n"));
    const size = slots.sessions[0].?.st.spans.items[0];
    try std.testing.expect(size.h * size.w <= 64);
    // turn 2 with room for it whole
    cfg.image_max_pixels = null;
    const q2 = try std.mem.replaceOwned(u8, gpa, q1, "}]}],\"stream\"", "}]},{\"role\":\"assistant\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}],\"stream\"");
    defer gpa.free(q2);
    const at = std.mem.indexOf(u8, q2, "\r\n\r\n").?;
    const body = q2[at + 4 ..];
    const req = try std.fmt.allocPrint(gpa, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost:8080\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    defer gpa.free(req);
    try std.testing.expect(body.len > q1.len - at);
    const r2 = try exchange(gpa, cfg, req);
    defer gpa.free(r2);
    try std.testing.expect(std.mem.endsWith(u8, r2, "data: [DONE]\n\n"));
    try std.testing.expectEqual(0, count(r2, "\"prompt_progress\"")); // nothing encoded
    const again = slots.sessions[0].?.st.spans.items;
    try std.testing.expectEqual(1, again.len);
    try std.testing.expectEqual([2]usize{ size.h, size.w }, .{ again[0].h, again[0].w });
    try std.testing.expect(slots.sessions[0].?.reused_tokens > size.h * size.w); // read once
    // another chat with the same picture has it whole
    const other = try std.mem.replaceOwned(u8, gpa, q1, "is vision working", "abcabcabcabcabcab");
    defer gpa.free(other);
    const r3 = try exchange(gpa, cfg, other);
    defer gpa.free(r3);
    try std.testing.expect(count(r3, "\"prompt_progress\"") > 0);
    const whole = slots.sessions[1].?.st.spans.items[0];
    try std.testing.expectEqual(@as(usize, 240), whole.h * whole.w);
}

test "a picture made smaller to fit the context is said: in the reply's timings and in /health" {
    const gpa = std.testing.allocator;
    try http.ignoreSigpipe(null);
    const fallbacks = @import("status/fallbacks.zig");
    defer fallbacks.planned(.no);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, tok_json);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var slots = try @import("../../engine/text_generation/many_chats/slots.zig").Slots.init(gpa, &model, .{ .max_context = 1200 }, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try @import("../../engine/text_generation/many_chats/scheduler.zig").Scheduler.create(gpa, std.testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    const vc: engine.vision.VConfig = .{ .depth = 1, .hidden = 16, .heads = 2, .inter = 24, .out = model.cfg.hidden_size, .pos_side = 4 };
    const v = try engine.vision_rand.make(arena.allocator(), 4, vc, .f32, false);
    const cfg: http.ServerConfig = .{ .slots = &slots, .scheduler = s, .tokenizer = &tok, .max_tokens = 3, .vision = &v };
    for ([_][2]usize{ .{ 640, 400 }, .{ 200, 100 } }, [_]bool{ true, false }) |size, small| {
        const b64 = try screenshot(gpa, size[0], size[1]);
        defer gpa.free(b64);
        const req = try uiRequest(gpa, b64);
        defer gpa.free(req);
        const got = try exchange(gpa, cfg, req);
        defer gpa.free(got);
        try std.testing.expectEqual(small, count(got, "\"fallbacks\":[\"picture_no_room\"]") > 0);
        try std.testing.expectEqual(!small, count(got, "\"fallbacks\":[]") > 0);
        const h = try exchange(gpa, cfg, "GET /health HTTP/1.1\r\nHost: localhost:8080\r\n\r\n");
        defer gpa.free(h);
        try std.testing.expectEqual(small, count(h, fallbacks.Kind.picture_no_room.text()) > 0);
    }
}

test "the reading of a picture ends between two layers when nobody waits for it any more" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, tok_json);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var slots = try @import("../../engine/text_generation/many_chats/slots.zig").Slots.init(gpa, &model, .{ .max_context = 1200 }, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const vc: engine.vision.VConfig = .{ .depth = 4, .hidden = 16, .heads = 2, .inter = 24, .out = model.cfg.hidden_size, .pos_side = 4 };
    const v = try engine.vision_rand.make(arena.allocator(), 4, vc, .f32, false);
    const cfg: http.ServerConfig = .{ .slots = &slots, .tokenizer = &tok, .vision = &v };
    const b64 = try screenshot(gpa, 200, 100);
    defer gpa.free(b64);
    const req = try uiRequest(gpa, b64);
    defer gpa.free(req);
    const Client = struct {
        n: usize = 0,
        fn layer(ctx: *anyopaque) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.n += 1;
            if (c.n == 2) return error.ClientDisconnected;
        }
    };
    var c: Client = .{};
    var prompt = try http.promptIdsCapped(gpa, &tok, .openai, req[std.mem.indexOf(u8, req, "\r\n\r\n").? + 4 ..], cfg.chat, 1 << 20);
    defer prompt.deinit(gpa);
    try std.testing.expectError(error.ClientDisconnected, http.withImagesFit(gpa, cfg, &tok, &prompt, .{ .ctx = @ptrCast(&c), .f = Client.layer }));
    try std.testing.expectEqual(@as(usize, 2), c.n);
}

test "with the scheduler an image encode waits for its pause (pool, GPU, image cache)" {
    const gpa = std.testing.allocator;
    try http.ignoreSigpipe(null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, tok_json);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
    var slots = try Slots.init(gpa, &model, .{ .max_context = 4096 }, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try @import("../../engine/text_generation/many_chats/scheduler.zig").Scheduler.create(gpa, std.testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    const vc: engine.vision.VConfig = .{ .depth = 2, .hidden = 16, .heads = 2, .inter = 24, .out = model.cfg.hidden_size, .pos_side = 4 };
    const v = try engine.vision_rand.make(arena.allocator(), 4, vc, .f32, false);
    var cache: engine.vision_input.Cache = .{ .a = gpa };
    defer cache.deinit();
    const cfg: http.ServerConfig = .{ .slots = &slots, .scheduler = s, .tokenizer = &tok, .max_tokens = 3, .vision = &v, .image_max_pixels = engine.image.min_pixels, .image_cache = &cache };
    const b64 = try screenshot(gpa, 300, 200);
    defer gpa.free(b64);
    const req = try uiRequest(gpa, b64);
    defer gpa.free(req);
    s.pause(); // as a decode tick would hold it
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    const t = try std.Thread.spawn(.{}, http.connection, .{ gpa, cfg, fds[0] });
    var off: usize = 0;
    while (off < req.len) off += @intCast(libc.write(fds[1], req[off..].ptr, req.len - off));
    var pfd = [_]libc.pollfd{.{ .fd = fds[1], .events = libc.POLL.IN, .revents = 0 }};
    const early = libc.poll(&pfd, 1, 300); // nothing while paused, not even the headers
    s.unpause();
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = libc.read(fds[1], &buf, buf.len);
        if (n <= 0) break;
        try reply.appendSlice(gpa, buf[0..@intCast(n)]);
    }
    t.join();
    try std.testing.expectEqual(@as(c_int, 0), early);
    try std.testing.expectStringStartsWith(reply.items, "HTTP/1.1 200 OK");
    try std.testing.expect(std.mem.endsWith(u8, reply.items, "data: [DONE]\n\n"));
}

test "plan refuses once the images alone pass the context, before decoding the rest" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const vc: engine.vision.VConfig = .{ .depth = 1, .hidden = 8, .heads = 2, .inter = 8, .out = 8, .pos_side = 2 };
    const v = try engine.vision_rand.make(arena.allocator(), 1, vc, .f32, false);
    const b64 = try screenshot(gpa, 1, 1);
    defer gpa.free(b64);
    const pad = 9;
    const vi = engine.vision_input;
    var many: [40][]const u8 = undefined; // each floors to min_pixels: 64 tokens, 2560 in all
    for (&many) |*m| m.* = b64;
    var ids: [40]u32 = undefined;
    @memset(&ids, pad);
    try std.testing.expectError(error.ContextTooLong, vi.plan(gpa, &v, &ids, pad, &many, .{ .room = 100 }));
    var p = try vi.plan(gpa, &v, ids[0..2], pad, many[0..2], .{ .room = 100 }); // two fit
    p.deinit(gpa);
    var q = try vi.plan(gpa, &v, &ids, pad, &many, .{}); // no room set: no cap here
    q.deinit(gpa);
}
