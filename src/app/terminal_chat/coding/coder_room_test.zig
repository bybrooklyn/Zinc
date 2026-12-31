//! A chat near its limit: what gives way, and what stays.
pub const std = @import("std");
pub const convo = @import("../convo.zig");
const coder_test = @import("coder_test.zig");
const win = coder_test.win;
pub const testing = coder_test.testing;
pub const io = coder_test.io;
const calls = coder_test.calls;
const says = coder_test.says;
const Rig = coder_test.Rig;
const has = coder_test.has;

test "coder: a chat near its limit is cut to the user's words and the model's own account, and goes on" {
    var g: Rig = undefined;
    const account = "a.txt has two lines; line 2 is still to be changed to say 2, then run the test.";
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    try g.init(&.{ says("hello"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says(account), says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try g.c.send("never push");
    g.r.n_ctx = 1000;
    g.r.web = true; // what came in, and what was allowed, is so after it too
    g.k.always = true;
    try g.c.send("fix line two");
    try testing.expectEqual(@as(usize, 4), g.s.seen.items.len);
    try has(g.s.seen.items[2], "about to be cut");
    try has(g.s.seen.items[2], "\"tool_choice\":\"none\"");
    const last = g.s.seen.items[3];
    for ([_][]const u8{ "never push", convo.sum_mark[0..30], account, "fix line two" }) |p| try has(last, p);
    try testing.expect(std.mem.indexOf(u8, last, "two lines:") == null and std.mem.indexOf(u8, last, "about to be cut") == null);
    try testing.expect(std.mem.lastIndexOf(u8, last, "fix line two").? > std.mem.indexOf(u8, last, account).?);
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expect(m[0].words() and !m[1].words() and m[2].words());
    try has(g.out.written(), "Shortened: ");
    try testing.expect(g.r.web and g.k.web and g.k.always);
}

test "coder: room is made while the end of a job is worked on: that stays open, not what the user asked before" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    try g.init(&.{ says("it runs"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says("The build was started, and it is over; what it printed is still to be told."), says("It went well.") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("delete the logs, then start the build");
    g.r.n_ctx = 1000;
    try g.c.send("[Job 1 ended, exit 0 after 2 s: make. All it printed: read_file /tmp/job-1.txt. The end of it:\nok]\n");
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expect(m[0].aside and std.mem.eql(u8, m[0].said(), "delete the logs, then start the build"));
    try testing.expect(m[1].aside and std.mem.startsWith(u8, m[1].content, convo.sum_mark));
    try testing.expect(!m[2].aside and std.mem.startsWith(u8, m[2].content, convo.job_mark));
}

test "coder: room is made after a message was typed into the work: it stands behind the one that is worked on" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    try g.init(&.{ says("hello"), read, full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" }}), says("They greeted me; a.txt has one line, b.txt too. Both are still to be changed."), says("done") });
    defer g.deinit();
    for ([_][]const u8{ "a.txt", "b.txt" }) |n| try g.tmp.dir.writeFile(io, .{ .sub_path = n, .data = "one\n" });
    const Typed = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque) ?@import("../typing/editor.zig").Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            defer s.n += 1;
            return if (s.n == 0) .{ .shown = testing.allocator.dupe(u8, "b too") catch return null } else null;
        }
    };
    var typed: Typed = .{};
    try g.c.send("hi");
    g.c.steer = .{ .ctx = &typed, .f = Typed.f };
    g.r.n_ctx = 1000;
    try g.c.send("change a");
    const m = g.c.convo.msgs.items;
    try testing.expectEqual(@as(usize, 5), m.len);
    for ([_][]const u8{ "hi", convo.sum_mark, "change a", "b too", "done" }, [_]bool{ true, true, false, true, false }, m) |s, aside, x| {
        try testing.expect(std.mem.startsWith(u8, x.content, s));
        try testing.expectEqual(aside, x.aside);
    }
}

const too_long = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"it does not fit\"}}";

test "coder: results that do not fit give way and the tools stay, also after a refusal; /compact works then too" {
    var g: Rig = undefined;
    const two = comptime calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" } });
    const account = "Both files are lists of words, a.txt and b.txt; nothing is left to do with them.";
    try g.init(&.{ two, too_long, says("they are alike"), too_long, says(account) });
    defer g.deinit();
    const a = g.ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..1200) |i| try page.print(a, "{d}: a line with some words in it\n", .{i});
    for ([_][]const u8{ "a.txt", "b.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = page.items });
    g.r.n_ctx = 16384;
    try g.c.send("compare the two");
    const s = g.s.seen.items;
    try testing.expect(s[1].len < 16384 * 36 / 10 and s[2].len < s[1].len / 10 * 8);
    for (s[1..3]) |x| for ([_][]const u8{ "\"tools\":[", "1199: a line", "bytes are left out here" }) |p| try has(x, p);
    try testing.expectEqualStrings("they are alike", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("/compact"));
    try has(g.out.written(), "Shortened: ");
    try has(g.s.seen.items[3], "about to be cut");
}

test "coder: a subagent's long reads do not end it" {
    var g: Rig = undefined;
    const read = struct {
        fn f(comptime n: []const u8) []const u8 {
            return calls(&.{.{ "read_file", "{\\\"path\\\":\\\"" ++ n ++ ".txt\\\"}" }});
        }
    }.f;
    try g.init(&.{ comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"read them\\\"}" }}), comptime read("a"), comptime read("b"), too_long, comptime read("c"), says("nothing odd"), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..700) |i| try page.print(a, "{d}: a line with some words in it\n", .{i});
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = page.items });
    g.r.n_ctx = 16384;
    try g.c.send("look for odd things");
    try has(g.s.seen.items[6], "nothing odd");
    try has(g.s.seen.items[5], "[The rest of this old output"); // the first read
    try has(g.s.seen.items[5], "699: a line"); // the last
}

test "coder: when the server cannot make room the message still goes, and the exchange goes on" {
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }});
    const again = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"b.txt\\\"}" }});
    try g.init(&.{ full ++ comptime says("hello"), says("short"), full ++ read, "gone", full ++ again, says("done") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("one");
    g.r.n_ctx = 1000;
    try testing.expect(try g.c.line("two"));
    try testing.expectEqual(@as(usize, 6), g.s.seen.items.len);
    try has(g.s.seen.items[5], "\"two\"");
    try testing.expectEqualStrings("done", g.c.convo.last().?.content);
}

test "coder: a reply that fails after room was made leaves the message; /retry says where the old exchange is" {
    var g: Rig = undefined;
    const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
    const account = "They greeted me first, then asked for the second thing; a.txt has one line.";
    try g.init(&.{ says("hello"), full ++ comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says(account), "gone", says("fine"), says(account) });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("one");
    g.r.n_ctx = 1000;
    try testing.expect(try g.c.line("two"));
    // [one, the summary, two] is as long as [one, hello, two] was
    try testing.expectEqual(@as(usize, 3), g.c.convo.msgs.items.len);
    try testing.expectEqualStrings("two", g.c.convo.last().?.content);
    g.r.n_ctx = 65536;
    try testing.expect(try g.c.line("three") and try g.c.line("/compact") and try g.c.line("/retry"));
    try has(g.out.written(), "That message is in the summary now.");
    try testing.expectEqual(@as(usize, 6), g.s.seen.items.len); // nothing was asked again
}
