//! ~/.zinc/pauses.log: when a provider wanted a pause or was busy, who said so and why. It stays on
//! this computer, and has nothing of a chat in it.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Pause = struct {
    by: []const u8, // "openrouter/x"
    from: []const u8 = "", // who is behind the provider, when they said it
    status: u16 = 0,
    word: []const u8 = "",
    say: []const u8 = "",
    seconds: u64,
    asked: bool = false, // they named the seconds; false: Zinc chose them
};

const most = 256 << 10; // bytes; then it begins anew

/// Without a word when it cannot be written: the chat goes on.
pub fn add(a: Allocator, io: std.Io, path: []const u8, p: Pause) void {
    const l = line(a, std.Io.Clock.real.now(io).toMilliseconds(), p) catch return;
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false, .lock = .exclusive, .permissions = @import("../../../operating_systems/private.zig").file_perm }) catch return;
    defer f.close(io);
    var at = (f.stat(io) catch return).size;
    if (at > most) {
        f.setLength(io, 0) catch return;
        at = 0;
    }
    f.writePositionalAll(io, l, at) catch {};
}

fn line(a: Allocator, ms: i64, p: Pause) ![]const u8 {
    const d = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, @divTrunc(ms, 1000))) };
    const y = d.getEpochDay().calculateYearDay();
    const m = y.calculateMonthDay();
    const s = d.getDaySeconds();
    const out = try std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC  {s}  status {d}  waits {d} s ({s})  from \"{s}\"  {s}  {s}", .{
        y.year,                                             m.month.numeric(), m.day_index + 1, s.getHoursIntoDay(),            s.getMinutesIntoHour(), s.getSecondsIntoMinute(), p.by, p.status, p.seconds,
        if (p.asked) "they asked for it" else "Zinc's own", p.from,            p.word,          p.say[0..@min(p.say.len, 600)],
    });
    for (out) |*b| if (b.* < 0x20 or b.* == 0x7f) {
        b.* = ' ';
    };
    return std.mem.concat(a, u8, &.{ out, "\n" });
}

test "a pause is one line, whatever they say" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const l = try line(ar.allocator(), 1798571004586, .{ .by = "openrouter/m", .from = "Mistral", .status = 429, .word = "1300", .say = "slow\ndown\x1b[31m", .seconds = 61, .asked = true });
    try std.testing.expectEqualStrings("2026-12-29 19:03:24 UTC  openrouter/m  status 429  waits 61 s (they asked for it)  from \"Mistral\"  1300  slow down [31m\n", l);
}
