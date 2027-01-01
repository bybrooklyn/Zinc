//! The conversation on a screen of its own (docs/29): kept as it was written, so that it can be
//! scrolled, marked with the mouse and drawn again in a window of another size. Leaving the
//! chat gives the terminal back as it was before. dock.zig writes it, over its own rows.
const std = @import("std");
pub const text = @import("text.zig");
const cells = @import("cells.zig");
pub const theme = @import("theme.zig");
pub const Renderer = @import("render.zig").Renderer;
pub const writing = @import("screen_parts/writing.zig");
pub const steps = @import("screen_parts/steps.zig");
const scrolling = @import("screen_parts/scrolling.zig");
pub const Allocator = std.mem.Allocator;

/// (No line wraps by itself: a character that is wider there than here cannot push its row into the next.)
pub const enter = "\x1b[?1049h\x1b[?7l\x1b[H\x1b[2J\x1b[?1002h\x1b[?1006h";
pub const leave = "\x1b[?1002l\x1b[?1006l\x1b[r\x1b[?7h\x1b[?1049l";

/// Keys are told apart from now on, and named by a US keyboard too (kitty's protocol, flags 1 and
/// 4). Each screen of the terminal has its own setting: it comes after `enter`, and goes before `leave`.
pub const keys_on = "\x1b[>5u";
pub const keys_off = "\x1b[<u";

/// Text, changes, bars and lines across go as far as the window does. (No window is wider than this.)
pub const cap = 500;

/// The column before which text ends in a window of `width`: two are free at the right, as at the left.
pub fn edge(width: usize) usize {
    return if (width < 30) width -| 1 else @min(width, cap) - 2;
}

/// A table or a rule: where it stands in the text, and what it was drawn from. Or (`id`) a step of
/// the model's: when it is open, `src` is what stood there before.
pub const Block = struct { at: usize, to: usize = 0, margin: usize = 0, id: u32 = 0, open: bool = false, src: []u8 = &.{} };

pub const Row = struct { line: u32, from: u32, to: u32 }; // offsets in `b`: where its line begins, and its own part

/// How a line goes on in further rows of the window. It is written before the line (render.zig,
/// display.zig) and stays here: the text is wrapped anew when the window changes, and what is
/// copied is the line itself, without what is ours in it.
pub const Flow = struct {
    own: usize = 0, // columns at its start that are ours (margin, bar, line number), no text
    hang: usize = 0, // where its further rows begin; a bar in the columns before is there in each
    most: usize = 0, // the last column for prose; 0: all of them
    cut: bool = false, // anywhere, as code is, and not between words

    pub fn format(f: Flow, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("\x1b[{d};{d};{d};{d}z", .{ f.own, f.hang, f.most, @intFromBool(f.cut) });
    }

    /// The one that stands before a line. Without: as a terminal does it.
    pub fn of(line: []const u8) Flow {
        var f: Flow = .{ .cut = true };
        if (!std.mem.startsWith(u8, line, "\x1b[")) return f;
        const n = seq(line);
        if (line[n - 1] != 'z') return f;
        var it = std.mem.splitScalar(u8, line[2 .. n - 1], ';');
        for ([_]*usize{ &f.own, &f.hang, &f.most }) |x| x.* = std.fmt.parseInt(usize, it.next() orelse return .{}, 10) catch 0;
        f.cut = std.mem.eql(u8, it.next() orelse "", "1");
        return f;
    }
};
pub const Spot = struct { row: usize, col: usize };
/// Words that lie over the text, in one row of the window (at_mouse.zig).
pub const Lay = struct { y: usize, x: usize, w: usize, s: []const u8 };
pub const Shown = struct { s: std.ArrayList(u8) = .empty, known: bool = false }; // what stands in a row of the window

pub const Screen = struct {
    gpa: Allocator,
    b: std.ArrayList(u8) = .empty, // the text with its colours; a line does not count on the one before
    rows: std.ArrayList(Row) = .empty,
    width: usize = 80,
    th: *const theme.Theme = &.{},
    old: std.ArrayList(theme.Theme) = .empty, // those before: the text still has their tones
    max: usize = 6 << 20, // bytes kept
    held: usize = 0, // and so many more, where one line has all of them
    style: std.ArrayList(u8) = .empty, // the colours that are on at the end of `b`
    owed: bool = false, // ... which the new line has not got yet
    top: ?usize = null, // the first row shown; null: the newest rows
    low: bool = false, // few rows stand right above the box, not at the top of the window
    /// While the newest rows show: the first one of them lies not before this one. `fill`
    /// (dock/rows.zig) sets it to the newest row for the room there is, rows `soft` and
    /// `loose` included, so a shorter box lets the text down again at once.
    base: usize = 0,
    floor: usize = 0, // the same, for a moment (dock.zig)
    lit: ?usize = null, // the model's words come up letter by letter: so much of `b` shows (stream.zig)
    cuts: usize = 0, // so often text before the end was changed
    mark: ?[2]Spot = null, // from where the button went down to where it is
    /// Over the text of a window that is scrolled up: in its first row the message of the user's that this
    /// is the answer to, in its last one the way back (dock.zig; "": it stands elsewhere).
    foot: [500]u8 = undefined, // (with the empty columns before it)
    foot_n: usize = 0,
    over: [2]bool = .{ false, false }, // whether they stood there in the last picture
    more: bool = false, // text came since it was scrolled up
    lay: ?Lay = null,
    wipe: usize = filled, // the big name (logo.zig): so many columns of it show
    drawn: std.ArrayList(Shown) = .empty,
    high: usize = 0, // the window's rows when it was drawn (0: nothing of it stands)
    at: isize = 0, // the row that stands in its first one
    tmp: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    anew: ?struct { id: u32, at: usize } = null, // what comes now takes the place of that step
    from: usize = 0, // where the text changed: it is wrapped again from there

    /// Before a block, with its margin and its source, and alone behind it (render.zig).
    pub const block = "\x1b]z";
    /// Behind text that came just now from the model: it need not show all at once.
    pub const flowing = block ++ "f\x07";
    pub const filled = std.math.maxInt(usize);

    pub fn deinit(s: *Screen) void {
        for ([_]*std.ArrayList(u8){ &s.b, &s.style, &s.tmp }) |l| l.deinit(s.gpa);
        s.rows.deinit(s.gpa);
        for (s.drawn.items) |*x| x.s.deinit(s.gpa);
        s.drawn.deinit(s.gpa);
        for (s.blocks.items) |x| s.gpa.free(x.src);
        s.blocks.deinit(s.gpa);
        s.old.deinit(s.gpa);
    }

    // ---- steps that open ----

    /// The window was cleared: everything is written again.
    pub fn forget(s: *Screen) void {
        for (s.drawn.items) |*x| x.known = false;
        s.high = 0;
    }

    // ---- the mouse ----

    // What is written onto the screen, and its lines at a width (screen_parts/writing.zig)
    pub const add = writing.add;
    pub const noted = writing.noted;
    pub const renew = writing.renew;
    pub const redraw = writing.redraw;
    pub const swap = writing.swap;
    pub const step = writing.step;
    pub const laid = writing.laid;
    pub const tint = writing.tint;
    pub const wrap = writing.wrap;
    pub const wrapOn = writing.wrapOn;
    pub const wrapLine = writing.wrapLine;
    pub const wrapFrom = writing.wrapFrom;
    pub const hangs = writing.hangs;
    pub const textAt = writing.textAt;
    pub const wide = writing.wide;
    pub const shorten = writing.shorten;
    pub const resize = writing.resize;

    // Steps that open and fold, and links (screen_parts/steps.zig)
    pub const colour = steps.colour;
    pub const takes = steps.takes;
    pub const stepAt = steps.stepAt;
    pub const under = steps.under;
    pub const linkAt = steps.linkAt;
    pub const stepNear = steps.stepNear;
    pub const isOpen = steps.isOpen;
    pub const open = steps.open;
    pub const fold = steps.fold;
    pub const inPlace = steps.inPlace;
    pub const alike = steps.alike;
    pub const pay = steps.pay;

    // Where the screen stands, and its rows drawn (screen_parts/scrolling.zig)
    pub const total = scrolling.total;
    pub const up = scrolling.up;
    pub const dark = scrolling.dark;
    pub const light = scrolling.light;
    pub const topmost = scrolling.topmost;
    pub const scroll = scrolling.scroll;
    pub const below = scrolling.below;
    pub const draw = scrolling.draw;
    pub const asked = scrolling.asked;
    pub const sent = scrolling.sent;
    pub const putAsked = scrolling.putAsked;
    pub const put = scrolling.put;
    pub const pass = scrolling.pass;
    pub const everything = scrolling.everything;
    pub const spot = scrolling.spot;
    pub const grow = scrolling.grow;
    pub const marked = scrolling.marked;
    pub const picture = scrolling.picture;
    pub const pictureAt = scrolling.pictureAt;
    pub const taken = scrolling.taken;
};

/// How long the escape sequence at the start of `s` is.
pub fn seq(s: []const u8) usize {
    if (s.len < 2) return s.len;
    if (s[1] == '[') {
        for (s[2..], 3..) |c, n| if (c >= 0x40 and c <= 0x7e) return n;
        return s.len;
    }
    if (s[1] == ']' or s[1] == '_') {
        for (s[2..], 2..) |c, i| {
            if (c == 7) return i + 1;
            if (c == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
        }
        return s.len;
    }
    return 2;
}

test {
    _ = @import("screen_rows_test.zig");
}
