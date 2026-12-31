//! Questions about a step, and what came of them.
const std = @import("std");
pub const text = @import("../text.zig");
const tools = @import("../../coding/tools.zig");
const files = @import("../../typing/files.zig");
const theme = @import("../theme.zig");
pub const Screen = @import("../screen.zig").Screen;
const panel_zig = @import("../panel.zig");
const display = @import("../display.zig");
pub const Panel = display.Panel;
const Display = display.Display;
pub const sinkDecision = Display.sinkDecision;
pub const cast = Display.cast;

/// Of "It was cut off before its report: No connection to a.org could be made (its certificate). To let it
/// finish ..." what fits into a line: "No connection to a.org could be made".
pub fn whyShort(s_: []const u8) []const u8 {
    var s = std.mem.trim(u8, s_[0 .. std.mem.indexOfScalar(u8, s_, '\n') orelse s_.len], " ");
    const lead = @import("../../subagents/mates.zig").cut_off;
    if (std.mem.startsWith(u8, s, lead)) s = s[lead.len..];
    for ([_][]const u8{ ". ", " (" }) |x| s = s[0 .. std.mem.indexOf(u8, s, x) orelse s.len];
    return std.mem.trimEnd(u8, s, ". ");
}

pub fn titleOf(args: std.json.Value, sum: []const u8) []const u8 {
    if (args == .object) if (args.object.get("title")) |t| if (t == .string and t.string.len > 0) return t.string;
    const from = std.mem.indexOf(u8, sum, ": ") orelse return "a subagent"; // "Subagent: Audit codecs, 3 steps"
    const end_ = std.mem.lastIndexOf(u8, sum, ", $") orelse sum.len; // (where it cost something)
    return sum[from + 2 .. std.mem.lastIndexOf(u8, sum[0..end_], ", ") orelse end_];
}

/// What nothing may fold away stands right under the line.
pub fn warned(d: *Display, s: []const u8) !void {
    try d.settle();
    try d.flow(0, false);
    try d.indent();
    try d.out.print("{s}{f}{s}\n", .{ if (d.color) theme.warn else "", text.safe(s), if (d.color) theme.reset else "" });
}

/// What stands over a question, to be taken away once it is answered: what came of it has its
/// place in the line, or is a change like any other.
pub fn askBegins(d: *Display, diff: []const u8) !void {
    try d.settle();
    try d.closeText();
    d.gpa.free(d.question.diff);
    d.step_id += 1;
    d.question = .{ .id = d.step_id, .last = d.last, .tall = d.tall, .diff = d.gpa.dupe(u8, diff) catch &.{} };
    if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
    try d.gap(.step);
}

pub fn askEnds(d: *Display) !void {
    if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
    d.asked = true;
}

pub fn askOver(d: *Display) !void {
    if (!d.flows) return;
    try d.out.print(Screen.block ++ "u;{d}\x07" ++ Screen.block ++ "\x07", .{d.question.id});
    d.last = d.question.last;
    d.tall = d.question.tall;
}

pub fn onApproveDecision(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) ![]const u8 {
    const d = cast(ctx);
    if (d.panel) |p| return d.allow(p, name, args, std.mem.eql(u8, conv, @import("../../turn.zig").ours));
    const ask = d.ask orelse return error.NoApproval;
    {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.stopLiveLocked();
        d.once = std.mem.eql(u8, name, @import("../../turn.zig").once);
        var buf: [256]u8 = undefined;
        var ar: std.heap.ArenaAllocator = .init(d.gpa);
        defer ar.deinit();
        const Own = struct { why: []const u8 = "", always: []const u8 = "" };
        const own: Own = if (std.mem.eql(u8, conv, @import("../../turn.zig").ours)) std.json.parseFromSliceLeaky(Own, ar.allocator(), args, .{ .ignore_unknown_fields = true }) catch .{} else .{};
        if (own.why.len > 0) try d.out.print("  {f}\n", .{text.safe(own.why)});
        if (own.always.len > 0) try d.out.print("  always is for: {f}\n", .{text.safe(own.always)});
        try d.out.print("{f}", .{text.safe(if (d.once) "  Allow? [y/n] " else if (d.asked) "  Allow? [y/n/always] " else tools.approvalLine(&buf, name, args, d.width))});
        try d.out.flush();
    }
    return sinkDecision(try ask.f(ask.ctx, d.out));
}

/// The allow prompt, in the box (asks.zig); what it is about stands in it, a change of a file above
/// it. `own`: `args` are Zinc's own words about it.
pub fn allow(d: *Display, p: anytype, name: []const u8, args: []const u8, own: bool) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    defer {
        d.gpa.free(d.about);
        d.about = &.{};
    }
    {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        try d.out.flush();
    }
    const x = try @import("../../permissions/asks.zig").of(a, name, args, own, d.about, d.width);
    const qs = [_]panel_zig.Question{x.q};
    var box: Panel = .init(d.gpa, "", &qs);
    defer box.deinit();
    p.f(p.ctx, &box);
    if (box.state != .done) return "deny";
    const w = box.words(0);
    if (w.len > 0) {
        d.words.clearRetainingCapacity();
        try d.words.print(d.gpa, "deny: {s}", .{w});
        return d.words.items;
    }
    return if (box.chose(0, 0)) "allow" else if (x.always) |n| (if (box.chose(0, n)) "always" else "deny") else "deny";
}

pub fn onQuestions(ctx: *anyopaque, a: std.mem.Allocator, qs: []const panel_zig.Question) anyerror!?[]const []const u8 {
    const d = cast(ctx);
    const p = d.panel orelse return null;
    {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        try d.out.flush();
    }
    var box: Panel = .init(d.gpa, "Ask", qs);
    defer box.deinit();
    p.f(p.ctx, &box);
    if (box.state != .done) return null;
    const out = try a.alloc([]const u8, qs.len);
    const b = try a.alloc(u8, 4096);
    for (out, 0..) |*o, i| o.* = try a.dupe(u8, box.answer(b, i));
    return out;
}

/// Parse y/n/always from an answer line (via files.parseAnswer).
pub fn parseApproval(ans: []const u8) enum { allow, deny, always } {
    return switch (files.parseAnswer(ans)) {
        .allow => .allow,
        .always => .always,
        .deny => .deny,
    };
}
