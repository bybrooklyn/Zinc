//! What tools do, print and change.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
pub const text = @import("../text.zig");
const tools = @import("../../coding/tools.zig");
const files = @import("../../typing/files.zig");
const theme = @import("../theme.zig");
pub const Screen = @import("../screen.zig").Screen;
const js = @import("../../../../server/api/formats/json_fast.zig");
const panel_zig = @import("../panel.zig");
pub const Pictures = @import("../pictures.zig");
const mermaid = @import("../../charts/mermaid.zig");
const show_core = @import("../../../../agent_tools/show/show.zig");
pub const Picture = @import("../../../../agent_tools/files/picture.zig").Picture;
const deeds_zig = @import("../deeds.zig");
pub const cap = @import("../screen.zig").cap;
const display = @import("../display.zig");
pub const Panel = display.Panel;
const Display = display.Display;
const Step = Display.Step;
pub const titleOf = Display.titleOf;
const Called = Display.Called;
pub const cast = Display.cast;

/// The live line shows what is running (State.setTool), kept until the tool ends.
/// What a command of the user's does that can take a while, for the box; "": it is over.
pub fn doing(d: *Display, what: []const u8) void {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    if (what.len > 0) return d.st.setTool(what);
    d.st.tool_len = 0;
    d.st.enter(1);
    d.st.phase = .prompt;
}

pub fn onToolStart(ctx: *anyopaque, line: []const u8) anyerror!void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    const off = !d.on;
    const step = d.st.step;
    const since = d.st.since;
    const who = d.st.who;
    const who_n = d.st.who_n;
    d.lock.unlock(d.io);
    if (off) try d.startLive(); // the terminal's own tool, after the reply that called it
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.st.who = who;
    d.st.who_n = who_n;
    d.st.step = step; // (a command that asked for something and goes on is the same step)
    d.st.since = since;
    const does = "Run ";
    d.st.command = std.mem.startsWith(u8, line, does);
    var b: [192]u8 = undefined;
    d.st.setTool(if (d.st.command) std.fmt.bufPrint(&b, "Running {s}", .{line[does.len..][0..@min(line.len - does.len, 180)]}) catch line else line);
}

pub fn sinkDecision(ans: []const u8) []const u8 {
    return switch (files.parseAnswer(ans)) {
        .allow => "allow",
        .always => "always",
        .deny => "deny",
    };
}

pub fn onToolAll(ctx: *anyopaque, all: []const u8) anyerror!void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    if (d.steps.items.len == 0) return;
    const s = &d.steps.items[d.steps.items.len - 1];
    const own = d.gpa.dupe(u8, all) catch return;
    d.steps_bytes = d.steps_bytes - s.out.len + own.len;
    d.gpa.free(s.out);
    s.out = own;
}

pub fn onPictures(ctx: *anyopaque, list: []const Picture) anyerror!void {
    _ = try cast(ctx).pictures(list); // where it draws none, the step's line has their size
}

/// Thumbnails under what was drawn last. False: not in this terminal.
pub fn pictures(d: *Display, list: []const Picture) !bool {
    if (!d.pics.on or list.len == 0) return false;
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    const look: Pictures.Look = .{ .width = d.width -| 1, .indent = d.margin(), .cell = Pictures.cellSize(1), .home = if (libc.getenv("HOME")) |h| std.mem.span(h) else "" };
    if (!try d.pics.show(d.gpa, d.io, d.out, list, look)) return false;
    try d.settle(); // (what comes after it has a line of its own)
    d.tall = true;
    try d.out.flush();
    return true;
}

/// The chat they belong to is over.
pub fn dropPictures(d: *Display) void {
    d.pics.free(d.out) catch {};
}

/// Ctrl+O in the terminal's own history: a step with all that it said. With more than one the
/// user picks it. (On its own screen the line opens where it stands: loop.zig.)
pub fn expandLast(d: *Display) !void {
    const last = d.steps.items[d.steps.items.len -| panel_zig.max_choices..];
    const n = last.len;
    if (n == 0) {
        try d.gap(.note);
        try d.out.print("{s}{s}nothing has run yet{s}\n", .{ d.dotted(d.alone), if (d.color) theme.dim else "", if (d.color) theme.reset else "" });
        return d.out.flush();
    }
    var at = n - 1;
    if (n > 1) if (d.panel) |p| {
        var cs: [panel_zig.max_choices]panel_zig.Choice = undefined;
        for (last, cs[0..n]) |s, *x| x.* = .{ .label = s.what };
        const q = [_]panel_zig.Question{.{ .text = "Which step?", .choices = cs[0..n], .other = "", .at = at }};
        var box: Panel = .init(d.gpa, "", &q);
        box.own = true;
        defer box.deinit();
        p.f(p.ctx, &box);
        if (box.state != .done) return;
        at = box.cur[0];
    };
    const step = &last[at];
    try d.gap(.note);
    if (step.change.len > 0) try d.changed(d.out, step, false) else {
        try d.row(d.out, step);
        try d.body(d.out, step, d.margin() + 4);
    }
    d.tall = true;
    try d.out.flush();
}

pub fn onTool(ctx: *anyopaque, call_json: []const u8, sum: []const u8, output: []const u8, ok: bool, ms: i64) !void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.step_ms = ms;
    d.st.tool_len = 0; // the tool is done: the live line takes the next phase
    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    d.stopLiveLocked();
    try d.closeThinkingLocked();
    if (d.think == .done) d.think = .none; // (a step in the middle of a reply: it can think again behind it)
    d.started = true;
    const call = try Called.of(a, call_json);
    const edits = std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file");
    var got = output;
    const asked = d.asked;
    d.asked = false;
    if (asked) {
        try d.askOver();
        if (ok and edits and got.len == 0) got = d.question.diff;
    }
    const args = try js.text(a, call.arguments); // (a whole file, when one was written)
    var buf: [384]u8 = undefined;
    const what = tools.oneLine(a, &buf, call.name, args, sum);
    if (ok and edits) if (tools.editDiff(got)) |e| { // (another server's: both texts, and not where they stand)
        const own = @import("../../../../agent_tools/files/edit.zig");
        got = try own.moved(a, try own.diff(a, e.old, e.new, 3), null);
    };
    const hunk = ok and std.mem.startsWith(u8, got, "@@ ");
    if (hunk or (ok and edits)) {
        d.keepStep(.{ .ok = true, .call = call_json, .what = if (hunk) bareName(what) else what, .out = output, .change = if (hunk) got else "" });
        if (asked and !d.flows) { // it stands above already
            try d.made(call.arguments);
            d.last = .step;
            d.tall = true;
            return d.out.flush();
        }
        const s = &d.steps.items[d.steps.items.len - 1];
        try d.gap(.step);
        if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{s.id});
        try d.changed(d.out, s, true);
        d.tall = hunk;
        if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
        try d.made(call.arguments);
    } else if (ok and std.mem.eql(u8, call.name, "ask_user") and output.len > 0) {
        d.keepStep(.{ .ok = ok, .call = call_json, .what = what, .out = output });
        try d.gap(.answer);
        try d.answered(call.arguments, output);
    } else if (ok and std.mem.eql(u8, call.name, "show")) {
        // the numbered list, whichever way the pictures themselves were drawn (kitty or
        // not): a number and a name, never colour alone. Draw: the chart's own rows.
        d.keepStep(.{ .ok = ok, .call = call_json, .what = what, .out = output });
        if (std.json.parseFromSliceLeaky(std.json.Value, a, args, .{})) |v| try d.showShone(a, v) else |_| {}
    } else if (d.docked and std.mem.eql(u8, call.name, @import("../../subagents/subagent.zig").name)) {
        const title = titleOf(call.arguments, sum);
        var id = d.crew.lineOf(title); // (it stands there since that one was over)
        if (id == 0) {
            try d.helped(title, ok, output, ms);
            id = d.step_id;
        }
        if (std.mem.indexOf(u8, output, @import("../../coding/missing.zig").lost)) |i| try d.warned(output[i .. std.mem.indexOfScalarPos(u8, output, i, '\n') orelse output.len]);
        d.keepStep(.{ .id = id, .ok = ok, .call = call_json, .what = what, .out = output });
    } else if (ok and @import("../../memory/memory_tool.zig").stands(call.name, sum)) {
        d.keepStep(.{ .ok = ok, .call = call_json, .what = sum, .out = output });
        try d.settle(); // (counted with other steps nobody would see it)
        try d.gap(.deeds);
        if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
        try d.flow(0, false);
        try d.out.print("{s}{s}", .{ d.dotted(d.alone), if (d.color) theme.dim else "" });
        try d.wrapped(sum, 0, 0);
        try d.out.print("{s}\n", .{if (d.color) theme.reset else ""});
        if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
    } else {
        const x = try deeds_zig.of(d.deeds_ar.allocator(), call.name, call.arguments, if (sum.len > 0) sum else what, output, ok);
        try d.did(x);
        const group = if (d.flows) d.group else 0;
        const at = d.deeds.items.len - 1;
        if (std.mem.indexOf(u8, output, @import("../../coding/missing.zig").lost)) |i| try d.warned(output[i .. std.mem.indexOfScalarPos(u8, output, i, '\n') orelse output.len]);
        d.keepStep(.{ .group = group, .ok = !x.bad, .call = call_json, .what = what, .out = output, .how = x.how });
        d.deeds.items[at].step = d.step_id;
    }
    try d.out.flush();
}

/// A file was changed: what could not be changed in it before is put right.
pub fn made(d: *Display, args: std.json.Value) !void {
    const path = if (args == .object) args.object.get("path") orelse return else return;
    if (path != .string) return;
    try d.settle(); // (it has a line of its own)
    try d.deeds.append(d.gpa, .{ .deed = .{ .line = "", .change = try d.deeds_ar.allocator().dupe(u8, path.string) } });
    d.since = d.deeds.items.len;
}

/// "Changed a.zig at line 3", "at lines 3, 9", "a.zig: lines 3-5 replaced", "Created b.zig, 50
/// lines": the change has the numbers.
pub fn bareName(s: []const u8) []const u8 {
    for ([_][]const u8{ " at line ", " at lines " }) |x| if (std.mem.lastIndexOf(u8, s, x)) |i| return s[0..i];
    if (std.mem.endsWith(u8, s, " replaced")) if (std.mem.lastIndexOf(u8, s, ": lines ")) |i| return s[0..i];
    const i = std.mem.lastIndexOf(u8, s, ", ") orelse return s;
    return if (std.mem.endsWith(u8, s, " lines") or std.mem.endsWith(u8, s, " line")) s[0..i] else s;
}

/// "● Changed shelf/store.py   +1 -2", and the change under it (`short`: of a long one its first
/// rows).
pub fn changed(d: *Display, w: *std.Io.Writer, s: *const Step, short: bool) !void {
    const verb = std.mem.indexOfScalar(u8, s.what, ' ') orelse s.what.len;
    const path = std.mem.trim(u8, s.what[verb..], " ");
    var add: usize = 0;
    var del: usize = 0;
    var it = std.mem.splitScalar(u8, s.change, '\n');
    while (it.next()) |l| if (l.len > 0) {
        add += @intFromBool(l[0] == '+');
        del += @intFromBool(l[0] == '-');
    };
    try d.file(w, s.what[0..verb], path, add, del, "");
    if (s.change.len == 0) return;
    var look = d.looks(path);
    if (short and tools.longer(s.change)) look.most = tools.first_rows;
    try tools.renderHunk(w, s.change, look);
}

/// The line over a change, here and in /diff. `instead`: what stands there, not lines.
pub fn file(d: *Display, w: *std.Io.Writer, verb: []const u8, path: []const u8, add: usize, del: usize, instead: []const u8) !void {
    const c = d.color;
    const off = if (c) theme.reset else "";
    try d.flowTo(w, 0, false);
    try w.splatByteAll(' ', d.margin() -| 2);
    try w.print("{s}" ++ theme.dot ++ "{s} {s}{f}{s} {f}", .{ if (c) theme.good else "", off, if (c) theme.bold else "", text.safe(verb), off, text.safe(path) });
    if (add + del > 0) try w.writeAll(text.sep);
    if (add > 0) try w.print("{s}+{d}{s}", .{ if (c) theme.good else "", add, off });
    if (add > 0 and del > 0) try w.writeAll(" ");
    if (del > 0) try w.print("{s}-{d}{s}", .{ if (c) theme.bad else "", del, off });
    if (instead.len > 0) try w.print(text.sep ++ "{s}{s}{s}", .{ if (c) theme.dim else "", instead, off });
    try w.writeAll("\n");
}

/// How a change of `path` is drawn.
pub fn looks(d: *const Display, path: []const u8) tools.Look {
    return .{ .color = d.color, .margin = d.margin(), .width = @min(d.width -| 1, cap - 2), .th = d.th, .flows = d.flows, .lang = .of(std.mem.trimStart(u8, std.fs.path.extension(path), ".")) };
}

/// "When does a book become late?  After 30 full days", for each question.
pub fn answered(d: *Display, args: std.json.Value, output: []const u8) !void {
    const qs: []const std.json.Value = if (args == .object) if (args.object.get("questions")) |v| if (v == .array) v.array.items else &.{} else &.{} else &.{};
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) {
        var q: []const u8 = "";
        var head: []const u8 = "";
        if (i < qs.len and qs[i] == .object) for ([_][]const u8{ "header", "question" }, [_]*[]const u8{ &head, &q }) |k, x| if (qs[i].object.get(k)) |v| if (v == .string) {
            x.* = v.string;
        };
        // (the line begins with the question or its short name, and either can have ": " in it)
        const at = std.mem.indexOf(u8, l, ": ") orelse 0;
        const from = for ([_][]const u8{ q, head }) |x| {
            if (x.len > 0 and std.mem.startsWith(u8, l, x) and std.mem.startsWith(u8, l[x.len..], ": ")) break x.len + 2;
        } else if (at > 0) at + 2 else 0;
        q = if (q.len == 0) l[0..at] else @import("../../permissions/ask.zig").short(q, "")[0];
        const answer = if (std.mem.endsWith(u8, l, " (Recommended)")) l[from .. l.len - " (Recommended)".len] else l[from..];
        try d.flow(0, false);
        try d.out.print("{s}{s}{f}{s}  {f}\n", .{ d.dotted(d.alone and i == 0), if (d.color) theme.dim else "", text.safe(q), if (d.color) theme.reset else "", text.safe(answer) });
    }
}

/// show's numbered lines from its arguments (gallery, compare, choose): a number and a
/// name each, the source beside it where the name is not the source. Empty otherwise.
fn shownLines(a: std.mem.Allocator, args: std.json.Value) ![]const []const u8 {
    if (args != .object) return &.{};
    const req = switch (try show_core.parse(a, args.object)) {
        .ok => |r| r,
        .no => return &.{},
    };
    if (req.mode == .draw) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (req.items, 0..) |it, i| {
        const nm = try it.shownName(a);
        const src = it.source();
        try out.append(a, if (std.mem.eql(u8, nm, src)) try std.fmt.allocPrint(a, "{d}. {s}", .{ i + 1, nm }) else try std.fmt.allocPrint(a, "{d}. {s} ({s})", .{ i + 1, nm, src }));
    }
    return out.items;
}

/// show draw as mermaid source (the model's own, or its chart data turned into one).
fn drawSource(a: std.mem.Allocator, args: std.json.Value) !?[]const u8 {
    if (args != .object) return null;
    const req = switch (try show_core.parse(a, args.object)) {
        .ok => |r| r,
        .no => return null,
    };
    if (req.mode != .draw) return null;
    return if (req.mermaid.len > 0) req.mermaid else try show_core.chartMermaid(a, req.chart.?, req.title);
}

/// What a show call puts under its step line: the numbered pictures (the kitty drawing of
/// them, where the terminal has one, comes through the pictures sink), or the chart drawn
/// by charts/mermaid.zig, its source where a picture does not fit.
pub fn showShone(d: *Display, a: std.mem.Allocator, args: std.json.Value) !void {
    if (drawSource(a, args) catch null) |src| {
        try d.gap(.answer);
        const room = d.width -| (d.margin() + 2);
        if (try mermaid.draw(a, src, room, d.th)) |rows| {
            for (rows) |row| {
                try d.flow(0, false);
                try d.indent();
                try d.out.print("{s}\n", .{row});
            }
            return;
        }
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, src, "\n"), '\n');
        while (lines.next()) |l| {
            try d.flow(0, false);
            try d.indent();
            try d.out.print("{f}\n", .{text.safe(std.mem.trimEnd(u8, l, "\r"))});
        }
        return;
    }
    const lines = try shownLines(a, args);
    if (lines.len == 0) return;
    try d.gap(.answer);
    for (lines) |l| {
        try d.flow(0, false);
        try d.indent();
        try d.out.print("{s}{f}{s}\n", .{ if (d.color) theme.dim else "", text.safe(l), if (d.color) theme.reset else "" });
    }
}

/// Where a row of `free` columns ends in `s`: after a space, or in a word that is too long.
pub fn breakAt(s: []const u8, free: usize) usize {
    var i: usize = 0;
    var w: usize = 0;
    var gap_at: usize = 0;
    while (i < s.len) {
        const n = text.next(s, i);
        w += text.width(s[i..n]);
        if (w > free) break;
        i = n;
        if (s[i - 1] == ' ') gap_at = i;
    }
    if (i == s.len) return i;
    return if (gap_at > i / 2) gap_at else @max(i, text.next(s, 0));
}

/// The mark in the margin of a line that begins something.
pub fn bullet(d: *Display, colour: []const u8) !void {
    try d.flow(0, false);
    try d.out.splatByteAll(' ', d.margin() -| 2);
    if (d.color) try d.out.print("{s}" ++ theme.dot ++ theme.reset ++ " ", .{colour}) else try d.out.writeAll(theme.dot ++ " ");
}

/// What the user's own command said: all of it, up to a screenful's worth.
pub fn printed(d: *Display, s: []const u8) !void {
    try d.gap(.step);
    d.tall = true;
    const max = 200;
    var it = std.mem.splitScalar(u8, s, '\n');
    const over = (std.mem.count(u8, s, "\n") + 1) -| max;
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) if (n >= over and (n > 0 or l.len > 0)) {
        if (n == over and over > 0) try d.out.print("  … {d} lines before this\n", .{over});
        try d.flow(0, true);
        try d.indent();
        try d.out.print("{f}\n", .{text.safe(std.mem.trimEnd(u8, l, "\r"))});
    };
    try d.out.flush();
}

/// What an approval question is about, above it: a change (its file, then the diff) or
/// a command, every line of it.
pub fn onDiff(ctx: *anyopaque, what: []const u8, diff: []const u8) !void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.st.tool_len = 0;
    d.stopLiveLocked();
    try d.closeThinkingLocked();
    if (d.panel != null and diff.len == 0) { // it stands in the question itself
        d.gpa.free(d.about);
        d.about = &.{};
        d.about = try d.gpa.dupe(u8, what);
        return d.out.flush();
    }
    try d.askBegins(diff);
    d.started = true;
    var it = std.mem.splitScalar(u8, what, '\n');
    try d.bullet(theme.live);
    const first = it.first();
    const verb = if (d.color) std.mem.indexOfScalar(u8, first, ' ') orelse 0 else 0;
    if (verb > 0) try d.out.print(theme.bold ++ "{f}" ++ theme.reset, .{text.safe(first[0..verb])});
    try d.wrapped(first[verb..], verb, 2);
    try d.out.writeAll("\n");
    while (it.next()) |l| {
        try d.flow(2, false);
        try d.indent();
        try d.out.writeAll("  ");
        try d.wrapped(l, 0, 2);
        try d.out.writeAll("\n");
    }
    if (diff.len > 0) {
        const k = d.looks(first);
        try tools.renderHunk(d.out, diff, k);
    }
    try d.askEnds();
    try d.out.flush();
}

test "show in the terminal: numbered lines from the arguments, and a chart as mermaid" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"mode\":\"compare\",\"items\":[{\"path\":\"a.png\",\"label\":\"Red\"},{\"url\":\"https://x.example/b.jpg\",\"caption\":\"Blue\"}]}", .{});
    const lines = try shownLines(a, v);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("1. Red (a.png)", lines[0]);
    try std.testing.expectEqualStrings("2. Blue (https://x.example/b.jpg)", lines[1]);
    const draw = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"mode\":\"draw\",\"chart\":{\"kind\":\"bar\",\"labels\":[\"a\"],\"series\":[{\"values\":[2]}]}}", .{});
    try std.testing.expectEqual(@as(usize, 0), (try shownLines(a, draw)).len);
    const src = (try drawSource(a, draw)).?;
    try std.testing.expect(std.mem.indexOf(u8, src, "xychart-beta") != null and std.mem.indexOf(u8, src, "bar [2]") != null);
    const given = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"mode\":\"draw\",\"mermaid\":\"graph TD\\n A-->B\"}", .{});
    try std.testing.expectEqualStrings("graph TD\n A-->B", (try drawSource(a, given)).?);
    const junk = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"mode\":\"nope\"}", .{});
    try std.testing.expectEqual(@as(usize, 0), (try shownLines(a, junk)).len);
    try std.testing.expect((try drawSource(a, junk)) == null);
}
