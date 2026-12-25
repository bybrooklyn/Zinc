//! The facts of a model (facts.zig) as the lines under the list of the Models screen. A line stands
//! only where something is known.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Facts = @import("facts.zig").Facts;
const board = @import("board.zig");
const Fact = board.Fact;
const Word = Fact.Word;
const size = @import("stats.zig").size;
const ollama = @import("../providers/ollama.zig");
const wrap = @import("wrap.zig");

pub fn lines(a: Allocator, f: *const Facts, W: usize) ![]const Fact {
    var out: std.ArrayList(Fact) = .empty;
    const slim = W < board.narrow;
    const here = std.mem.eql(u8, f.from, "Zinc");
    try add(a, &out, "", &.{ .{ .s = f.name, .how = .bold }, .{ .s = if (here) ", Zinc's own" else try std.mem.concat(a, u8, &.{ " from ", f.from }), .how = .dim } });
    if (slim and f.says.len > 0) { // (else it stands at the name)
        try add(a, &out, "", &.{.{ .s = f.says }});
        try out.append(a, .{});
    }
    if (f.steps.len > 0) {
        const w = try a.alloc(Word, f.steps.len * 2 - 1);
        for (f.steps, 0..) |s, i| {
            if (i > 0) w[i * 2 - 1] = .{ .s = "  " };
            w[i * 2] = .{ .s = s, .how = if (f.at == i) .bold else .dim };
        }
        try out.append(a, .{ .key = "Thinking", .words = w });
    }
    const eyes = if (f.pictures) |p| (if (p) "reads pictures" else "no pictures") else "";
    if (f.room > 0) {
        var b: [16]u8 = undefined;
        var c: [16]u8 = undefined;
        const gets = if (f.gets > 0) try std.fmt.allocPrint(a, ", {s} of them here", .{size(&c, f.gets)}) else "";
        try add(a, &out, "Context", &.{.{ .s = try std.fmt.allocPrint(a, "{s} tokens{s}{s}{s}", .{ size(&b, f.room), gets, if (eyes.len > 0) ", " else "", eyes }) }});
    } else if (eyes.len > 0) try add(a, &out, "Pictures", &.{.{ .s = if (f.pictures.?) "yes" else "no" }});
    if (f.disk > 0) try add(a, &out, "Size", &.{.{ .s = try std.fmt.allocPrint(a, "{d:.1} GB", .{@as(f64, @floatFromInt(f.disk)) / 1e9}) }}); // (as Ollama counts)
    if (here) {
        try add(a, &out, "Price", &.{.{ .s = "free" }});
    } else if (f.plan) {
        try add(a, &out, "Price", &.{.{ .s = "goes on your plan" }});
    } else if (f.price) |p| {
        try add(a, &out, "Price", &.{ .{ .s = try both(a, p.in, p.out) }, .{ .s = if (slim) "" else " for a million tokens", .how = .dim } });
        if (f.over) |o| {
            var b: [16]u8 = undefined;
            try add(a, &out, " ", &.{ .{ .s = try both(a, o.price.in, o.price.out) }, .{ .s = try std.fmt.allocPrint(a, " when a chat is over {s}", .{size(&b, o.at)}), .how = .dim } });
        }
    }
    if (f.chats.len > 0) {
        var s: std.ArrayList(u8) = .empty;
        for (f.chats, 0..) |d, i| if (d < 0.005) try s.print(a, "{s}${d:.3}", .{ if (i > 0) "  " else "", d }) else try s.print(a, "{s}${d:.2}", .{ if (i > 0) "  " else "", d });
        try add(a, &out, "Your chats", &.{ .{ .s = s.items }, .{ .s = switch (f.chats.len) {
            1 => "   the last one",
            2 => "   the last two",
            else => "   the last three",
        }, .how = .dim } });
    }
    if (f.gets > 0 and f.gets < ollama.enough) {
        const s = ollama.little(try a.alloc(u8, 320), f.name, f.gets);
        var rows: [4][]const u8 = undefined;
        for (rows[0..@min(rows.len, wrap.tail(s, W -| 2, &rows))]) |l| try add(a, &out, "", &.{.{ .s = l }});
    }
    return out.items;
}

fn add(a: Allocator, out: *std.ArrayList(Fact), key: []const u8, words: []const Word) !void {
    try out.append(a, .{ .key = key, .words = try a.dupe(Word, words) });
}

fn both(a: Allocator, in: f64, out: f64) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} in, {s} out", .{ try dollars(a, in), try dollars(a, out) });
}

/// "$4", "$0.10", "$0.035"
pub fn dollars(a: Allocator, d: f64) ![]const u8 {
    if (d == 0) return "nothing";
    if (@abs(d - @round(d)) < 1e-6) return std.fmt.allocPrint(a, "${d}", .{@round(d)});
    return if (@abs(d * 100 - @round(d * 100)) < 0.05) std.fmt.allocPrint(a, "${d:.2}", .{d}) else std.fmt.allocPrint(a, "${d:.3}", .{d});
}

test "told: what is known of a model has a line, and what is not has none" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct {
        fn all(x: Allocator, f: Facts, W: usize) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (try lines(x, &f, W)) |l| {
                try out.print(x, "{s}{s}", .{ l.key, if (l.key.len > 0) ": " else "" });
                for (l.words) |w| try out.print(x, "{s}{s}{s}", .{ if (w.how == .bold) "*" else "", w.s, if (w.how == .bold) "*" else "" });
                try out.append(x, '\n');
            }
            return out.items;
        }
    };
    const opus: Facts = .{ .name = "Claude Opus 5.6", .from = "Anthropic", .away = true, .says = "Long coding work", .steps = &.{ "low", "medium", "high" }, .at = 1, .room = 1_000_000, .pictures = true, .price = .{ .in = 4, .out = 20 }, .chats = &.{ 0.42, 0.06, 0.0012 } };
    try t.expectEqualStrings(
        \\*Claude Opus 5.6* from Anthropic
        \\Thinking: low  *medium*  high
        \\Context: 1M tokens, reads pictures
        \\Price: $4 in, $20 out for a million tokens
        \\Your chats: $0.42  $0.06  $0.001   the last three
        \\
    , try T.all(a, opus, 100));
    try t.expect(std.mem.startsWith(u8, try T.all(a, opus, 59), "*Claude Opus 5.6* from Anthropic\nLong coding work\n\nThinking: "));
    try t.expectEqualStrings("*x* from Ollama Cloud\n", try T.all(a, .{ .name = "x", .from = "Ollama Cloud", .away = true }, 100));
    const little = try T.all(a, .{ .name = "gemma4:12b", .from = "Ollama", .away = false, .room = 131072, .gets = 4096, .disk = 8_149_190_253, .pictures = false }, 100);
    try t.expect(std.mem.startsWith(u8, little, "*gemma4:12b* from Ollama\nContext: 128K tokens, 4K of them here, no pictures\nSize: 8.1 GB\nOllama gives gemma4:12b 4K tokens, too few for work on files."));
    try t.expect(std.mem.indexOf(u8, try T.all(a, .{ .name = "h", .from = "A", .away = true, .price = .{ .in = 0.1, .out = 0.5 }, .over = .{ .at = 100_000, .price = .{ .in = 0.5, .out = 2.5 } } }, 100), " : $0.50 in, $2.50 out when a chat is over 100K\n") != null);
}
