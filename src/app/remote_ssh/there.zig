//! `zn over-ssh`: the end of a tunnel (tunnel.zig) at the computer that has the model. The Zinc on
//! the user's laptop starts it through ssh. It says how the server is here, starts it when it is told
//! to, and ends with its input: when the laptop's Zinc is gone, nothing of it stays.
const std = @import("std");
const Allocator = std.mem.Allocator;
const running = @import("../commands/server/running.zig");
const hc = @import("../commands/server/hclient.zig");
const autostart = @import("../commands/server/autostart.zig");
const load = @import("../commands/server/load.zig");
const friendly = @import("../setup/friendly.zig");
const text = @import("../terminal_chat/screen/text.zig");
const config = @import("../../config.zig");
const build_info = @import("build_info");

/// What a chat asks of the server, as a number. It goes up when a server that does not know the
/// new thing would do something wrong with the request; a server takes all the older ones.
pub const speaks: u32 = 1;

/// Stands before each line that is for the other end: a shell's own start can print things too.
pub const mark = "zinc-over-ssh ";

pub const State = enum { up, old, stopped, no_model, failed };

pub const Word = struct {
    zinc: []const u8 = "", // the version here
    speaks: u32 = 0,
    port: u16 = 0,
    state: State = .stopped,
    why: []const u8 = "", // of `failed`
    model: []const u8 = "", // the server's name for it
    props: []const u8 = "", // of its /props what a chat reads: over a slow line each question costs seconds
};

/// The word in a line; null: it is none.
pub fn parse(a: Allocator, line: []const u8) ?Word {
    const at = std.mem.indexOf(u8, line, mark) orelse return null;
    return std.json.parseFromSliceLeaky(Word, a, line[at + mark.len ..], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

fn say(out: *std.Io.Writer, w: Word) !void {
    try out.print(mark ++ "{f}\n", .{std.json.fmt(w, .{})});
    try out.flush();
}

fn look(a: Allocator, io: std.Io, t: running.Target, dir: []const u8) Word {
    var w: Word = .{ .zinc = build_info.version, .speaks = speaks, .port = t.port };
    const h = running.probe(a, t.port) orelse {
        w.state = if (friendly.modelPresent(io, dir)) .stopped else .no_model;
        return w;
    };
    if (h.get("model")) |m| if (m == .string) {
        w.model = m.string;
    };
    w.state = .up;
    if (hc.fetch(a, "GET", t.port, "/props", t.key, "", 5)) |r| {
        w.props = part(a, r.body) catch "";
        // A server from before the chat had tools of its own ignores "zinc_tools_only": it would add
        // its own, which work on the files here.
        if (std.mem.indexOf(u8, w.props, "\"card_ctx\"") == null) w.state = .old;
    } else |_| {}
    return w;
}

/// What Remote.read takes from /props.
fn part(a: Allocator, body: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    if (v != .object) return "";
    var o: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "model_path", "total_slots", "modalities", "default_generation_settings" }) |k| if (v.object.get(k)) |x| try o.put(a, k, x);
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
}

/// As a chat on this computer starts it (autostart.zig).
fn start(a: Allocator, io: std.Io, home: []const u8, t: running.Target, dir: []const u8, o: autostart.Opts) Word {
    var err: std.Io.Writer.Allocating = .init(a);
    var b: [256]u8 = undefined;
    var none: std.Io.Writer.Discarding = .init(&b);
    var q = o;
    var why: []const u8 = "";
    q.why = &why;
    const ok = autostart.ensureServer(io, a, home, t, dir, &none.writer, &err.writer, q) catch false;
    var w = look(a, io, t, dir);
    if (ok or w.state == .up) return w;
    w.state = .failed;
    w.why = text.utf8Clean(a, if (why.len > 0) text.completePrefix(why[0..@min(why.len, 300)]) else reason(err.written())) catch "";
    return w;
}

/// The last line that says what was wrong: what to do about it stands indented under it.
fn reason(log: []const u8) []const u8 {
    var it = std.mem.splitBackwardsScalar(u8, log, '\n');
    while (it.next()) |l| {
        const x = std.mem.trim(u8, l, " \t\r");
        if (x.len == 0 or l[0] == ' ' or std.mem.startsWith(u8, x, "zn-serve: starting")) continue;
        return text.completePrefix(x[0..@min(x.len, 200)]);
    }
    return "";
}

test "over ssh, there: why it did not start is the line above the hints" {
    try testing.expectEqualStrings("zn serve: no model", reason("zn-serve: starting zn serve\nzn serve: no model\n  zn setup    get it\n  zn doctor   check\n\n"));
    try testing.expectEqualStrings("", reason("zn-serve: starting zn serve\n  x\n"));
}

pub fn run(io: std.Io, gpa: Allocator, home: []const u8, in: *std.Io.Reader, out: *std.Io.Writer, o: autostart.Opts) !u8 {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    var begin = true;
    while (true) {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        const line = if (begin) "look" else (in.takeDelimiter('\n') catch return 0) orelse return 0;
        begin = false;
        const what = std.mem.trim(u8, line, " \r\t");
        const t = running.target(io, a, home);
        const dir = load.defaultModelDir(io, a, home) catch "";
        if (std.mem.eql(u8, what, "look")) say(out, look(a, io, t, dir)) catch return 0;
        if (std.mem.eql(u8, what, "start")) say(out, start(a, io, home, t, dir, o)) catch return 0;
    }
}

const testing = std.testing;

test "over ssh, there: how the server is, its port, and the end with the end of the input" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var f: @import("../other_ai_providers/connection/fake.zig").Fake = .{
        .a = a,
        .answers = &.{
            .{ .path = "/health", .body = "{\"engine\":\"zinc\",\"model\":\"m-1\"}", .stays = true },
            .{ .path = "/props", .body = "{\"default_generation_settings\":{\"n_ctx\":9}}" }, // an old one
            .{ .path = "/props", .body = "{\"chat_template\":\"long\",\"default_generation_settings\":{\"n_ctx\":9,\"card_ctx\":0}}" },
        },
    };
    try f.start();
    defer f.stop();
    try tmp.dir.createDirPath(io, ".zinc");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zinc/config.json", .data = try std.fmt.allocPrint(a, "{{\"port\":{d}}}", .{f.port}) });
    var in: std.Io.Reader = .fixed("what\nlook\n");
    var out: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(@as(u8, 0), try run(io, testing.allocator, home, &in, &out.writer, .{}));
    var it = std.mem.tokenizeScalar(u8, out.written(), '\n');
    const one = parse(a, it.next().?).?;
    try testing.expect(one.state == .old and one.port == f.port and one.speaks == speaks and one.zinc.len > 0);
    const two = parse(a, it.next().?).?;
    try testing.expect(two.state == .up and it.next() == null);
    try testing.expectEqualStrings("m-1", two.model);
    try testing.expectEqualStrings("{\"default_generation_settings\":{\"n_ctx\":9,\"card_ctx\":0}}", two.props);
}

test "over ssh, there: without a model it says so, and a start that fails says why" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".zinc");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zinc/config.json", .data = try std.fmt.allocPrint(a, "{{\"port\":{d}}}", .{try @import("../commands/server/serve_stop_test.zig").freePort()}) });
    var in: std.Io.Reader = .fixed("start\n");
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try run(io, testing.allocator, home, &in, &out.writer, .{ .exe_override = "/bin/false", .timeout_s = 10, .poll_ms = 20 });
    var it = std.mem.tokenizeScalar(u8, out.written(), '\n');
    try testing.expect(parse(a, it.next().?).?.state == .no_model);
    const w = parse(a, it.next().?).?;
    try testing.expect(w.state == .failed and w.why.len > 0);
}

test "over ssh, there: a word among what a shell prints, and one of a later Zinc" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expect(parse(a, "Welcome!") == null and parse(a, mark ++ "{") == null);
    const w = parse(a, "\x1b[0m" ++ mark ++ "{\"zinc\":\"9.0\",\"speaks\":7,\"port\":81,\"state\":\"up\",\"new\":[1]}").?;
    try testing.expect(w.speaks == 7 and w.port == 81 and w.state == .up);
}

test {
    // (from here they are found by their names, also when nothing else of the chat is tested)
    _ = @import("tunnel.zig");
    _ = @import("../terminal_chat/who_answers/other_pc.zig");
}
