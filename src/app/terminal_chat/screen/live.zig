//! The live area before a reply's text: a spinner with what is happening (reading the
//! prompt, thinking) and a dim preview of the latest reasoning. Drawn in place.
const std = @import("std");
const theme = @import("theme.zig");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const count = @import("stats.zig").count;
const headline = @import("../../../engine/text_generation/thinking/headline.zig");

const spin = [_][]const u8{"⠋"}; // one simple character, no motion beyond it (owner: smooth, not animated)
pub const preview_lines = 0;
/// A headline stays this long (seconds) before the next replaces it.
const dwell = 0.8;

/// The thinking's latest words, in rows. It is wrapped from where a row began, so a row
/// stays as it is once the next has started.
pub const Thought = struct {
    buf: [1536]u8 = undefined,
    n: usize = 0,

    pub const max = 3;

    pub fn add(t: *Thought, bytes: []const u8) void {
        for (bytes) |b| {
            const c: u8 = if (b == '\n') b else if (b < 0x20 or b == 0x7f) ' ' else b;
            if (c == '*' or c == '`') continue; // marks
            if ((c == ' ' or c == '\n') and (t.n == 0 or t.buf[t.n - 1] == ' ' or t.buf[t.n - 1] == '\n')) continue;
            if (t.n == t.buf.len) t.drop(std.mem.indexOfScalarPos(u8, &t.buf, t.buf.len / 2, ' ') orelse t.n - 1);
            t.buf[t.n] = c;
            t.n += 1;
        }
    }

    fn drop(t: *Thought, n: usize) void {
        std.mem.copyForwards(u8, t.buf[0 .. t.n - n], t.buf[n..t.n]);
        t.n -= n;
    }

    pub fn rows(t: *Thought, width: usize, out: *[max][]const u8) []const []const u8 {
        var n = wrap.tail(text.completePrefix(t.buf[0..t.n]), width, out);
        if (n > max) {
            t.drop(@intFromPtr(out[0].ptr) - @intFromPtr(&t.buf));
            n = wrap.tail(text.completePrefix(t.buf[0..t.n]), width, out);
        }
        return out[0..@min(n, max)];
    }
};

/// Tokens a second as they come, for the line at the bottom: over the last two and a half seconds of
/// writing. A pause of more than a second (a tool, a prompt) begins a new stretch, so waiting never
/// lowers the number: the last one stays until the new stretch is a second long.
pub const Meter = struct {
    marks: [32]Mark = undefined, // a tenth of a second or more apart, the oldest first
    n: usize = 0,
    total: u64 = 0,
    last: i64 = 0, // when a token came
    said: i64 = 0, // when a number was given

    const Mark = struct { at: i64, total: u64 };

    /// `tokens` came at `now` (ms). A number: it is time to show this one.
    pub fn add(m: *Meter, tokens: usize, now: i64) ?f64 {
        if (tokens == 0) return null;
        m.total += tokens;
        const fresh = m.n == 0 or now - m.last > 1000;
        m.last = now;
        if (fresh) {
            m.marks[0] = .{ .at = now, .total = m.total };
            m.n = 1;
            return null;
        }
        if (now - m.marks[m.n - 1].at >= 100) {
            while (m.n > 1 and (now - m.marks[1].at >= 2500 or m.n == m.marks.len)) : (m.n -= 1)
                std.mem.copyForwards(Mark, m.marks[0 .. m.n - 1], m.marks[1..m.n]);
            m.marks[m.n] = .{ .at = now, .total = m.total };
            m.n += 1;
        }
        const from = m.marks[0];
        if (now - from.at < 1000 or now - m.said < 500) return null;
        const rate = @as(f64, @floatFromInt(m.total - from.total)) * 1000 / @as(f64, @floatFromInt(now - from.at));
        if (rate < 1) return null;
        m.said = now;
        return rate;
    }
};

test "speed as it comes: steady, in bursts, a pause in between, a short reply" {
    const near = std.testing.expectApproxEqAbs;
    var m: Meter = .{};
    var t: i64 = 5000;
    var first: i64 = 0;
    var shown: f64 = 0;
    var last: i64 = 0;
    for (0..1000) |_| { // 100 tok/s for ten seconds
        if (m.add(1, t)) |r| {
            if (first == 0) first = t - 5000 else try std.testing.expect(t - last >= 500);
            last = t;
            shown = r;
            try near(100, r, 0.01);
        }
        t += 10;
    }
    try std.testing.expect(first >= 1000 and first <= 1100 and shown > 0);
    t += 20_000; // a tool runs
    var at: ?i64 = null;
    const from = t;
    for (0..200) |_| { // 50 tok/s, five tokens at once (drafting)
        if (m.add(5, t)) |r| {
            if (at == null) at = t - from;
            try near(50, r, 0.01); // (the pause is no part of it)
        }
        t += 100;
    }
    try std.testing.expect(at.? >= 1000 and at.? <= 1100);
    var short: Meter = .{};
    for (0..9) |i| try std.testing.expectEqual(null, short.add(3, @intCast(100 + i * 100)));
    var fast: Meter = .{}; // many tokens a millisecond do not fill the marks
    for (0..40_000) |i| if (fast.add(1, @intCast(1000 + i / 10))) |r| try near(10_000, r, 100);
}

pub const State = struct {
    phase: enum { prompt, thinking, tool, writing } = .prompt,
    /// prompt position and length (total 0: unknown, as from a server)
    done: usize = 0,
    total: usize = 0,
    /// tokens generated so far in this phase (for tok/s)
    gen_tokens: usize = 0,
    /// phase seconds at the last frame (for tok/s in meterSuffix)
    gen_secs: f64 = 0,
    /// context meter: tokens used of the limit (0 limit: unknown)
    ctx_used: usize = 0,
    ctx_limit: usize = 0,
    /// one-line tool summary while a call runs (display-owned copy)
    tool_line: [192]u8 = undefined,
    tool_len: usize = 0,
    command: bool = false, // it is a command: what it prints shows
    first: bool = false, // nothing was answered in this chat yet: Zinc's own instructions are read with the message
    who: [64]u8 = undefined, // who is waited for
    who_n: usize = 0,
    heard: i64 = 0, // when something last came of the reply (term.nowMs)
    theirs: bool = false, // `tool_line` is a call that the model is still writing
    step: u64 = 0, // what runs now, and since when (term.nowMs)
    since: i64 = 0,
    /// what the model is working on, read off its thinking (engine/text_generation/thinking/headline.zig)
    hl: headline.Headliner = .{},
    thought: Thought = .{},
    shown: [headline.max_len + 8]u8 = undefined,
    sn: usize = 0,
    shown_ver: usize = 0,
    shown_at: f64 = -dwell,

    /// Something came of the reply.
    pub fn hear(st: *State) void {
        st.heard = @import("term.zig").nowMs();
    }

    pub fn addThinking(st: *State, bytes: []const u8) void {
        _ = st.hl.feed(bytes);
        st.thought.add(bytes);
    }

    /// Another step begins; the one that runs already goes on.
    pub fn enter(st: *State, step: u64) void {
        if (st.step == step) return;
        st.step = step;
        st.since = @import("term.zig").nowMs();
    }

    /// Copies a one-line tool summary into the live area and switches to the tool phase.
    pub fn setTool(st: *State, line: []const u8) void {
        st.enter(std.hash.Wyhash.hash(9, same(line)));
        st.theirs = false;
        const n = @min(line.len, st.tool_line.len);
        for (line[0..n], st.tool_line[0..n]) |b, *o| o.* = if (b < 0x20 or b == 0x7f) ' ' else b; // one line, no control bytes
        st.tool_len = n;
        st.phase = .tool;
    }

    /// The headline now: the newest one once the last has been up for `dwell`.
    fn current(st: *State, secs: f64) []const u8 {
        if (st.hl.version != st.shown_ver and secs - st.shown_at >= dwell) {
            const c = st.hl.current();
            @memcpy(st.shown[0..c.len], c);
            st.sn = c.len;
            st.shown_ver = st.hl.version;
            st.shown_at = secs;
        }
        return st.shown[0..st.sn];
    }
};

/// The rows `widths` (columns of lines drawn) take at `width` now, once the terminal
/// re-flowed them: what to move up over to redraw.
pub fn rows(widths: []const usize, width: usize) usize {
    var n: usize = 0;
    for (widths) |c| n += @max(1, (c + @max(width, 1) - 1) / @max(width, 1));
    return n;
}

/// What names the step in a line about it: the line it is at and the seconds in it go on in the same one.
pub fn same(line: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, line, ", line ")) |i| return line[0..i];
    const s = std.mem.trimEnd(u8, line, " s");
    var n = s.len;
    while (n > 0 and std.ascii.isDigit(s[n - 1])) n -= 1;
    return if (s.len < line.len and n < s.len) line[0..n] else line;
}

/// So long without a word, in the middle of a reply, is told.
pub const hush_ms = 8000;
/// And so long before its first one.
const long_ms = 30_000;

/// What goes on, for the box at the bottom, which adds the time.
pub fn label(buf: []u8, st: *State, width: usize) []const u8 {
    return labelAt(buf, st, width, @import("term.zig").nowMs());
}

fn labelAt(buf: []u8, st: *State, width: usize, now: i64) []const u8 {
    var wb: [300]u8 = undefined;
    const who = st.who[0..st.who_n];
    const hush = if (st.heard > 0 and who.len > 0) now - st.heard else 0;
    var s: []const u8 = switch (st.phase) {
        .writing => "Writing",
        .prompt => if (st.total > 0 or who.len == 0) (if (st.first and who.len == 0 and (st.total == 0 or st.total > 1500)) "Reading Zinc's instructions" else "Reading") else if (hush < long_ms) std.fmt.bufPrint(&wb, "Waiting for {s}", .{who}) catch "Reading" else std.fmt.bufPrint(&wb, "Waiting for {s}. Some models think for minutes before the first word", .{who}) catch "Reading",
        .tool => st.tool_line[0..st.tool_len],
        .thinking => "Thinking", // its last lines stand above (a title made of them reads badly)
    };
    if (hush >= hush_ms and (st.phase == .writing or st.phase == .thinking or (st.phase == .tool and st.theirs)))
        s = std.fmt.bufPrint(&wb, "{s}, but nothing new from {s} for {d} s", .{ wrap.truncate(buf, s, 40), who, @divTrunc(hush, 1000) }) catch s;
    const t = wrap.truncate(buf, s, width);
    if (t.ptr == buf.ptr) return t;
    const n = @min(t.len, buf.len);
    @memcpy(buf[0..n], t[0..n]);
    return buf[0..n];
}

/// Writes the area's one line (overwritten from \r and cleared after, short of the last
/// column), its width in `widths`; returns how many lines (1).
pub fn frame(w: *std.Io.Writer, st: *State, tick: usize, secs: f64, width: usize, widths: *[1 + preview_lines]usize) !usize {
    st.gen_secs = secs;
    var head: [256]u8 = undefined; // a long tool line plus the meters
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    const what = switch (st.phase) {
        .prompt => blk: {
            var mb: [24]u8 = undefined;
            const meters = meterSuffix(&mb, st);
            if (st.total > 0 and st.done > 0)
                break :blk std.fmt.bufPrint(&head, "reading prompt  {s}/{s} tokens  {d}%  {d:.1}s{s}", .{ count(&a, st.done), count(&b, st.total), st.done * 100 / st.total, secs, meters });
            if (st.total > 0)
                break :blk std.fmt.bufPrint(&head, "reading prompt  {s} tokens  {d:.1}s{s}", .{ count(&a, st.total), secs, meters });
            break :blk std.fmt.bufPrint(&head, "reading prompt  {d:.1}s{s}", .{ secs, meters });
        },
        .writing => "writing",
        .tool => blk: {
            var mb: [24]u8 = undefined;
            const meters = meterSuffix(&mb, st);
            var hb: [200]u8 = undefined;
            const room_h = (@max(width, 12) - 3) -| text.width(meters);
            break :blk std.fmt.bufPrint(&head, "{s}{s}", .{ wrap.truncate(&hb, st.tool_line[0..st.tool_len], @max(room_h, 4)), meters });
        },
        .thinking => blk: { // the headline gives way, the timer and meters stay
            var t: [64]u8 = undefined;
            const meters = meterSuffix(&t, st);
            var t2: [64]u8 = undefined;
            const timer = std.fmt.bufPrint(&t2, "  {d:.1}s{s}", .{ secs, meters }) catch meters;
            const h = st.current(secs);
            var hb: [160]u8 = undefined;
            const room_h = (@max(width, 12) - 3) -| text.width(timer);
            break :blk std.fmt.bufPrint(&head, "{s}{s}", .{ wrap.truncate(&hb, if (h.len > 0) h else "thinking", @max(room_h, 4)), timer });
        },
    } catch "";
    var cut: [200]u8 = undefined;
    const room = @max(width, 12) - 3;
    const lab = wrap.truncate(&cut, what, room);
    try w.print("\r" ++ theme.live ++ "{s}" ++ theme.reset ++ " " ++ theme.dim ++ "{f}" ++ theme.reset, .{ spin[tick % spin.len], text.safe(lab) });
    widths[0] = 2 + text.width(lab);
    try w.writeAll("\x1b[K");
    return 1;
}

test "the thinking frame is one clean line that fits, with the headline and the timer" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var st: State = .{ .phase = .thinking };
    // block art, fences, CJK and a long sentence in the thinking
    st.addThinking("████████████ ████████ ██████████████████████████\n```\nlet x = 1;\n```\n");
    st.addThinking("Okay, so let me sketch the characters for 思考は日本語で続きます、とても長い文です。 and then the plot of the story.\n");
    var ws: [1 + preview_lines]usize = undefined;
    for ([_]usize{ 80, 30, 14 }) |width| {
        out.clearRetainingCapacity();
        const n = try frame(&out.writer, &st, 3, 4.24, width, &ws);
        try std.testing.expectEqual(@as(usize, 1), n);
        try std.testing.expect(ws[0] < width);
        var vis: [512]u8 = undefined;
        const got = strip(&vis, out.written());
        try std.testing.expect(std.mem.indexOf(u8, got, "█") == null and std.mem.indexOf(u8, got, "`") == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), '\n') == null);
        try std.testing.expect(text.width(got) < width);
        try std.testing.expect(std.mem.indexOf(u8, got, "4.2s") != null); // the timer survives the cut
    }
    out.clearRetainingCapacity();
    _ = try frame(&out.writer, &st, 3, 4.24, 200, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Sketching the characters") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "4.2s") != null);
}

test "a headline stays up for the dwell time" {
    var st: State = .{ .phase = .thinking };
    st.addThinking("Wait, I should check the first idea again.\n");
    try std.testing.expectEqualStrings("Checking the first idea again", st.current(0.1));
    st.addThinking("Now let me write the opening line of the story.\n");
    try std.testing.expectEqualStrings("Checking the first idea again", st.current(0.5));
    try std.testing.expectEqualStrings("Writing the opening line of the story", st.current(1.0));
}

test "live: it says who is waited for, and for how long nothing came of a reply that had begun" {
    const eq = std.testing.expectEqualStrings;
    var st: State = .{ .heard = 1000 };
    var b: [120]u8 = undefined;
    try eq("Reading", labelAt(&b, &st, 100, 1000));
    @memcpy(st.who[0..12], "Ollama Cloud");
    st.who_n = 12;
    try eq("Waiting for Ollama Cloud", labelAt(&b, &st, 100, 1000));
    try eq("Waiting for Ollama Cloud. Some models think for minutes before the first word", labelAt(&b, &st, 100, 31_000));
    st.who_n = 0; // the first message to Qwen4: thousands of tokens before it, a minute on a small Mac
    st.first = true;
    try eq("Reading Zinc's instructions", labelAt(&b, &st, 100, 1000));
    st.total = 4800;
    try eq("Reading Zinc's instructions", labelAt(&b, &st, 100, 1000));
    st.total = 300; // (kept from before)
    try eq("Reading", labelAt(&b, &st, 100, 1000));
    st.first = false;
    st.who_n = 12;
    st.total = 100; // Zinc's own server says how far it is
    try eq("Reading", labelAt(&b, &st, 100, 1000));
    st.phase = .thinking;
    try eq("Thinking", labelAt(&b, &st, 100, 8999));
    try eq("Thinking, but nothing new from Ollama Cloud for 8 s", labelAt(&b, &st, 100, 9000));
    st.setTool("Writing a.zig, line 7"); // the terminal's own step: nobody is waited for
    try eq("Writing a.zig, line 7", labelAt(&b, &st, 100, 60_000));
    st.theirs = true;
    try eq("Writing a.zig, line 7, but nothing new from Ollama Cloud for 59 s", labelAt(&b, &st, 100, 60_000));
}

test "live: a figure that runs on makes no other step" {
    const eq = std.testing.expectEqualStrings;
    try eq("Writing a.zig", same("Writing a.zig, line 7"));
    try eq(same("OpenAI is busy. Trying again in 12 s"), same("OpenAI is busy. Trying again in 3 s"));
    try eq(same("Thinking, but nothing new from X for 9 s"), same("Thinking, but nothing new from X for 10 s"));
    for ([_][]const u8{ "Read src/x.zig", "Running make 2", "Reads", "" }) |x| try eq(x, same(x));
}

test "the prompt frame shows progress when known" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var st: State = .{ .done = 512, .total = 2048 };
    var ws: [1 + preview_lines]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), try frame(&out.writer, &st, 0, 0.5, 80, &ws));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "reading prompt  512/2K tokens  25%  0.5s") != null);
}

test "one spinner character, a context meter, and a tool phase line" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var st: State = .{ .phase = .thinking, .ctx_used = 1310, .ctx_limit = 32768 };
    st.addThinking("Now let me write the opening line of the story.\n");
    var ws: [1 + preview_lines]usize = undefined;
    _ = try frame(&out.writer, &st, 7, 1.0, 200, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ctx 3%") != null);
    // the frame carries only the single spinner glyph, whatever the tick
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "⠋") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "⠙") == null);
    st.setTool("Read src/x.zig");
    out.clearRetainingCapacity();
    _ = try frame(&out.writer, &st, 1, 0.2, 80, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Read src/x.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ctx 3%") != null);
}

test "tok/s shows when tokens have flowed, hidden at zero" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var st: State = .{ .phase = .thinking, .gen_tokens = 0 };
    var ws: [1 + preview_lines]usize = undefined;
    _ = try frame(&out.writer, &st, 0, 2.0, 200, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "tok/s") == null);
    st.gen_tokens = 101;
    out.clearRetainingCapacity();
    _ = try frame(&out.writer, &st, 0, 2.0, 200, &ws);
    // (101-1)/2.0 = 50 tok/s
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "50 tok/s") != null);
}

/// "  ctx {d}%" when the limit is known, plus "  {d} tok/s" once tokens flow
/// (the rate uses `gen_tokens` and `gen_secs`, stored by the latest frame).
fn meterSuffix(buf: []u8, st: *const State) []const u8 {
    var tmp: [96]u8 = undefined;
    var pos: usize = 0;
    if (st.ctx_limit > 0) {
        const pct = @min(st.ctx_used * 100 / st.ctx_limit, 100);
        const s = std.fmt.bufPrint(&tmp, "  ctx {d}%", .{pct}) catch "";
        if (pos + s.len <= buf.len) {
            @memcpy(buf[pos..][0..s.len], s);
            pos += s.len;
        }
    }
    if (st.gen_tokens >= 2 and st.gen_secs > 0) {
        const rate = @as(f64, @floatFromInt(st.gen_tokens - 1)) / st.gen_secs;
        if (rate >= 1) {
            const s = std.fmt.bufPrint(&tmp, "  {d:.0} tok/s", .{rate}) catch "";
            if (pos + s.len <= buf.len) {
                @memcpy(buf[pos..][0..s.len], s);
                pos += s.len;
            }
        }
    }
    return buf[0..pos];
}

/// `s` without its escape sequences and carriage returns (tests).
pub fn strip(buf: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x1b) {
            i += 1;
            while (i < s.len and !std.ascii.isAlphabetic(s[i])) i += 1;
        } else if (s[i] != '\r' and n < buf.len) {
            buf[n] = s[i];
            n += 1;
        }
    }
    return buf[0..n];
}

test "the live line drops control bytes from a tool call's text" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var st: State = .{};
    st.setTool("Bash x\x1b]52;c;QQ==\x07y");
    st.phase = .tool;
    var ws: [1 + preview_lines]usize = undefined;
    _ = try frame(&out.writer, &st, 0, 1.0, 80, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Bash x ]52;c;QQ== y") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 7) == null);
}

test "a tool line is one line of plain bytes and a long one still shows on a wide terminal" {
    var st: State = .{};
    st.setTool("Bash a\nb\x1b[2J\x07");
    try std.testing.expectEqualStrings("Bash a b [2J ", st.tool_line[0..st.tool_len]);
    var long: [188]u8 = undefined;
    @memset(&long, 'u');
    st.setTool(&long);
    st.ctx_used = 5000;
    st.ctx_limit = 32768;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var ws: [1 + preview_lines]usize = undefined;
    _ = try frame(&out.writer, &st, 0, 1.0, 400, &ws);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "uuuuuuuuuu") != null);
}

test "the thinking's rows stay as they are while the last one grows" {
    var t: Thought = .{};
    var out: [Thought.max][]const u8 = undefined;
    t.add("**Looking**\n\nThe slug test fails, so ");
    try std.testing.expectEqualStrings("Looking", t.rows(22, &out)[0]);
    t.add("read the module first. Then the regex");
    const r = t.rows(22, &out);
    try std.testing.expectEqual(@as(usize, 3), r.len);
    try std.testing.expectEqualStrings("The slug test fails,", r[0]);
    try std.testing.expectEqualStrings("so read the module", r[1]);
    try std.testing.expectEqualStrings("first. Then the regex", r[2]);
    for (0..500) |_| t.add("words é go on ");
    for (t.rows(22, &out)) |x| try std.testing.expect(text.width(x) <= 22 and std.unicode.utf8ValidateSlice(x));
}
