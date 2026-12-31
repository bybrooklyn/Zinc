//! serve's system prompt prefix (warm_prompt.zig) on the tiny model: warmed once, new chats
//! with other start times (other runtime blocks) restore it, a restart reads it back from the
//! spill store (written at serve's stop), and the replies are those of a server that never
//! warmed it.
const std = @import("std");
const Fixture = @import("../../server/chat_history/conv_http_test.zig").Fixture;
const Slots = @import("../text_generation/many_chats/slots.zig").Slots;
const Scheduler = @import("../text_generation/many_chats/scheduler.zig").Scheduler;
const warm_prompt = @import("warm_prompt.zig");
const ConvStore = @import("../chats/conv_store.zig").Store;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Chat = struct { cache_n: i64 = 0, prompt_n: i64 = 0, content: []const u8 = "" };

/// Starts of three chats an hour apart: three runtime blocks.
const starts = [_]i64{ 1796756580_000, 1796760180_000, 1796763780_000 };

/// One server over `f` (slots and a scheduler; saved states in `disk`), warmed first if
/// `warm`; one chat per start; at its end the pinned entry is spilled, as serve's stop does.
/// Returns the warm's result.
fn server(f: *Fixture, disk: *ConvStore, warm: bool, out: []Chat) !Scheduler.Warmed {
    return serverUntil(f, disk, warm, true, &starts, out);
}

/// `stops`: false: it goes without a stop's writes.
fn serverUntil(f: *Fixture, disk: *ConvStore, warm: bool, stops: bool, times: []const i64, out: []Chat) !Scheduler.Warmed {
    const gpa = std.testing.allocator;
    var sl = try Slots.init(gpa, &f.model, .{ .max_context = 4096, .turn = 200, .conv = disk }, 3, std.math.maxInt(usize));
    defer sl.deinit();
    const sched = try Scheduler.create(gpa, std.testing.io, &sl, .{ .chunk = 64 });
    defer sched.destroy();
    try sched.start();
    var cfg = f.cfg;
    cfg.loaded_model = null;
    cfg.slots = &sl;
    cfg.scheduler = sched;
    var w: Scheduler.Warmed = .{};
    if (warm) {
        warm_prompt.kick(cfg);
        var ms: usize = 0;
        while (w.how == null and w.err == null) : (ms += 1) {
            if (ms > 120_000) return error.Timeout;
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            w = sched.lastWarm();
        }
        try std.testing.expectEqual(@as(usize, (try warm_prompt.ids(f.arena.allocator(), cfg)).len), w.tokens);
    }
    for (times, out) |t, *o| {
        const imp = try f.path("{{\"title\":\"t\",\"messages\":[{{\"role\":\"user\",\"content\":\"what is a zebra?\",\"time\":{d}}}]}}", .{t});
        const id = (try f.json("POST", "/zinc/conversations/import", imp)).object.get("id").?.string;
        const r = try f.call(cfg, "POST", try f.path("/zinc/conversations/{s}/regenerate", .{id}), "{\"settings\":{\"thinking\":\"off\",\"temperature\":0}}");
        try std.testing.expect(std.mem.endsWith(u8, r, "data: [DONE]\n\n"));
        const msgs = (try f.json("GET", try f.path("/zinc/conversations/{s}", .{id}), "")).object.get("messages").?.array.items;
        const st = msgs[1].object.get("stats").?.object;
        o.* = .{ .cache_n = st.get("cache_n").?.integer, .prompt_n = st.get("prompt_n").?.integer, .content = msgs[1].object.get("content").?.string };
    }
    sched.stop();
    if (stops) sched.cache.spillPinned();
    return w;
}

test "a system text that nobody warmed is read once: from the disk after a stop, and after none where it is written at once" {
    const pc = @import("../chats/prefix_cache.zig");
    for ([_]bool{ false, true }) |at_once| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        _ = try f.json("PUT", "/zinc/settings", "{\"thinking\":\"off\"}");
        var disk = ConvStore.init(std.testing.io, std.testing.allocator, try f.path("{s}/cache/conv", .{f.cfg.home.?}), 7, 1 << 40);
        const prefix: i64 = @intCast((try warm_prompt.ids(f.arena.allocator(), f.cfg)).len);
        pc.base_at_once = at_once;
        defer pc.base_at_once = false;
        // (the web page's system text ends with the chat's start time: the same one twice)
        var first: [1]Chat = undefined;
        _ = try serverUntil(&f, &disk, false, !at_once, starts[0..1], &first);
        try std.testing.expect(first[0].cache_n < prefix);
        var next: [1]Chat = undefined;
        _ = try serverUntil(&f, &disk, false, false, starts[0..1], &next);
        try std.testing.expect(next[0].cache_n >= prefix);
        try std.testing.expectEqualStrings(first[0].content, next[0].content);
        // a chat with a last system turn of its own (another start time, another folder) reads only that
        var other: [1]Chat = undefined;
        _ = try serverUntil(&f, &disk, false, false, starts[1..2], &other);
        try std.testing.expect(other[0].cache_n >= prefix and other[0].cache_n <= next[0].cache_n);
    }
}

test "warm system prompt: every new chat restores it, a restart reads it from disk, replies unchanged" {
    // a Mac's processor does not warm unless asked (warm_prompt.off), and the wait below would never end
    const was = if (std.c.getenv("ZINC_WARM")) |v| try std.testing.allocator.dupeSentinel(u8, std.mem.span(v), 0) else null;
    defer if (was) |v| {
        _ = setenv("ZINC_WARM", v, 1);
        std.testing.allocator.free(v);
    } else {
        _ = unsetenv("ZINC_WARM");
    };
    _ = setenv("ZINC_WARM", "1", 1);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.json("PUT", "/zinc/settings", "{\"thinking\":\"off\"}"); // as the chats ask
    var disk = ConvStore.init(std.testing.io, std.testing.allocator, try f.path("{s}/cache/conv", .{f.cfg.home.?}), 7, 1 << 40);
    const prefix: i64 = @intCast((try warm_prompt.ids(f.arena.allocator(), f.cfg)).len);
    try std.testing.expect(prefix > 1000); // the template's turn and the default prompt

    var cold: [3]Chat = undefined;
    _ = try serverUntil(&f, &disk, false, false, &starts, &cold); // (its stop would write the prefix)
    try std.testing.expect(cold[0].cache_n < prefix); // nothing to reuse yet

    var hot: [3]Chat = undefined;
    try std.testing.expectEqual(@as(?@import("../chats/session.zig").Session.Warmed, .prefilled), (try server(&f, &disk, true, &hot)).how);
    var again: [3]Chat = undefined;
    try std.testing.expectEqual(@as(?@import("../chats/session.zig").Session.Warmed, .disk), (try server(&f, &disk, true, &again)).how);
    for (cold, hot, again) |c, h, g| {
        for ([_]Chat{ h, g }) |x| {
            try std.testing.expect(x.cache_n >= prefix); // the warmed prefix, at least
            try std.testing.expectEqualStrings(c.content, x.content);
            try std.testing.expectEqual(c.prompt_n + c.cache_n, x.prompt_n + x.cache_n);
        }
    }
}
