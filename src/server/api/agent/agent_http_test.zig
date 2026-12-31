//! /v1/chat/completions with zn's tools over a socket: zinc events in the stream, manual
//! approval through /zinc/tools/approve, the JSON reply, and /zinc/files.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const testing = std.testing;
const http = @import("../http.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const fixture = @import("../../../engine/text_generation/answer_format/grammar_fixture.zig");
const tools = @import("../../../agent_tools/tools.zig");
const agent_test = @import("agent_test.zig");
const files_test = @import("../../../agent_tools/files/files_test.zig");

fn request(alloc: std.mem.Allocator, path: []const u8, extra: []const u8, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "POST {s} HTTP/1.1\r\nHost: localhost\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ path, extra, body.len, body });
}

/// Send `req` on a socket pair, read the reply; `on_data` sees it as it grows.
fn exchange(cfg: http.ServerConfig, req: []const u8, ctx: anytype, comptime on_data: fn (@TypeOf(ctx), []const u8) void) ![]u8 {
    var fds: [2]libc.fd_t = undefined;
    _ = libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds);
    _ = libc.write(fds[1], req.ptr, req.len);
    const t = try std.Thread.spawn(.{}, http.testConnection, .{ testing.allocator, cfg, fds[0] });
    var out: std.ArrayList(u8) = .empty;
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = libc.read(fds[1], &buf, buf.len);
        if (n <= 0) break;
        try out.appendSlice(testing.allocator, buf[0..@intCast(n)]);
        on_data(ctx, out.items);
    }
    _ = libc.close(fds[1]);
    t.join();
    return out.toOwnedSlice(testing.allocator);
}

fn ignore(_: void, _: []const u8) void {}

/// Approve each waiting call as its event shows (manual mode asks for every call: the
/// model may make one per step, max_steps 2).
const Approver = struct {
    cfg: http.ServerConfig,
    from: usize = 0, // data scanned so far
    approved: usize = 0,
    refused: bool = false,
    fn f(self: *Approver, data: []const u8) void {
        const key = "\"type\":\"tool_approval\",\"id\":\"";
        while (std.mem.indexOf(u8, data[self.from..], key)) |rel| {
            const id_at = self.from + rel + key.len;
            const id = std.mem.sliceTo(data[id_at..], '"');
            if (id_at + id.len >= data.len) return;
            self.from = id_at + id.len;
            const body = std.fmt.allocPrint(testing.allocator, "{{\"conversation\":\"\",\"id\":\"{s}\",\"decision\":\"allow\"}}", .{id}) catch return;
            defer testing.allocator.free(body);
            const req = request(testing.allocator, "/zinc/tools/approve", "", body) catch return;
            defer testing.allocator.free(req);
            const r = http.handleRequest(testing.allocator, self.cfg, req) catch return;
            defer testing.allocator.free(r.body);
            if (std.mem.eql(u8, r.status, "200 OK")) self.approved += 1 else self.refused = true;
        }
    }
};

fn manual() tools.settings.Settings {
    return .{ .mode = .manual };
}

test "tools over HTTP: zinc events, approval, the JSON reply, files" {
    const alloc = testing.allocator;
    var tok = try fixture.tokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try files_test.tmpStore(arena.allocator(), &tmp);
    var rt: tools.Runtime = .{ .reg = .{ .gpa = alloc }, .max_steps = 2, .env = .{ .store = &store } };
    defer rt.reg.deinit();
    try agent_test.registry(&rt.reg);
    const cfg: http.ServerConfig = .{ .io = testing.io, .loaded_model = &session, .tokenizer = &tok, .max_tokens = 400, .tools = &rt };

    // /v1 runs the tools only for a request that opts in
    const on = "{\"zinc_tools\":true," ++ agent_test.body[1..];
    const stream_body = "{\"stream\":true,\"stream_options\":{\"include_usage\":true}," ++ on[1..];
    const req = try request(alloc, "/v1/chat/completions", "", stream_body);
    defer alloc.free(req);
    const sse = try exchange(cfg, req, {}, ignore);
    defer alloc.free(sse);
    try testing.expect(std.mem.indexOf(u8, sse, "event: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"t") != null);
    try testing.expect(std.mem.indexOf(u8, sse, "\"type\":\"tool_end\"") != null);
    try testing.expect(std.mem.indexOf(u8, sse, "\"tool_calls\"") == null); // built-ins never go to the client
    try testing.expect(std.mem.endsWith(u8, sse, "data: [DONE]\n\n"));
    try testing.expect(std.mem.indexOf(u8, sse, "\"timings\":{\"prompt_n\":") != null and std.mem.indexOf(u8, sse, "\"usage\":{\"prompt_tokens\":") != null);

    // manual mode: the turn waits until the approve endpoint allows the call
    tools.settings.source = manual;
    defer tools.settings.source = tools.settings.defaults;
    var ap: Approver = .{ .cfg = cfg };
    const sse2 = try exchange(cfg, req, &ap, Approver.f);
    defer alloc.free(sse2);
    try testing.expect(ap.approved >= 1 and !ap.refused);
    try testing.expect(std.mem.indexOf(u8, sse2, "\"type\":\"tool_end\",\"id\":\"t") != null);
    try testing.expect(std.mem.indexOf(u8, sse2, "\"ok\":true") != null);
    // not streamed, the client cannot approve: the call is refused at once
    const req_plain = try request(alloc, "/v1/chat/completions", "", on);
    defer alloc.free(req_plain);
    const refused = try exchange(cfg, req_plain, {}, ignore);
    defer alloc.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "\"summary\":\"Needs approval") != null);
    try testing.expect(std.mem.indexOf(u8, refused, "\"tool_calls\"") == null);
    // header-only opt-in in manual streamed mode (issue 3): zinc events and
    // tool_approval ride the X-Zinc-Tools opt-in, so the approver can answer.
    const head_body = "{\"stream\":true," ++ agent_test.body[1..];
    const req_head = try request(alloc, "/v1/chat/completions", "X-Zinc-Tools: true\r\n", head_body);
    defer alloc.free(req_head);
    var ap2: Approver = .{ .cfg = cfg };
    const sse_head = try exchange(cfg, req_head, &ap2, Approver.f);
    defer alloc.free(sse_head);
    try testing.expect(std.mem.indexOf(u8, sse_head, "event: zinc\ndata:") != null);
    try testing.expect(ap2.approved >= 1 and !ap2.refused);
    try testing.expect(std.mem.indexOf(u8, sse_head, "\"type\":\"tool_end\",\"id\":\"t") != null);
    tools.settings.source = tools.settings.defaults;

    // not streamed: one JSON reply with the steps; "zinc_tools": false turns them off
    const req3 = try request(alloc, "/v1/chat/completions", "", on);
    defer alloc.free(req3);
    const plain = try exchange(cfg, req3, {}, ignore);
    defer alloc.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "\"zinc_tools\":[{\"id\":\"t") != null);
    const off = try request(alloc, "/v1/chat/completions", "", "{\"zinc_tools\":false," ++ agent_test.body[1..]);
    defer alloc.free(off);
    const own = try exchange(cfg, off, {}, ignore);
    defer alloc.free(own);
    try testing.expect(std.mem.indexOf(u8, own, "zinc_tools") == null and std.mem.startsWith(u8, own, "HTTP/1.1 200"));
    // no opt-in at all: the same (a harness gets only the tools it sent)
    const plain_req = try request(alloc, "/v1/chat/completions", "", agent_test.body);
    defer alloc.free(plain_req);
    const none = try exchange(cfg, plain_req, {}, ignore);
    defer alloc.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "zinc_tools") == null and std.mem.startsWith(u8, none, "HTTP/1.1 200"));

    // upload, then download
    const up = try request(alloc, "/zinc/files", "X-Filename: notes%20one.md\r\n", "# hi");
    defer alloc.free(up);
    const r = try http.handleRequest(alloc, cfg, up);
    defer alloc.free(r.body);
    try testing.expectEqualStrings("200 OK", r.status);
    const info = try std.json.parseFromSlice(tools.files.Info, alloc, r.body, .{});
    defer info.deinit();
    try testing.expectEqualStrings("notes one.md", info.value.name);
    const get = try std.fmt.allocPrint(alloc, "GET /zinc/files/{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{info.value.id});
    defer alloc.free(get);
    const g = try http.handleRequest(alloc, cfg, get);
    defer alloc.free(g.body);
    try testing.expectEqualStrings("# hi", g.body);
    const m = try http.handleRequest(alloc, cfg, "GET /zinc/mcp/tools HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(m.body);
    try testing.expectEqualStrings("[]", m.body);
    // a folder upload keeps its relative path
    const up2 = try request(alloc, "/zinc/files", "X-Filename: src%2Fmain.zig\r\n", "x");
    defer alloc.free(up2);
    const r2 = try http.handleRequest(alloc, cfg, up2);
    defer alloc.free(r2.body);
    try testing.expect(std.mem.indexOf(u8, r2.body, "\"name\":\"src/main.zig\"") != null);
}

test "keepalive: a slow tool-loop turn has one status line, stream and not" {
    const alloc = testing.allocator;
    var tok = try fixture.tokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try files_test.tmpStore(arena.allocator(), &tmp);
    var rt: tools.Runtime = .{ .reg = .{ .gpa = alloc }, .max_steps = 2, .env = .{ .store = &store } };
    defer rt.reg.deinit();
    try agent_test.registry(&rt.reg);
    const cfg: http.ServerConfig = .{ .io = testing.io, .loaded_model = &session, .tokenizer = &tok, .max_tokens = 400, .tools = &rt };
    // every tick is due: as a reply slower than the interval on a slow box
    http.keep_waiting.test_interval_ms = 0;
    defer http.keep_waiting.test_interval_ms = null;
    http.keep_waiting.test_early200 = true; // ZINC_EARLY_200=1: the early 200 is what this test exercises
    defer http.keep_waiting.test_early200 = null;
    @import("../status/fallbacks.zig").experts("mapped");
    defer @import("../status/fallbacks.zig").experts("");
    const on = "{\"zinc_tools\":true," ++ agent_test.body[1..];
    // not streamed: early headers, whitespace, then the JSON body, one status line
    const req = try request(alloc, "/v1/chat/completions", "", on);
    defer alloc.free(req);
    const plain = try exchange(cfg, req, {}, ignore);
    defer alloc.free(plain);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "HTTP/1.1 "));
    const at = (std.mem.indexOf(u8, plain, "\r\n\r\n") orelse return error.MissingHeaders) + 4;
    const v = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, plain[at..], " \r\n\t"), .{});
    defer v.deinit();
    try testing.expect(v.value.object.get("choices") != null);
    try testing.expectEqualStrings("experts_on_disk", v.value.object.get("timings").?.object.get("fallbacks").?.array.items[0].string); // (zinc tells the user)
    // streamed: SSE headers only, and no line of the stream starts with a space
    const sreq = try request(alloc, "/v1/chat/completions", "", "{\"stream\":true," ++ on[1..]);
    defer alloc.free(sreq);
    const sse = try exchange(cfg, sreq, {}, ignore);
    defer alloc.free(sse);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, sse, "HTTP/1.1 "));
    try testing.expect(std.mem.indexOf(u8, sse, "text/event-stream") != null and std.mem.indexOf(u8, sse, "application/json") == null);
    try testing.expect(std.mem.indexOf(u8, sse, "\n ") == null);
    try testing.expect(std.mem.endsWith(u8, sse, "data: [DONE]\n\n"));
}

test "tools on /v1 only by opt-in: zinc_tools true, or a web_search server-tool entry" {
    var rt: tools.Runtime = .{ .reg = .{ .gpa = testing.allocator } };
    defer rt.reg.deinit();
    const cfg: http.ServerConfig = .{ .tools = &rt };
    const head = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const T = struct { body: []const u8, want: bool };
    for ([_]T{
        .{ .body = "{\"messages\":[]}", .want = false },
        .{ .body = "{\"zinc_tools\":false,\"messages\":[]}", .want = false },
        .{ .body = "{\"zinc_tools\":true,\"messages\":[]}", .want = true },
        .{ .body = "{\"tools\":[{\"type\":\"web_search\"}],\"messages\":[]}", .want = true },
        .{ .body = "{\"tools\":[{\"type\":\"web_search_preview\"}],\"messages\":[]}", .want = true },
        .{ .body = "{\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\",\"max_uses\":3}],\"messages\":[]}", .want = true },
        .{ .body = "{\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"web_search\"}}],\"messages\":[]}", .want = false },
    }) |c| {
        const req = try std.mem.concat(testing.allocator, u8, &.{ head, c.body });
        defer testing.allocator.free(req);
        try testing.expectEqual(c.want, @import("agent.zig").wants(testing.allocator, cfg, req));
    }
    // --no-tools (no runtime): never
    try testing.expect(!@import("agent.zig").wants(testing.allocator, .{}, head ++ "{\"zinc_tools\":true}"));
}

fn figure(s: []const u8, key: []const u8) !usize {
    const at = (std.mem.indexOf(u8, s, key) orelse return error.NoFigure) + key.len;
    return std.fmt.parseInt(usize, s[at .. std.mem.indexOfNonePos(u8, s, at, "0123456789") orelse s.len], 10);
}

test "read ahead: all before the next message's words is read, and the message goes on from there" {
    const alloc = testing.allocator;
    var tok = try fixture.tokenizer(alloc);
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try files_test.tmpStore(a, &tmp);
    var rt: tools.Runtime = .{ .reg = .{ .gpa = alloc }, .max_steps = 2, .env = .{ .store = &store } };
    defer rt.reg.deinit();
    try agent_test.registry(&rt.reg);
    const cfg: http.ServerConfig = .{ .io = testing.io, .loaded_model = &session, .tokenizer = &tok, .max_tokens = 400, .tools = &rt };
    const pre = "\"zinc_tools\":true,\"chat_template_kwargs\":{\"enable_thinking\":false},\"stream\":true,\"stream_options\":{\"include_usage\":true},\"max_tokens\":2,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"yes\"},{\"role\":\"user\",\"content\":\"";
    var n: [2][3]usize = undefined;
    for ([_][2][]const u8{ .{ "{\"n_predict\":0,\"zinc_read_ahead\":true,", "." }, .{ "{", "go on then" } }, &n) |x, *o| {
        const got = try exchange(cfg, try request(a, "/v1/chat/completions", "", try std.mem.concat(a, u8, &.{ x[0], pre, x[1], "\"}]}" })), {}, ignore);
        defer alloc.free(got);
        o.* = .{ try figure(got, "\"prompt_n\":"), try figure(got, "\"cache_n\":"), try figure(got, "\"predicted_n\":") };
    }
    try testing.expectEqual(@as(usize, 0), n[0][2]);
    try testing.expectEqual(n[0][0] + n[0][1], n[1][1]); // all of it, and no more
    try testing.expect(n[1][0] > 0 and n[1][2] > 0);
}

/// zn chat's own client against this server, over a socket. The tiny model calls no tool by
/// itself: the first request is made to ask for one on its way.
const Between = struct {
    cfg: http.ServerConfig,
    fd: libc.fd_t,
    n: usize,
    bodies: [2][]const u8 = @splat(""), // as they came to the server
    a: std.mem.Allocator, // for them

    fn serve(b: *Between) void {
        var i: usize = 0;
        while (i < b.n) {
            const c = libc.accept(b.fd, null, null);
            if (c < 0) return;
            defer _ = libc.close(c);
            i += @intFromBool(b.one(c, i) catch return);
        }
    }

    /// False: it was no message. (One that waits long looks at /health in between, over a connection of its own.)
    fn one(b: *Between, c: libc.fd_t, i: usize) !bool {
        const a = testing.allocator;
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(a);
        var buf: [4096]u8 = undefined;
        const at = while (true) {
            const n = libc.read(c, &buf, buf.len);
            if (n <= 0) return error.Gone;
            try got.appendSlice(a, buf[0..@intCast(n)]);
            const e = (std.mem.indexOf(u8, got.items, "\r\n\r\n") orelse continue) + 4;
            if (std.mem.startsWith(u8, got.items, "GET ")) {
                http.writeAll(c, "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n{\"status\":\"ok\"}") catch {};
                return false;
            }
            const l = (std.ascii.findIgnoreCase(got.items[0..e], "content-length: ") orelse return error.NoLength) + 16;
            if (got.items.len - e >= try std.fmt.parseInt(usize, std.mem.sliceTo(got.items[l..e], '\r'), 10)) break e;
        };
        const body = try std.mem.concat(a, u8, &.{ "{\"seed\":3,", if (i == 0) "\"tool_choice\":\"required\"," else "", got.items[at + 1 ..] });
        defer a.free(body);
        b.bodies[i] = try b.a.dupe(u8, body);
        const req = try request(a, "/v1/chat/completions", "X-Zinc-Mode: harness\r\n", body);
        defer a.free(req);
        const back = try exchange(b.cfg, req, {}, ignore);
        defer a.free(back);
        var sent: usize = 0;
        while (sent < back.len) {
            const n = libc.write(c, back[sent..].ptr, back.len - sent);
            if (n <= 0) return true;
            sent += @intCast(n);
        }
        return true;
    }
};

const many = blk: {
    @setEvalBranchQuota(20_000);
    var s: []const u8 = "";
    for (0..150) |_| s = s ++ "and more of the page, ";
    break :blk s;
};
const long_page = "[1] The port is 4711. " ++ many;

fn pageCall(_: *const tools.tool.Tool, c: *tools.tool.Ctx, _: std.json.ObjectMap) anyerror!tools.tool.Result {
    return .{ .text = try c.arena.dupe(u8, long_page), .summary = "Read a" };
}

test "rounds: zn chat's next request has what a tool here read, and all of it is read already" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tok = try fixture.tokenizerOf(alloc, &.{});
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    // as `zn serve` runs it: slots and a scheduler, which keep where each prompt ended
    var slots = try @import("../../../engine/text_generation/many_chats/slots.zig").Slots.init(alloc, &model, .{ .max_context = 20000 }, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const sched = try @import("../../../engine/text_generation/many_chats/scheduler.zig").Scheduler.create(alloc, testing.io, &slots, .{});
    defer sched.destroy();
    try sched.start();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try files_test.tmpStore(arena.allocator(), &tmp);
    var rt: tools.Runtime = .{ .reg = .{ .gpa = alloc }, .max_steps = 1, .max_rounds = 3, .env = .{ .store = &store } };
    defer rt.reg.deinit();
    try rt.reg.add(.{ .name = "read_file", .description = "Read a file", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"enum\":[\"a\"]}},\"required\":[\"path\"]}", .verb = "Reading", .subject = "path", .untrusted = true, .call = pageCall });
    var b: Between = .{ .cfg = .{ .io = testing.io, .slots = &slots, .scheduler = sched, .tokenizer = &tok, .max_tokens = 400, .tools = &rt, .queue_timeout_ms = 30_000 }, .fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0), .n = 2, .a = arena.allocator() };
    defer _ = libc.close(b.fd);
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expect(libc.bind(b.fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(b.fd, 4) == 0);
    var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
    try testing.expectEqual(0, libc.getsockname(b.fd, @ptrCast(&sa), &len));
    const th = try std.Thread.spawn(.{}, Between.serve, .{&b});
    defer {
        _ = libc.shutdown(b.fd, libc.SHUT.RDWR);
        th.join();
    }

    const turn = @import("../../../app/terminal_chat/turn.zig");
    const N = struct {
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    var none: u8 = 0;
    const sink: turn.Sink = .{ .ctx = &none, .thinking = N.put, .text = N.put, .stop = N.no };
    var cv: @import("../../../app/terminal_chat/convo.zig").Convo = .init(alloc);
    defer cv.deinit();
    cv.think = .off;
    var r: @import("../../../app/terminal_chat/who_answers/remote.zig").Remote = .{ .gpa = alloc, .port = std.mem.bigToNative(u16, sa.port), .keep = &cv, .max_tokens = 400 };
    r.params.temperature = 0; // the same turn each time
    r.params.given |= @import("../../../engine/text_generation/choosing_words/sampler.zig").SampleParams.given_temperature;
    try cv.add(.{ .role = .user, .content = "hi" });
    var one = try r.reply(&cv, sink);
    defer one.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), cv.msgs.items.len); // the call and its result came in
    try testing.expectEqualStrings("read_file", cv.msgs.items[1].calls[0].name);
    try testing.expectEqualStrings(long_page, cv.msgs.items[2].content);
    // The chat goes on behind the result, as after a step of the terminal's. (The answer is noise of
    // a model without training: not all of its tokens have a text, so it stays out.)
    var two = try r.reply(&cv, sink);
    defer two.deinit(alloc);
    // the same two requests again, to look at their tokens: what the second one asks to be read is
    // what the first turn had read when its tool was done, to the last token
    var ids: [2][]const u32 = undefined;
    for (b.bodies, &ids, 0..) |body, *x, n| {
        var log: agent_test.Log = .{};
        defer log.log.deinit(alloc);
        var o = try @import("agent.zig").chatTurn(alloc, b.cfg, .{ .body = body, .conversation = "t-rounds", .mode = .harness }, log.sink());
        defer o.deinit();
        x.* = try arena.allocator().dupe(u32, o.ids[0..o.gens[1 - n].prompt]);
    }
    try testing.expect(ids[0].len > 1000);
    try testing.expectEqualSlices(u32, ids[0], ids[1]);
}
