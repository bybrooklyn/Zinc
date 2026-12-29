//! What Anthropic's own search did inside of a reply: each search is a step on the screen, its
//! pages have numbers as those of Zinc's search, and what Claude has from a page says which one.
const std = @import("std");
const got = @import("got.zig");
const Got = got.Got;
const Convo = @import("../../terminal_chat/convo.zig").Convo;
const Sink = @import("../../terminal_chat/turn.zig").Sink;
const text = @import("../../terminal_chat/screen/text.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// A page: its number, title and address.
pub const Page = struct { n: usize = 0, t: []const u8 = "", u: []const u8 = "" };

/// One step, as convo.Msg.searched keeps it.
pub const One = struct {
    id: []const u8 = "", // as long as its result is not there: that can come with the next reply
    q: []const u8 = "",
    ran: bool = false, // `q` was a command on Anthropic's computer
    at: usize = 0, // where in the answer it stands
    ms: i64 = 0,
    no: []const u8 = "", // why it failed
    s: []const Page = &.{},

    pub fn line(x: *const One, a: Allocator) ![]const u8 {
        if (x.no.len > 0) return std.fmt.allocPrint(a, "Could not {s}: {s}", .{ if (x.ran) "run a script at Anthropic" else "search the web", x.no });
        return std.mem.concat(a, u8, &.{ if (x.ran) "Ran on Anthropic's computer, not here: " else "Searched the web for ", x.q });
    }

    /// The call it was, for a list of steps.
    pub fn name(x: *const One) []const u8 {
        return if (x.ran) "anthropic_code" else "web_search";
    }

    pub fn args(x: *const One, a: Allocator) !std.json.Value {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, if (x.ran) "command" else "query", .{ .string = x.q });
        return .{ .object = o };
    }

    /// All of it: the pages, as Zinc's search lists them.
    pub fn whole(x: *const One, a: Allocator) ![]const u8 {
        if (x.no.len > 0) return x.no;
        if (x.s.len == 0) return if (x.ran) "It ran on Anthropic's computer. Nothing here was changed." else "Nothing was found.";
        var out: std.Io.Writer.Allocating = .init(a);
        for (x.s, 0..) |p, i| try out.writer.print("{s}[{d}] {s}\n{s}", .{ if (i > 0) "\n\n" else "", p.n, p.t, p.u });
        return out.written();
    }

    pub fn show(x: *const One, a: Allocator, sink: Sink) !void {
        const call = try std.json.Stringify.valueAlloc(a, .{ .name = x.name(), .arguments = try x.args(a) }, .{});
        if (sink.tool) |f| try f(sink.ctx, call, try x.line(a), x.no, x.no.len == 0, x.ms);
        if (sink.tool_all) |f| try f(sink.ctx, try x.whole(a));
    }
};

pub fn read(a: Allocator, json: []const u8) []const One {
    if (json.len == 0) return &.{};
    return std.json.parseFromSliceLeaky([]const One, a, json, .{ .ignore_unknown_fields = true }) catch &.{};
}

pub const Searches = struct {
    convo: ?*const Convo = null, // what was found before keeps its numbers
    count: ?*usize = null, // the chat's numbers given out so far; several subagents count on it at once
    io: ?std.Io = null,
    list: std.ArrayList(One) = .empty,
    began: std.ArrayList(i64) = .empty, // when, one for each of the list
    cited: std.ArrayList(Page) = .empty, // in this reply, each once
    old: ?[]const One = null, // of the replies before
    written: usize = 0, // bytes that Claude wrote for these tools: tokens that nobody sees

    fn now(s: *const Searches) i64 {
        return if (s.io) |io| @import("../connection/wire.zig").ms(io) else 0;
    }

    /// Claude writes a call: some lines of code take seconds.
    pub fn starts(_: *const Searches, g: *Got, name: []const u8) !void {
        const f = g.sink.tool_start orelse return;
        try f(g.sink.ctx, if (eql(u8, name, "web_search") or eql(u8, name, "code_execution")) "Searching the web" else "Working on Anthropic's computer");
    }

    /// It is written: `in` are its arguments.
    pub fn begins(s: *Searches, g: *Got, name: []const u8, id: []const u8, in: []const u8) !void {
        const o = got.parse(g.a, in) orelse got.Obj.empty;
        const start = g.sink.tool_start;
        if (eql(u8, name, "code_execution")) { // it searches from there, or sorts what is there already
            const code = got.str(o, "code");
            if (start) |f| try f(g.sink.ctx, if (std.mem.indexOf(u8, code, "web_search(") != null) "Searching the web" else "Sorting what was found");
            return;
        }
        var x: One = .{ .id = try g.a.dupe(u8, id), .at = g.text.items.len, .ran = !eql(u8, name, "web_search") };
        // (beside a call of Zinc's Claude puts it one level deeper at times)
        const q = if (!x.ran) (if (got.str(o, "query").len > 0) got.str(o, "query") else if (got.obj(o, "params")) |p| got.str(p, "query") else "") else if (got.str(o, "path").len > 0) got.str(o, "path") else got.str(o, "command");
        x.q = try flat(g.a, q, 300);
        try s.list.append(g.a, x);
        try s.began.append(g.a, s.now());
        if (start) |f| try f(g.sink.ctx, if (x.ran) return else try std.mem.concat(g.a, u8, &.{ "Searching the web for ", x.q }));
    }

    /// What came of the call `id`.
    pub fn ends(s: *Searches, g: *Got, id: []const u8, c: std.json.Value) !void {
        const i = for (s.list.items, 0..) |x, i| {
            if (x.id.len > 0 and eql(u8, x.id, id)) break i;
        } else blk: { // it was called in the reply before
            const b = for (s.earlier(g.a)) |x| {
                if (x.id.len > 0 and eql(u8, x.id, id)) break x;
            } else return;
            try s.list.append(g.a, .{ .q = b.q, .ran = b.ran, .at = g.text.items.len });
            try s.began.append(g.a, s.now());
            break :blk s.list.items.len - 1;
        };
        const x = &s.list.items[i];
        x.id = "";
        x.ms = @max(0, s.now() - s.began.items[i]);
        if (c == .object) {
            const e = got.str(c.object, "error_code");
            const failed = e.len > 0 or (got.int(c.object, "return_code") orelse 0) != 0;
            if (failed) x.no = try g.a.dupe(u8, why(e));
        } else if (c == .array) {
            var l: std.ArrayList(Page) = .empty;
            for (c.array.items) |r| if (r == .object and got.str(r.object, "url").len > 0) {
                try l.append(g.a, try s.page(g.a, r.object));
            };
            x.s = l.items;
        }
        try x.show(g.a, g.sink);
    }

    fn why(e: []const u8) []const u8 {
        const all = [_][2][]const u8{
            .{ "too_many_requests", "Anthropic allows no more searches right now" }, .{ "unavailable", "Anthropic's search does not answer" },
            .{ "max_uses_exceeded", "it has searched often enough for one answer" }, .{ "invalid_tool_input", "Claude wrote the search in a wrong form" },
            .{ "query_too_long", "the search was too long" },                        .{ "", "it ended with an error" },
        };
        for (all) |x| if (eql(u8, x[0], e)) return x[1];
        return e;
    }

    fn earlier(s: *Searches, a: Allocator) []const One {
        if (s.old == null) {
            var l: std.ArrayList(One) = .empty;
            if (s.convo) |c| for (c.msgs.items) |*m| l.appendSlice(a, read(a, m.searched)) catch {};
            s.old = l.items;
        }
        return s.old.?;
    }

    /// A page has one number in its conversation.
    fn page(s: *Searches, a: Allocator, o: got.Obj) !Page {
        const url = try flat(a, got.str(o, "url"), 2000);
        for ([_][]const One{ s.list.items, s.earlier(a) }) |l| for (l) |x| for (x.s) |p| if (eql(u8, p.u, url)) return p;
        for (s.cited.items) |p| if (eql(u8, p.u, url)) return p;
        const n = if (s.count) |k| @atomicRmw(usize, k, .Add, 1, .monotonic) + 1 else blk: {
            var most: usize = 0;
            for (s.list.items) |x| for (x.s) |p| {
                most = @max(most, p.n);
            };
            break :blk most + 1;
        };
        const t = try flat(a, got.str(o, "title"), 160);
        return .{ .n = n, .t = if (t.len > 0) t else url, .u = url };
    }

    /// The words that just ended are from these pages.
    pub fn cites(s: *Searches, g: *Got, from: []const std.json.Value) !void {
        var here: std.ArrayList(usize) = .empty;
        var out: std.Io.Writer.Allocating = .init(g.a);
        for (from) |v| {
            if (v != .object or got.str(v.object, "url").len == 0) continue;
            const p = try s.page(g.a, v.object);
            if (std.mem.indexOfScalar(usize, here.items, p.n) != null) continue;
            try here.append(g.a, p.n);
            try out.writer.print("{s}[{d}]", .{ if (here.items.len == 1) " " else "", p.n });
            for (s.cited.items) |x| {
                if (x.n == p.n) break;
            } else try s.cited.append(g.a, p);
        }
        try g.say(out.written());
    }

    /// Under an answer that has such numbers: what they stand for.
    pub fn close(s: *Searches, g: *Got) !void {
        if (s.cited.items.len > 0) try g.say(try sources(g.a, s.cited.items));
    }

    pub fn json(s: *const Searches, gpa: Allocator) ![]u8 {
        if (s.list.items.len == 0) return gpa.dupe(u8, "");
        return std.json.Stringify.valueAlloc(gpa, s.list.items, .{});
    }
};

pub const head = "\n\nSources:";

pub fn sources(a: Allocator, l: []const Page) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(head ++ "\n");
    for (l) |p| {
        try w.print("\n- [{d}] [", .{p.n});
        for (p.t) |c| try w.writeByte(switch (c) {
            '[' => '(',
            ']' => ')',
            '`', '*' => ' ',
            else => c,
        });
        try w.print("]({s})", .{try address(a, p.u)});
    }
    return out.written();
}

/// As it can stand in a link.
pub fn address(a: Allocator, u: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, u, "(", "%28"), ")", "%29");
}

/// One line of at most `n` bytes: whoever has a page writes its title.
fn flat(a: Allocator, s: []const u8, n: usize) ![]const u8 {
    const b = try a.dupe(u8, text.completePrefix(s[0..@min(s.len, n)]));
    for (b) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = ' ';
    };
    return std.mem.trim(u8, b, " ");
}
