//! What stands inside a line: bold, code words, links.
const std = @import("std");
const text = @import("../text.zig");
const theme = @import("../theme.zig");
const render = @import("../render.zig");
pub const reset = render.reset;
pub const dim = render.dim;
const Style = render.Style;
const Renderer = render.Renderer;

pub fn inl(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    if (!r.markdown) return r.put(s);
    if (r.in != .none and r.in != .off) return r.linkFeed(s);
    if (r.run_n > 0) {
        if (s[0] == r.run_c) {
            r.run_n += 1;
            return;
        }
        try r.marks(s[0]);
    }
    if (r.esc) {
        r.esc = false;
        if (std.ascii.isPrint(s[0]) and !std.ascii.isAlphanumeric(s[0]) and s[0] != ' ') return r.put(s);
        try r.put("\\");
    }
    if (!r.st.code) switch (s[0]) {
        '\\' => {
            r.esc = true;
            return;
        },
        '[' => if (r.in == .none) {
            r.in = .label;
            r.ln = 0;
            return r.hold(s);
        },
        else => {},
    };
    if (r.st.code and s[0] != '`') return r.lit(s);
    if (s[0] == '`' or (!r.st.code and std.mem.indexOfScalar(u8, "*_~", s[0]) != null)) {
        r.run_c = s[0];
        r.run_n = 1;
        return;
    }
    try r.put(s);
}

/// Whether markers open or close a style is told by what stands on both sides.
pub fn marks(r: *Renderer, next: u8) !void {
    const c = r.run_c;
    const n = r.run_n;
    r.run_n = 0;
    const next_word = std.ascii.isAlphanumeric(next) or next >= 0x80;
    const next_space = std.mem.indexOfScalar(u8, " \n\t,.;:)!?", next) != null;
    var was = r.st;
    if (c == '`') {
        if (r.st.code and n == r.ticks) {
            r.st.code = false;
            return r.named();
        }
        if (r.st.code or next == '\n') { // text after all
            for (0..n) |_| try r.lit("`");
            return;
        }
        r.st.code = true;
        r.ticks = n;
        r.held = true;
        r.sn = 0;
        return;
    } else {
        const closes = r.prev != .space and (c != '_' or !next_word);
        const opens = !next_space and (r.prev != .word or (c == '*' and n > 1));
        if (c == '~') {
            if (n == 2 and (if (r.st.strike) closes else opens)) r.st.strike = !r.st.strike;
        } else if (n <= 3) {
            const b = n >= 2;
            const i = n != 2;
            const on = (!b or r.st.bold) and (!i or r.st.ital);
            if (if (on) closes else opens) {
                if (b) r.st.bold = !on;
                if (i) r.st.ital = !on;
            }
        }
    }
    if (std.meta.eql(was, r.st)) { // text after all
        for (0..n) |_| try r.put(&.{c});
        return;
    }
    std.mem.swap(Style, &was, &r.st); // the word so far keeps its own style
    if (r.wn == 0) r.wst = was;
    r.st = was;
    try r.styleToWord();
}

/// A character between backticks.
pub fn lit(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    if (!r.held) return r.put(s);
    if (r.sn + s.len > r.span.len) {
        try r.letGo();
        return r.put(s);
    }
    @memcpy(r.span[r.sn..][0..s.len], s);
    r.sn += s.len;
}

/// What was held of a code word is text.
pub fn letGo(r: *Renderer) std.Io.Writer.Error!void {
    r.held = false;
    var i: usize = 0;
    while (i < r.sn) {
        const j = text.cpNext(r.span[0..r.sn], i);
        try r.put(r.span[i..j]);
        i = j;
    }
    r.sn = 0;
}

/// The code word is whole: blue when a click opens it, bold when it is there to be run, else warm.
pub fn named(r: *Renderer) std.Io.Writer.Error!void {
    if (!r.held) return;
    const s = r.span[0..r.sn];
    if (!r.cell) if (r.files) |f| {
        var ar: std.heap.ArenaAllocator = .init(r.gpa);
        defer ar.deinit();
        r.st.file = @import("../../typing/opens.zig").clickable(ar.allocator(), f, s) catch false;
    };
    r.st.cmd = !r.cell and !r.st.file and @import("../../coding/meant.zig").toRun(r.before[0..r.bn], r.cmd_at, s);
    const cmd = r.st.cmd;
    const word = !cmd and !r.st.file and r.th.code_word.n > 0;
    if (!cmd and !r.st.file and !word) return r.letGo();
    r.st.code = word;
    if (r.wn == 0) r.wst = r.st;
    try r.styleToWord();
    try r.letGo();
    r.st.cmd = false;
    r.st.file = false;
    r.st.code = false;
    if (r.wn == 0) r.wst = r.st;
    try r.styleToWord();
    if (cmd) r.cmd_at = r.bn;
}

/// The last of the text is kept: it says what a code word behind it is there for.
pub fn note(r: *Renderer, s: []const u8) void {
    if (r.cell or !r.markdown) return;
    if (r.bn + s.len > r.before.len) {
        const half = text.cpNext(r.before[0..r.bn], r.before.len / 2);
        std.mem.copyForwards(u8, r.before[0 .. r.bn - half], r.before[half..r.bn]);
        r.bn -= half;
        r.cmd_at = if (r.cmd_at) |i| std.math.sub(usize, i, half) catch null else null;
    }
    @memcpy(r.before[r.bn..][0..s.len], s);
    r.bn += s.len;
}

pub fn hold(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    if (r.ln + s.len > r.link.len) {
        try r.unhold();
        return r.inl(s);
    }
    @memcpy(r.link[r.ln..][0..s.len], s);
    r.ln += s.len;
}

/// Not a link: what was held is text.
pub fn unhold(r: *Renderer) std.Io.Writer.Error!void {
    const n = r.ln;
    r.ln = 0;
    r.in = .off;
    try r.again(r.link[0..n]);
    r.in = .none;
}

pub fn again(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const j = text.cpNext(s, i);
        try r.inl(s[i..j]);
        i = j;
    }
}

/// "[label](address)": the label underlined, then the address, so nothing hides behind it.
pub fn linkFeed(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    switch (r.in) {
        .label => {
            if (s[0] == '[') {
                try r.unhold();
                return r.inl(s);
            }
            if (s[0] == ']') r.in = .mid;
            return r.hold(s);
        },
        .mid => {
            if (s[0] != '(') {
                try r.unhold();
                return r.inl(s);
            }
            r.in = .url;
            return r.hold(s);
        },
        else => {
            if (s[0] == ' ' or s[0] != ')') return r.hold(s);
            const all = r.link[0..r.ln];
            const mid = std.mem.indexOf(u8, all, "](") orelse return r.unhold();
            const label = all[1..mid];
            const url = all[mid + 2 ..];
            r.ln = 0;
            r.in = .off;
            r.st.link = true;
            try r.styleToWord();
            try r.again(label);
            if (r.run_n > 0) try r.marks(' ');
            r.st.link = false;
            try r.styleToWord();
            const file = std.mem.indexOfScalar(u8, url, ':') == null and std.mem.endsWith(u8, url, std.mem.trim(u8, label, "`"));
            if (!file and !std.mem.eql(u8, label, url)) {
                try r.put(" ");
                r.st.url = true;
                try r.styleToWord();
                try r.put("(");
                var i: usize = 0;
                while (i < url.len) {
                    const j = text.cpNext(url, i);
                    try r.put(url[i..j]);
                    i = j;
                }
                try r.put(")");
                r.st.url = false;
                try r.styleToWord();
            }
            r.in = .none;
        },
    }
}

pub fn put(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    r.note(s);
    if (s[0] == ' ' or s[0] == '\t') {
        try r.flushWord();
        r.spaces += 1;
        r.prev = .space;
        return;
    }
    r.prev = if (std.ascii.isAlphanumeric(s[0]) or s[0] >= 0x80) .word else .punct;
    try r.wordAdd(s);
}

pub fn seq(r: *const Renderer, st: Style, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}", .{
        reset,                                     r.base,                            r.line_style,
        if (st.bold or st.cmd) theme.bold else "", if (st.ital) theme.italic else "", if (st.strike) theme.struck else "",
        if (st.link) theme.link else "",           if (st.url) dim else "",           if (st.file) theme.code else "",
        if (st.code) r.th.code_word.seq() else "",
    }) catch reset;
}

pub fn restyle(r: *Renderer, st: Style) !void {
    var buf: [128]u8 = undefined;
    try r.out.writeAll(r.seq(st, &buf));
}

pub fn styleToWord(r: *Renderer) !void {
    var buf: [128]u8 = undefined;
    const q = r.seq(r.st, &buf);
    if (r.wn + q.len > r.word.len) try r.flushWord();
    @memcpy(r.word[r.wn..][0..q.len], q);
    r.wn += q.len;
    r.at = r.wn;
}

/// One codepoint more. A mark or a joiner belongs to the letter or emoji before it.
pub fn wordAdd(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
    if (r.wn + s.len > r.word.len) try r.flushWord();
    if (s[0] >= 0x80 and r.at < r.wn) {
        @memcpy(r.word[r.wn..][0..s.len], s);
        const both = r.word[r.at .. r.wn + s.len];
        if (text.next(both, 0) == both.len) {
            r.wn += s.len;
            const w = text.seqWidth(both);
            r.ww = r.ww - r.aw + w;
            r.aw = w;
            if (r.at == 0 or both.len > 128 or r.ww <= r.room() -| r.hang) return;
            // it grew past the edge (⚠ became ⚠️): what is before it goes first
            var last: [128]u8 = undefined;
            const n = both.len;
            @memcpy(last[0..n], both);
            r.wn = r.at;
            r.ww -= w;
            try r.flushWord();
            @memcpy(r.word[0..n], last[0..n]);
            r.wst = r.st;
            r.wn = n;
            r.ww = w;
            return;
        }
    }
    const w = text.seqWidth(s);
    if (r.ww > 0 and r.ww + w > r.room() -| r.hang) try r.flushWord(); // wider than a line: break it
    if (r.wn == 0) r.wst = r.st;
    r.at = r.wn;
    r.aw = w;
    @memcpy(r.word[r.wn..][0..s.len], s);
    r.wn += s.len;
    r.ww += w;
}

pub fn flushWord(r: *Renderer) std.Io.Writer.Error!void {
    if (r.wn == 0) return;
    if (!r.flows and r.ww > 0 and r.col > r.hang and r.col + r.spaces + r.ww > r.room()) {
        try r.out.writeAll(reset ++ "\n");
        try r.out.splatByteAll(' ', r.margin);
        try r.out.splatByteAll(' ', r.hang);
        try r.restyle(r.wst);
        r.col = r.hang;
    } else if (r.spaces > 0) {
        const fits = r.flows or r.col + r.spaces + r.ww <= r.room();
        if (!fits and r.ww == 0) { // (colours alone: the spaces wait for the word, which goes to the next row)
            try r.out.writeAll(r.word[0..r.wn]);
            r.wn = 0;
            r.at = 0;
            return;
        }
        if (fits) try r.out.splatByteAll(' ', r.spaces); // (else: before a word that takes all of the row)
        if (fits) r.col += r.spaces;
    }
    r.spaces = 0;
    try r.out.writeAll(r.word[0..r.wn]);
    r.col += r.ww;
    r.wn = 0;
    r.ww = 0;
    r.at = 0;
}

pub fn endLine(r: *Renderer) !void {
    switch (r.kind) {
        .code => {
            const n = r.cbn;
            r.cbn = 0;
            try r.codeLine(r.codebuf[0..n], true);
        },
        .table => try r.table.append(r.gpa, '\n'),
        .para => {
            if (r.in != .none) try r.unhold();
            if (r.run_n > 0) try r.marks('\n');
            if (r.held) try r.letGo();
            if (r.esc) try r.put("\\");
            try r.flushWord();
            r.note("\n");
            try r.out.writeAll(reset ++ "\n");
        },
    }
    r.esc = false;
    r.st = .{};
    r.quoted = false;
    r.spaces = 0;
    r.col = 0;
    r.line_start = true;
    r.line_style = "";
    r.kind = .para;
    r.hn = 0;
}
