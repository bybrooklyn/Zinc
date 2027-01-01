//! The conversation as a request carries it, written straight into the socket. A message's length
//! there is counted once and kept with it, so a long chat is never in memory a second time only
//! to be sent.
const std = @import("std");
const convo = @import("../convo.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const hc = @import("../../commands/server/hclient.zig");
const Convo = convo.Convo;
const Msg = convo.Msg;
const Writer = std.Io.Writer;

/// What a message takes in a request, and for which of its texts that was counted.
pub const Len = struct { of: u64 = 0, n: usize = 0, utf8: bool = false };

/// Its texts are UTF-8: that was seen when it was counted.
pub fn sure(m: *const Msg) bool {
    return m.wire.utf8 and m.wire.of == key(m);
}

/// Its texts are never changed in place, only others put there: where they lie says enough.
pub fn key(m: *const Msg) u64 {
    var h: std.hash.Wyhash = .init(1);
    for ([_][]const u8{ m.content, m.brief orelse "", m.near orelse "", m.reasoning, m.call_id }) |s| h.update(std.mem.asBytes(&[2]usize{ @intFromPtr(s.ptr), s.len }));
    h.update(std.mem.asBytes(&[6]usize{ @intFromPtr(m.images.ptr), m.images.len, @intFromPtr(m.videos.ptr), m.videos.len, @intFromPtr(m.audios.ptr), m.audios.len }));
    h.update(std.mem.asBytes(&[2]usize{ @intFromPtr(m.calls.ptr), m.calls.len }));
    h.update(&.{ @backingInt(m.role), @intFromBool(m.muteTo(false)), @intFromBool(m.shed), @intFromBool(m.brief != null), @intFromBool(m.near != null) });
    return h.final() | 1; // (0: not counted yet)
}

fn lenOf(m: *Msg) usize {
    const k = key(m);
    if (m.wire.of != k) {
        var b: [2048]u8 = undefined;
        var d: Writer.Discarding = .init(&b);
        var j = within(&d.writer);
        j.beginArray() catch unreachable; // it takes everything
        const before = d.fullCount();
        convo.writeInto(&j, m, false) catch unreachable;
        var good = std.unicode.utf8ValidateSlice(m.sent()) and std.unicode.utf8ValidateSlice(m.reasoning);
        for (m.calls) |x| good = good and std.unicode.utf8ValidateSlice(x.args);
        m.wire = .{ .of = k, .n = @intCast(d.fullCount() - before), .utf8 = good };
    }
    return m.wire.n;
}

/// A JSON writer that stands behind "messages" in the request's object.
fn within(w: *Writer) std.json.Stringify {
    return .{ .writer = w, .options = .{ .whitespace = .indent_1 }, .indent_level = 1, .next_punctuation = .colon };
}

/// The bytes that `end` writes.
fn length(c: *const Convo) usize {
    var none = c.*;
    none.msgs = .empty;
    var b: [2048]u8 = undefined;
    var d: Writer.Discarding = .init(&b);
    end(&d.writer, &none) catch unreachable;
    var n: usize = @intCast(d.fullCount());
    for (c.msgs.items) |*m| n += lenOf(m);
    if (c.msgs.items.len == 0) return n;
    return n + c.msgs.items.len - 1 + @as(usize, if (c.system.len > 0) 1 else 2); // the commas; the list's end stands on a row of its own
}

/// A request from behind its "messages" on: the same bytes as in Convo.write.
pub fn end(w: *Writer, c: *const Convo) Writer.Error!void {
    var j = within(w);
    try c.list(&j);
    try j.endObject();
}

/// A socket as a writer.
const Out = struct {
    fd: libc.fd_t,
    stop: hc.Stop,
    stopped: bool = false,
    sent: usize = 0,
    w: Writer,

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const o: *Out = @alignCast(@fieldParentPtr("w", w));
        try o.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |s| {
            try o.put(s);
            n += s.len;
        }
        for (0..splat) |_| try o.put(data[data.len - 1]);
        return n + splat * data[data.len - 1].len;
    }

    fn body(o: *Out, before: []const u8, c: *const Convo) Writer.Error!void {
        try o.w.writeAll(before);
        try end(&o.w, c);
        try o.w.flush();
    }

    fn put(o: *Out, s: []const u8) Writer.Error!void {
        hc.writeUntil(o.fd, s, o.stop) catch |e| {
            o.stopped = e == error.Stopped;
            return error.WriteFailed;
        };
        o.sent += s.len;
    }
};

/// Send a request whose body is `before` (up to its "messages") and the conversation.
/// error.Stopped: `stop` said so.
pub fn send(a: std.mem.Allocator, fd: libc.fd_t, port: u16, key_: ?[]const u8, before: []const u8, c: *const Convo, stop: hc.Stop) !void {
    const all = before.len + length(c);
    try hc.head(a, fd, "POST", port, "/v1/chat/completions", key_, "X-Zinc-Mode: harness\r\n", all);
    const buf = try a.alloc(u8, 64 << 10);
    defer a.free(buf);
    var o: Out = .{ .fd = fd, .stop = stop, .w = .{ .vtable = &.{ .drain = Out.drain }, .buffer = buf } };
    o.body(before, c) catch |e| return if (o.stopped) error.Stopped else e;
    if (o.sent == all) return;
    for (c.msgs.items) |*m| m.wire = .{}; // the server waits for more, or read half of it: counted anew the next time
    return error.WriteFailed;
}

/// The same as bytes, head and all, to be sent by another thread.
pub fn whole(a: std.mem.Allocator, port: u16, key_: ?[]const u8, before: []const u8, c: *const Convo) ![]u8 {
    var w: Writer.Allocating = try .initCapacity(a, before.len + length(c) + 1024);
    errdefer w.deinit();
    const text = try hc.headText(a, "POST", port, "/v1/chat/completions", key_, "X-Zinc-Mode: harness\r\n", before.len + length(c));
    defer a.free(text);
    try w.writer.writeAll(text);
    try w.writer.writeAll(before);
    try end(&w.writer, c);
    return w.toOwnedSlice();
}

test "a request: the end of what Convo.write writes, as long as counted, also after a change" {
    const gpa = std.testing.allocator;
    var c = Convo.init(gpa);
    defer c.deinit();
    const T = struct {
        fn check(x: *Convo) !void {
            var got: Writer.Allocating = .init(gpa);
            defer got.deinit();
            try end(&got.writer, x);
            try std.testing.expectEqual(got.written().len, length(x));
            const all = try x.toJson(gpa);
            defer gpa.free(all);
            const at = std.mem.indexOf(u8, all, "\"messages\"").? + "\"messages\"".len;
            try std.testing.expectEqualStrings(all[at..], got.written());
        }
    };
    try T.check(&c);
    try c.setSystem("Be \"brief\".\n");
    try T.check(&c);
    try c.add(.{ .role = .user, .content = "what is\tthis? 日本", .images = &.{.{ .b64 = "QUJD" }} });
    try c.add(.{ .role = .assistant, .content = "I look.", .reasoning = "why\n\"x\"", .calls = &.{ .{ .id = "c0", .name = "read_file", .args = "{\"path\":\"a.zig\"}" }, .{ .id = "c1", .name = "run_command", .args = "{}" } } });
    try c.add(.{ .role = .tool, .content = "a.zig, 2 lines:\n\tconst a = \"\\n\";\n\x1b[0m", .call_id = "c0" });
    try c.add(.{ .role = .tool, .content = "caf\xe9", .call_id = "c1" });
    try T.check(&c);
    c.msgs.items[1].mute = true;
    c.msgs.items[2].brief = "a.zig, 2 lines";
    try T.check(&c);
    c.msgs.items[0].images = &.{};
    c.msgs.items[0].shed = true;
    try T.check(&c);
    const m = c.pop().?;
    try T.check(&c);
    try c.add(m);
    try T.check(&c);
    try c.setSystem("");
    try T.check(&c);
}

/// The JSON of 1.1.3's Convo.write (std.json for every string), to hold today's bytes against.
fn before113(w: *Writer, c: *const Convo) !void {
    var j: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_1 } };
    try j.beginObject();
    try j.objectField("reasoning_effort");
    try j.write(Convo.effortName(c.effort()));
    if (c.think == .tokens) {
        try j.objectField("thinking_budget");
        try j.write(c.think.tokens);
    }
    try j.objectField("messages");
    try j.beginArray();
    if (c.system.len > 0) try j.write(.{ .role = "system", .content = c.system });
    for (c.msgs.items) |*m| {
        try j.beginObject();
        try j.objectField("role");
        try j.write(@tagName(m.role));
        try j.objectField("content");
        try j.write(m.sent());
        if (m.role == .assistant and m.reasoning.len > 0 and !m.muteTo(false)) {
            try j.objectField("reasoning_content");
            try j.write(m.reasoning);
        }
        if (m.calls.len > 0) {
            try j.objectField("tool_calls");
            try j.beginArray();
            for (m.calls) |x| try j.write(.{ .id = x.id, .type = "function", .function = .{ .name = x.name, .arguments = x.args } });
            try j.endArray();
        }
        if (m.role == .tool) {
            try j.objectField("tool_call_id");
            try j.write(m.call_id);
        }
        try j.endObject();
    }
    try j.endArray();
    try j.endObject();
}

test "a conversation is the same bytes as in 1.1.3: a server that read it does not read it again" {
    const gpa = std.testing.allocator;
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.setSystem("Rules:\n- \"short\"\t\\ \x01 日本 😀");
    var r: std.Random.DefaultPrng = .init(3);
    var b: [900]u8 = undefined;
    for (0..60) |i| {
        for (&b) |*x| x.* = if (r.random().uintLessThan(u8, 9) == 0) "\n\t\"\\\r\x08\x0c\x1b\x7f"[r.random().uintLessThan(usize, 9)] else r.random().intRangeAtMost(u8, ' ', '~');
        const n = r.random().uintLessThan(usize, b.len);
        const s = if (i == 7) "\xff no text \xe9" else b[0..n];
        switch (i % 4) {
            0 => try c.add(.{ .role = .user, .content = s }),
            1 => try c.add(.{ .role = .assistant, .content = s, .reasoning = b[n..], .calls = &.{ .{ .id = "a", .name = "x\"y", .args = s }, .{ .id = "b", .name = "z", .args = "{}" } } }),
            2 => try c.add(.{ .role = .tool, .content = s, .call_id = "a" }),
            else => try c.add(.{ .role = .assistant, .content = s, .brief = if (i % 8 == 3) "short\n" else null, .reasoning = "r", .mute = i % 3 == 0 }),
        }
    }
    for ([_]@TypeOf(c.think){ .auto, .off, .{ .tokens = 700 } }) |t| {
        c.think = t;
        var want: Writer.Allocating = .init(gpa);
        defer want.deinit();
        try before113(&want.writer, &c);
        const got = try c.toJson(gpa);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want.written(), got);
    }
}

test "a request goes through a socket whole, however long" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    var c = Convo.init(gpa);
    defer c.deinit();
    const long = try gpa.alloc(u8, 300_000);
    defer gpa.free(long);
    for (long, 0..) |*x, i| x.* = if (i % 61 == 0) '\n' else 'a' + @as(u8, @intCast(i % 26));
    try c.add(.{ .role = .user, .content = long });
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const R = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn run(fd: libc.fd_t, to: *std.ArrayList(u8)) void {
            var b: [8192]u8 = undefined;
            while (true) {
                const n = libc.read(fd, &b, b.len);
                if (n <= 0) return;
                to.appendSlice(std.testing.allocator, b[0..@intCast(n)]) catch return;
            }
        }
    };
    const th = try std.Thread.spawn(.{}, R.run, .{ fds[0], &got });
    const sent = send(gpa, fds[1], 1, null, "{\"stream\":true,\"messages\"", &c, .{ .ctx = &got, .f = R.no });
    _ = libc.close(fds[1]);
    th.join();
    try sent;
    const at = std.mem.indexOf(u8, got.items, "\r\n\r\n").? + 4;
    const v = try std.json.parseFromSlice(std.json.Value, gpa, got.items[at..], .{});
    defer v.deinit();
    try std.testing.expectEqualStrings(long, v.value.object.get("messages").?.array.items[0].object.get("content").?.string);
    var b: [40]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, got.items[0..at], try std.fmt.bufPrint(&b, "Content-Length: {d}\r\n", .{got.items.len - at})) != null);
}
