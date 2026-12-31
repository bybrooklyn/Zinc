//! advice: Zinc's model asks a bigger one when it is stuck. It says the problem in its own
//! words and picks the pieces of code; the other sees nothing else, has no tools, and answers
//! once. Whether it may is the user's to say, one time (who.zig, `may`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const tool = @import("../../../agent_tools/tool.zig");
const Result = tool.Result;
const Coder = @import("../coding/coder.zig").Coder;
const who_zig = @import("../who_answers/who.zig");
const Who = who_zig.Who;
const turn = @import("../turn.zig");
const Convo = @import("../convo.zig").Convo;
const conn = @import("../../other_ai_providers/connection/conn.zig");
const hold = @import("../../other_ai_providers/keep_private/hold.zig");
const quiet = @import("../../other_ai_providers/formats/got.zig").quiet;

pub const name = "advice";
const max_code = 48 << 10;

pub fn json(a: Allocator, model: []const u8) ![]const u8 {
    const about = try std.fmt.allocPrint(a, "Ask a bigger model ({s}) for advice. For when you are stuck: the same thing failed twice, or you do not see the cause. Not for what a look at the code, a test or a search would tell: it costs the user money. It sees nothing of this chat and cannot open files. It can be wrong: check what it says.", .{model});
    return std.json.Stringify.valueAlloc(a, .{ .type = "function", .function = .{ .name = name, .description = about, .parameters = .{
        .type = "object",
        .properties = .{
            .problem = .{ .type = "string", .description = "a few sentences: what should happen, what happens instead with the exact error, what you tried, and your question" },
            .code = .{ .type = "array", .items = .{ .type = "string" }, .description = "the pieces of code it needs, as few as will do: [\"src/a.zig:40-120\"]" },
        },
        .required = .{"problem"},
    } } }, .{});
}

const system =
    \\You advise a smaller model that works as a coding agent in a user's project and is stuck. You see only what it tells you here. Say what is most likely wrong and what to do about it, the most likely first, with exact names, lines and code where that helps, in at most 400 words. Where you are not sure, say what to look at to find out. No greeting, no praise.
;

pub fn run(w: *Who, k: *Coder, a: Allocator, o: std.json.ObjectMap, sink: turn.Sink) !Result {
    const c = w.helper() orelse return no("No other model is connected.");
    const problem = std.mem.trim(u8, tool.str(o, "problem") orelse "", " \r\n\t");
    if (problem.len == 0) return no("problem is missing: say in a few sentences what is wrong.");
    if (!try w.may(a, c.model.label(), sink)) return no(who_zig.not_allowed ++ "Go on alone, or tell the user what is in the way.");
    if (w.helper_left == 0) return no("No more advice in this run. Go on alone, or say what is in the way.");
    w.helper_left -= 1;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, problem);
    var held: std.ArrayList(u8) = .empty;
    if (o.get("code")) |v| {
        var paths: std.json.Array = .init(a);
        if (v == .array) for (v.array.items) |x| if (x == .string) {
            const one = try std.json.Stringify.valueAlloc(a, .{ .path = x.string }, .{});
            if (c.far()) if (try hold.named(a, "read_file", one)) |f| {
                try held.print(a, " {s} was not sent: it can hold logins.", .{f});
                continue;
            };
            try paths.append(x);
        };
        if (paths.items.len > 0) {
            var q: std.json.ObjectMap = .empty;
            try q.put(a, "paths", .{ .array = paths });
            const r = try k.readFiles(a, q);
            const cut = @import("../screen/text.zig").completePrefix(r.text[0..@min(r.text.len, max_code)]);
            try text.print(a, "\n\nThe code, each piece under its name with line numbers:\n{s}{s}", .{ cut, if (cut.len < r.text.len) "\n[The rest is left out.]" else "" });
        }
    }
    const said_ = try ask(w, c, a, system, text.items, sink);
    var b: [24]u8 = undefined;
    return switch (said_) {
        .no => |why| .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ "No advice came: ", why }), .summary = try std.fmt.allocPrint(a, "Asked {s}, no answer", .{c.model.label()}), .preview = why },
        .yes => |x| .{
            .text = try std.fmt.allocPrint(a, "{s}\n\n[Advice of {s}, which saw only what you sent.{s} Check it before you build on it.]", .{ x.text, c.model.label(), held.items }),
            .summary = try std.fmt.allocPrint(a, "Asked {s}{s}{s}", .{ c.model.label(), if (x.cost > 0) ", " else "", if (x.cost > 0) who_zig.money(&b, x.cost) else "" }),
            .preview = x.text,
        },
    };
}

pub const Said = union(enum) { yes: struct { text: []const u8, cost: f64 }, no: []const u8 };

/// One question to `c`, on its own and without tools.
pub fn ask(w: *Who, c: *const conn.Conn, a: Allocator, how: []const u8, question: []const u8, sink: turn.Sink) !Said {
    if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Asking ", c.model.label() }));
    var cv: Convo = .init(a);
    try cv.setSystem(how);
    try cv.add(.{ .role = .user, .content = question });
    var s = quiet.sink;
    s.ctx = sink.ctx;
    s.stop = sink.stop;
    s.tool_start = sink.tool_start; // (a wait is told)
    var bare: usize = 0;
    var said: conn.Said = .{};
    defer w.paid(c.by, "", said.cost); // (of answers that broke off)
    const r = c.reply(a, &cv, .{ .bare = &bare }, s, &said) catch |e| return .{ .no = if (e == error.Server) try said.told(a) else if (e == error.Interrupted) "it was broken off" else @errorName(e) };
    w.paid(c.by, "", r.stats.cost);
    w.planAdd(r.stats.allowance);
    if (r.stats.interrupted) return .{ .no = "it was broken off" };
    const t = std.mem.trim(u8, r.text, " \r\n\t");
    return if (t.len == 0) .{ .no = "it was empty" } else .{ .yes = .{ .text = t, .cost = r.stats.cost } };
}

fn no(why: []const u8) Result {
    return .{ .ok = false, .text = why, .summary = "Asked nobody", .preview = why };
}
