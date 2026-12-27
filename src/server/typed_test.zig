//! typed.zig on the tiny model: the send goes on from what was read of it while it was written,
//! the reply is the one without that, and nothing unsent reaches the drive.
const std = @import("std");
const testing = std.testing;
const http = @import("http.zig");
const Fixture = @import("conv_http_test.zig").Fixture;
const Rig = @import("draft_test.zig").Rig;
const wire = @import("agent_http_test.zig");
const agent_test = @import("agent_test.zig");
const tools = @import("../tools/tools.zig");
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const kept = @import("../engine/conv_store.zig");

const before = "\"zinc_tools\":true,\"chat_template_kwargs\":{\"enable_thinking\":false},\"stream\":true,\"stream_options\":{\"include_usage\":true},\"temperature\":0,\"seed\":7,\"max_tokens\":4,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"yes\"},{\"role\":\"user\",\"content\":\"";
const typed_head = "X-Zinc-Mode: harness\r\nX-Zinc-Typed: 1\r\n";
const words = "tell me about zebras and their stripes in some detail please, and why a zebra has them at all, ";

fn post(a: std.mem.Allocator, extra: []const u8, flags: []const u8, last: []const u8) ![]u8 {
    return wire.request(a, "/v1/chat/completions", extra, try std.mem.concat(a, u8, &.{ "{", flags, before, last, "\"}]}" }));
}

fn run(a: std.mem.Allocator, cfg: http.ServerConfig, req: []const u8) ![]const u8 {
    const got = try wire.exchange(cfg, req, {}, struct {
        fn f(_: void, _: []const u8) void {}
    }.f);
    defer testing.allocator.free(got);
    return a.dupe(u8, got);
}

const Sent = struct { text: []const u8, cached: usize };

/// The reply's words and how much of the prompt was not read again.
fn send(a: std.mem.Allocator, cfg: http.ServerConfig, last: []const u8) !Sent {
    const got = try run(a, cfg, try post(a, "X-Zinc-Mode: harness\r\n", "", last));
    var text: std.ArrayList(u8) = .empty;
    var it = std.mem.splitSequence(u8, got, "\"content\":\"");
    _ = it.next();
    while (it.next()) |x| try text.appendSlice(a, x[0 .. std.mem.indexOfScalar(u8, x, '"') orelse 0]);
    const key = "\"cache_n\":";
    const at = (std.mem.indexOf(u8, got, key) orelse return error.NoFigure) + key.len;
    return .{ .text = text.items, .cached = try std.fmt.parseInt(usize, got[at..std.mem.indexOfNonePos(u8, got, at, "0123456789").?], 10) };
}

const With = struct {
    f: Fixture,
    rig: Rig,
    rt: tools.Runtime,
    cfg: http.ServerConfig,

    fn init(w: *With) !void {
        try w.f.init();
        try w.rig.init(&w.f, 2);
        w.rt = .{ .reg = .{ .gpa = testing.allocator }, .max_steps = 2, .env = .{} };
        try agent_test.registry(&w.rt.reg);
        w.cfg = w.rig.cfgFiles(&w.f, &w.rt, null, null);
    }
    fn deinit(w: *With) void {
        w.rig.deinit();
        w.rt.reg.deinit();
        w.f.deinit();
    }
    fn draft(w: *With, last: []const u8, want: []const u8) !void {
        const a = w.f.arena.allocator();
        const got = try run(a, w.cfg, try post(a, typed_head, "\"n_predict\":0,\"zinc_typed\":true,", last));
        try testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    /// The slot that holds the draft, and its tokens.
    fn held(w: *With) ?struct { tokens: usize, unsent: usize, files: bool } {
        for (w.rig.sl.sessions) |*x| if (x.*) |*s| if (s.unsent > 0) return .{ .tokens = s.history.items.len, .unsent = s.unsent, .files = s.convPending() };
        return null;
    }
};

test "typed: the send goes on from what was typed, with the reply it would have had" {
    var plain: With = undefined;
    try plain.init();
    defer plain.deinit();
    const want = try send(plain.f.arena.allocator(), plain.cfg, words ++ "and why");

    var w: With = undefined;
    try w.init();
    defer w.deinit();
    try w.draft(words, "\"status\":\"done\"");
    const h = w.held().?;
    try testing.expect(h.tokens > h.unsent and !h.files);
    const got = try send(w.f.arena.allocator(), w.cfg, words ++ "and why");
    try testing.expectEqualStrings(want.text, got.text);
    try testing.expect(got.cached >= h.tokens);
    try testing.expect(w.held() == null);
}

test "typed: text changed before what was sent is read anew, and the reply is right" {
    const other = "say what a horse eats in winter, at some length, and in the summer too";
    var plain: With = undefined;
    try plain.init();
    defer plain.deinit();
    const want = try send(plain.f.arena.allocator(), plain.cfg, other);

    var w: With = undefined;
    try w.init();
    defer w.deinit();
    try w.draft(words, "done");
    try w.draft(words ++ words, "done");
    const got = try send(w.f.arena.allocator(), w.cfg, other);
    try testing.expectEqualStrings(want.text, got.text);
    try testing.expect(got.cached > 0); // what stands before the words stays read
}

test "typed: Enter while it is being read" {
    const long = words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words;
    var plain: With = undefined;
    try plain.init();
    defer plain.deinit();
    const want = try send(plain.f.arena.allocator(), plain.cfg, long);

    var w: With = undefined;
    try w.init();
    defer w.deinit();
    const T = struct {
        fn draft(x: *With, said: []const u8) void {
            x.draft(said, "status") catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, T.draft, .{ &w, long });
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const got = try send(a.allocator(), w.cfg, long);
    th.join();
    try testing.expectEqualStrings(want.text, got.text);
}

/// Whether a file under `dir` holds these tokens.
fn onDrive(dir: std.Io.Dir, run_: []const u8) !bool {
    var it = try dir.walk(testing.allocator);
    defer it.deinit();
    while (try it.next(testing.io)) |e| if (e.kind == .file) {
        const all = try e.dir.readFileAlloc(testing.io, e.basename, testing.allocator, .unlimited);
        defer testing.allocator.free(all);
        if (std.mem.indexOf(u8, all, run_) != null) return true;
    };
    return false;
}

test "typed: nothing that was not sent reaches the drive" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const long = words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words ++ words;
    var found: [2]bool = undefined;
    var run_: [32]u8 = undefined;
    // the message only typed, then (to see that the look finds it) sent
    for (&found, [_]bool{ false, true }) |*seen, sent| {
        var w: With = undefined;
        try w.init();
        defer w.deinit();
        const dir = try std.fmt.allocPrint(w.f.arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const turn = w.f.cfg.tokenizer.?.special_to_id.get("<|im_start|>").?;
        var store: kept.Store = .init(testing.io, testing.allocator, try std.fmt.allocPrint(w.f.arena.allocator(), "{s}/conv", .{dir}), 1, 1 << 40);
        store.min_tokens = 1;
        store.turn = turn;
        w.rig.sched.stop();
        w.rig.sched.destroy();
        w.rig.sl.deinit();
        w.rig.sl = try Slots.init(testing.allocator, &w.f.model, .{ .max_context = 8192, .conv = &store, .turn = turn, .disk = .{ .io = testing.io, .dir = dir, .variant = 1 } }, 2, std.math.maxInt(usize));
        w.rig.sched = try Scheduler.create(testing.allocator, testing.io, &w.rig.sl, .{ .prefix_every = 64 });
        try w.rig.sched.start();
        w.cfg = w.rig.cfgFiles(&w.f, &w.rt, null, null);
        if (sent) {
            _ = try send(w.f.arena.allocator(), w.cfg, long);
        } else {
            try w.draft(long, "done");
            const x = &w.rig.sl.sessions[0].?;
            try testing.expect(x.history.items.len - x.unsent > 1024); // (long enough for the disk cache)
            @memcpy(&run_, std.mem.sliceAsBytes(x.history.items[x.unsent + 4 ..][0..8]));
        }
        w.rig.sched.stop(); // what was queued is written
        w.rig.sched.cache.releaseIdle(); // and what an idle server writes
        for (0..w.rig.sl.sessions.len) |i| _ = w.rig.sl.dropIdle(i); // and a chat pushed out
        seen.* = try onDrive(tmp.dir, &run_);
    }
    try testing.expect(!found[0]);
    try testing.expect(found[1]);
}
