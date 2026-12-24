//! web_search and fetch_url in this process. Beside Zinc's own model they run on its server;
//! a provider's model has no such server, so the terminal does it with the same code and the
//! same settings (search.json). MCP servers stay with Zinc's server.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tools = @import("../../tools/tools.zig");
const webtools = tools.webtools;
const url_out = @import("../../tools/url_out.zig");
const Result = tools.tool.Result;
const Coder = @import("coder.zig").Coder;
const Who = @import("who.zig").Who;
const turn = @import("turn.zig");
const page = @import("tools.zig").page;

const names = [_][]const u8{ "web_search", "fetch_url" };

/// Both, as they stand in a request.
pub fn json(a: Allocator) ![]const u8 {
    const T = struct { type: []const u8 = "function", function: struct { name: []const u8, description: []const u8, parameters: std.json.Value } };
    var out: std.ArrayList(u8) = .empty;
    for (names, [_][]const u8{ webtools.search_description, webtools.fetch_description }, [_][]const u8{ webtools.search_schema, webtools.fetch_schema }) |n, d, s| {
        if (out.items.len > 0) try out.append(a, ',');
        const t: T = .{ .function = .{ .name = n, .description = d, .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, s, .{}) } };
        try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, t, .{}));
    }
    return out.items;
}

pub const Web = struct {
    cfg: ?tools.engines.Config = null, // read when it is first needed
    sources: usize = 0, // the numbers given out so far

    pub fn tool(w: *Web, who: *Who, k: *Coder, a: Allocator, name: []const u8, o: std.json.ObjectMap, sink: turn.Sink) !?Result {
        const search = std.mem.eql(u8, name, names[0]);
        if (!search and !std.mem.eql(u8, name, names[1])) return null;
        const what = tools.tool.str(o, if (search) "query" else "url") orelse return Result{ .ok = false, .text = if (search) "query is missing" else "url is missing", .summary = "Looked for nothing" };
        const short = if (search) what else page(a, try std.json.Stringify.valueAlloc(a, .{ .url = what }, .{})) orelse what;
        // an address that could carry something out, and that nobody but the model has named
        if (!search and url_out.carries(what) and !named(k, what)) {
            const why = "It is long or holds something like a key, and it stands nowhere in this chat.";
            switch (try k.question(a, "fetch_url", .{ .url = what, .why = why, .always = "" }, sink)) {
                .no => |words| return Result{ .ok = false, .text = words orelse "Not opened: the user did not allow this address.", .summary = try std.fmt.allocPrint(a, "Did not open {s}", .{short}) },
                else => {},
            }
        }
        if (w.cfg == null) w.cfg = tools.engines.load(who.ar.allocator(), who.io, try std.fmt.allocPrint(a, "{s}/search.json", .{who.data}));
        if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (search) "Searching the web for " else "Reading ", short }));
        const env: tools.tool.Env = .{ .io = who.io, .search = w.cfg.? };
        var ctx: tools.tool.Ctx = .{ .arena = a, .env = &env, .conversation = "", .first_source = w.sources + 1 };
        const none: tools.tool.Tool = .{ .name = name, .description = "", .schema = "", .call = undefined };
        var r = (if (search) webtools.webSearch(&none, &ctx, o) else webtools.fetchUrl(&none, &ctx, o)) catch |e| Result{ .ok = false, .text = try std.fmt.allocPrint(a, "It did not work: {s}.", .{@errorName(e)}) };
        for (r.sources) |x| w.sources = @max(w.sources, x.n);
        k.web = true;
        r.summary = if (search) try std.fmt.allocPrint(a, "Searched the web for {s}", .{short}) else try std.fmt.allocPrint(a, "{s} {s}", .{ if (r.ok) "Read" else "Could not read", short });
        r.preview = "";
        return r;
    }

    fn named(k: *Coder, url: []const u8) bool {
        const c = k.chat orelse return false;
        for (c.convo.msgs.items) |*m| if (m.role != .assistant and std.mem.indexOf(u8, m.content, url) != null) return true;
        return false;
    }
};

test "web here: the tools are the server's own, in one list's form" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), try std.mem.concat(ar.allocator(), u8, &.{ "[", try json(ar.allocator()), "]" }), .{});
    try std.testing.expectEqual(@as(usize, 2), v.array.items.len);
    try std.testing.expectEqualStrings("fetch_url", v.array.items[1].object.get("function").?.object.get("name").?.string);
}
