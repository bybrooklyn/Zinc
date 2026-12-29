//! A server that stops in the middle of a reply says that the reply broke off, on every route, streamed
//! or whole, with Zinc's own tools or without. (Clients ask again then; the web UI's own turn keeps what
//! came, marked as stopped: conv_http_test.zig.)
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const testing = std.testing;
const http = @import("../../../server/api/http.zig");
const engine = @import("../../models/qwen4/model.zig");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const tools = @import("../../../agent_tools/tools.zig");

const words = "{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"a\",\"b\"]},\"minItems\":4000}"; // it cannot end early
const ask = "\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"enable_thinking\":false,\"temperature\":0,\"seed\":3";
const format = "\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"w\",\"strict\":true,\"schema\":" ++ words ++ "}}";

/// The stop comes once a few tokens of the reply are there.
fn stopper(s: *Scheduler, from: u64, given_up: *std.atomic.Value(bool)) void {
    while (@atomicLoad(u64, &s.tokens, .monotonic) < from + 4 and !given_up.load(.acquire)) std.Thread.yield() catch {};
    shutdown.request();
}

test "a server that stops in the middle of a reply says so on every route" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tok = try @import("../answer_format/grammar_fixture.zig").tokenizerOf(gpa, &.{});
    defer tok.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var slots = try Slots.init(gpa, &model, .{ .max_context = 40000 }, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    var rt: tools.Runtime = .{ .reg = .{ .gpa = gpa }, .max_steps = 2 };
    defer rt.reg.deinit();
    const cfg: http.ServerConfig = .{ .io = testing.io, .slots = &slots, .scheduler = s, .tokenizer = &tok, .max_tokens = 20000, .tools = &rt, .queue_timeout_ms = 30_000 };
    defer shutdown.reset();
    const Case = struct { path: []const u8, body: []const u8, whole: []const u8, broke: []const u8 };
    const cases = [_]Case{
        .{ .path = "/v1/chat/completions", .body = "\"zinc_tools\":true," ++ ask ++ "," ++ format, .whole = "\"finish_reason\":\"", .broke = "\"type\":\"server_shutting_down\"" },
        .{ .path = "/v1/chat/completions", .body = ask ++ "," ++ format, .whole = "\"finish_reason\":\"", .broke = "\"type\":\"server_shutting_down\"" },
        .{ .path = "/v1/messages", .body = ask ++ ",\"max_tokens\":20000,\"output_config\":{\"format\":{\"type\":\"json_schema\",\"schema\":" ++ words ++ "}}", .whole = "end_turn", .broke = "overloaded_error" },
        .{ .path = "/v1/responses", .body = "\"input\":\"hi\",\"reasoning\":{\"effort\":\"none\"},\"temperature\":0,\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":\"w\",\"strict\":true,\"schema\":" ++ words ++ "}}", .whole = "\"status\":\"completed\"", .broke = "server_shutting_down" },
    };
    for (cases) |c| for ([_]bool{ true, false }) |stream| {
        errdefer std.debug.print("{s} stream={}\n", .{ c.path, stream });
        const body = try std.fmt.allocPrint(gpa, "{{\"stream\":{},{s}}}", .{ stream, c.body });
        defer gpa.free(body);
        const req = try std.fmt.allocPrint(gpa, "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ c.path, body.len, body });
        defer gpa.free(req);
        var fds: [2]libc.fd_t = undefined;
        try testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        try testing.expectEqual(@as(isize, @intCast(req.len)), libc.write(fds[1], req.ptr, req.len));
        shutdown.reset();
        var over: std.atomic.Value(bool) = .init(false);
        const stop = try std.Thread.spawn(.{}, stopper, .{ s, @atomicLoad(u64, &s.tokens, .monotonic), &over });
        const th = try std.Thread.spawn(.{}, http.testConnection, .{ gpa, cfg, fds[0] });
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = libc.read(fds[1], &buf, buf.len);
            if (n <= 0) break;
            try out.appendSlice(gpa, buf[0..@intCast(n)]);
        }
        th.join();
        over.store(true, .release);
        stop.join();
        errdefer std.debug.print("{s}\n", .{out.items[out.items.len -| 600..]});
        // streamed: what came, then the error; whole: a 503, and nothing of the half
        try testing.expect(std.mem.startsWith(u8, out.items, if (stream) "HTTP/1.1 200" else "HTTP/1.1 503"));
        try testing.expect(std.mem.indexOf(u8, out.items, c.broke) != null);
        try testing.expect(std.mem.indexOf(u8, out.items, c.whole) == null);
    };
}
