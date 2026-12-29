//! The model's steps, as short lines between its texts.
const std = @import("std");
pub const Error = @import("../render.zig").Error;
pub const text = @import("../text.zig");
const wrap = @import("../wrap.zig");
const theme = @import("../theme.zig");
pub const Screen = @import("../screen.zig").Screen;
const deeds_zig = @import("../deeds.zig");
const display = @import("../display.zig");
const Display = display.Display;
const Step = Display.Step;
const Done = Display.Done;
const size = Display.size;
pub const Whole = Display.Whole;
const most_open = Display.most_open;
const Kind = Display.Kind;
pub const whyShort = Display.whyShort;
const Called = Display.Called;

pub fn dropStep(d: *Display) void {
    const s = d.steps.orderedRemove(0);
    d.steps_bytes -= size(&s);
    for ([_][]u8{ s.call, s.what, s.out, s.how, s.change }) |x| d.gpa.free(x);
}

pub fn dropSteps(d: *Display, l: *std.ArrayList(Step)) void {
    for (l.items) |s| for ([_][]u8{ s.call, s.what, s.out, s.how, s.change }) |x| d.gpa.free(x);
    l.deinit(d.gpa);
    l.* = .empty;
}

/// What a click on `id` opens: rows for under it, or (`all`) the whole of it anew. A line for
/// several steps opens into them, each to be opened by itself. (For the box's thread: it must
/// not hold the box's lock.)
pub fn whole(d: *Display, gpa: std.mem.Allocator, id: u32, o: *std.ArrayList(u8)) !Whole {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    var out: std.Io.Writer.Allocating = .fromArrayList(gpa, o);
    defer o.* = out.toArrayList();
    const w = &out.writer;
    var n: usize = 0;
    var one: ?*const Step = null;
    for (d.steps.items) |*x| if (x.group == id or x.id == id) {
        n += 1;
        one = x;
    };
    const s = one orelse return .gone;
    if (n > 1) {
        for (d.steps.items) |*x| if (x.group == id) {
            try w.print(Screen.block ++ "s;{d}\x07", .{x.id});
            try d.row(w, x);
            try w.writeAll(Screen.block ++ "\x07");
        };
        return .under;
    }
    if (s.change.len > 0) {
        try d.changed(w, s, false);
        if (std.mem.indexOfScalar(u8, std.mem.trimEnd(u8, s.out, "\n"), '\n') != null and !std.mem.startsWith(u8, s.out, "@@ ")) try d.body(w, s, 4); // (what a checker found)
        return .all;
    }
    // (the line only counts: what it was comes first, a step of several has said that already)
    if (s.id != id) try d.row(w, s);
    try d.body(w, s, 6);
    return .under;
}

/// One step of several: "    Ran make   exit 2   a.c:3: expected ';'".
pub fn row(d: *Display, w: *std.Io.Writer, s: *const Step) !void {
    const c = d.color;
    try d.flowTo(w, 2, false);
    try w.splatByteAll(' ', d.margin() + 2);
    try w.print("{s}{f}{s}", .{ if (c) theme.dim else "", text.safe(s.what), if (c) theme.reset else "" });
    if (s.how.len > 0) try w.print("{s}{s}{f}{s}", .{ text.sep, if (!c) "" else if (s.ok) theme.good else if (s.red) theme.bad else theme.dim, text.safe(s.how), if (c) theme.reset else "" });
    try w.writeAll("\n");
}

/// All that a step said, `in` columns in; a command with more than its first line comes first.
pub fn body(d: *Display, w: *std.Io.Writer, s: *const Step, in: usize) !void {
    const c = d.color;
    var ar = std.heap.ArenaAllocator.init(d.gpa);
    defer ar.deinit();
    const cmd = try commandOf(ar.allocator(), s.call);
    const dim, const off = if (c) .{ theme.dim, theme.reset } else .{ "", "" };
    if (cmd.len > 0 and (std.mem.indexOfScalar(u8, cmd, '\n') != null or std.mem.indexOf(u8, s.what, cmd) == null)) {
        var it = std.mem.splitScalar(u8, cmd, '\n');
        while (it.next()) |l| {
            try d.flowTo(w, in - d.margin(), true);
            try w.splatByteAll(' ', in);
            try w.print("{f}\n", .{text.safe(l)});
        }
    }
    const all = std.mem.trimEnd(u8, s.out, " \r\n");
    if (all.len == 0) return;
    var it = std.mem.splitScalar(u8, all, '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        try d.flowTo(w, in - d.margin(), true);
        try w.splatByteAll(' ', in);
        if (n == most_open) return w.print("{s}… {d} more lines, too many for here{s}\n", .{ dim, std.mem.count(u8, it.rest(), "\n") + 2, off });
        try w.print("{s}{f}{s}\n", .{ dim, text.safe(std.mem.trimEnd(u8, l, "\r")), off });
    }
}

pub fn commandOf(a: std.mem.Allocator, call: []const u8) ![]const u8 {
    const c = try Called.of(a, call);
    const v = c.arguments;
    if (v != .object) return "";
    const x = v.object.get(if (std.mem.eql(u8, c.name, "memory")) "more" else "command") orelse return ""; // (a note's fact stands in its line)
    return if (x == .string) x.string else "";
}

/// Every block begins with a dot, and an empty row stands before it: white for the model's words,
/// grey for what was done, green for a change, yellow for what waits for you. The work stands right
/// under the words it belongs to, without a dot. A command of the user's and its few words are one
/// thing, and so are several of them.
pub fn gap(d: *Display, next: Kind) Error!void {
    if (next != .deeds) try d.settle();
    try d.unhold();
    const was = d.last;
    const few = if (d.under) |n| n <= 2 else false;
    d.under = switch (next) {
        .command => 0,
        .note => if (d.under) |n| n + 1 else null,
        else => null,
    };
    const tall = d.tall;
    d.last = next;
    d.tall = false;
    try d.closeText();
    d.alone = was != .none or next != .note; // (the first lines of all have none)
    if (was == .none) return;
    const near = !tall and switch (next) {
        .deeds, .answer => was == .text or was == .answer or was == .deeds,
        .note => was == .note or was == .command,
        .command => was == .command or (was == .note and few),
        .thought => was == .thought,
        else => false,
    };
    d.alone = !near;
    if (!near) try d.out.writeAll("\n");
}

/// The margin of a block's first line, whose words are not the model's.
pub fn dotted(d: *const Display, alone: bool) []const u8 {
    if (!d.docked) return "";
    return if (!alone) "  " else if (d.color) theme.dim ++ theme.dot ++ theme.reset ++ " " else theme.dot ++ " ";
}

pub fn closeText(d: *Display) Error!void {
    if (!d.open) return;
    d.open = false;
    try d.md.finish();
}

/// The work since the last text is done: its line stands.
pub fn settle(d: *Display) Error!void {
    if (d.deeds.items.len == d.since) return;
    if (!d.flows) {
        // what stands in the terminal's own history can turn red no more: it is as it is by now
        for (d.since..d.deeds.items.len) |i| d.deeds.items[i].deed.red = deeds_zig.broken(d.deeds.items, i);
        try d.gap(.deeds);
        try d.deedLine(d.deeds.items[d.since..], d.alone);
    }
    d.since = d.deeds.items.len;
    d.group = 0;
}

pub fn deedLine(d: *Display, all: []const Done, alone: bool) !void {
    try d.flow(0, false);
    try d.out.writeAll(d.dotted(alone));
    try deeds_zig.write(d.out, all, d.color);
    try d.out.writeAll("\n");
}

/// The reply is over: the lines of what is broken still turn red, where they stand.
pub fn turnOver(d: *Display) !void {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    try d.turnOverLocked();
    try d.out.flush();
}

pub fn turnOverLocked(d: *Display) !void {
    try d.settle();
    const all = d.deeds.items;
    var i: usize = 0;
    while (i < all.len) {
        const from = i;
        var red = false;
        while (i < all.len and (i == from or (all[i].group == all[from].group and all[i].group > 0))) : (i += 1) {
            const x = &all[i];
            if (x.group == 0 or !deeds_zig.broken(all, i)) continue;
            x.deed.red = true;
            red = true;
            for (d.steps.items) |*s| if (s.id == x.step) {
                s.red = true;
            };
        }
        if (!red) continue;
        try d.out.print(Screen.block ++ "u;{d}\x07", .{all[from].group});
        try d.deedLine(all[from..i], all[from].alone);
        try d.out.writeAll(Screen.block ++ "\x07");
    }
    d.deeds.clearRetainingCapacity();
    d.since = 0;
    _ = d.deeds_ar.reset(.retain_capacity);
}

/// One more step into the line; on its own screen it grows where it stands.
pub fn did(d: *Display, x: deeds_zig.Deed) !void {
    if (!d.flows) {
        try d.closeText(); // (what is said after it begins anew, and the line stands between the two)
        return d.deeds.append(d.gpa, .{ .deed = x });
    }
    if (d.group == 0) {
        try d.gap(.deeds);
        d.step_id += 1;
        d.group = d.step_id;
        try d.out.print(Screen.block ++ "s;{d}\x07", .{d.group});
    } else try d.out.print(Screen.block ++ "u;{d}\x07", .{d.group});
    const alone = if (d.deeds.items.len > d.since) d.deeds.items[d.since].alone else d.alone;
    try d.deeds.append(d.gpa, .{ .deed = x, .group = d.group, .alone = alone });
    try d.deedLine(d.deeds.items[d.since..], alone);
    try d.out.writeAll(Screen.block ++ "\x07");
}

/// A subagent is over, from its own thread: its line stands under the words that sent it. A click
/// opens its answer, once the model has it (onTool).
pub fn subOver(d: *Display, x_: ?*@import("../../subagents/crew.zig").One, ok: bool, said_: []const u8) void {
    const x = x_ orelse return;
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    if (!ok) x.why_n = put(&x.why, whyShort(said_));
    d.crew.end(x, ok);
    if (!d.docked) return;
    d.helped(x.title[0..x.title_n], ok, said_, x.ms) catch return;
    x.line = d.step_id;
    d.out.flush() catch {};
}

pub fn put(b: []u8, s: []const u8) usize {
    const t = text.completePrefix(s[0..@min(s.len, b.len)]);
    @memcpy(b[0..t.len], t);
    return t.len;
}

/// "Finished "Audit codecs"   31s", "Failed "Audit minis"   no connection   40s".
pub fn helped(d: *Display, title: []const u8, ok: bool, said_: []const u8, ms: i64) !void {
    try d.settle();
    try d.gap(.deeds);
    d.step_id += 1;
    if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
    try d.flow(0, false);
    const dim, const off = if (d.color) .{ theme.dim, theme.reset } else .{ "", "" };
    try d.out.print("{s}{s}{s}{s}{s} \"{f}\"", .{ d.dotted(d.alone), if (ok or !d.color) dim else theme.bad, if (ok) "Finished" else "Failed", off, dim, text.safe(title) });
    var b: [24]u8 = undefined;
    const time = if (ms > 0) @import("../under.zig").List.whole(&b, ms) else "";
    if (!ok) { // all of it in one row
        var cut: [400]u8 = undefined;
        const why = wrap.truncate(&cut, whyShort(said_), d.textWidth() -| (d.margin() + "Failed \"\"".len + text.width(title) + 2 * text.sep.len + time.len));
        if (why.len > 3) try d.out.print(text.sep ++ "{f}", .{text.safe(why)});
    }
    if (time.len > 0) try d.out.print(text.sep ++ "{s}", .{time});
    try d.out.print("{s}\n", .{off});
    if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
}
