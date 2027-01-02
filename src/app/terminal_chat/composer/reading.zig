//! The thread that reads the keys: when it looks, sleeps and draws again.
const std = @import("std");
pub const term = @import("../screen/term.zig");
pub const notify = @import("../screen/notify.zig");
pub const keys = @import("../typing/keys.zig");
const leaving = @import("../saved_chats/leaving.zig");
const info = @import("../who_answers/remote_info.zig");
pub const text = @import("../screen/text.zig");
pub const begin = @import("../who_answers/begin.zig");
const at_mouse = @import("../typing/at_mouse.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;
pub const Still = loop.Still;
const long = Composer.long;

/// /clear: nothing goes on, and it is about nothing yet.
pub fn cleared(b: *Composer) void {
    b.dock.lock();
    defer b.dock.unlock();
    if (b.big != null) b.closeBig();
    b.title.over();
    b.titled();
}

/// A word on the desktop, when nobody seems to be looking. With the dock's lock held.
pub fn notice(b: *Composer, head: []const u8, body: []const u8) void {
    if (!b.c.notify or !(if (b.looks) |l| !l else term.nowMs() - b.last_key > 20_000)) return;
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const title = std.fmt.allocPrint(a, "{s}{s}{s}", .{ head, if (b.title.what().len > 0) ": " else "", b.title.what() }) catch return;
    const seq = blk: {
        b.dock.unlock();
        defer b.dock.lock();
        break :blk notify.say(b.c.io, a, title, body);
    };
    if (seq) |s| b.dock.raw(s);
}

pub fn run(b: *Composer) void {
    var buf: [4096]u8 = undefined;
    var sb: info.Bar = .{};
    var fresh = true; // nothing is drawn yet: no waiting for a key
    defer {
        b.dock.lock();
        b.dock.shared = false;
        b.dock.unlock();
    }
    var fed: i64 = 0; // the last byte
    var shown: i64 = 0; // the last picture
    var still: Still = .{};
    while (!b.quit.load(.acquire)) {
        if (b.frozen.load(.acquire)) { // (/restart's hand-over: keys not read stay in the terminal)
            std.Io.sleep(b.c.io, .fromMilliseconds(2), .awake) catch {};
            continue;
        }
        var eof = false;
        b.dock.lock();
        const beat = b.rhythm();
        const due = b.dock.due() orelse long;
        const idle = still.wait(b.atRest(), b.nap(), beat);
        const soon: i32 = if (b.clicked != null) @intCast(std.math.clamp(b.open_at - term.nowMs(), 0, 250)) else long;
        b.dock.unlock();
        const wait: i32 = if (fresh) 0 else @min(due, soon, b.slideIn(), if (b.patience()) |ms| @min(@as(i32, @intCast(std.math.clamp(fed + ms - term.nowMs(), 0, ms))), if (b.pasting()) idle else due) else idle);
        var n: usize = 0;
        if (b.early.items.len > 0) {
            n = @min(buf.len, b.early.items.len);
            @memcpy(buf[0..n], b.early.items[0..n]);
            b.early.replaceRangeAssumeCapacity(0, n, &.{});
        } else n = term.readSome(0, &buf, wait, &eof);
        fresh = false;
        const more = n == buf.len and term.moreInput(0); // a paste still arriving: drawn at its end
        const shows = b.pane();
        if (b.view) |*l| l.follow(b.c.io) catch {};
        sb.fill(b.c, if (shows) |p| &p.disp else &b.c.disp, b.dock.cols);
        b.dock.lock();
        defer b.dock.unlock();
        b.swept();
        const quiet = term.nowMs() - fed;
        if (n > 0) fed = term.nowMs();
        var typed = !eof and b.heard(buf[0..n], quiet);
        // A key may have freed what waits, by whatever layer it was read at (Enter or Esc on
        // the one being changed, Up and Down off it, one taken back): the chat thread looks
        // again, so nothing is left waiting here with nothing running.
        if (b.waiting.any()) b.cond.signal(b.c.io);
        if (b.clicked) |at| if (term.nowMs() >= b.open_at) {
            b.openAt(at) catch {};
            typed = true; // (it shows, and has something to say)
        };
        if (b.slid()) typed = true;
        if (b.clips.late(term.nowMs())) |why| {
            b.clipped(.{ .no = why }) catch {};
            typed = true;
        }
        if (b.hand.to) |m| {
            b.hand.to = null;
            if (at_mouse.hover(b, m.y, m.x)) typed = true;
            if (b.hand.news(b.takes(m.y, m.x))) |s| b.dock.raw(s);
        }
        const end = leaving.seen(eof);
        if (end != .stay and !b.c.leave.now()) b.leave(end);
        if (end == .lost) return; // (nobody sees it, and nothing can be typed)
        if (eof) {
            b.eof = true;
            b.stop.store(true, .release);
            b.cond.signal(b.c.io);
            return;
        }
        if (term.continued()) b.resumed();
        if (b.panel) |p| if (p.aside) |x| if (p.state == .open) {
            b.lent(x);
            p.state = .done;
            b.cond.signal(b.c.io);
            fresh = true;
            continue;
        };
        const resized = b.dock.resize();
        const filled = b.menu.fill() or b.start.take(b.c.io);
        if (b.panel) |p| if (p.gone) |g| if (g.load(.acquire) and p.state == .open) {
            p.state = .closed;
            b.cond.signal(b.c.io);
        };
        b.owed();
        if (resized or b.asking() or b.pane() != shows) at_mouse.shut(b) else at_mouse.covered(b);
        if (b.pane() != shows) { // what goes on is another's now
            fresh = true;
            b.dock.marked();
            continue;
        }
        // nothing goes on and nothing changed: the same picture is not even put together again
        const now = term.nowMs();
        const on_way = begin.now.load(.acquire);
        b.glide.go(now, if (on_way) |g| (if (g.state.load(.acquire) == .loads) &g.load else null) else null);
        if (on_way) |g| if (!g.told and g.state.load(.acquire) != .loads) {
            g.told = true;
            b.push(.stands) catch {};
        };
        b.barred(now);
        const rest = b.atRest() and (if (b.jobs()) |s| s.running() == 0 else true);
        const says = sb.hash();
        if (still.holds(rest, says, (n > 0 and !b.hand.only) or typed or resized or filled or b.dock.due() != null)) continue;
        // (new words wait for the next picture; far away the wheel does too, and the figures alone are no reason for one)
        const later = if (b.far) b.dock.due() != 0 and now - shown < beat else (b.dock.soon() or b.hand.only) and now - shown < beat;
        if (more or (b.pasting() and now - shown < 500) or (!typed and !resized and !filled and later)) continue;
        b.draw(&sb);
        shown = now;
        still.drawn(rest, says);
    }
}

/// What came from the terminal, `quiet` ms after the byte before it. True: more than the wheel
/// turned.
pub fn heard(b: *Composer, s: []const u8, quiet: i64) bool {
    var typed = false;
    // The mark that ends a paste can be lost, or come in two parts. A pause in a paste is no
    // Escape key; after a long one the paste is over, and with a key of the user's too.
    const over = b.pasting() and if (s.len == 0) quiet >= b.patience().? else b.ed.parser.alone(s, quiet >= @as(i64, if (b.far) 1000 else 300));
    if (over) {
        _ = b.ed.parser.timeout();
        b.key(.paste_end) catch {};
        typed = true;
    } else if (s.len == 0 and !b.pasting() and quiet >= b.patience() orelse return false) if (b.ed.parser.timeout()) |k| {
        typed = true; // (Escape: it is one once no more bytes came)
        b.key(k) catch {};
    };
    b.hand.only = s.len > 0;
    for (s) |x| if (b.ed.parser.feed(x)) |k| {
        if (k == .mouse and k.mouse.what == .move) {
            b.hand.to = k.mouse;
            continue;
        }
        b.hand.only = false;
        typed = typed or (k != .mouse and k != .clip);
        b.key(k) catch {};
    };
    return typed;
}

/// A question, or a list that the user opened, stands instead of the line.
pub fn asking(b: *const Composer) bool {
    return b.panel != null and b.stood > 0;
}

/// A question that has just come up is not read yet: what would answer it was on its way to
/// the line. The Enter after a message that was read over once more must not allow a command.
pub fn tooEarly(b: *const Composer, k: keys.Key, now: i64) bool {
    if (b.asked_for or !(k == .enter or k == .char or k == .paste_begin)) return false;
    return b.stood == 0 or now < b.stood + @as(i64, if (b.ed.line().len > 0) 1200 else if (b.again) 300 else 600);
}

/// The question shows from now on.
pub fn stand(b: *Composer, now: i64) void {
    if (b.stood > 0) return;
    b.stood = now + @as(i64, if (b.far) 200 else 0); // (until it is there, over ssh)
    const s = b.ed.line();
    if (b.slip and s.len > 0 and text.next(s, 0) == s.len) b.ed.reset(); // that letter was no message
    b.slip = false;
}

/// How long after the last byte, in ms, something begun is taken for all there is: a paste, or
/// a sequence (it can come in two packets; after this it was the Escape key).
pub fn patience(b: *const Composer) ?i64 {
    if (b.pasting()) return if (b.far) 10_000 else 3_000;
    const p = &b.ed.parser;
    // (nobody types a packet: a line that stands still for a moment makes no Escape key of its parts)
    const awaits = b.clips.state != .idle;
    if (p.packet() != null or p.state == .st or (awaits and p.pending() and (p.state == .osc or b.clips.begun))) return 15_000;
    if (awaits and p.state == .esc) return 1_000; // (the answer can begin like this; only here an Escape key waits for it)
    if (p.state == .osc and p.said_n > 2) return 2_000; // (a paste that the terminal announces by itself)
    return if (!b.ed.parser.pending()) null else if (b.far) 100 else 40;
}

pub fn pasting(b: *const Composer) bool {
    return b.ed.pasting or if (b.panel) |p| p.pasting else false;
}

/// While nothing goes on: when to look again without a key. A command in the background is
/// looked after; else only the branch can change (`git switch` in another terminal), and a
/// key, a click or coming back to the window shows it at once.
pub fn nap(b: *const Composer) i32 {
    if (@import("builtin").os.tag == .windows) return 500; // (no signal there when the window changes its size)
    if (b.jobs()) |s| if (s.running() > 0 or s.news() != null) return 500;
    if (b.clips.state != .idle) return 500;
    var pb: [48]u8 = undefined;
    if (b.c.audit.progress(b.c.io, &pb) != null) return 500;
    return long;
}

/// Something goes on that is worth a word. Most commands are over before one could read it.
pub fn works(b: *const Composer, now: i64) bool {
    return b.busy and (b.asked or b.turn_at != 0 or now - b.quiet > 300);
}

/// ms between two pictures while nothing is typed and no words come. The light over the live line
/// and the bar need more of them than the figures.
pub fn rhythm(b: *const Composer) i32 {
    const lit = b.busy and b.panel == null and b.theme.full and b.theme.bg != null and !b.dock.mono;
    return if (b.far) 125 else if (lit) 33 else if (b.glide.on) 40 else 80;
}

/// Nothing goes on that shows.
pub fn atRest(b: *const Composer) bool {
    var pb: [48]u8 = undefined;
    if (b.c.audit.progress(b.c.io, &pb) != null) return false;
    return !b.busy and !b.tidy and !b.glide.on and !b.reads and begin.now.load(.acquire) == null and (b.view == null or b.view.?.job == null or b.view.?.ended) and b.menu.lister.on == null and b.menu.chats.on == null and (b.btw == null or b.btw.?.state != .asking) and !b.waiting.any() and b.panel == null and term.nowMs() > b.quit_by + 100;
}

/// The running step is the last one here (leaving.zig).
pub fn leave(b: *Composer, why: leaving.Why) void {
    b.c.leave.set(why);
    b.eof = true;
    b.cond.signal(b.c.io);
}

/// What was typed and not sent is there again when the chat goes on.
pub fn unsent(b: *Composer) void {
    b.dock.lock();
    defer b.dock.unlock();
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var all: std.ArrayList([]const u8) = .empty;
    _ = b.waiting.keep(&b.ed) catch false; // (one that is being changed: once, as it is now, and the draft it stands over)
    for (b.waiting.items.items) |x| if (x.what == .line) all.append(a, x.what.line.full(a) catch continue) catch return;
    for (b.now_cmds.items) |s| all.append(a, s) catch return; // (taken at the next step, but not lost when the chat is left)
    if (b.kept) |l| all.append(a, l.full(a) catch "") catch return;
    const s = b.ed.full(a) catch "";
    if (s.len > 0) all.append(a, s) catch return;
    const l = &b.c.leave;
    const stem = if (b.c.store != null and b.c.conv_id != null) std.fs.path.join(a, &.{ b.c.store.?.dir, b.c.conv_id.? }) catch return else "";
    l.typed(b.c, all.items, stem) catch {};
}
