//! What the search looks for in a file: a fixed text (found with wide compares, needle.zig), or
//! a regular expression (pattern_parse.zig, pattern_vm.zig) that first looks for the text every
//! match must hold, and runs only on the lines that have it. Lines are the unit: no match
//! crosses one. Smart case, as rg has it: no capital in the pattern means case does not matter.
const std = @import("std");
const parse = @import("pattern_parse.zig");
const vm = @import("pattern_vm.zig");
const Needle = @import("needle.zig").Needle;
const Allocator = std.mem.Allocator;

pub const Line = struct {
    start: usize, // of the line in the text
    end: usize, // before its newline
    at: usize, // where the match starts in the line
};

pub const Matcher = struct {
    a: Allocator,
    fold: bool,
    /// The whole pattern is this text.
    text: ?Needle = null,
    prog: ?vm.Prog = null,
    /// A text every match holds, when the pattern has one.
    must: ?Needle = null,
    /// It is a pattern that did not parse, taken as the text it is.
    plain: bool = false,

    /// `a` is an arena that stays until the matcher is done with. An empty pattern or one that
    /// does not parse is searched as text, and `plain` says so.
    pub fn init(a: Allocator, src: []const u8, fold: bool) !Matcher {
        var m: Matcher = .{ .a = a, .fold = fold };
        var body = src;
        var f = fold;
        if (std.mem.startsWith(u8, body, "(?i)")) {
            body = body[4..];
            f = true;
            m.fold = true;
        }
        const tree = parse.parse(a, body, f) catch |e| switch (e) {
            error.Syntax => return m.asText(src),
            error.OutOfMemory => return e,
        };
        if (literalOf(a, tree) catch null) |s| {
            if (s.len == 0) return m.asText(src);
            m.text = try Needle.init(a, s, f);
            return m;
        }
        m.prog = vm.compile(a, tree, f) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return m.asText(src),
        };
        var run: std.ArrayList(u8) = .empty;
        var best: []const u8 = "";
        must(a, tree, &run, &best) catch {};
        end(a, &run, &best) catch {};
        if (best.len > 0) m.must = try Needle.init(a, best, f);
        return m;
    }

    fn asText(m: Matcher, src: []const u8) !Matcher {
        var x = m;
        x.plain = src.len > 0;
        x.prog = null;
        x.text = try Needle.init(m.a, if (src.len == 0) "\x00" else src, m.fold);
        return x;
    }

    pub fn scratch(m: *const Matcher, a: Allocator) !?vm.Vm {
        return if (m.prog) |*p| try vm.Vm.init(a, p) else null;
    }

    /// The first line from `from` (a line's start) on that fits.
    pub fn next(m: *const Matcher, v: *?vm.Vm, text: []const u8, from: usize) ?Line {
        var pos = from;
        if (m.text) |n| {
            const p = n.find(text, pos) orelse return null;
            const ls = if (std.mem.lastIndexOfScalar(u8, text[0..p], '\n')) |k| k + 1 else 0;
            const le = std.mem.indexOfScalarPos(u8, text, p, '\n') orelse text.len;
            if (le < p + n.bytes.len) return m.next(v, text, le + 1); // it stood across a line
            return .{ .start = ls, .end = ls + std.mem.trimEnd(u8, text[ls..le], "\r").len, .at = p - ls };
        }
        while (pos < text.len) {
            var ls = pos;
            if (m.must) |n| {
                const p = n.find(text, pos) orelse return null;
                ls = if (std.mem.lastIndexOfScalar(u8, text[0..p], '\n')) |k| k + 1 else 0;
                if (ls < pos) ls = pos;
            }
            const le = std.mem.indexOfScalarPos(u8, text, ls, '\n') orelse text.len;
            const line = std.mem.trimEnd(u8, text[ls..le], "\r");
            if (v.*.?.find(line)) |r| return .{ .start = ls, .end = ls + line.len, .at = r[0] };
            pos = le + 1;
        }
        return null;
    }
};

/// The text a tree stands for when it is only bytes in a row.
fn literalOf(a: Allocator, n: *const parse.Node) !?[]const u8 {
    switch (n.*) {
        .byte => |b| return try a.dupe(u8, &.{b}),
        .cat => |l| {
            var out: std.ArrayList(u8) = .empty;
            for (l) |x| {
                if (x.* != .byte) return null;
                try out.append(a, x.byte);
            }
            return out.items;
        },
        else => return null,
    }
}

/// The longest run of bytes in a row that every match holds (what stands in front of "*" or
/// in one side of "|" is not in every match). A zero-width test leaves a run whole.
fn must(a: Allocator, n: *const parse.Node, run: *std.ArrayList(u8), best: *[]const u8) !void {
    switch (n.*) {
        .byte => |b| try run.append(a, b),
        .assert => {},
        .cat => |l| for (l) |x| try must(a, x, run, best),
        .rep => |r| {
            try end(a, run, best);
            if (r.min > 0) try must(a, r.sub, run, best);
            try end(a, run, best);
        },
        else => try end(a, run, best),
    }
}

fn end(a: Allocator, run: *std.ArrayList(u8), best: *[]const u8) !void {
    if (run.items.len > best.len) best.* = try a.dupe(u8, run.items);
    run.clearRetainingCapacity();
}
