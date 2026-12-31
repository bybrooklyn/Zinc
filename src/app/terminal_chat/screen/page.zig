//! What stands over the box, as a whole: /clear puts it aside with the chat that it shows
//! (takeback.zig), and /undo puts it back as it was. It is kept, not written anew: a stored chat has
//! lost what its steps looked like. In a terminal's own history nothing can be put aside.
const std = @import("std");
const Display = @import("display.zig").Display;
const Screen = @import("screen.zig").Screen;

/// Who has the screen (loop.zig): it takes a page (null: an empty one) for the one that stands there.
/// Null: it has none of its own. `hold`: nothing is drawn until it is let go.
pub const Turn = struct { ctx: *anyopaque, f: *const fn (*anyopaque, ?Screen) ?Screen, hold: *const fn (*anyopaque, bool) void };

pub const Page = struct {
    d: *Display,
    scr: Screen,
    steps: @FieldType(Display, "steps"), // so that a click still opens them
    bytes: usize,
    crew: @FieldType(@import("../subagents/crew.zig").Crew, "all"), // its subagents
    jobs: u32, // and its commands in the background: those behind this one
    last: Display.Kind,
    tall: bool,
    first: u24, // its pictures stay in the terminal's memory
    n: u24,

    /// An empty page from now on. The line that asked for it belongs to neither.
    pub fn aside(d: *Display) !?Page {
        const turn = d.turn orelse return null;
        try d.settled();
        const scr = turn.f(turn.ctx, null) orelse return null;
        d.lock.lockUncancelable(d.io); // (a click reads the steps)
        defer d.lock.unlock(d.io);
        const p: Page = .{ .d = d, .scr = scr, .steps = d.steps, .bytes = d.steps_bytes, .crew = d.crew.take(), .jobs = d.crew.jobs, .last = d.last, .tall = d.tall, .first = d.pics.first, .n = d.pics.n };
        d.steps = .empty;
        d.steps_bytes = 0;
        d.last = .none;
        d.tall = false;
        d.pics.first += d.pics.n;
        d.pics.n = 0;
        return p;
    }

    /// It stands there again; what stood there meanwhile is gone.
    pub fn back(p: *Page) !void {
        const d = p.d;
        errdefer p.drop();
        const turn = d.turn orelse return p.drop();
        try d.settled();
        d.dropPictures();
        if (turn.f(turn.ctx, p.scr)) |x| {
            var old = x;
            old.deinit();
        }
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.dropSteps(&d.steps);
        d.steps = p.steps;
        d.steps_bytes = p.bytes;
        d.crew.give(p.crew);
        d.crew.jobs = p.jobs;
        d.last = p.last;
        d.tall = p.tall;
        d.pics.first = p.first;
        d.pics.n = p.n;
    }

    pub fn drop(p: *Page) void {
        var pics = p.d.pics;
        pics.first = p.first;
        pics.n = p.n;
        pics.free(p.d.out) catch {};
        p.d.dropSteps(&p.steps);
        p.d.crew.forget(&p.crew);
        p.scr.deinit();
    }
};

test {
    _ = @import("page_test.zig");
}
