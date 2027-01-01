//! The rows of the box, drawn.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const under_zig = @import("../screen/under.zig");
pub const theme = @import("../screen/theme.zig");
pub const Dock = @import("../screen/dock.zig").Dock;
pub const Row = @import("../typing/menu.zig").Row;
pub const Waiting = @import("../typing/waiting.zig").Waiting;
const cmds = @import("../slash_commands/commands.zig");
const jobs_zig = @import("../../../agent_tools/shell/jobs.zig");
const info = @import("../who_answers/remote_info.zig");
pub const count = @import("../screen/stats.zig").count;
pub const text = @import("../screen/text.zig");
pub const begin = @import("../who_answers/begin.zig");
const loop = @import("../loop.zig");
pub const left = loop.left;
const Composer = loop.Composer;

/// What Tab, or Right at the line's end, would add to it: grey, and nothing of the message yet.
pub fn ghost(b: *const Composer) []const u8 {
    return if (b.ed.searching or b.ed.pasting or b.ed.cur < b.ed.line().len) "" else b.menu.ghost();
}

pub fn planning(b: *const Composer) bool {
    return if (b.c.coder) |k| k.planning else false;
}

/// A word to the user, under the line until the next key.
pub fn say(b: *Composer, s: []const u8) void {
    b.said_n = @min(s.len, b.said.len);
    @memcpy(b.said[0..b.said_n], s[0..b.said_n]);
}

/// "12s   1.2K tokens": whole seconds, tenths would never stand still.
pub fn figures(buf: []u8, ms: i64, tokens: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var a: [24]u8 = undefined;
    w.print("{s}", .{under_zig.List.whole(&a, ms)}) catch {};
    if (tokens > 0) w.print(text.sep ++ "{s} tokens", .{count(a[0..16], tokens)}) catch {};
    return w.buffered();
}

/// What goes on, without the flashes: a text shows once it has been true for a quarter of a
/// second. The line it is at goes on counting in the same text: a file is written faster than a
/// quarter of a second for each.
pub fn steady(b: *Composer, what: []const u8, now: i64) []const u8 {
    const h = std.hash.Wyhash.hash(0, @import("../screen/live.zig").same(what));
    if (h != b.next_text) {
        b.next_text = h;
        b.next_at = now;
    }
    const new = h != b.text_is and (b.text_n == 0 or now - b.next_at >= 250 or !b.was_busy);
    if (new or h == b.text_is) {
        b.text_n = @min(what.len, b.text_b.len);
        @memcpy(b.text_b[0..b.text_n], what[0..b.text_n]);
    }
    if (new) {
        b.text_is = h;
        b.lit_at = now;
    }
    b.was_busy = true;
    return text.completePrefix(b.text_b[0..b.text_n]);
}

pub fn jobs(b: *const Composer) ?*jobs_zig.Jobs {
    return if (b.c.coder) |k| k.jobs else null;
}

/// The live line's colour, for a step that has been running for `ms`.
pub fn warm(b: *Composer, v: *Dock.View, now: i64, ms: i64) void {
    v.heat = theme.heat(ms);
    // (not far away: there the light moves with every picture and rewrites the whole line)
    if (!b.far and b.theme.full and b.theme.bg != null and !b.dock.mono) v.shine = b.shine.go(now, ms, text.width(v.now));
}

pub fn turn(b: *const Composer, now: i64) []const u8 {
    return theme.spin[@intCast(@mod(@divTrunc(now, @as(i64, if (b.far) 250 else 100)), theme.spin.len))];
}

/// A subagent or a job in the chat's place: what goes on there, whose it is, and the way back.
pub fn drawView(b: *Composer, sb: *info.Bar, now: i64) !void {
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const all = try b.listed(a, true);
    const i = for (all, 0..) |x, n| {
        if (std.meta.eql(x.key, b.view.?.key)) break n;
    } else return b.closeView();
    const x = &all[i];
    var v: Dock.View = .{ .alone = true, .whose = x.name, .right = if (all.len > 1) "left and right: the others" ++ text.sep ++ "esc goes back" else "esc goes back" };
    var nb: [64]u8 = undefined;
    if (x.is == .works) {
        v.spin = b.turn(now);
        const waits = !x.key.job and x.from == 0;
        const what = if (x.key.job) try std.mem.concat(a, u8, &.{ "Running ", if (b.view.?.job) |j| j.name else "" }) else if (waits) "Waits for its turn" else sb.now();
        v.now = b.steady(what, now);
        b.warm(&v, now, if (x.key.job) x.ms.? else if (waits) 0 else now - sb.since);
        if (!waits) v.figures = figures(&nb, x.ms orelse now - x.from, if (x.key.job) 0 else sb.tokens);
        if (!x.key.job) v.thought = sb.thought();
        if (!x.key.job) v.tail = sb.tail();
        if (!x.key.job) v.steps = sb.steps();
    }
    v.jump = b.wayBack("click");
    v.left = if (b.said_n > 0) b.said[0..b.said_n] else if (all.len > 1) try std.fmt.allocPrint(a, "{d} of {d}", .{ i + 1, all.len }) else "";
    b.dock.show(v);
}

/// Zinc's own model in the last row, while it loads and while it reads its instructions.
pub fn coming(b: *Composer, v: *Dock.View, now: i64, buf: *[96]u8) void {
    if (!b.glide.on and !b.reads) return;
    const own = b.c.eng == .remote and b.c.eng.remote.far() == null;
    if (b.glide.on) {
        v.load = &b.glide;
        if (own) { // it stands where the name will
            v.right = std.mem.trimStart(u8, v.right[v.who..], " ");
            v.who = 0;
        }
    }
    const r = @import("../who_answers/remote.zig").reading();
    if (!r.on or !own) b.reads = false;
    if (!b.reads or r.of == 0 or r.at >= r.of) {
        b.reads_at = 0;
        return;
    }
    if (b.reads_at == 0) b.reads_at = now;
    if (now - b.reads_at < 600) return; // (on a graphics card it is over by then)
    var x: [16]u8 = undefined;
    var y: [16]u8 = undefined;
    v.stage = std.fmt.bufPrint(buf, "Reading its instructions, {s} of {s}", .{ count(&x, r.at), count(&y, r.of) }) catch "";
}

/// Messages wait for the model to stand. False: there are none, or one is being changed.
/// They stand over the line as the other waiting messages do, labelled queued, until the
/// model takes them: only then do they stand in the text as sent.
pub fn heldBack(b: *Composer) bool {
    if (!begin.holds(b.c) or b.waiting.open != null) return false;
    var mb: [Waiting.shown][]const u8 = undefined;
    return b.waiting.messages(&mb).len > 0;
}

pub fn draw(b: *Composer, sb: *info.Bar) void {
    const now = term.nowMs();
    if (b.panel != null and now >= b.typing) b.stand(now);
    b.dock.turnTo(if (b.pane()) |p| &p.sheet else if (b.big) |x| x.sheet else null);
    if (b.pane() != null) return b.drawView(sb, now) catch {};
    b.ed.width = b.dock.cols - 3;
    b.menu.jobs = if (b.jobs()) |s| s.any() else false;
    var v: Dock.View = .{
        .line = b.ed.line(),
        .cur = b.ed.cur,
        .sel = b.ed.selected(),
        .loose = if (b.c.coder) |k| k.modeOdd() else false,
        .right = sb.right(),
        .who = sb.wn,
        .menu = if (b.ed.searching) &.{} else b.menu.rows(),
        .ghost = b.ghost(),
        .skills = b.menu.skills,
    };
    if (b.c.coder) |k| v.says(k.modeShown());
    var wb: [Waiting.shown]Row = undefined;
    v.waiting = b.waiting.rows(&wb);
    v.tone = b.theme.user.seq();
    var nb: [400]u8 = undefined;
    var sbuf: [400]u8 = undefined;
    var rb: [128]u8 = undefined;
    var pb: std.Io.Writer.Allocating = .init(b.c.gpa);
    defer pb.deinit();
    var gb: [96]u8 = undefined;
    var mb: [96]u8 = undefined;
    var cbuf: [48]u8 = undefined;
    const checking = b.c.audit.progress(b.c.io, &cbuf); // /superverify's thread is at work
    b.coming(&v, now, &mb);
    const held = b.heldBack();
    if (b.panel) |p| {
        v.own = p.own;
        if (now >= b.typing) {
            const d = p.draw(&pb.writer, b.dock.cols, b.dock.rows -| 6, b.dock.color) catch return;
            v.panel = pb.written();
            b.drawn = d;
            v.panel_cur = if (d.cursor) |c| .{ c.row, c.col } else null;
        } else {
            v.asks = true;
            v.now = if (b.slip) "The question has only just come up" else "A question is next";
            v.hint = if (b.slip) "answer once more" else "when you stop typing";
        }
    } else if (b.works(now) and !b.ending(now)) {
        // (Esc does the nearest thing first: a chat that is scrolled up goes down, a side answer closes)
        const stops = !b.c.whole.load(.acquire) and b.dock.below() == 0 and b.under.on == null and (b.btw == null or b.btw.?.state == .none);
        const waits = b.waiting.lines() > 0;
        v.empty = if (b.eof) "ctrl+c closes it now" else if (waits) (if (stops) "up changes what waits" ++ text.sep ++ "esc stops the work and sends it" else "up edits what waits") else "Add a message";
        v.thought = sb.thought();
        v.tail = sb.tail();
        v.steps = sb.steps();
        v.deep = if (b.dock.rows < 20) 0 else 3;
        v.spin = b.turn(now);
        const what = if (b.stop.load(.acquire)) "Ending the step" else if (b.eof) "Finishing this step, then it closes" else if (b.auditing) checking orelse "Trying a finding" else sb.now();
        v.now = b.steady(what, now);
        if (std.mem.eql(u8, v.now, what)) {
            v.read = sb.read;
            b.age = now - sb.since;
        }
        b.warm(&v, now, b.age);
        var ca: [16]u8 = undefined;
        var cb: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&rb);
        if (!b.auditing) if (checking) |p| w.print("{s}" ++ text.sep, .{p}) catch {};
        if (sb.read[1] > 0) w.print("{s} of {s}" ++ text.sep, .{ count(&ca, sb.read[0]), count(&cb, sb.read[1]) }) catch {};
        if (left(now - sb.since, sb.read)) |secs| w.print("about {d}s left" ++ text.sep, .{secs}) catch {};
        if (stops and !waits and !b.eof) w.writeAll("esc stops it") catch {};
        // with a draft in the line the empty line's word is not there: say it here instead
        if (waits and b.ed.line().len > 0 and b.waiting.open == null) w.writeAll(if (stops) "up changes what waits" ++ text.sep ++ "esc stops the work and sends it" else "up edits what waits") catch {};
        if (sb.read[1] == 0 and !b.c.disp.crew.live) if (b.jobs()) |s| if (s.waits.load(.acquire) and now - b.lit_at > 2000) {
            w.writeAll(text.sep ++ "ctrl+b to the background") catch {};
        };
        v.hint = w.buffered();
        b.pace.see(sb.tokens, now);
        v.figures = figures(&nb, now - b.since, if (b.c.whole.load(.acquire)) 0 else b.pace.shown); // (no model is at work there)
    } else if (b.tidy) {
        b.was_busy = false;
        v.spin = b.turn(now);
        v.now = "Shortening the chat";
        b.warm(&v, now, now - b.tidy_at);
        const waits = b.waiting.lines() > 0 and b.waiting.open == null;
        if (waits and b.ed.line().len > 0) v.hint = "up edits what waits";
        v.empty = if (waits and b.ed.line().len == 0) "up edits what waits" else if (b.planning()) "Say what to plan, or / for commands" else "Ask for a change, or / for commands";
    } else {
        b.was_busy = false;
        // a message that is not taken up at once never stands there without a word
        // (and one that is does not stand there first as if it had to wait)
        if (!held and b.waiting.any() and (b.held_at == 0 or now - b.held_at < 150)) v.waiting = &.{};
        if (held) {
            if (b.held_at == 0) b.held_at = now;
            v.spin = b.turn(now);
            v.now = b.glide.words(&gb, begin.name);
            b.warm(&v, now, now - b.held_at);
            v.figures = figures(&nb, now - b.held_at, 0);
            v.hint = "up edits what waits" ++ text.sep ++ "esc takes it back";
            v.empty = "Add a message";
        } else if (!b.waiting.any()) b.held_at = 0 else if (b.held_at == 0) b.held_at = now else if (now - b.held_at > 700) {
            v.spin = b.turn(now);
            v.now = "Getting ready";
            b.warm(&v, now, now - b.held_at);
            v.figures = figures(&nb, now - b.held_at, 0);
            if (b.waiting.open == null) v.hint = "up edits what waits";
        }
        if (!held and !b.waiting.any()) if (checking) |p| {
            v.spin = b.turn(now);
            v.now = p;
            b.warm(&v, now, 0);
        };
        if (!held) v.empty = if (b.planning()) "Say what to plan, or / for commands" else "Ask for a change, or / for commands";
    }
    if (b.waiting.open != null) v.left = "enter keeps the change" ++ text.sep ++ "empty it to drop the message" ++ text.sep ++ "esc leaves it as it was" else if (cmds.own(v.line) != null) v.left = "enter runs it in your shell, and Zinc sees what it says";
    if (b.ed.searching) {
        v.left = std.fmt.bufPrint(&sbuf, "earlier messages with \"{s}\"", .{b.ed.search_query.items[0..@min(b.ed.search_query.items.len, 200)]}) catch "";
        v.right = "ctrl+r older" ++ text.sep ++ "enter takes it" ++ text.sep ++ "esc back";
    } else if (now < b.quit_by) v.left = "ctrl+c again quits" else if (b.said_n > 0) v.left = b.said[0..b.said_n];
    v.jump = if (v.panel.len > 0) b.wayBack("click") else b.wayBack("click or esc");
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    var aw: std.Io.Writer.Allocating = .init(ar.allocator());
    if (b.btw) |*x| x.rows(&aw.writer, ar.allocator(), b.dock.cols, if (x.made) @max(3, b.dock.rows -| 14) else @max(3, b.dock.rows / 3), b.dock.color, &b.theme) catch {};
    v.aside = aw.written();
    var uw: std.Io.Writer.Allocating = .init(ar.allocator());
    const all = b.listed(ar.allocator(), b.under.on != null and b.under.all) catch &.{};
    b.under.follow(all);
    if (all.len > 0) b.under.rows(&uw.writer, all, @max(2, (b.dock.rows -| 8) / 2), b.dock.wide() - 2, if (b.dock.color) b.theme.blue.seq() else null, now) catch {};
    v.under = uw.written();
    v.listed = b.under.on != null;
    if (v.listed and v.left.len == 0) v.left = if (b.dock.scr != null) "enter looks inside" ++ text.sep ++ "esc goes back" else "esc goes back"; // (the terminal's own history has no place for it)
    if (v.left.len == 0 and b.kept != null) v.left = "draft kept, ctrl+s";
    var tw: std.Io.Writer.Allocating = .init(ar.allocator());
    if (b.start.on) {
        v.start = true;
        const used = 8 + @min(b.dock.starts.items.len, 10) + v.menu.len + b.dock.scrTotal();
        b.start.draw(&tw.writer, b.dock.rows -| used, b.dock.wide() - 2, b.dock.color) catch {};
        v.recent = tw.written();
        if (b.start.at != null) {
            v.listed = true;
            v.left = "enter opens it" ++ text.sep ++ "esc goes back";
        }
    }
    b.dock.show(v);
}
