//! Tables as they are drawn at a width, those that a model got wrong too.
const std = @import("std");
const table = @import("table.zig");
const Renderer = @import("render.zig").Renderer;

fn drawn(wide: usize, src: []const u8, want: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var o: std.ArrayList(u8) = .empty;
    for (try table.draw(a, src, wide, &.{}), 0..) |r, i| {
        if (i > 0) try o.append(a, '\n');
        try o.appendSlice(a, @import("live.zig").strip(try a.alloc(u8, r.len), r));
    }
    try std.testing.expectEqualStrings(want, o.items);
}

const notes =
    \\| # | Improvement | Why |
    \\|---|---|---|
    \\| 1 | **Fix the fallback** in chain.zig | It counts an empty list as a found one, and the notes of what failed are dropped |
    \\| 2 | **Say why** | Cut off or empty |
    \\| 3 | **One path** | Not two |
;

test "table: one line under the head, and room only round a row that wraps" {
    try drawn(70, notes,
        \\#   Improvement        Why
        \\───────────────────────────────────────────────────────────────
        \\1   Fix the fallback   It counts an empty list as a found one,
        \\    in chain.zig       and the notes of what failed are dropped
        \\
        \\2   Say why            Cut off or empty
        \\3   One path           Not two
    );
}

test "table: with columns narrower than their words it is a list" {
    try drawn(24, notes,
        \\1 Fix the fallback in
        \\chain.zig
        \\  Why  It counts an
        \\       empty list as a
        \\       found one, and
        \\       the notes of what
        \\       failed are
        \\       dropped
        \\
        \\2 Say why
        \\  Why  Cut off or empty
        \\
        \\3 One path
        \\  Why  Not two
    );
    try drawn(20,
        \\| Name | What it does |
        \\|---|---|
        \\| configuration.zig | Reads the settings |
    ,
        \\configuration.zig
        \\  What it does:
        \\  Reads the settings
    );
}

test "table: numbers stand to the right, what the source says goes first" {
    try drawn(80,
        \\| Engine | Speed | Memory | Version | Cost | Note |
        \\|---|---|:--|---|---|---|
        \\| Zinc | 83 tok/s | 6.1 GB | 1.1.3 | **$0.50** | 2 runs of it |
        \\| other | 1,041 | 12 GB | 0.9.12 | - | |
    ,
        \\Engine      Speed   Memory   Version    Cost   Note
        \\───────────────────────────────────────────────────────────
        \\Zinc     83 tok/s   6.1 GB   1.1.3     $0.50   2 runs of it
        \\other       1,041   12 GB    0.9.12        -
    );
}

test "table: what a model gets wrong" {
    // dashes that are none, a cell more or less, no end of a row, an empty line in it, another table right after
    const src = "| Name | Files\n|\u{2014}|\u{2013}|\n\n| a \\| b | 3 | more |\n| `x | y`\n\n| Other | T<br>wo |\n|--|--|\n| 1 | 2 |";
    try drawn(60, src,
        \\Name    Files
        \\────────────────────
        \\a | b       3   more
        \\x | y
        \\
        \\Other    T
        \\        wo
        \\──────────
        \\    1    2
    );
    // no line under the head
    try drawn(60, "| Name | Files |\n| a | 3 |", "Name   Files\n────────────\na          3");
    try drawn(60, "|---|", "");
}

test "table: none is wider than its room, and none loses a word" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const words = [_][]const u8{ "a", "the", "**bold**", "`code`", "日本語", "configuration", "12", "$4.50", "src/app/terminal_chat/screen/render.zig", "one<br>two", "-", "" };
    for (0..600) |k| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var s: std.ArrayList(u8) = .empty;
        const cols = r.intRangeAtMost(usize, 1, if (k % 40 == 0) 70 else 7);
        for (0..r.intRangeAtMost(usize, 1, if (k % 100 == 1) 900 else 9)) |row| {
            for (0..cols) |c| {
                try s.appendSlice(a, "|");
                if (row == 1) try s.appendSlice(a, "---") else {
                    for (0..r.uintLessThan(usize, 6)) |_| try s.print(a, " {s}", .{words[r.uintLessThan(usize, words.len)]});
                    try s.print(a, " w{d}x{d}", .{ row, c });
                }
            }
            try s.appendSlice(a, "|\n");
        }
        const wide = r.intRangeAtMost(usize, 12, 170);
        errdefer std.debug.print("at {d} columns:\n{s}\n", .{ wide, s.items });
        var all: std.ArrayList(u8) = .empty;
        for (try table.draw(a, s.items, wide, &.{})) |l| {
            try std.testing.expect(Renderer.shown(l) <= wide);
            try all.appendSlice(a, l);
        }
        for (@min(2, cols)..cols) |c| if (std.mem.indexOf(u8, all.items, try std.fmt.allocPrint(a, "w0x{d}", .{c})) == null and cols < 60) return error.Lost;
    }
}
