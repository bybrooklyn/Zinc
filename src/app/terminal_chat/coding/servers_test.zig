//! servers.zig through the chat's own tools: with the stand-in of lsp_test.zig, and with clangd where
//! that is installed.
const std = @import("std");
const builtin = @import("builtin");
const servers = @import("servers.zig");
const table = @import("../../../agent_tools/code_lookup/lsp_servers.zig");
const stand = @import("../../../agent_tools/code_lookup/lsp_test.zig");
const Coder = @import("coder.zig").Coder;
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Sink = @import("../turn.zig").Sink;
const which = @import("../../../agent_tools/sandbox/sandbox.zig").which;
const testing = std.testing;
const io = testing.io;

const Bench = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    k: Coder,

    fn init(b: *Bench, files: []const [2][]const u8) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        if (@import("../../../agent_tools/shell/shell.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        const a = b.ar.allocator();
        try b.tmp.dir.createDirPath(io, "p");
        for (files) |f| {
            const p = try std.fs.path.join(a, &.{ "p", f[0] });
            try b.tmp.dir.createDirPath(io, std.fs.path.dirname(p).?);
            try b.tmp.dir.writeFile(io, .{ .sub_path = p, .data = f[1] });
        }
        const top = try b.tmp.dir.realPathFileAlloc(io, ".", a);
        b.k = .{ .project = try Project.onHeap(testing.allocator, io, try std.fs.path.join(a, &.{ top, "p" })), .mode = .auto };
        b.k.cache = try std.fs.path.join(a, &.{ top, "cache" });
        b.k.tmp = try std.fs.path.join(a, &.{ top, "tmp" });
    }

    fn deinit(b: *Bench) void {
        table.stand_in = null;
        b.k.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    fn do(b: *Bench, name: []const u8, args: anytype) ![]const u8 {
        const a = b.ar.allocator();
        b.k.last = 0;
        return (try b.k.call(a, .{ .id = "1", .name = name, .args = try std.json.Stringify.valueAlloc(a, args, .{}) }, quiet)).text;
    }

    /// Its server is up and has read the project.
    fn begin(b: *Bench, new: []const u8) !void {
        _ = try b.do("write_file", .{ .path = new, .content = "int begin;\n" });
        const k = b.k.servers.live.items[0].k.?;
        for (0..2000) |_| if (!k.loaded.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }

    fn edit(b: *Bench, path: []const u8, old: []const u8, new: []const u8) ![]const u8 {
        return b.do("edit_file", .{ .path = path, .old = old, .new = new });
    }
};

const quiet: Sink = .{ .ctx = undefined, .thinking = none, .text = none, .stop = go };
fn none(_: *anyopaque, _: []const u8) anyerror!void {}
fn go(_: *anyopaque) bool {
    return false;
}

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) != null) return;
    std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
    return error.TestUnexpectedResult;
}

const shop = [_][2][]const u8{ .{ "server.py", stand.script }, .{ "shop.h", "int one();\nint two();\n" }, .{ "main.c", "#include \"shop.h\"\nint x = two();\n" } };

test "servers: a change says what it broke in another file, and a slow server says it with the next result" {
    if (which(testing.allocator, io, "python3")) |p| testing.allocator.free(p) else return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(&shop);
    defer b.deinit();
    table.stand_in = .{ .s = &stand.fake, .cmd = "exec python3 server.py" };
    try b.begin("a.c");
    const one = try b.edit("shop.h", "two();", "two(int a);");
    try has(one, "[fake finds 1 error that was not there before]\nmain.c:2:1: error: two needs a number");
    try has(try b.edit("shop.h", "one();", "one(void);"), "[fake finds nothing new. 1 error from before is still there: main.c:2]");
    try has(try b.edit("main.c", "two()", "two(1)"), "[fake finds no errors any more. No test has run]");
    try has(try b.do("read_file", .{ .path = "main.c" }), "two(1)");
    // plan mode has none
    b.k.planning = true;
    try testing.expect(!servers.on(&b.k));
    b.k.planning = false;
    // one that takes longer than anybody waits
    b.k.servers.deinit(testing.allocator);
    table.stand_in = .{ .s = &stand.fake, .cmd = "exec python3 server.py slow" };
    try b.begin("b.c");
    const t0 = @import("../../../agent_tools/shell/shell.zig").ms(io);
    const two = try b.edit("main.c", "two(1);", "two(1); // bad one");
    try testing.expect(@import("../../../agent_tools/shell/shell.zig").ms(io) - t0 < 3500);
    try testing.expect(std.mem.indexOf(u8, two, "[fake finds") == null);
    const k = b.k.servers.live.items[0].k.?;
    for (0..1500) |_| if (!k.waiting()) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    try has(try b.do("read_file", .{ .path = "shop.h" }), "[fake finds 1 error that was not there before your last change]\nmain.c:2:20: error: this is bad one");
}

test "servers: one that falls over starts once more, and then the change goes on without" {
    if (which(testing.allocator, io, "python3")) |p| testing.allocator.free(p) else return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(&shop);
    defer b.deinit();
    table.stand_in = .{ .s = &stand.fake, .cmd = "exec python3 server.py crash" };
    for ([_][]const u8{ "one", "two", "three", "four" }, [_][]const u8{ "two", "three", "four", "five" }, 0..) |x, y, i| {
        if (i == 0) try b.tmp.dir.writeFile(io, .{ .sub_path = "p/n.c", .data = "int one;\n" });
        try has(try b.edit("n.c", x, y), "Changed n.c");
        const l = &b.k.servers.live.items[0];
        if (l.k) |k| for (0..500) |_| if (!k.done.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    const l = b.k.servers.live.items[0];
    try testing.expect(l.k == null and l.fell == 2 and l.said);
    try testing.expectEqualStrings("it ended by itself (exit 3): no such toolchain", l.no);
}

test "servers: with clangd a header's change is told where it breaks" {
    const s = &table.all[1];
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const cmd = try table.command(ar.allocator(), io, s) orelse return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(&.{
        .{ "compile_flags.txt", "-std=c17\n" },
        .{ "till.h", "int total(void);\n" },
        .{ "main.c", "#include \"till.h\"\nint main(void) { return total(); }\n" },
    });
    defer b.deinit();
    table.stand_in = .{ .s = s, .cmd = cmd };
    const r = try b.edit("till.h", "total(void)", "total(int least)");
    if (std.mem.indexOf(u8, r, "[clangd") == null) { // a cold start can take longer than the change waits
        const k = b.k.servers.live.items[0].k.?;
        for (0..2000) |_| if (!k.waiting()) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        try has(try b.do("read_file", .{ .path = "till.h" }), "main.c:2:");
    } else try has(r, "[clangd finds 1 error that was not there before]\nmain.c:2:");
    // the check of this one file is not needed any more
    try has(try b.edit("main.c", "total()", "total(3)"), "[clangd finds no errors any more. No test has run]");
    try has(try b.edit("main.c", "return total(3);", "return totl(3);"), "totl");
}

test "servers: the tool by name, and a rename that /undo takes back" {
    if (which(testing.allocator, io, "python3")) |p| testing.allocator.free(p) else return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(&(shop ++ [_][2][]const u8{.{ "x.h", "int fixed();\n" }}));
    defer b.deinit();
    const a = b.ar.allocator();
    table.stand_in = .{ .s = &stand.fake, .cmd = "exec python3 server.py" };
    try testing.expect(try servers.offered(&b.k, a));
    try has(try b.do("symbol", .{ .do = "references", .name = "two" }), "2 lines in 2 files\nmain.c:2: int x = two();");
    try has(try b.do("symbol", .{ .do = "symbols", .path = "./shop.h" }), "2-2 function two");
    b.k.project.undo.base = try std.fs.path.join(a, &.{ std.fs.path.dirname(b.k.cache.?).?, "undo" });
    const r = try b.do("symbol", .{ .do = "rename", .name = "two", .to = "three" });
    try has(r, "Renamed two to three in 2 files: main.c shop.h");
    try has(try b.do("read_file", .{ .path = "main.c" }), "int x = three();");
    _ = try b.k.project.takeBack(a, 0);
    try has(try b.do("read_file", .{ .path = "main.c" }), "int x = two();");
    const Q = struct { do: []const u8, name: []const u8, path: []const u8, to: []const u8 };
    for ([_]struct { Q, []const u8 }{
        .{ .{ .do = "rename", .name = "fixed", .path = "", .to = "x" }, "Cannot rename: it is fixed" },
        .{ .{ .do = "rename", .name = "two", .path = "", .to = "a b" }, "is no name" },
        .{ .{ .do = "hover", .name = "two", .path = "../x.c", .to = "" }, "not in the project" },
        .{ .{ .do = "hover", .name = "two", .path = "no.c", .to = "" }, "there is no file no.c" },
        .{ .{ .do = "hover", .name = "two", .path = "server.py", .to = "" }, "use search" },
        .{ .{ .do = "look", .name = "two", .path = "", .to = "" }, "do is definition" },
    }) |t| try has(try b.do("symbol", t[0]), t[1]);
}
