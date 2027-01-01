//! "Web search" in /config as a user goes through it, and a search that a paid engine answers.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const Two = @import("../who_answers/who_test.zig").Two;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const says = rig.says;
const set = @import("search_set.zig");

const json = "application/json";
const found = "{\"organic\":[{\"title\":\"Zig 0.17.1\",\"link\":\"https://ziglang.org/news/\",\"snippet\":\"It is out.\"}],\"credits\":1}";
const no_key = "{\"message\":\"Unauthorized.\",\"statusCode\":403}";
const blocked = "{\"results\":[],\"unresponsive_engines\":[[\"google cse\",\"Suspended: CAPTCHA\"]]}";

fn file(s: *Two) ![]const u8 {
    const a = s.g.ar.allocator();
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/search.json", .{s.w.data}), a, .limited(1 << 16)) catch "";
}

test "web search in /config: a key is tried with one search, kept in the keyring's place, and shows nowhere" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .path = "/serper", .status = "403 Forbidden", .kind = json, .body = no_key },
        .{ .path = "/serper", .kind = json, .body = found },
        .{ .path = "/search", .kind = json, .body = blocked },
    });
    defer s.deinit();
    set.home = s.f.url("/serper");
    defer set.home = "";
    const a = s.g.ar.allocator();
    try t.expectEqualStrings("DuckDuckGo, free", try set.short(a, &s.w));
    const show = s.g.c.disp.panel.?;
    s.press = &.{ "2\r", "\x1b[200~WRONG-11\x1b[201~\r", "\x1b[200~SECRET-77\x1b[201~\r" };
    try set.run(&s.g.c, &s.w, show);
    try has(s.asked.items, "2,500 searches are free, then 0.1 cent each, in packs from $50.");
    try has(s.asked.items, "Serper does not take that key.");
    try has(s.f.seen.items[1].head, "SECRET-77");
    try has(s.g.out.written(), "Serper is set up. Its key is in ");
    try has(s.g.out.written(), "Zinc searches with Serper, then DuckDuckGo now.");
    try t.expectEqualStrings("Serper", try set.short(a, &s.w));
    try t.expectEqualStrings("SECRET-77", s.w.keys.get(a, "search.serper").?);
    try t.expectApproxEqAbs(@as(f64, 0.001), s.w.spent(), 1e-9); // the search that tried it
    for ([_][]const u8{ s.g.out.written(), s.asked.items, try file(&s), try s.g.c.convo.toJson(a) }) |x| try t.expect(std.mem.indexOf(u8, x, "SECRET") == null);

    // her own goes before it, also when the engines behind it are blocked at the moment
    s.asked.clearRetainingCapacity();
    const url = s.f.url("");
    s.press = &.{ "2\r", try std.mem.concat(a, u8, &.{ url[7..], "/\r" }) };
    try set.run(&s.g.c, &s.w, show);
    try has(s.asked.items, "$0.001 this month.");
    try t.expectEqualStrings("Your SearXNG, then Serper", try set.short(a, &s.w));
    try has(try file(&s), try std.mem.concat(a, u8, &.{ "\"url\": \"", url, "\"" }));

    // and the paid one goes, with its key
    s.press = &.{ "2\r", "2\r" };
    try set.run(&s.g.c, &s.w, show);
    try has(s.g.out.written(), "Serper is removed. Zinc searches with your SearXNG, then DuckDuckGo now.");
    try t.expect(s.w.keys.get(a, "search.serper") == null and std.mem.indexOf(u8, try file(&s), "serper") == null);
    try t.expectEqual(@as(usize, 3), s.f.seen.items.len);

    // a file that somebody broke by hand is not written over
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/search.json", .{s.w.data}), .data = "{\"backends\":" });
    try t.expectEqualStrings("search.json cannot be read", try set.short(a, &s.w));
    try set.run(&s.g.c, &s.w, show);
    try has(s.g.out.written(), "cannot be read, so Zinc does not write into it.");
    try t.expectEqualStrings("{\"backends\":", try file(&s));
}

test "a provider's model that searches: the paid engine after the user's own, in the chat's cost; a key that is refused is said once" {
    if (win) return error.SkipZigTest;
    const look = comptime rig.calls(&.{.{ "web_search", "{\\\"query\\\":\\\"zig release\\\"}" }});
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .path = "/chat/completions", .body = look },
        .{ .path = "/chat/completions", .body = comptime says("It is out.") },
        .{ .path = "/chat/completions", .body = look },
        .{ .path = "/chat/completions", .body = comptime says("Nothing.") },
        .{ .path = "/search", .kind = json, .body = blocked, .stays = true },
        .{ .path = "/serper", .kind = json, .body = found },
        .{ .path = "/serper", .status = "403 Forbidden", .kind = json, .body = no_key, .stays = true },
    });
    defer s.deinit();
    set.home = s.f.url("/serper");
    defer set.home = "";
    const a = s.g.ar.allocator();
    const p = try std.fmt.allocPrint(a, "{s}/search.json", .{s.w.data});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = try std.fmt.allocPrint(a, "{{\"backends\":[{{\"backend\":\"searxng\",\"url\":\"{s}\"}},{{\"backend\":\"serper\",\"url\":\"{s}\"}}]}}", .{ s.f.url(""), set.home }) });
    _ = try s.w.keys.put(a, "search.serper", "SECRET-77");
    try s.connect();
    try t.expect(try s.g.c.line("/model big"));
    try s.g.c.send("is it out?");
    try has(s.g.out.written(), "It is out.");
    const msgs = s.g.c.convo.msgs.items;
    try has(msgs[msgs.len - 2].content, "[1] Zig 0.17.1\nhttps://ziglang.org/news/");
    try has(msgs[msgs.len - 2].content, "SearXNG failed (EnginesBlocked); these are from Serper");
    try t.expectApproxEqAbs(@as(f64, 0.001), s.w.spent(), 1e-6);
    const spent = @import("../who_answers/spend.zig");
    try t.expectApproxEqAbs(@as(f64, 0.001), spent.of(spent.month(a, io, s.w.data, spent.today()), "serper", spent.today()).today, 1e-9);
    try t.expect(std.mem.indexOf(u8, s.g.out.written(), "/config, Web search") == null);
    try s.g.c.send("and now?");
    try has(s.g.out.written(), "Serper does not take its key, so it did not search. /config, Web search, puts that right.");
}

test "Zinc's own model: what its server's search cost comes into the chat, and what is wrong with the key is said" {
    if (win) return error.SkipZigTest;
    const paid = "event: zinc\ndata: {\"type\":\"paid\",\"by\":\"serpex\",\"dollars\":0.0008,\"trouble\":\"Serper has no credit left\"}\n\n";
    var s: Two = undefined;
    try s.init(&.{comptime paid ++ says("Done.")}, &.{});
    defer s.deinit();
    try s.g.c.send("look it up");
    try has(s.g.out.written(), "Done.");
    try t.expectApproxEqAbs(@as(f64, 0.0008), s.w.spent(), 1e-9);
    try has(s.g.out.written(), "Serper has no credit left, so it did not search.");
}
