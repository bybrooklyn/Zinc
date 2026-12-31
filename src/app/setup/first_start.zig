//! The first start: nobody can answer yet. What is already there comes first, for example an
//! Ollama with models on this computer; the 42 GB of Zinc's own model are one way of several.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Who = @import("../terminal_chat/who_answers/who.zig").Who;
const lists = @import("../terminal_chat/who_answers/lists.zig");
const wire = @import("../other_ai_providers/connection/wire.zig");
const friendly = @import("friendly.zig");
const load = @import("../commands/server/load.zig");
const wizard = @import("wizard.zig");
const config = @import("../../config.zig");
const Ask = @import("setup.zig").Ask;

pub const End = union(enum) {
    ready, // Zinc's own model is here (or there is no terminal to ask in)
    code: u8,
    models, // the chat begins with the Models screen
};

pub fn run(io: std.Io, a: Allocator, home: []const u8, who: ?*Who, out: *std.Io.Writer) !End {
    const dir = try load.defaultModelDir(io, a, home);
    if (friendly.modelPresent(io, dir)) return .ready;
    const ask = Ask.open();
    if (!ask.tty) return .ready; // told below, with the commands
    const has = if (who) |w| try there(a, w) else "";
    switch (try choose(ask, out, has)) {
        .use, .connect => return .models,
        .later => {
            return .{ .code = 0 };
        },
        .own => {},
    }
    wizard.runWizard(io, a, false, false, out) catch |e| {
        if (e == error.BadConfig) return .{ .code = @backingInt(config.ExitCode.usage) }; // already explained
        return e;
    };
    return if (friendly.modelPresent(io, dir)) .ready else .{ .code = @backingInt(config.ExitCode.refused_resource) };
}

const Way = enum { use, own, connect, later };

fn choose(ask: anytype, out: *std.Io.Writer, has: []const u8) !Way {
    const all = [_]struct { Way, []const u8 }{
        .{ .use, "One of these" },
        .{ .own, "Zinc's own model: a 42 GB download, then free and private" },
        .{ .connect, "A model from a provider: Claude, ChatGPT, OpenRouter or another" },
        .{ .later, "Nothing for now: zinc asks again when you start it" },
    };
    const l: []const @TypeOf(all[0]) = if (has.len > 0) &all else all[1..];
    try out.print("\n{s}\nWhat do you want to use?\n\n", .{if (has.len > 0) has else "Zinc has no model yet."});
    for (l, 1..) |x, i| try out.print("  {d}. {s}\n", .{ i, x[1] });
    // (Enter takes what is there already; a download is typed)
    if (has.len > 0) try out.print("\n1 to {d}, Enter takes 1: ", .{l.len}) else try out.print("\n1 to {d}: ", .{l.len});
    try out.flush();
    var b: [16]u8 = undefined;
    for (0..3) |_| {
        const s = ask.line(&b);
        if (s.len == 0 and has.len > 0) return .use;
        const n = std.fmt.parseInt(usize, s, 10) catch 0;
        if (n >= 1 and n <= l.len) return l[n - 1][0];
        if (s.len == 0) break;
        try out.print("1 to {d}: ", .{l.len});
        try out.flush();
    }
    return .later;
}

/// "Ollama runs here with gemma4:12b and 2 more."; "" when nothing is there.
fn there(a: Allocator, w: *Who) ![]const u8 {
    try lists.begin(w);
    const end = wire.ms(w.io) + 2000;
    while (wire.ms(w.io) < end) {
        _ = try lists.settle(w);
        for (w.asked.items) |x| {
            if (!x.taken) break;
        } else break;
        std.Io.sleep(w.io, .fromMilliseconds(20), .awake) catch break;
    }
    const gs = try lists.groups(w, a, "");
    for (gs) |*g| if (g.local and g.models.len > 0) return std.fmt.allocPrint(a, "{s} runs here with {s}.", .{ g.name, try some(a, g) });
    for (gs) |*g| if (g.models.len > 0) return std.fmt.allocPrint(a, "{s} is connected, with {s}.", .{ g.name, try some(a, g) });
    return "";
}

/// "gemma4:12b and 2 more"
fn some(a: Allocator, g: *const lists.Group) ![]const u8 {
    const first = g.models[(try @import("../other_ai_providers/models/models.zig").front(a, g.models, 1, &.{}))[0]].label();
    return if (g.models.len == 1) first else std.fmt.allocPrint(a, "{s} and {d} more", .{ first, g.models.len - 1 });
}

test "the first question has what is there first, and no download without a word typed" {
    const T = struct {
        l: []const []const u8,
        i: usize = 0,
        fn line(t: *@This(), _: []u8) []const u8 {
            defer t.i += 1;
            return if (t.i < t.l.len) t.l[t.i] else "";
        }
    };
    const has = "Ollama runs here with gemma4:12b and 2 more.";
    for ([_]struct { []const u8, []const []const u8, Way }{
        .{ has, &.{""}, .use },                  .{ has, &.{"2"}, .own },         .{ has, &.{"3"}, .connect }, .{ has, &.{"4"}, .later },
        .{ "", &.{""}, .later },                 .{ "", &.{"1"}, .own },          .{ "", &.{"2"}, .connect },  .{ "", &.{"3"}, .later },
        .{ has, &.{ "y", "9", "3" }, .connect }, .{ "", &.{ "y", "n" }, .later },
    }) |x| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var t: T = .{ .l = x[1] };
        try std.testing.expectEqual(x[2], try choose(&t, &out.writer, x[0]));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), if (x[0].len > 0) has else "Zinc has no model yet.") != null);
        try std.testing.expect((std.mem.indexOf(u8, out.written(), "1. One of these") != null) == (x[0].len > 0));
    }
}

test "what is there is named: a server on this computer before a provider" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const g: lists.Group = .{ .id = "ollama", .name = "Ollama", .local = true, .models = &.{ .{ .id = "gemma4:12b" }, .{ .id = "x:1b" }, .{ .id = "y:1b" } } };
    try std.testing.expect(std.mem.endsWith(u8, try some(a, &g), " and 2 more"));
    var one = g;
    one.models = g.models[0..1];
    try std.testing.expectEqualStrings("gemma4:12b", try some(a, &one));
}
