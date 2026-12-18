//! ZINC_DRAFT_LOG=FILE (zn gen, measurement only): at every decode position each source
//! proposes a chain, nothing is verified, and the target decodes plain greedy steps. One
//! JSONL line a position: {"pos":N,"tok":T,"mtp":[..],"dflash":[..],"lookup":[..]}. `tok`
//! is the token at history index `pos` (the pending sample); the true next tokens are the
//! `tok` of the lines after it (analyse.py).
const std = @import("std");
const spec = @import("spec.zig");

pub const max_sources = 4;
pub const max_chain = spec.Depth.max;

pub const Source = struct { name: []const u8, d: spec.Drafter, cap: usize };

pub const Log = struct {
    file: ?*std.c.FILE = null,
    srcs: [max_sources]Source = undefined,
    n: usize = 0,

    pub fn open(self: *Log, path: [*:0]const u8) !void {
        self.file = std.c.fopen(path, "wb") orelse return error.CannotOpenDraftLog;
    }

    pub fn close(self: *Log) void {
        if (self.file) |f| _ = std.c.fclose(f);
        self.file = null;
    }

    pub fn add(self: *Log, name: []const u8, d: spec.Drafter, cap: usize) void {
        std.debug.assert(self.n < max_sources);
        self.srcs[self.n] = .{ .name = name, .d = d, .cap = @min(cap, max_chain) };
        self.n += 1;
    }

    /// `history` ends with the pending sample (index pos).
    pub fn record(self: *Log, history: []const u32) void {
        const f = self.file orelse return;
        if (history.len == 0) return;
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print("{{\"pos\":{d},\"tok\":{d}", .{ history.len - 1, history[history.len - 1] }) catch return;
        for (self.srcs[0..self.n]) |s| {
            var out: [max_chain]u32 = undefined;
            const got = @min(s.d.propose(s.d.ctx, history, out[0..s.cap]), s.cap);
            w.print(",\"{s}\":[", .{s.name}) catch return;
            for (out[0..got], 0..) |t, i| w.print("{s}{d}", .{ if (i > 0) "," else "", t }) catch return;
            w.writeAll("]") catch return;
        }
        w.writeAll("}\n") catch return;
        const line = w.buffered();
        _ = std.c.fwrite(line.ptr, 1, line.len, f);
    }

    /// Each source's prompt hook (a source the session does not call itself).
    pub fn prompt(self: *Log, prefix: []const u32, kept: bool) void {
        for (self.srcs[0..self.n]) |s| if (s.d.prompt) |p| p(s.d.ctx, prefix, kept);
    }
};
