//! Clicks, scrolling, and the list under the line.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const crew_zig = @import("../subagents/crew.zig");
pub const Pane = @import("../screen/pane.zig").Pane;
pub const keys = @import("../typing/keys.zig");
pub const theme = @import("../screen/theme.zig");
pub const Chat = @import("../repl.zig").Chat;
const panel_zig = @import("../screen/panel.zig");
const jobs_zig = @import("../../../agent_tools/shell/jobs.zig");
const info = @import("../who_answers/remote_info.zig");
const loop_test = @import("../loop_test.zig");
pub const History = loop_test.History;
pub const Panel = loop_test.Panel;
pub const Composer = loop_test.Composer;
pub const Typed = loop_test.Typed;
const pc = @import("../../../operating_systems/pc.zig");

/// Over ssh, for a test: `clip.copy` then sends OSC 52 to the writer it is given, and
/// touches no clipboard of this computer (no wl-copy, pbcopy, Windows clipboard or tmux).
const FarEnv = struct {
    ar: std.heap.ArenaAllocator = undefined,
    ssh: ?[:0]u8 = null,
    tmux: ?[:0]u8 = null,
    wayland: ?[:0]u8 = null,

    fn begin(f: *FarEnv) void {
        f.ar = .init(std.testing.allocator);
        const a = f.ar.allocator();
        const grab = struct {
            fn get(al: std.mem.Allocator, name: [*:0]const u8) ?[:0]u8 {
                const v = std.c.getenv(name) orelse return null;
                return std.fmt.allocPrintSentinel(al, "{s}", .{std.mem.span(v)}, 0) catch null;
            }
        };
        f.ssh = grab.get(a, "SSH_CONNECTION");
        f.tmux = grab.get(a, "TMUX");
        f.wayland = grab.get(a, "WAYLAND_DISPLAY");
        _ = pc.unsetenv("TMUX");
        _ = pc.unsetenv("WAYLAND_DISPLAY");
        _ = pc.setenv("SSH_CONNECTION", "zinc-test", 1);
    }

    fn end(f: *FarEnv) void {
        const put = struct {
            fn put(name: [*:0]const u8, old: ?[:0]u8) void {
                if (old) |v| _ = pc.setenv(name, v.ptr, 1) else _ = pc.unsetenv(name);
            }
        };
        put.put("SSH_CONNECTION", f.ssh);
        put.put("TMUX", f.tmux);
        put.put("WAYLAND_DISPLAY", f.wayland);
        f.ar.deinit();
    }
};

fn lineY(b: *Composer) u16 {
    return @intCast(b.dock.rows - b.dock.h + b.dock.hit.line);
}

/// A mouse event as the chat hands it on: under the lock, which a copy lets go of.
fn let(b: *Composer, m: keys.Mouse) !void {
    b.dock.lock();
    defer b.dock.unlock();
    try b.mouse(m);
}

/// The release copied `want` (over ssh: its OSC 52, in what the box wrote) and said so.
fn copied(b: *Composer, want: []const u8) !void {
    const a = std.testing.allocator;
    errdefer std.debug.print("expected copies {f}, box wrote {f}\n", .{ std.ascii.hexEscape(want, .lower), std.ascii.hexEscape(b.dock.o.items, .lower) });
    const enc = std.base64.standard.Encoder;
    const buf = try a.alloc(u8, enc.calcSize(want.len));
    defer a.free(buf);
    try std.testing.expectEqualStrings("Copied", b.said[0..b.said_n]);
    try std.testing.expect(std.mem.indexOf(u8, b.dock.o.items, enc.encode(buf, want)) != null);
}

test "chat composer: a click on a file's name opens the file, and one beside it does not" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const desktop = @import("../../../operating_systems/desktop.zig");
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "p/shelf");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/shelf/store.py", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stand-in", .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"$@\" >> '{s}/log.new'\nmv '{s}/log.new' '{s}/log'\n", .{ top, top, top }), .flags = .{ .permissions = .fromMode(0o755) } });
    desktop.stand_in = try std.fs.path.join(a, &.{ top, "stand-in" });
    defer desktop.stand_in = null;
    var pr: @import("../../../agent_tools/files/project.zig").Project = undefined;
    pr.root = try std.fs.path.join(a, &.{ top, "p" });
    var k: @import("../coding/coder.zig").Coder = undefined;
    k.project = &pr;
    k.home = "/nonexistent/home";
    var c: Chat = undefined;
    c.audit = .{};
    c.gpa = std.testing.allocator;
    c.io = io;
    c.coder = &k;
    var hist = History.init(c.gpa, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = c.gpa, .io = io, .fd = -1, .scr = .{ .gpa = c.gpa, .width = 60 } }, .ed = .init(c.gpa, &hist), .menu = .{ .gpa = c.gpa, .io = io }, .waiting = .{ .gpa = c.gpa } };
    defer b.deinit();
    defer b.dock.scr.?.deinit();
    var past: std.ArrayList(u8) = .empty;
    try b.dock.scr.?.add("  The bug is in shelf/store.py:25, not in shelf/gone.py:3\n", &past);
    b.dock.lock();
    defer b.dock.unlock();
    for ([_]usize{ 4, 45 }) |col| try std.testing.expect(!try b.file(.{ .row = 0, .col = col })); // a word, and a file that is not there
    try std.testing.expect(try b.file(.{ .row = 0, .col = 20 }));
    try std.testing.expectEqualStrings("Opened store.py", b.said[0..b.said_n]);
    const log = for (0..200) |_| {
        if (tmp.dir.readFileAlloc(io, "log", a, .limited(4096))) |x| break x else |_| std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    } else return error.NotOpened;
    try std.testing.expect(std.mem.indexOf(u8, log, "p/shelf/store.py") != null);
}

test "chat composer: Down goes into the list under the line, Up and Esc back, and a letter is for the line" {
    const a = std.testing.allocator;
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    c.disp.docked = true;
    var hist = History.init(a, 4);
    defer hist.deinit();
    try hist.add("an earlier one");
    var b: Composer = .{ .c = &c, .busy = true, .dock = .{ .gpa = a, .io = c.io, .fd = -1, .cols = 80, .rows = 30, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.free();
    const T = struct {
        /// The keys, a picture, and the row that has the mark; "": none.
        fn mark(x: *Composer, ks: []const keys.Key) ![]const u8 {
            for (ks) |k| try x.key(k);
            var sb: info.Bar = .{};
            x.draw(&sb);
            for (x.dock.hit.under..x.dock.hit.under + x.dock.hit.under_n) |i| if (std.mem.indexOf(u8, x.dock.was.get(i), theme.picked ++ theme.pick) != null) return x.dock.was.get(i);
            return "";
        }
    };
    const eq = std.testing.expectEqualStrings;
    const has = std.mem.indexOf;
    try eq("", try T.mark(&b, &.{ .up, .down })); // with no list these two are the history's
    try std.testing.expect(b.ed.line().len == 0 and b.under.on == null);
    c.disp.crew.start();
    const one = c.disp.crew.add("Audit site");
    c.disp.crew.begin(one);
    c.disp.crew.doing(one, "reads a.ts");
    c.disp.crew.begin(c.disp.crew.add("Audit codecs"));
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(!b.dock.hidden and b.dock.hit.under_n == 2);
    try eq("", try T.mark(&b, &.{.up})); // the history: Down comes back from it first
    try eq("an earlier one", b.ed.line());
    try eq("", try T.mark(&b, &.{.down}));
    try std.testing.expect(has(u8, try T.mark(&b, &.{.down}), "Audit site   ") != null and b.dock.hidden);
    try std.testing.expect(has(u8, try T.mark(&b, &.{ .down, .down }), "Audit codecs") != null);
    try std.testing.expect(has(u8, try T.mark(&b, &.{.up}), "Audit site   ") != null);
    try eq("", try T.mark(&b, &.{.up})); // up from the first one
    try std.testing.expect(!b.dock.hidden);
    try eq("", try T.mark(&b, &.{ .down, .escape }));
    try std.testing.expect(!b.stop.load(.acquire)); // it only left the list
    try eq("", try T.mark(&b, &.{ .down, .{ .char = .{ .b = .{ 'x', 0, 0, 0 }, .n = 1 } } }));
    try eq("x", b.ed.line());
    // a click marks a row, a click in the line goes back
    const h = b.dock.hit.under;
    try b.click(h + 1, 5);
    try std.testing.expect(has(u8, try T.mark(&b, &.{}), "Audit codecs") != null);
    try b.click(b.dock.hit.line, 5);
    try eq("", try T.mark(&b, &.{}));
    // once they are done the list is gone, and Down shows it again
    c.disp.crew.end(one, true);
    c.disp.crew.over();
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(b.dock.hit.under_n == 0);
    try std.testing.expect(has(u8, try T.mark(&b, &.{.down}), "Audit site   ") != null and b.dock.hit.under_n == 2);
    try std.testing.expect((try T.mark(&b, &.{.clear_screen})).len > 0); // the same picture anew, and still in the list
    const own = b.dock.scr; // in the terminal's own history there is no place to look inside: that is said
    b.dock.scr = null;
    try b.key(.enter);
    b.dock.scr = own;
    try std.testing.expect(b.view == null and std.mem.startsWith(u8, b.said[0..b.said_n], "to look inside, set Stays after leaving"));
    // Enter: that one in the chat's place, with nothing to type in; Esc goes back to its row
    try b.dock.scr.?.add("the chat", &b.dock.past);
    c.disp.crew.dock = &b.dock;
    const two = c.disp.crew.all.items[1];
    for ([_]*crew_zig.One{ one.?, two }, [_][]const u8{ "Look at the site.", "Look at the codecs." }) |x, t| {
        x.pane = try Pane.create(a, &b.dock, &c.disp);
        try x.pane.?.disp.said(t);
    }
    const S = struct {
        fn shows(x: *Composer, k: keys.Key, t: []const u8) !bool {
            try x.key(k);
            var sb: info.Bar = .{};
            x.draw(&sb);
            x.dock.o.clearRetainingCapacity();
            x.dock.clear();
            x.draw(&sb);
            return std.mem.indexOf(u8, x.dock.o.items, t) != null;
        }
    };
    const letter: keys.Key = .{ .char = .{ .b = .{ 'y', 0, 0, 0 }, .n = 1 } };
    try std.testing.expect(b.under.on != null and try S.shows(&b, .enter, "the site.") and b.dock.hidden);
    try std.testing.expect(has(u8, b.dock.was.get(b.dock.was.n - 1), "Audit site") != null and has(u8, b.dock.was.get(b.dock.was.n - 1), "esc goes back") != null);
    try std.testing.expect(try S.shows(&b, .right, "the codecs.") and try S.shows(&b, .right, "the site.") and try S.shows(&b, .left, "the codecs."));
    try std.testing.expect(try S.shows(&b, letter, "the codecs.") and try S.shows(&b, .enter, "the codecs."));
    try eq("x", b.ed.line()); // (from before)
    try std.testing.expect(try S.shows(&b, .escape, "the chat") and b.under.on.?.id == two.id);
    // a question needs the chat: what it is about stands there
    try std.testing.expect(try S.shows(&b, .enter, "the codecs."));
    const q = [_]panel_zig.Question{.{ .text = "Run this?", .choices = &.{.{ .label = "Yes" }} }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    b.panel = &p;
    b.typing = 0;
    try std.testing.expect(try S.shows(&b, .up, "the chat") and b.dock.over == null);
    try std.testing.expect(for (0..b.dock.was.n) |i| {
        if (has(u8, b.dock.was.get(i), "Run this?") != null) break true;
    } else false);
    b.panel = null;
    b.stood = 0;
    try std.testing.expect(try S.shows(&b, .up, "the codecs."));
    // what is pasted is for the line
    try b.key(.paste_begin);
    try std.testing.expect(b.view == null and b.under.on == null and b.ed.pasting);
    try b.key(letter);
    try b.key(.paste_end);
    try eq("xy", b.ed.line());
    // another chat: who looks at one of them sees the chat again, and only then it is freed
    try std.testing.expect(try S.shows(&b, .down, "the chat") and try S.shows(&b, .enter, "the site."));
    c.disp.crew.clear();
    try std.testing.expect(c.disp.crew.gone.items.len == 2);
    b.swept();
    try std.testing.expect(b.view == null and b.dock.over == null and c.disp.crew.gone.items.len == 0);
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(b.under.on == null and !b.dock.hidden);
    c.disp.crew.dock = null;
}

test "chat composer: scrolled up, a button leads back and the first row to its message; both take a click, and nothing moves for them" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    const d = &b.dock;
    b.slide.each = 1;
    x.c.disp.dock(&d.w, &b.theme);
    x.c.disp.flows = true;
    x.c.disp.color = true;
    d.start();
    d.cols = 100;
    d.rows = 24;
    d.scr.?.width = 100;
    try x.c.disp.said("why is it late?");
    for (0..80) |_| try d.scr.?.add("  words\n", &d.past);
    const T = struct {
        fn at(y: *Typed) isize {
            y.b.dock.stale = true;
            y.b.dock.drawn_at = 0;
            _ = y.shows("");
            return y.b.dock.scr.?.at;
        }
        fn rest(y: *Typed) isize {
            y.b.slid_at = 0;
            y.b.slide.till = 0;
            _ = y.b.slid();
            return at(y);
        }
        fn foot(y: *Typed) []const u8 {
            return y.b.dock.scr.?.foot[0..y.b.dock.scr.?.foot_n];
        }
    };
    const end = T.at(&x);
    const line = d.rows - d.h + d.at_row;
    try std.testing.expect(d.jump == null and T.foot(&x).len == 0);
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    try std.testing.expectEqual(end - 1, T.rest(&x));
    try std.testing.expect(std.mem.indexOf(u8, T.foot(&x), "Jump to the end   click or esc") != null);
    try std.testing.expect(d.jump.? == d.rows - d.h - 1 and line == d.rows - d.h + d.at_row and !x.shows("below"));
    // while it works the button has the empty row over the line
    try d.scr.?.add("  more\n", &d.past);
    b.busy = true;
    b.turn_at = 1;
    try b.waiting.push(.{ .line = .{ .shown = try b.c.gpa.dupe(u8, "and then this") } });
    try std.testing.expect(x.shows("New text below   click or esc") and T.foot(&x).len == 0 and T.at(&x) == end - 1);
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(d.jump.? - (d.rows - d.h)), "New text below") != null);
    b.busy = false;
    b.turn_at = 0;
    b.waiting.pop().?.line.deinit(b.c.gpa);
    _ = T.at(&x);
    // beside the button a click is one in the text
    try b.mouse(.{ .what = .press, .y = @intCast(d.jump.?), .x = 1 });
    try std.testing.expect(b.slide.left == 0);
    try b.mouse(.{ .what = .press, .y = @intCast(d.jump.?), .x = @intCast(d.jump_x[0]) });
    try std.testing.expectEqual(end + 1, T.rest(&x));
    try std.testing.expect(d.jump == null and T.foot(&x).len == 0);
    // the first row: to the message
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    _ = T.rest(&x);
    try b.mouse(.{ .what = .press, .y = 0, .x = 30 });
    try std.testing.expectEqual(@as(isize, 0), T.rest(&x) - @as(isize, @intCast(d.scr.?.asked() orelse 0)));
    try std.testing.expect(d.scr.?.asked() == null);
}

test "chat composer: clicks on a job whose text shows already open it anew, and none goes to the text before" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    var g: @import("../coding/coder_test.zig").Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    var s: jobs_zig.Jobs = .{ .gpa = a, .io = x.c.io };
    defer s.deinit();
    x.c.coder = &g.k;
    defer x.c.coder = null;
    g.k.jobs = &s;
    defer g.k.jobs = null;
    var ar: std.heap.ArenaAllocator = .init(a);
    const j = try ar.allocator().create(jobs_zig.Job);
    j.* = .{ .ar = undefined, .io = x.c.io, .name = "make", .id = 1, .o = .{ .root = "", .command = "make", .cache = "" }, .ask = null, .ask_ctx = &g, .from = 0, .joined = true };
    try std.testing.expectEqual(0, std.c.pipe(&j.over));
    j.ar = ar;
    try s.list.append(a, j);
    try std.testing.expect(x.shows("make"));
    const y = x.b.dock.rows - x.b.dock.h + x.b.dock.hit.under;
    for (0..4) |_| for ([_]@FieldType(keys.Mouse, "what"){ .press, .release }) |w| try x.b.mouse(.{ .what = w, .x = 5, .y = @intCast(y) });
    try std.testing.expect(x.b.view != null and x.b.view.?.key.job);
    x.b.closeView();
}

test "chat composer: the row of a right click goes with the job's text it stands on" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    var g: @import("../coding/coder_test.zig").Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    var s: jobs_zig.Jobs = .{ .gpa = a, .io = x.c.io };
    defer s.deinit();
    x.c.coder = &g.k;
    defer x.c.coder = null;
    g.k.jobs = &s;
    defer g.k.jobs = null;
    var ar: std.heap.ArenaAllocator = .init(a);
    const j = try ar.allocator().create(jobs_zig.Job);
    j.* = .{ .ar = undefined, .io = x.c.io, .name = "make", .id = 1, .o = .{ .root = "", .command = "make", .cache = "" }, .ask = null, .ask_ctx = &g, .from = 0, .joined = true };
    try std.testing.expectEqual(0, std.c.pipe(&j.over));
    j.ar = ar;
    try s.list.append(a, j);
    try x.b.openView(.{ .job = true, .id = 1 });
    try x.b.view.?.pane.command("curl https://a.example/file");
    x.b.dock.stale = true;
    _ = x.shows("");
    try x.b.mouse(.{ .what = .menu, .x = 14, .y = 0 });
    try std.testing.expect(x.b.row.there());
    x.b.closeView(); // (its text is freed: the row must not write into it afterwards)
    try std.testing.expect(!x.b.row.there() and x.b.row.on == null);
}

test "chat composer: far away the live line does not shine, the spinner steps half as often, and a slide waits an eighth of a second" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.theme = theme.from(.{ 0, 0, 0 }, true);
    var v: @TypeOf(b.dock).View = .{ .now = "Running" };
    b.far = true;
    b.warm(&v, 1000, 0);
    try std.testing.expect(v.shine == null); // (the heat colour stays; the light that rewrites the line does not come)
    b.far = false;
    b.warm(&v, 2000, 0);
    try std.testing.expect(v.shine != null);
    try std.testing.expectEqualStrings(theme.spin[0], b.turn(99));
    try std.testing.expectEqualStrings(theme.spin[1], b.turn(100));
    b.far = true;
    try std.testing.expectEqualStrings(theme.spin[0], b.turn(249));
    try std.testing.expectEqualStrings(theme.spin[1], b.turn(250));
    b.slide.left = 1;
    b.slid_at = term.nowMs();
    try std.testing.expect(b.slideIn() >= 100);
    b.far = false;
    b.slid_at = term.nowMs();
    try std.testing.expect(b.slideIn() <= 33);
}

test "chat composer: a drag over the typed text marks it as in the chat, the release copies it over ssh, typing replaces it, Backspace deletes it, an arrow drops it" {
    var env: FarEnv = .{};
    env.begin();
    defer env.end();
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.far = true; // (the screen is on another computer; the copy goes by OSC 52, as in the chat)
    const eq = std.testing.expectEqualStrings;
    try x.keys_("fix the slug");
    _ = x.shows("");
    const y = lineY(b);
    // a single click still puts the cursor there, and marks nothing
    try b.mouse(.{ .what = .press, .y = y, .x = 2 });
    try std.testing.expect(b.ed.selected() == null and b.ed.cur == 0);
    try b.mouse(.{ .what = .drag, .y = y, .x = 4 });
    try std.testing.expectEqual([2]usize{ 0, 3 }, b.ed.selected().?);
    try std.testing.expect(x.shows(theme.invert ++ "fix"));
    try let(b, .{ .what = .release, .y = y, .x = 4 });
    try copied(b, "fix");
    try std.testing.expectEqual([2]usize{ 0, 3 }, b.ed.selected().?); // (the mark stands after the copy)
    try x.keys_("X");
    try eq("X the slug", b.ed.line());
    try std.testing.expect(b.ed.selected() == null);
    // Backspace deletes the whole mark, not the letter before the cursor
    _ = x.shows(""); // (typing can move the line: press where it stands now)
    try b.mouse(.{ .what = .press, .y = lineY(b), .x = 4 });
    try b.mouse(.{ .what = .drag, .y = lineY(b), .x = 6 });
    try let(b, .{ .what = .release, .y = lineY(b), .x = 6 });
    try copied(b, "the");
    try b.key(.backspace);
    try eq("X  slug", b.ed.line());
    try std.testing.expect(b.ed.selected() == null);
    // an arrow drops it, and moves from its end
    _ = x.shows("");
    try b.mouse(.{ .what = .press, .y = lineY(b), .x = 5 });
    try b.mouse(.{ .what = .drag, .y = lineY(b), .x = 8 });
    try let(b, .{ .what = .release, .y = lineY(b), .x = 8 });
    try std.testing.expect(!std.meta.eql(b.ed.selected().?, [2]usize{ 0, 0 }));
    const end = b.ed.selected().?[1];
    try b.key(.left);
    try std.testing.expect(b.ed.selected() == null and b.ed.cur == end - 1);
    try eq("X  slug", b.ed.line());
}

test "chat composer: two presses mark the word, three the line, Shift+press extends, and one press drops the mark" {
    var env: FarEnv = .{};
    env.begin();
    defer env.end();
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.far = true;
    try x.keys_("fix the slug test");
    _ = x.shows("");
    const y = lineY(b);
    const tap = struct {
        fn f(c: *Composer, row: u16, at: u16, shift: bool) !void {
            try c.mouse(.{ .what = .press, .y = row, .x = at, .shift = shift });
            try let(c, .{ .what = .release, .y = row, .x = at, .shift = shift });
        }
    };
    // in "slug" (columns 8-11), at its second letter
    try tap.f(b, y, 2 + 9, false);
    b.click_at = term.nowMs() - 100; // (the second press is well within the count, however slow the test)
    try b.mouse(.{ .what = .press, .y = y, .x = 2 + 9 });
    try std.testing.expectEqual([2]usize{ 8, 12 }, b.ed.selected().?);
    try let(b, .{ .what = .release, .y = y, .x = 2 + 9 });
    try copied(b, "slug");
    b.click_at = term.nowMs() - 100;
    try b.mouse(.{ .what = .press, .y = y, .x = 2 + 9 });
    try std.testing.expectEqual([2]usize{ 0, 17 }, b.ed.selected().?);
    try let(b, .{ .what = .release, .y = y, .x = 2 + 9 });
    try copied(b, "fix the slug test");
    // one press elsewhere: the cursor goes there, the mark is gone, nothing is copied
    try tap.f(b, y, 2 + 5, false);
    try std.testing.expect(b.ed.selected() == null and b.ed.cur == 5 and b.said_n == 0);
    // Shift+press extends from where the cursor stands, then from the mark's fixed end
    try tap.f(b, y, 2 + 10, true);
    try std.testing.expectEqual([2]usize{ 5, 11 }, b.ed.selected().?);
    try copied(b, "he slu"); // (bytes 5..11)
    try tap.f(b, y, 2 + 14, true);
    try std.testing.expectEqual([2]usize{ 5, 15 }, b.ed.selected().?);
    try copied(b, "he slug te");
    try std.testing.expectEqualStrings("fix the slug test", b.ed.line());
}

test "chat composer: a drag over wrapped rows of the line marks across them" {
    var env: FarEnv = .{};
    env.begin();
    defer env.end();
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.far = true;
    b.dock.cols = 18; // the line wraps: "aaaa bbbb cccc" over "dddd"
    try x.keys_("aaaa bbbb cccc dddd");
    _ = x.shows("");
    try std.testing.expectEqual(@as(usize, 2), b.dock.hit.seen);
    const y = lineY(b);
    try b.mouse(.{ .what = .press, .y = y, .x = 2 + 10 });
    try b.mouse(.{ .what = .drag, .y = y + 1, .x = 2 + 1 });
    try std.testing.expectEqual([2]usize{ 10, 17 }, b.ed.selected().?);
    try std.testing.expectEqualStrings("cccc dd", b.ed.line()[10..17]);
    try std.testing.expect(x.shows(theme.invert ++ "cccc"));
    try std.testing.expect(x.shows(theme.invert ++ "dd"));
    try let(b, .{ .what = .release, .y = y + 1, .x = 2 + 1 });
    try copied(b, "cccc dd");
    try b.key(.backspace);
    try std.testing.expectEqualStrings("aaaa bbbb dd", b.ed.line()); // (10..17 of it went)
}

test "chat composer: a click on a picture stands it large; a click or Esc puts it back; a drag still marks" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    const d = &b.dock;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const picmod = @import("../../../agent_tools/files/picture.zig");
    const pic = picmod.open("shots/wide.png", try picmod.sample(a, 300, 60)).ok;
    x.c.disp.dock(&d.w, &b.theme);
    d.start();
    x.c.disp.flows = true;
    x.c.disp.color = true;
    x.c.disp.width = 100;
    x.c.disp.pics.first = 0x010203;
    d.cols = 100;
    d.rows = 30;
    d.h = 4;
    if (d.scr) |*s| s.width = 100;
    try d.scr.?.add("  words here\n", &d.past);
    // no pictures in this terminal: nothing stands, and nothing is kept
    try std.testing.expect(!try x.c.disp.pictures(&.{pic}));
    try std.testing.expectEqual(@as(usize, 0), x.c.disp.pics.saved.items.len);
    // pictures drawn: a cell of one is there, and the hand takes it
    x.c.disp.pics.on = true;
    try std.testing.expect(try x.c.disp.pictures(&.{pic}));
    const saved = x.c.disp.pics.find(0x010203).?;
    const small_cols, const small_rows = .{ saved.cols, saved.rows };
    _ = x.shows("");
    const s = d.front().?;
    const Spot = @import("../screen/screen.zig").Spot;
    var at: Spot = .{ .row = 0, .col = 0 };
    var found = false;
    outer: for (0..s.rows.items.len) |r| for (0..100) |c| if (s.pictureAt(.{ .row = r, .col = c })) |pid| {
        try std.testing.expectEqual(@as(u24, 0x010203), pid);
        at = .{ .row = r, .col = c };
        found = true;
        break :outer;
    };
    try std.testing.expect(found);
    const y: u16 = @intCast(@as(isize, @intCast(at.row)) - s.at);
    try std.testing.expect(b.takes(y, @intCast(at.col)));
    const tap = struct {
        fn f(c: *Composer, yy: u16, xx: u16) !void {
            try let(c, .{ .what = .press, .y = yy, .x = xx });
            try let(c, .{ .what = .release, .y = yy, .x = xx });
        }
    };
    // a drag from it marks, as ever, and stands nothing large
    try b.mouse(.{ .what = .press, .y = y, .x = @intCast(at.col) });
    try b.mouse(.{ .what = .drag, .y = y, .x = @intCast(at.col + 2) });
    try std.testing.expect(d.front().?.mark != null);
    try let(b, .{ .what = .release, .y = y, .x = @intCast(at.col + 2) });
    try std.testing.expect(b.big == null);
    d.front().?.mark = null;
    // a click: large, over the chat, and wider and taller than the small one, and fitting the window
    try tap.f(b, y, @intCast(at.col));
    try std.testing.expect(b.big != null);
    try std.testing.expect(b.big.?.cols > small_cols and b.big.?.rows > small_rows);
    try std.testing.expect(d.over == b.big.?.sheet);
    try std.testing.expect(d.front() == &b.big.?.sheet.scr);
    try std.testing.expect(b.big.?.rows + 3 <= d.rows - d.h);
    try std.testing.expect(b.big.?.cols + 4 <= d.cols);
    // the wheel does not put it back
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    try std.testing.expect(b.big != null);
    // a click in the text puts it back, and the release after it opens nothing under it
    try b.mouse(.{ .what = .press, .y = y, .x = @intCast(at.col) });
    try std.testing.expect(b.big == null and d.over == null);
    try b.mouse(.{ .what = .release, .y = y, .x = @intCast(at.col) });
    try std.testing.expect(b.big == null and b.clicked == null);
    // a click stands it large again, however soon after the last; Esc puts it back
    try tap.f(b, y, @intCast(at.col));
    try std.testing.expect(b.big != null);
    try b.key(.escape);
    try std.testing.expect(b.big == null and d.over == null);
    // and the text is the chat's own again, picture cells and all
    _ = x.shows("");
    try std.testing.expect(d.front().?.pictureAt(at) != null);
}

test "chat composer: a paste mark in the line is taken whole by two presses, copied in full, and deleted whole" {
    var env: FarEnv = .{};
    env.begin();
    defer env.end();
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.far = true;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~ ok" }) |s| try x.keys_(s);
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines] ok", b.ed.line());
    _ = x.shows("");
    const y = lineY(b);
    try b.mouse(.{ .what = .press, .y = y, .x = 2 + 6 });
    try let(b, .{ .what = .release, .y = y, .x = 2 + 6 });
    b.click_at = term.nowMs() - 100;
    try b.mouse(.{ .what = .press, .y = y, .x = 2 + 6 });
    try std.testing.expectEqual([2]usize{ 4, 24 }, b.ed.selected().?);
    try let(b, .{ .what = .release, .y = y, .x = 2 + 6 });
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    for (0..20) |_| try want.appendSlice(std.testing.allocator, "row\n");
    try copied(b, want.items);
    try b.key(.backspace);
    try std.testing.expectEqualStrings("see  ok", b.ed.line());
}
