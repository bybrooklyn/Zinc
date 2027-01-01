//! Scrolling, and the views that lie over the chat.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const tasks = @import("../slash_commands/tasks.zig");
pub const Pane = @import("../screen/pane.zig").Pane;
const under_zig = @import("../screen/under.zig");
pub const text = @import("../screen/text.zig");
const at_mouse = @import("../typing/at_mouse.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;
const Look = Composer.Look;
const long = Composer.long;

/// In how many ms scrolling goes on. (Far away fewer pictures, not a longer way.)
pub fn slideIn(b: *const Composer) i32 {
    if (b.slide.left == 0) return long;
    const step: i64 = if (b.far) 125 else 8;
    const cap: i64 = if (b.far) 125 else 33;
    return @intCast(std.math.clamp(b.slid_at + step - term.nowMs(), 0, cap));
}

/// The rows of it that are due. False: nothing moved.
pub fn slid(b: *Composer) bool {
    if (b.slide.left == 0 or b.slideIn() > 0) return false;
    const now = term.nowMs();
    const by = b.slide.step(now);
    b.slid_at = now; // (also when it is not a whole row yet: looked at again with the next picture)
    if (by == 0) return false;
    switch (b.slides) {
        .text, .end => {
            const x = b.dock.front() orelse return false;
            const top, const base = .{ x.top, x.base };
            b.dock.scroll(by);
            if (b.slides == .end and b.slide.left == 0) b.dock.scroll(std.math.maxInt(i32)); // (more may have come)
            if (std.meta.eql(top, x.top) and base == x.base) b.slide.stop(); // there is no more of it
        },
        .panel => if (b.panel) |p| for (0..@abs(by)) |_| p.turn(std.math.sign(by)) else b.slide.stop(),
        .menu => if (b.menu.open()) b.menu.turn(by) else b.slide.stop(),
    }
    return true;
}

/// One report of the wheel or the trackpad over a list: a row.
pub fn slideBy(b: *Composer, of_: @FieldType(Composer, "slides"), by: isize) void {
    if (b.slides != of_) b.slide.stop();
    b.slides = of_;
    b.slide.push(by, term.nowMs());
}

/// So many rows, for a key; `end`: to the newest ones. A long way begins near its end.
pub fn slideTo(b: *Composer, by: isize, end: bool) void {
    const page = b.dock.page();
    const near = std.math.clamp(by, -page, page);
    if (by != near) b.dock.scroll(by - near);
    b.slides = if (end) .end else .text;
    b.slide.go(near, term.nowMs());
}

/// What the button says while the text is scrolled up, and how one takes it.
pub fn wayBack(b: *Composer, comptime how: []const u8) []const u8 {
    if (b.dock.below() == 0) return "";
    return if (b.dock.front().?.more) "New text below" ++ text.sep ++ how else "Jump to the end" ++ text.sep ++ how;
}

pub fn slideToEnd(b: *Composer) void {
    b.slideTo(@intCast(b.dock.below()), true);
}

/// The subagents and jobs, those at work first. `old`: also those of this chat that are over.
pub fn listed(b: *Composer, a: std.mem.Allocator, old: bool) ![]under_zig.Item {
    var all: std.ArrayList(under_zig.Item) = .empty;
    const crew = &b.c.disp.crew;
    try crew.list(a, &all, false);
    if (b.jobs()) |s| try tasks.list(s, a, &all, null);
    if (old) try crew.list(a, &all, true);
    if (old) if (b.jobs()) |s| try tasks.list(s, a, &all, crew.jobs);
    return all.items;
}

/// The text of a subagent or job that shows in the chat's place. (A question of the chat's needs
/// what stands over it: until it is answered the chat shows.)
pub fn pane(b: *const Composer) ?*Pane {
    return if (b.asking()) null else if (b.view) |l| l.pane else null;
}

pub fn openView(b: *Composer, key_: under_zig.Key) !void {
    if (b.big != null) b.closeBig();
    if (b.dock.scr == null) return b.say("to look inside, set Stays after leaving to Nothing in /config");
    var l: Look = undefined;
    if (key_.job) {
        const j = (b.jobs() orelse return).get(key_.id) orelse return;
        l = .{ .key = key_, .job = j, .pane = try Pane.create(b.c.gpa, &b.dock, &b.c.disp) };
    } else {
        const x = b.c.disp.crew.get(key_.id) orelse return;
        l = .{ .key = key_, .one = x, .pane = x.pane orelse return };
    }
    b.closeView();
    b.view = l;
    b.dock.turnTo(&l.pane.sheet);
}

/// The chat again.
pub fn closeView(b: *Composer) void {
    const l = b.view orelse return;
    at_mouse.shut(b); // (it can stand on the text that goes now)
    b.view = null;
    b.dock.turnTo(null);
    b.from = null; // (a mark that was begun in the other text)
    b.clicked = null;
    b.text_n = 0;
    if (l.one == null) l.pane.destroy();
}

/// The subagents of a chat that is over go once nobody looks at them.
pub fn swept(b: *Composer) void {
    const crew = &b.c.disp.crew;
    if (b.view) |l| if (l.one) |x| if (crew.left(x)) b.closeView();
    crew.sweep();
}

/// The last step in sight opens where it stands.
pub fn openNear(b: *Composer) !void {
    const id = b.dock.front().?.stepNear(b.dock.rows - b.dock.h);
    if (id > 0) try b.unfold(id) else b.say("nothing has run yet");
}
