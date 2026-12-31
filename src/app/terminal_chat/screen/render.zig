//! Streaming Markdown: headings, bold, italic, code, links, lists, quotes, tables and code
//! blocks, word-wrapped at the terminal width. Works a codepoint at a time, so how the text
//! is split into tokens never changes the output (a code line and a table show once whole).
//! Without color it drops control bytes and passes the rest through.
pub const std = @import("std");
pub const text = @import("text.zig");
pub const code = @import("highlight.zig");
pub const table = @import("table.zig");
const mermaid = @import("../charts/mermaid.zig");
const theme = @import("theme.zig");
pub const Flow = @import("screen.zig").Flow;
pub const Screen = @import("screen.zig").Screen;
pub const Places = @import("../permissions/places.zig").Places;
pub const blocks = @import("render/blocks.zig");
pub const words = @import("render/words.zig");

pub const reset = theme.reset;
pub const dim = theme.dim;
const no_tones: theme.Theme = .{};

/// What is on at a place in a line.
pub const Style = struct {
    bold: bool = false,
    ital: bool = false,
    strike: bool = false,
    code: bool = false, // between backticks. That alone looks like all the rest
    file: bool = false, // a file or folder that a click opens
    cmd: bool = false, // a command that the user is meant to run
    link: bool = false,
    url: bool = false,
};

pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error;

pub const Renderer = struct {
    out: *std.Io.Writer,
    color: bool = true,
    /// columns the text may take, the margin among them
    width: usize = 80,
    /// blank columns at the left
    margin: usize = 0,
    /// stands in the margin of the first line, when that is prose
    mark: []const u8 = "",
    mark_look: []const u8 = "", // its colour; "": the terminal's own
    /// false: plain wrapped text in `base` style (thinking), no Markdown
    markdown: bool = true,
    /// a table's cell: no blocks, only what stands in a line
    cell: bool = false,
    /// lines go out whole, each with how it goes on: the chat's own screen wraps them (screen.zig)
    flows: bool = false,
    redrawn: bool = false, // ... and this is one of its tables, for a window of another size
    base: []const u8 = "",
    th: *const theme.Theme = &no_tones,
    after_h: bool = false, // the block before was a heading
    is_h: bool = false,
    gpa: std.mem.Allocator = std.heap.page_allocator,

    u: [4]u8 = undefined,
    un: usize = 0,
    head: [64]u8 = undefined,
    hn: usize = 0,
    line_start: bool = true,
    kind: enum { para, code, table } = .para,
    /// something was drawn; a blank line stands before what comes next
    any: bool = false,
    gap: bool = false,

    fence: usize = 0, // its backticks, or tildes (`fence_c`); 0: no code block
    fence_c: u8 = '`',
    skip: bool = false, // the rest of the fence's own line
    fence_sp: usize = 0,
    lang: [32]u8 = undefined,
    langn: usize = 0,
    hl: code.State = .{}, // what of it is open: a string, a comment
    codebuf: [1024]u8 = undefined,
    cbn: usize = 0,
    ccol: ?usize = null, // columns of the code row drawn so far
    table: std.ArrayList(u8) = .empty, // rows of a table, or a picture's source, until all are there
    picture: bool = false, // the code block is one
    waiting: bool = false, // ... and a line says so
    cut: bool = false, // it has no end

    line_style: []const u8 = "",
    st: Style = .{},
    ticks: usize = 0, // the backticks that opened the code
    /// The code word being read: what it is shows at its end (`named`).
    span: [600]u8 = undefined,
    sn: usize = 0,
    held: bool = false,
    files: ?*const Places = null, // where the files are that it can name; null: none is looked for
    before: [160]u8 = undefined, // the last of the text, and where in it a command for the user ended
    bn: usize = 0,
    cmd_at: ?usize = null,
    run_c: u8 = 0, // markers read, until what follows tells their meaning
    run_n: usize = 0,
    esc: bool = false,
    prev: enum { space, punct, word } = .space,
    link: [600]u8 = undefined,
    ln: usize = 0,
    in: enum { none, label, mid, url, off } = .none,

    word: [320]u8 = undefined,
    wn: usize = 0,
    ww: usize = 0,
    at: usize = 0, // its last character, and the columns of that
    aw: usize = 0,
    wst: Style = .{}, // the style the word starts in
    spaces: usize = 0,
    col: usize = 0,
    quoted: bool = false,
    hang: usize = 0, // where a wrapped line starts

    pub fn feed(r: *Renderer, bytes: []const u8) Error!void {
        if (!r.color) return r.pass(bytes);
        for (bytes) |b| {
            if (control(b)) continue;
            if (r.un == 0 and b < 0x80) {
                try r.cp(&.{b});
                continue;
            }
            if (r.un > 0 and b & 0xc0 != 0x80) r.un = 0; // broken sequence: drop it
            r.u[r.un] = b;
            r.un += 1;
            if (r.un >= text.seqLen(r.u[0])) {
                const n = r.un;
                r.un = 0;
                if ((n == 2 and r.u[0] == 0xc2 and text.c1(r.u[1])) or text.turns(r.u[0..n])) continue;
                try r.cp(r.u[0..n]);
            }
        }
    }

    pub fn pass(r: *Renderer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        r.line_start = bytes[bytes.len - 1] == '\n';
        var from: usize = 0; // written up to here
        for (bytes, 0..) |b, i| {
            if (r.un > 0) { // held until it is whole: a C1 control and a sign that turns the text are dropped
                r.u[r.un] = b;
                r.un += 1;
                const c = r.u[0..r.un];
                from = i + 1;
                if (c.len == 2 and c[0] == 0xe2 and (b == 0x80 or b == 0x81)) continue;
                r.un = 0;
                if ((c.len == 2 and c[0] == 0xc2 and text.c1(b)) or text.turns(c)) continue;
                try r.out.writeAll(c[0 .. c.len - 1]);
                from = i; // (it can begin the next one)
            }
            const holds = b == 0xc2 or b == 0xe2;
            if (!holds and !control(b)) continue;
            try r.out.writeAll(bytes[from..i]);
            from = i + 1;
            if (holds) {
                r.u[0] = b;
                r.un = 1;
            }
        }
        return r.out.writeAll(bytes[from..]);
    }

    /// ESC, CR and the other controls but newline and tab: model text (steered by a web
    /// page) must not drive the terminal (OSC 52 clipboard, title, overwrites).
    fn control(b: u8) bool {
        return (b < 0x20 and b != '\n' and b != '\t') or b == 0x7f;
    }

    /// End of the stream: draw what is held, reset styles, end the line.
    pub fn finish(r: *Renderer) Error!void {
        if (!r.color) {
            r.un = 0; // a character that did not end: dropped
            if (!r.line_start) try r.out.writeAll("\n");
            r.line_start = true;
            return;
        }
        if (r.line_start and r.hn > 0) try r.decide(true);
        if (!r.line_start) try r.endLine();
        r.cut = r.fence > 0; // stopped in the middle of it, or the model forgot the end
        if (r.cut) try r.closeFence();
        try r.drawTable();
        r.table.deinit(r.gpa);
        r.table = .empty;
    }

    fn cp(r: *Renderer, s: []const u8) !void {
        if (r.skip) {
            r.skip = s[0] != '\n';
            return;
        }
        if (r.line_start) {
            if (s[0] == '\n') {
                if (r.hn > 0) {
                    try r.decide(true);
                    return if (r.line_start) {} else r.endLine(); // a fence or a rule is drawn whole
                }
                if (r.fence > 0) return r.codeLine("", true);
                r.gap = true; // (a table may go on behind it)
                return;
            }
            if (r.hn + s.len > r.head.len) { // undecided this long: plain text
                const was = r.fence;
                try r.decide(true);
                r.skip = r.fence != was;
                if (r.line_start and !r.skip) try r.start(r.head[0..r.hn], 0, "", "", 0);
                return r.cp(s);
            }
            @memcpy(r.head[r.hn..][0..s.len], s);
            r.hn += s.len;
            return r.decide(false);
        }
        if (s[0] == '\n') return r.endLine();
        switch (r.kind) {
            .code => try r.codeFeed(s),
            .table => try r.table.appendSlice(r.gpa, s),
            .para => try r.inl(s),
        }
    }

    /// A blank line before what comes, when one is due (never at the top).
    pub fn space(r: *Renderer, want: bool) !void {
        // (a heading stands right on its text, also where the source has a blank line)
        if (r.any and (r.gap or want) and (!r.after_h or r.is_h)) try r.out.writeAll("\n");
        r.after_h = false;
        r.any = true;
        r.gap = false;
    }

    // ---- code blocks ----

    // ---- tables ----

    // ---- pictures ----

    /// The id of the line that says what is coming: the screen takes it away as it renews a step.
    pub const waits = Screen.block ++ "s;4294967295\x07";
    pub const waited = Screen.block ++ "u;4294967295\x07" ++ Screen.block ++ "\x07";

    // ---- what stands in a line ----

    // Blocks of Markdown: headings, code, tables, pictures (render/blocks.zig)
    const decide = blocks.decide;
    pub const blockBegins = blocks.blockBegins;
    pub const blockEnds = blocks.blockEnds;
    pub const room = blocks.room;
    pub const lead = blocks.lead;
    pub const start = blocks.start;
    pub const openFence = blocks.openFence;
    pub const closeFence = blocks.closeFence;
    pub const codeRow = blocks.codeRow;
    pub const codeFeed = blocks.codeFeed;
    pub const codeLine = blocks.codeLine;
    pub const drawTable = blocks.drawTable;
    pub const drawn = blocks.drawn;
    pub const pictureLine = blocks.pictureLine;
    pub const drawPicture = blocks.drawPicture;
    pub const lines = blocks.lines;
    pub const shown = blocks.shown;

    // What stands inside a line: bold, code words, links (render/words.zig)
    pub const inl = words.inl;
    pub const marks = words.marks;
    pub const lit = words.lit;
    pub const letGo = words.letGo;
    pub const named = words.named;
    pub const note = words.note;
    pub const hold = words.hold;
    pub const unhold = words.unhold;
    pub const again = words.again;
    pub const linkFeed = words.linkFeed;
    pub const put = words.put;
    pub const seq = words.seq;
    pub const restyle = words.restyle;
    pub const styleToWord = words.styleToWord;
    pub const wordAdd = words.wordAdd;
    pub const flushWord = words.flushWord;
    pub const endLine = words.endLine;
};

pub fn renderAs(a: std.mem.Allocator, src: []const u8, chunk: usize, init: Renderer) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var r = init;
    r.out = &out.writer;
    r.gpa = a;
    var i: usize = 0;
    while (i < src.len) : (i += chunk) try r.feed(src[i..@min(src.len, i + chunk)]);
    try r.finish();
    return out.toOwnedSlice();
}

/// What `src` looks like at `width`, without its escapes.
pub fn seen(a: std.mem.Allocator, src: []const u8, width: usize) ![]u8 {
    const out = try renderAs(a, src, 3, .{ .out = undefined, .width = width });
    defer a.free(out);
    return visible(a, out);
}

pub fn visible(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i += 2; // ESC [
            while (i < s.len and !std.ascii.isAlphabetic(s[i])) i += 1;
            i += 1;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

test {
    _ = @import("render_test.zig");
}
