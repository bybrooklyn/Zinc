//! web_search and fetch_url in this process. Beside Zinc's own model they run on its server;
//! a provider's model has no such server, so the terminal does it with the same code and the
//! same settings (search.json). MCP servers stay with Zinc's server.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tools = @import("../../../agent_tools/tools.zig");
const webtools = tools.webtools;
const hosts = @import("../../../agent_tools/permissions/hosts.zig");
const convo = @import("../convo.zig");
const Chat = @import("../repl.zig").Chat;
const Result = tools.tool.Result;
const Coder = @import("coder.zig").Coder;
const Who = @import("../who_answers/who.zig").Who;
const turn = @import("../turn.zig");
const page = @import("tools.zig").page;
const Pages = @import("pages.zig").Pages;
const side_web = @import("../permissions/side_web.zig");

const names = [_][]const u8{ "web_search", "fetch_url" };

const here = "here"; // this chat's name in hosts.zig: the terminal has one at a time
const most_hits = 20; // of one search, at least as many as there can be

/// Another chat begins: what the user allowed in the last one is over.
pub fn forget() void {
    hosts.forget(here);
}

/// Whether text that is neither the user's nor the project's is in the chat, or a private file
/// of theirs: from the web, from somebody's tool, or printed by a command of their own.
pub fn foreign(c: *const Chat) bool {
    if (c.eng != .remote) return false;
    if (c.eng.remote.web or (if (c.coder) |k| k.web or k.private else false)) return true;
    for (c.convo.msgs.items) |*m| if (std.mem.startsWith(u8, m.content, convo.ran_mark)) return true;
    return false;
}

/// Anthropic's own search found these (providers/searches.zig): they may be opened, as what Zinc's found.
pub fn took(gpa: Allocator, searched: []const u8) void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    for (@import("../../other_ai_providers/formats/searches.zig").read(ar.allocator(), searched)) |x| for (x.s) |p| hosts.found(here, p.u);
}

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

/// `r`, numbered from 1, with its pages from `base` on: what numbering it from there gives.
fn numbered(a: Allocator, r: Result, base: usize) !Result {
    var from: tools.tool.Cites = .{ .base = base };
    return tools.tool.intoTurn(&from, a, r);
}

pub const Web = struct {
    sources: usize = 0, // the numbers given out so far
    pages: Pages, // and which pages they are

    pub fn tool(w: *Web, who: *Who, k: *Coder, a: Allocator, name: []const u8, o: std.json.ObjectMap, sink: turn.Sink) !?Result {
        const search = std.mem.eql(u8, name, names[0]);
        if (!search and !std.mem.eql(u8, name, names[1])) return null;
        const what = tools.tool.str(o, if (search) "query" else "url") orelse return Result{ .ok = false, .text = if (search) "query is missing" else "url is missing", .summary = "Looked for nothing" };
        const short = if (search) what else page(a, try std.json.Stringify.valueAlloc(a, .{ .url = what }, .{})) orelse what;
        var args = o;
        // (auto mode: only an address that looks like it carries a login is asked about)
        const strange = (k.web or k.private) and !@import("../permissions/quiet.zig").on(k, sink);
        if (!search) switch (try hosts.weigh(a, what, .{ .chat = here, .foreign = strange, .said = try said(k, a) })) {
            .open => |u| if (!std.mem.eql(u8, u, what)) { // as the page wrote it that gave it
                args = try o.clone(a);
                try args.put(a, "url", .{ .string = u });
            },
            // (`always` is not shown for a page: a yes holds for its host as it is)
            .ask => switch (try k.question(a, "fetch_url", .{ .url = what, .always = "its host" }, sink)) {
                .no => |words| return Result{ .ok = false, .text = words orelse "Not opened: the user has not allowed this address. Do without it, or say why you need it.", .summary = try std.fmt.allocPrint(a, "Did not open {s}", .{short}) },
                else => hosts.note(here, what, .allowed),
            },
        };
        var ks = who.keys;
        ks.stop = .{ .ctx = sink.ctx, .f = sink.stop };
        const cfg: tools.engines.Config = .{ .file = try std.fmt.allocPrint(a, "{s}/search.json", .{who.data}), .keys = ks.forSearch() };
        if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (search) "Searching the web for " else "Reading ", short }));
        const env: tools.tool.Env = .{ .io = who.io, .search = cfg, .web = @import("../slash_commands/search_set.zig").options(.{ .ctx = sink.ctx, .f = sink.stop }) };
        // (while it waits others may ask for numbers, too)
        // (beside others of the same reply it numbers from 1, and takes its numbers when its turn comes)
        const beside = side_web.beside();
        const first = if (beside) 1 else (if (sink.apart != null) @atomicRmw(usize, &w.sources, .Add, if (search) most_hits else 1, .monotonic) else @atomicLoad(usize, &w.sources, .monotonic)) + 1;
        var ctx: tools.tool.Ctx = .{ .arena = a, .env = &env, .conversation = "", .first_source = first };
        const none: tools.tool.Tool = .{ .name = name, .description = "", .schema = "", .call = undefined };
        if (sink.apart) |f| f(sink.ctx, true);
        var r = (if (search) webtools.webSearch(&none, &ctx, args) else webtools.fetchUrl(&none, &ctx, args)) catch |e| Result{ .ok = false, .text = if (sink.stop(sink.ctx)) "Not finished: the user broke in." else try std.fmt.allocPrint(a, "It did not work: {s}.", .{@errorName(e)}) };
        if (sink.apart) |f| f(sink.ctx, false);
        if (beside) r = try numbered(a, r, @atomicLoad(usize, &w.sources, .monotonic) + 1);
        for (r.sources) |x| {
            _ = @atomicRmw(usize, &w.sources, .Max, x.n, .monotonic); // (a subagent's reply counts on it meanwhile)
            try w.pages.put(x.n, x.title, x.url);
            if (search) hosts.found(here, x.url) else if (r.ok) if (k.pages) |p| try p.opened(x.title, x.url);
        }
        if (!search) {
            hosts.visited(here, what);
            hosts.offer(here, r.links);
        }
        if (search) who.searched(r.by, r.dollars, r.trouble);
        k.web = true;
        r.summary = if (search) try std.fmt.allocPrint(a, "Searched the web for {s}", .{short}) else try std.fmt.allocPrint(a, "{s} {s}", .{ if (r.ok) "Read" else "Could not read", short });
        r.preview = "";
        return r;
    }

    /// The user's own messages, without what they pasted.
    fn said(k: *Coder, a: Allocator) ![]const []const u8 {
        const c = k.chat orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (c.convo.msgs.items) |*m| if (m.words()) try out.append(a, try c.pasted.without(a, m.said()));
        return out.items;
    }
};

test "web here: the tools are the server's own, in one list's form" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), try std.mem.concat(ar.allocator(), u8, &.{ "[", try json(ar.allocator()), "]" }), .{});
    try std.testing.expectEqual(@as(usize, 2), v.array.items.len);
    try std.testing.expectEqualStrings("fetch_url", v.array.items[1].object.get("function").?.object.get("name").?.string);
}

test "web here: a search that ran beside others gets the numbers it would have had alone" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const r = try numbered(ar.allocator(), .{ .ok = true, .text = "[1] One\nsee [2] there\n[2] Two", .summary = "", .sources = &.{ .{ .n = 1, .title = "One", .url = "https://a.example/" }, .{ .n = 2, .title = "Two", .url = "https://b.example/" } } }, 7);
    try std.testing.expectEqualStrings("[7] One\nsee [2] there\n[8] Two", r.text);
    try std.testing.expectEqual(@as(usize, 8), r.sources[1].n);
}

