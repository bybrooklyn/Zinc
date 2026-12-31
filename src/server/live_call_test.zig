//! The live view of a call against the parser, with the call cut at every byte.
const std = @import("std");
const testing = std.testing;
const live = @import("live_call.zig");
const loop = @import("../agent_tools/loop.zig");
const tool = @import("../agent_tools/tool.zig");
const tool_call = @import("api/formats/tool_call.zig");

var ticks: u64 = 0;
fn running() u64 {
    ticks += live.every_ms;
    return ticks;
}
fn frozen() u64 {
    return 1;
}

pub const Got = struct {
    a: std.mem.Allocator,
    events: std.ArrayList(std.json.ObjectMap) = .empty,
    fn f(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const g: *Got = @ptrCast(@alignCast(ctx));
        // every event is one JSON object
        const v = try std.json.parseFromSliceLeaky(std.json.Value, g.a, ev.zinc, .{});
        try g.events.append(g.a, v.object);
    }
    pub fn sink(g: *Got) loop.Sink {
        return .{ .ctx = g, .f = f };
    }
    fn field(g: *Got, key: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (g.events.items) |e| {
            const k = e.get("field") orelse continue;
            if (std.mem.eql(u8, k.string, key)) try out.appendSlice(g.a, e.get("delta").?.string);
        }
        return out.items;
    }
};

fn nothing(_: *const tool.Tool, _: *tool.Ctx, _: std.json.ObjectMap) anyerror!tool.Result {
    unreachable; // the live view runs nothing
}

pub fn registry(reg: *tool.Registry) !void {
    try reg.add(.{ .name = "write_file", .description = "w", .schema = "{}", .verb = "Writing", .subject = "path", .call = nothing });
}

const bodies = [_][]const u8{
    "\n<function=write_file>\n<parameter=path>\nsrc/main.rs\n</parameter>\n<parameter=content>\nfn main() {\n    println!(\"h\u{e9} \u{1f600} \\n </param\");\n}\n\n</parameter>\n</function>\n",
    "<function=write_file>\n<parameter=content>\na </parameter> b\n</parameter x\n</parameter>\n<parameter=path>\np\n</parameter>\n</function>",
    "<function=write_file><parameter=content>\none</parameter>\n<parameter=path>\ntwo</parameter></function>",
    "<function=write_file>\r\n<parameter=content>\r\nx\r\ny\r\n</parameter>\r\n<parameter=path>\r\n</parameter>\r\n</function>",
    "<function=write_file>\n<parameter=path>\n</parameter>\n<parameter=content>\n\n\n</parameter>\n</function>",
};

test "cut at every byte, the fields add up to what the parser says" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try registry(&reg);
    for (bodies) |body| {
        const want = try tool_call.check(a, std.mem.trim(u8, body, " \t\r\n"), null);
        const args = (try std.json.parseFromSliceLeaky(std.json.Value, a, want.call.arguments, .{})).object;
        for ([_]*const fn () u64{ running, frozen }) |clock| {
            // 0: one byte at a time; else two pieces, split there
            for (0..body.len + 1) |cut| {
                var got: Got = .{ .a = a };
                var w: live.Writing = .{ .a = a, .sink = got.sink(), .reg = &reg, .clock = clock };
                if (cut == 0) {
                    for (1..body.len + 1) |n| try w.feed(body[0..n]);
                } else try w.feed(body[0..cut]);
                const id = try w.done(body);
                try testing.expect(id.len > 0);
                try testing.expectEqualStrings("write_file", got.events.items[0].get("name").?.string);
                for (args.keys(), args.values()) |k, v| try testing.expectEqualStrings(v.string, try got.field(k));
                for (got.events.items) |e| try testing.expectEqualStrings(id, e.get("id").?.string);
            }
        }
    }
}

test "what is not a call of a tool here is not shown; a dropped one says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tool.Registry = .{ .gpa = testing.allocator };
    defer reg.deinit();
    try registry(&reg);
    var got: Got = .{ .a = a };
    var w: live.Writing = .{ .a = a, .sink = got.sink(), .reg = &reg };
    for ([_][]const u8{ "<function=rm>\n<parameter=path>\nx\n</parameter>\n</function>", "{\"name\":\"write_file\",\"arguments\":{}}", "plain" }) |b| {
        try w.feed(b);
        try testing.expectEqualStrings("", try w.done(b));
    }
    try testing.expectEqual(@as(usize, 0), got.events.items.len);
    try w.feed("<function=write_file>\n<parameter=content>\nab");
    try w.drop("stopped");
    try testing.expectEqualStrings("tool_drop", got.events.items[got.events.items.len - 1].get("type").?.string);
    try w.drop("twice");
    try testing.expectEqualStrings("stopped", got.events.items[got.events.items.len - 1].get("reason").?.string);
}
