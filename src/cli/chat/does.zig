//! What a subagent does, in a few words for its row (under.zig): "reads src/build.ts", "searches for
//! innerHTML", "runs bun audit".
const std = @import("std");
const text = @import("text.zig");
const deeds = @import("deeds.zig");
const Allocator = std.mem.Allocator;

/// The words that steps begin with, as they are said while it is at them.
const said = [_][2][]const u8{
    .{ "Run", "runs" },           .{ "Ran", "runs" },          .{ "Read", "reads" },       .{ "Reading", "reads" },
    .{ "Searching", "searches" }, .{ "Searched", "searches" }, .{ "Checking", "checks" },  .{ "Check", "checks" },
    .{ "Checked", "checks" },     .{ "Waiting", "waits" },     .{ "Asking", "asks" },      .{ "Looking", "looks" },
    .{ "Writing", "writes" },     .{ "Wrote", "writes" },      .{ "Changing", "changes" }, .{ "Changed", "changes" },
    .{ "Created", "creates" },    .{ "Opened", "opens" },      .{ "Called", "calls" },     .{ "Loaded", "loads" },
};

/// A line about a step that begins, or that was made.
pub fn line(a: Allocator, s_: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, s_[0 .. std.mem.indexOfScalar(u8, s_, '\n') orelse s_.len], " .");
    const out = "Run outside the sandbox: ";
    if (std.mem.startsWith(u8, s, out)) return std.mem.concat(a, u8, &.{ "runs ", s[out.len..], " outside the sandbox" });
    const n = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    for (said) |x| if (std.mem.eql(u8, s[0..n], x[0])) return std.mem.concat(a, u8, &.{ x[1], s[n..] });
    const own = try a.dupe(u8, s);
    if (own.len > 1 and !std.ascii.isUpper(own[1])) own[0] = std.ascii.toLower(own[0]);
    return own;
}

/// A step that ended, as Sink.tool has it.
pub fn step(a: Allocator, call: []const u8, sum: []const u8, show: []const u8, ok: bool) ![]const u8 {
    const c = try @import("display.zig").Display.Called.of(a, call);
    const d = try deeds.of(a, c.name, c.arguments, sum, show, ok);
    if (!d.ran or d.name.len == 0) return line(a, if (d.how.len > 0) d.how else d.line);
    return switch (d.kind) {
        .read => if (d.n > 1) std.fmt.allocPrint(a, "reads {d} files", .{d.n}) else std.mem.concat(a, u8, &.{ "reads ", d.name }),
        .listed => std.mem.concat(a, u8, &.{ "lists ", d.name }),
        .searched => std.mem.concat(a, u8, &.{ "searches for ", d.name }),
        .web => std.mem.concat(a, u8, &.{ "searches the web for ", d.name }),
        .opened => std.mem.concat(a, u8, &.{ "opens ", d.name }),
        .ran => std.mem.concat(a, u8, &.{ "runs ", d.name }),
        .started => std.mem.concat(a, u8, &.{ "starts ", d.name, " in the background" }),
        .sent, .other => line(a, d.line),
    };
}

test "does: a step in the words of a row" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "Run cd sand; cargo test\nmore", "runs cd sand; cargo test" },
        .{ "Run outside the sandbox: git push", "runs git push outside the sandbox" },
        .{ "Searching the web for zig io", "searches the web for zig io" },
        .{ "Reading docs.example", "reads docs.example" },
        .{ "Changed a.zig at line 3", "changes a.zig at line 3" },
        .{ "MCP is slow", "MCP is slow" },
        .{ "Not run", "not run" },
        .{ "", "" },
    }) |x| try std.testing.expectEqualStrings(x[1], try line(a, x[0]));
    const Step = struct { []const u8, []const u8, []const u8, bool, []const u8 };
    for ([_]Step{
        .{ "{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"src/build.ts\\\"}\"}", "Read src/build.ts, 40 lines", "", true, "reads src/build.ts" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"paths\":[\"a\",\"b\"]}}", "Read a and b", "", true, "reads 2 files" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"path\":\"tests\"}}", "Read tests, a folder with 4 entries", "", true, "lists tests" },
        .{ "{\"name\":\"search\",\"arguments\":{\"pattern\":\"innerHTML\"}}", "Searched innerHTML: 3 hits in 2 files", "", true, "searches for innerHTML" },
        .{ "{\"name\":\"run_command\",\"arguments\":{\"command\":\"bun audit\"}}", "Ran bun audit", "exit 1", false, "runs bun audit" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"path\":\"no.py\"}}", "Could not read no.py: there is no such file", "", false, "could not read no.py" },
        .{ "{\"name\":\"write_file\",\"arguments\":{}}", "Created b.zig, 50 lines", "", true, "creates b.zig, 50 lines" },
    }) |x| try std.testing.expectEqualStrings(x[4], try step(a, x[0], x[1], x[2], x[3]));
}
