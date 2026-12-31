//! A deleted chat leaves none of its words: not in a slot, a restore point, a waiting write or a file. What
//! another chat goes on from stays.
const std = @import("std");
const testing = std.testing;
const http = @import("../api/http.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const kept = @import("../../engine/chats/conv_store.zig");
const conv_file = @import("../../engine/chats/conv_file.zig");
const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
const Scheduler = @import("../../engine/text_generation/many_chats/scheduler.zig").Scheduler;
const live = @import("conv_live.zig");
const ct = @import("conv_http_test.zig");
const hf = @import("../api/http_fuzz.zig");

const io = testing.io;
const same = "the question that both of these chats begin with, word for word";
const a_only = "only the first chat has this second message in it";
const c_only = "a third chat about something else altogether, by itself";

const Rig = struct {
    f: ct.Fixture,
    dir: []const u8,
    store: kept.Store,
    slots: Slots,
    s: *Scheduler,
    idle_ns: u64 = 5 * 60 * std.time.ns_per_s,

    fn init(r: *Rig, n: usize) !void {
        return r.initIdle(n, 5 * 60 * std.time.ns_per_s);
    }
    fn initIdle(r: *Rig, n: usize, idle_ns: u64) !void {
        r.idle_ns = idle_ns;
        try r.f.init();
        errdefer r.f.deinit();
        const a = r.f.arena.allocator();
        r.dir = try std.fmt.allocPrint(a, "{s}/.zinc/cache", .{r.f.cfg.home.?});
        const mark = r.f.cfg.tokenizer.?.special_to_id.get("<|im_start|>").?;
        r.store = .init(io, testing.allocator, try std.fmt.allocPrint(a, "{s}/conv", .{r.dir}), 1, 1 << 40);
        r.store.min_tokens = 1;
        r.store.turn = mark;
        r.slots = try Slots.init(testing.allocator, &r.f.model, .{ .max_context = 8192, .conv = &r.store, .turn = mark, .disk = .{ .io = io, .dir = r.dir, .variant = 1 } }, n, std.math.maxInt(usize));
        errdefer r.slots.deinit();
        r.s = try Scheduler.create(testing.allocator, io, &r.slots, .{ .prefix_every = 64, .conv_idle_ns = r.idle_ns });
        errdefer r.s.destroy();
        try r.s.start();
        r.f.cfg.loaded_model = null;
        r.f.cfg.slots = &r.slots;
        r.f.cfg.scheduler = r.s;
    }
    fn deinit(r: *Rig) void {
        r.s.destroy();
        r.slots.deinit();
        r.f.deinit();
    }
    fn chat(r: *Rig) ![]const u8 {
        return (try r.f.json("POST", "/zinc/conversations", "{\"title\":\"x\"}")).object.get("id").?.string;
    }
    /// One turn; the prompt's tokens that were held already.
    fn turn(r: *Rig, id: []const u8, text: []const u8) !i64 {
        _ = try r.f.call(r.f.cfg, "POST", try r.f.path("/zinc/conversations/{s}/messages", .{id}), try r.f.path("{{\"content\":\"{s}\",\"settings\":{{\"thinking\":\"off\",\"temperature\":0,\"seed\":3}}}}", .{text}));
        const m = (try r.f.json("GET", try r.f.path("/zinc/conversations/{s}", .{id}), "")).object.get("messages").?.array.items;
        return ct.stats(m[m.len - 1]).get("cache_n").?.integer;
    }
    fn delete(r: *Rig, id: []const u8) !i64 {
        return (try r.f.json("DELETE", try r.f.path("/zinc/conversations/{s}", .{id}), "")).object.get("states").?.integer;
    }
    /// Everything held to disk, and all of it held on.
    fn file(r: *Rig) !void {
        r.s.pause();
        _ = r.slots.saveAll();
        for (r.s.cache.entries.items) |e| _ = r.s.saver.offerSpill(&e.snap, e.tokens, 1, false);
        r.s.unpause();
        r.s.saver.wait();
    }
    /// How many files, and how many slots and points, have `text` in them.
    fn holds(r: *Rig, text: []const u8) ![2]usize {
        const a = r.f.arena.allocator();
        const w = try r.f.cfg.tokenizer.?.encodeOrdinary(a, text);
        var n: [2]usize = .{ 0, 0 };
        for ([_][]const u8{ r.dir, r.store.dir }) |p| {
            var d = try std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |x| if (x.kind == .file) {
                const k = conv_file.peek(io, a, try std.fs.path.join(a, &.{ p, x.name })) orelse continue;
                n[0] += @intFromBool(std.mem.indexOf(u32, k.tokens, w) != null);
            };
        }
        r.s.pause();
        defer r.s.unpause();
        for (r.s.cache.entries.items) |e| n[1] += @intFromBool(std.mem.indexOf(u32, e.tokens, w) != null);
        for (r.slots.sessions) |*x| if (x.*) |*ss| {
            n[1] += @intFromBool(std.mem.indexOf(u32, ss.history.items, w) != null);
        };
        return n;
    }
    /// Files, points and slots with more than a system text.
    fn others(r: *Rig) !usize {
        const a = r.f.arena.allocator();
        const pc = @import("../../engine/chats/prefix_cache.zig");
        var n: usize = 0;
        for ([_][]const u8{ r.dir, r.store.dir }) |p| {
            var d = try std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |x| if (x.kind == .file) {
                const k = conv_file.peek(io, a, try std.fs.path.join(a, &.{ p, x.name })) orelse continue;
                n += @intFromBool(!pc.systemOnly(k.tokens, r.store.turn.?));
            };
        }
        r.s.pause();
        defer r.s.unpause();
        for (r.s.cache.entries.items) |e| n += @intFromBool(!pc.systemOnly(e.tokens, r.store.turn.?));
        for (r.slots.sessions) |*x| if (x.*) |*ss| {
            n += @intFromBool(ss.history.items.len > 0 and !pc.systemOnly(ss.history.items, r.store.turn.?));
        };
        return n;
    }
    /// As an older version wrote them: no mark in any file, nor in memory.
    fn unmark(r: *Rig) !void {
        for ([_][]const u8{ r.dir, r.store.dir }) |p| {
            var d = try std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |x| if (x.kind == .file) conv_file.mark(io, try std.fs.path.join(r.f.arena.allocator(), &.{ p, x.name }), 0);
        }
        r.s.pause();
        defer r.s.unpause();
        for (r.s.cache.entries.items) |e| e.snap.chat = 0;
    }
};

test "a deleted chat leaves none of its words, and what another chat shares stays" {
    var r: Rig = undefined;
    try r.init(4);
    defer r.deinit();
    const a = try r.chat();
    const b = try r.chat();
    const c = try r.chat();
    _ = try r.turn(a, same);
    _ = try r.turn(a, a_only ++ filler);
    try r.file(); // a pause (the next chat starts with this one's prompt, so it goes on in its slot)
    _ = try r.turn(b, same);
    _ = try r.turn(c, c_only);
    try r.file();
    for ([_][]const u8{ same, a_only, c_only }) |x| for (try r.holds(x)) |n| try testing.expect(n > 0);
    const third = try r.holds(c_only);
    try testing.expect(try r.delete(a) >= 3);
    try testing.expectEqual([2]usize{ 0, 0 }, try r.holds(a_only));
    try testing.expectEqual(third, try r.holds(c_only));
    const left = try r.holds(same); // b's: its slot, and its points and files
    try testing.expect(left[0] > 0 and left[1] > 0);
    try testing.expect(try r.turn(b, "and on") > same.len); // it goes on from there
    try r.file();
    // the last chat that has it: now it is gone
    _ = try r.delete(b);
    try testing.expectEqual([2]usize{ 0, 0 }, try r.holds(same));
    // files that an older version left have no mark: the chat's own words tell them
    try r.unmark();
    try testing.expect(try r.delete(c) > 0);
    try testing.expectEqual(@as(usize, 0), (try r.holds(c_only))[0]);
}

const filler = blk: {
    @setEvalBranchQuota(20_000);
    var s: []const u8 = "";
    for (0..60) |_| s = s ++ " and more of it, "; // (long enough for a .state file)
    break :blk s;
};

test "a state that stays for another chat goes with that one, also when no message in it is long" {
    var r: Rig = undefined;
    try r.init(3);
    defer r.deinit();
    const a = try r.chat();
    const b = try r.chat();
    _ = try r.turn(a, "hi");
    _ = try r.turn(a, "why");
    _ = try r.turn(b, "hi");
    try r.file();
    _ = try r.delete(a);
    try testing.expect(try r.others() > 0);
    _ = try r.delete(b);
    try testing.expectEqual(@as(usize, 0), try r.others());
}

test "a chat is deleted while its reply is being written: the reply ends first" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(2);
    defer r.deinit();
    r.f.cfg.max_tokens = 4000;
    const id = try r.chat();
    const body = "{\"content\":\"" ++ same ++ "\",\"settings\":{\"thinking\":\"off\",\"seed\":3}}";
    const req = try r.f.path("POST /zinc/conversations/{s}/messages HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ id, body.len, body });
    const T = struct {
        fn go(cfg: http.ServerConfig, q: []const u8, over: *std.atomic.Value(bool)) void {
            if (hf.exchange(testing.allocator, cfg, q)) |x| testing.allocator.free(x) else |_| {}
            over.store(true, .release);
        }
    };
    var over: std.atomic.Value(bool) = .init(false);
    const th = try std.Thread.spawn(.{}, T.go, .{ r.f.cfg, req, &over });
    while (!live.running(id) and !over.load(.acquire)) std.Thread.yield() catch {};
    _ = try r.delete(id);
    th.join();
    try testing.expect(std.mem.startsWith(u8, try r.f.call(r.f.cfg, "GET", try r.f.path("/zinc/conversations/{s}", .{id}), ""), "HTTP/1.1 404"));
    try testing.expectEqual([2]usize{ 0, 0 }, try r.holds(same));
}

/// Holds the write of an idle chat's state, on the scheduler's thread.
const Writes = struct {
    var in: std.atomic.Value(bool) = .init(false);
    var go: std.atomic.Value(bool) = .init(false);
    var paused: std.atomic.Value(bool) = .init(false);
    var s: *Scheduler = undefined;
    fn hold(_: u64, _: u64) void {
        if (std.Thread.getCurrentId() != s.tid.load(.acquire)) return;
        in.store(true, .release);
        while (!go.load(.acquire)) std.Thread.yield() catch {};
    }
    fn pause() void {
        s.pause();
        paused.store(true, .release);
        s.unpause();
    }
};

test "nobody touches a chat's state while it is saved for having been idle: a delete waits for the end of it" {
    var r: Rig = undefined;
    try r.initIdle(1, 0); // idle at once
    defer r.deinit();
    for ([_]*std.atomic.Value(bool){ &Writes.in, &Writes.go, &Writes.paused }) |x| x.store(false, .release);
    Writes.s = r.s;
    kept.Store.on_save = Writes.hold;
    defer kept.Store.on_save = null;
    defer Writes.go.store(true, .release);
    const id = try r.chat();
    _ = try r.turn(id, a_only ++ filler);
    var waited: usize = 0;
    while (!Writes.in.load(.acquire) and waited < 3000) : (waited += 1) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    try testing.expect(Writes.in.load(.acquire));
    // what forget.states and a prompt's pictures do before they read or free a slot
    const th = try std.Thread.spawn(.{}, Writes.pause, .{});
    try std.Io.sleep(io, .fromMilliseconds(200), .awake);
    const early = Writes.paused.load(.acquire);
    Writes.go.store(true, .release);
    th.join();
    try testing.expect(!early);
    // and then the chat goes, with what was just written
    _ = try r.delete(id);
    try testing.expectEqual([2]usize{ 0, 0 }, try r.holds(a_only));
}
