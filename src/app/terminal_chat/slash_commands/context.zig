//! /context: what the next message takes along, part by part, and how much room is left. It counts
//! what is sent, not what is stored: a brief in place of an old result, no thinking that is set
//! aside. The server's tokenizer counts; without it the length says about how much. What the
//! server counted beyond these parts (its own rules, the marks between messages) stands as its own.
//! context_view.zig draws it.
const std = @import("std");
const convo = @import("../convo.zig");
const text = @import("../screen/text.zig");
const coder = @import("../coding/coder.zig");
const trim = @import("../saved_chats/trim.zig");
const shorten = @import("../saved_chats/shorten.zig");
const steps = @import("../coding/tools.zig");
const view_zig = @import("context_view.zig");
const hc = @import("../../commands/server/hclient.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const image = @import("../../../engine/vision/image.zig");
const picture = @import("../../../agent_tools/files/picture.zig");
const Remote = @import("../who_answers/remote.zig").Remote;
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

pub const Part = enum {
    messages,
    summary,
    answers,
    thinking,
    files,
    changes,
    commands,
    results,
    pictures,
    own,
    zinc,
    tools,
    skills,
    project,
    notes,

    /// At most 21 columns: a name is not cut in a window of 40.
    fn name(p: Part) []const u8 {
        return switch (p) {
            .messages => "Your messages",
            .summary => "The earlier chat",
            .answers => "Zinc's answers",
            .thinking => "Thinking",
            .files => "Files read",
            .changes => "Changes to files",
            .commands => "Commands and output",
            .results => "Other tool results",
            .pictures => "Pictures",
            .own => "Your system prompt",
            .zinc => "Zinc's instructions",
            .tools => "The tools",
            .skills => "Skills",
            .project => "The project's rules",
            .notes => "What Zinc remembers",
        };
    }

    /// Whether the user can get rid of it: one of these can stand among the largest pieces.
    fn loose(p: Part) bool {
        return p != .zinc and p != .tools;
    }
};

/// A stretch of what is sent. `n`: its tokens. `new`: it came after the server's last count.
pub const Piece = struct { part: Part, name: []const u8, text: []const u8 = "", n: usize = 0, new: bool = false };

/// Where a call and its result belong, and their name.
const Place = struct { Part, []const u8 };

const List = struct {
    a: Allocator,
    all: std.ArrayList(Piece) = .empty,

    fn add(l: *List, part: Part, name: []const u8, s: []const u8, new: bool) !void {
        if (s.len > 0) try l.all.append(l.a, .{ .part = part, .name = name, .text = s, .new = new });
    }
};

/// One line of plain text for a name.
fn line(a: Allocator, s: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n#*");
    const first = text.completePrefix(t[0..@min(120, std.mem.indexOfScalar(u8, t, '\n') orelse t.len)]);
    const o = try a.dupe(u8, first);
    for (o) |*b| if (b.* < 0x20 or b.* == 0x7f) {
        b.* = ' ';
    };
    return o;
}

/// The start of an answer, without its Markdown.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    const l = try a.dupe(u8, try line(a, s));
    var n: usize = 0;
    for (l) |b| if (b != '*' and b != '`') {
        l[n] = b;
        n += 1;
    };
    return l[0..n];
}

/// Who answers when it is a provider's model and not Zinc's server ("openrouter/x").
fn provider(c: *const Chat) ?[]const u8 {
    if (!@hasDecl(Remote, "far")) return null; // (providers are not in every branch yet)
    if (c.eng != .remote) return null;
    return if (c.eng.remote.far()) |x| x.by else null;
}

/// Whether pictures go to who answers.
fn sees(c: *const Chat) bool {
    if (!@hasDecl(Remote, "far") or c.eng != .remote) return true;
    return if (c.eng.remote.far()) |x| x.model.eyes else true;
}

/// Whether this reply's thinking goes along: a provider's model gets only its own (providers/prep.zig).
fn thinks(m: *const convo.Msg, by: ?[]const u8) bool {
    if (m.muteTo(by != null)) return false;
    if (!@hasField(convo.Msg, "by")) return true;
    return by == null or std.mem.eql(u8, m.by, by.?);
}

/// All that a request carries, but for the pictures' tokens and what the server adds.
pub fn pieces(a: Allocator, c: *Chat) ![]Piece {
    var l: List = .{ .a = a };
    try system(&l, c);
    if (c.eng == .remote and c.eng.remote.tools) try l.add(.tools, "the tools", c.eng.remote.project, false);
    const by = provider(c);
    const msgs = c.convo.msgs.items;
    var last: usize = 0; // behind the last reply
    for (msgs, 1..) |m, i| if (m.role == .assistant) {
        last = i;
    };
    var called: std.StringHashMapUnmanaged(Place) = .empty; // by the calls' ids
    for (msgs, 0..) |*m, i| {
        const new = i >= last;
        var shown: []const u8 = "a picture";
        switch (m.role) {
            .user => try user(&l, m, by != null, new),
            .assistant => {
                const s = if (by == null) m.sent() else m.content; // (that one gets its answers whole)
                try l.add(.answers, try std.mem.concat(a, u8, &.{ "answer: ", try plain(a, s) }), s, new);
                if (thinks(m, by)) {
                    try l.add(.thinking, "thinking", m.reasoning, new);
                    if (@hasField(convo.Msg, "proof") and by != null) try l.add(if (m.searched.len > 0) .results else .thinking, if (m.searched.len > 0) "Anthropic's web search" else "thinking", m.proof, new);
                }
                for (m.calls) |x| {
                    const w = try what(a, c, x);
                    try called.put(a, x.id, w);
                    try l.add(w[0], w[1], x.args, new);
                }
            },
            .tool => {
                const w: Place = called.get(m.call_id) orelse .{ .results, "a tool" };
                shown = w[1];
                try l.add(w[0], w[1], m.sentTo(by != null), new);
            },
        }
        if (sees(c)) for (m.images) |x| try l.all.append(a, .{ .part = .pictures, .name = shown, .n = tokensOf(a, x), .new = new });
        if (sees(c)) for (m.videos) |x| try l.all.append(a, .{ .part = .pictures, .name = "a video", .n = tokensOf(a, .{ .b64 = x.b64, .mime = x.mime }), .new = new });
        if (sees(c)) for (m.audios) |x| try l.all.append(a, .{ .part = .pictures, .name = "an audio file", .n = tokensOf(a, .{ .b64 = x.b64, .mime = x.mime }), .new = new });
    }
    return l.all.items;
}

/// The system text, which repl.zig joins of these parts.
fn system(l: *List, c: *Chat) !void {
    const all = c.convo.system;
    var left = all.len;
    const ours = [_]struct { Part, []const u8, []const u8 }{
        .{ .own, "your system prompt", c.system_user },
        .{ .zinc, "Zinc's instructions", c.coder_text },
        .{ .zinc, "Zinc's instructions", c.coder_far }, // (one of the two is in it)
        .{ .zinc, "which model it is", @import("../who_answers/self.zig").in(all) },
        .{ .skills, "the list of skills", c.skills.rules },
        .{ .notes, "what Zinc remembers", if (c.memory.far.len > 0 and std.mem.indexOf(u8, all, c.memory.far) != null) c.memory.far else c.convo.notes orelse "" },
    };
    for (ours) |x| {
        const s = std.mem.trim(u8, x[2], " \t\r\n");
        if (s.len == 0 or std.mem.indexOf(u8, all, s) == null) continue;
        try l.add(x[0], x[1], s, false);
        left -|= s.len + 2;
    }
    // each file of the project's by itself: "[Instructions from /p/AGENTS.md]"
    const rules = std.mem.trim(u8, c.instructions.text, " \t\r\n");
    if (rules.len > 0 and std.mem.indexOf(u8, all, rules) != null and std.mem.indexOf(u8, c.system_user, rules) == null) {
        const mark = "[Instructions from ";
        var from: usize = 0;
        while (from < rules.len) {
            const next = if (std.mem.indexOfPos(u8, rules, from + 1, "\n" ++ mark)) |i| i + 1 else rules.len;
            const s = rules[from..next];
            const path = if (std.mem.startsWith(u8, s, mark)) s[mark.len .. std.mem.indexOfAnyPos(u8, s, mark.len, "]\n") orelse s.len] else "";
            const at = std.mem.trimEnd(u8, if (std.mem.endsWith(u8, path, " (imported)")) path[0 .. path.len - 11] else path, " ");
            try l.add(.project, if (at.len > 0) try line(l.a, std.fs.path.basename(at)) else "the project's rules", s, false);
            from = next;
        }
        left -|= rules.len + 2;
    }
    if (left > 40) try l.all.append(l.a, .{ .part = .zinc, .name = "Zinc's instructions", .n = about(left) });
}

/// The user's own words, and what stands under them that nobody typed.
fn user(l: *List, m: *const convo.Msg, far: bool, new: bool) !void {
    const s = m.sentTo(far);
    if (std.mem.startsWith(u8, s, convo.ran_mark)) {
        const cmd = std.mem.trimStart(u8, s[convo.ran_mark.len..], "$ ");
        return l.add(.commands, try std.mem.concat(l.a, u8, &.{ "!", try line(l.a, cmd) }), s, new);
    }
    if (std.mem.startsWith(u8, s, convo.sum_mark)) return l.add(.summary, "the summary of the earlier chat", s, new);
    if (std.mem.startsWith(u8, s, convo.notes_mark)) return l.add(.thinking, "thinking", s, new);
    if (@hasDecl(convo, "left_mark")) if (std.mem.startsWith(u8, s, convo.left_mark)) return l.add(.zinc, "Zinc's instructions", s, new);
    var at: usize = s.len;
    for ([_][]const u8{ convo.skill_mark, convo.hook_mark, convo.sudo_mark, convo.self_mark, convo.plan_mark }) |k| at = @min(at, std.mem.indexOf(u8, s, k) orelse s.len);
    try l.add(.messages, try std.mem.concat(l.a, u8, &.{ "message: ", try line(l.a, s[0..at]) }), s[0..at], new);
    while (at < s.len) {
        const here = s[at..];
        var end = here.len;
        for ([_][]const u8{ convo.hook_mark, convo.sudo_mark, convo.self_mark, convo.plan_mark }) |k| end = @min(end, std.mem.indexOfPos(u8, here, 1, k) orelse here.len);
        if (std.mem.startsWith(u8, here, convo.skill_mark)) {
            const word = s[0 .. std.mem.indexOfAny(u8, s, " \t\n") orelse s.len];
            try l.add(.skills, try std.mem.concat(l.a, u8, &.{ "skill ", std.mem.trimStart(u8, word, "/") }), here[0..end], new);
        } else if (std.mem.startsWith(u8, here, convo.hook_mark)) try l.add(.results, "your hooks", here[0..end], new) else try l.add(.zinc, "Zinc's instructions", here[0..end], new);
        at += end;
    }
}

fn what(a: Allocator, c: *Chat, x: convo.Call) !Place {
    const v = js.parse(a, x.args) catch std.json.Value.null;
    const o: std.json.ObjectMap = if (v == .object) v.object else .empty;
    const get = struct {
        fn f(m: std.json.ObjectMap, k: []const u8) []const u8 {
            const y = m.get(k) orelse return "";
            return if (y == .string) y.string else "";
        }
    }.f;
    const is = struct {
        fn f(n: []const u8, of: []const []const u8) bool {
            for (of) |y| if (std.mem.eql(u8, n, y)) return true;
            return false;
        }
    }.f;
    const root = if (c.coder) |k| k.project.root else "";
    if (is(x.name, &.{"read_file"})) {
        if (o.get("paths")) |l| if (l == .array and l.array.items.len > 0) {
            var s: std.ArrayList(u8) = .empty;
            for (l.array.items, 0..) |p, i| if (p == .string) try s.print(a, "{s}{s}", .{ if (i > 0) ", " else "", inside(p.string, root) });
            return .{ .files, try line(a, s.items) };
        };
        return .{ .files, try line(a, inside(get(o, "path"), root)) };
    }
    if (is(x.name, &.{ "edit_file", "write_file" })) return .{ .changes, try line(a, inside(get(o, "path"), root)) };
    if (is(x.name, &.{"run_command"})) return .{ .commands, try line(a, coder.headline(get(o, "command"), root)) };
    if (is(x.name, &.{"background"})) return .{ .commands, "a job in the background" };
    if (is(x.name, &.{"skill"})) return .{ .skills, try std.mem.concat(a, u8, &.{ "skill ", try line(a, get(o, "name")) }) };
    if (c.coder) |k| if (k.plugins.tool(x.name) != null) return .{ .commands, try line(a, x.name) };
    if (steps.mcpName(a, x.name)) |n| return .{ .results, try line(a, n) };
    const of = for ([_][]const u8{ "pattern", "query", "url", "glob", "prompt" }) |k| {
        if (get(o, k).len > 0) break get(o, k);
    } else "";
    return .{ .results, try line(a, try std.mem.concat(a, u8, &.{ x.name, if (of.len > 0) " " else "", of })) };
}

fn inside(path: []const u8, root: []const u8) []const u8 {
    return if (root.len > 0 and path.len > root.len and std.mem.startsWith(u8, path, root) and std.fs.path.isSep(path[root.len])) path[root.len + 1 ..] else path;
}

/// Tokens of a text by its length alone (as trim.zig reckons).
pub fn about(bytes: usize) usize {
    return (bytes * 10 + 35) / 36;
}

/// What the model makes of a picture: a token for each 32 x 32 pixels, and two around it.
fn tokensOf(a: Allocator, x: convo.Image) usize {
    const most = image.max_pixels / (32 * 32) + 2;
    const dec = std.base64.standard.Decoder;
    const b = a.alloc(u8, dec.calcSizeForSlice(x.b64) catch return most) catch return most;
    dec.decode(b, x.b64) catch return most;
    const p = switch (picture.open("", b)) {
        .ok => |p| p,
        .no => return most,
    };
    const hw = image.smartResize(p.h, p.w, image.max_pixels) catch return most;
    return hw[0] / 32 * (hw[1] / 32) + 2;
}

/// The tokens of each text, from whoever has the model's tokenizer; null: nobody here.
fn count(a: Allocator, c: *Chat, texts: []const []const u8) !?[]usize {
    const n = try a.alloc(usize, texts.len);
    if (c.eng == .local) {
        for (texts, n) |s, *x| {
            const ids = try c.eng.local.tok.encode(c.gpa, s);
            defer c.gpa.free(ids);
            x.* = ids.len;
        }
        return n;
    }
    const r = c.eng.remote;
    if (r.port == 0) return null;
    if (provider(c) != null) return null; // its model has another tokenizer
    var from: usize = 0;
    while (from < texts.len) { // a few MB at a time: a request has a limit
        var to = from;
        var bytes: usize = 0;
        while (to < texts.len and (to == from or bytes + texts[to].len < 4 << 20)) : (to += 1) bytes += texts[to].len;
        if (!try ask(a, r, texts[from..to], n[from..to])) return null;
        from = to;
    }
    return n;
}

/// POST /tokenize {"texts":[…]} -> {"counts":[…]}. False: a server without it (1.1.3), or none.
fn ask(a: Allocator, r: *const Remote, texts: []const []const u8, n: []usize) !bool {
    var b: std.Io.Writer.Allocating = .init(a);
    const w = &b.writer;
    try w.writeAll("{\"texts\":");
    for (texts, 0..) |s, i| {
        try w.writeByte(if (i == 0) '[' else ',');
        try js.string(w, try text.utf8Clean(a, s));
    }
    try w.writeAll(if (texts.len == 0) "[]}" else "]}");
    const got = hc.fetch(a, "POST", r.port, "/tokenize", r.key, b.written(), 5) catch return false;
    if (got.status != 200) return false;
    const v = js.view(a, got.body) catch return false;
    if (v != .object) return false;
    const l = v.object.get("counts") orelse return false;
    if (l != .array or l.array.items.len != n.len) return false;
    for (l.array.items, n) |x, *y| y.* = if (x == .integer and x.integer >= 0) @intCast(x.integer) else return false;
    return true;
}

/// All that /context shows.
pub fn view(a: Allocator, c: *Chat) !view_zig.View {
    const all = try pieces(a, c);
    var texts: std.ArrayList([]const u8) = .empty;
    for (all) |x| if (x.text.len > 0) try texts.append(a, x.text);
    const n = try count(a, c, texts.items);
    var i: usize = 0;
    for (all) |*x| if (x.text.len > 0) {
        x.n = if (n) |l| l[i] else about(x.text.len);
        i += 1;
    };
    var sums: [std.enums.values(Part).len]usize = @splat(0);
    var sum: usize = 0;
    var new: usize = 0;
    for (all) |x| {
        sums[@backingInt(x.part)] += x.n;
        sum += x.n;
        if (x.new) new += x.n;
    }
    var rows: std.ArrayList(view_zig.Row) = .empty;
    for (sums, std.enums.values(Part)) |k, p| if (k > 0) try rows.append(a, .{ .name = p.name(), .n = k });
    std.mem.sort(view_zig.Row, rows.items, {}, larger);

    // the server's own count, when it is for the chat as it stands (nothing taken back or out since)
    const s = c.eng.last();
    const known = c.counted > 0 and c.counted == c.convo.msgs.items.len - trailing(c) and s.prompt > 0 and s.context == s.prompt + s.tokens;
    const used = if (known) s.context + new else sum;
    var v: view_zig.View = .{
        .used = used,
        .limit = c.eng.limit(),
        .known = known,
        .exact = n != null,
        .rows = rows.items,
        .server = if (known) used -| sum else 0,
        .fewer = if (known) sum -| used else 0,
        .largest = try largest(a, all),
        .shrinks = c.eng == .remote and c.convo.msgs.items.len > 1,
    };
    if (c.eng == .remote and v.limit > 0) {
        const most = if (provider(c) == null) trim.idle else v.limit / 10 * 7; // (trim.zig)
        if (most < v.limit) v.aside = most -| used;
        for (c.convo.msgs.items) |m| if (m.role == .tool and (m.brief != null or (m.near != null and provider(c) == null))) {
            v.trimmed = true;
        };
        if (shortenedAt(c, v.limit)) |at| v.shorter = at -| used;
    }
    return v;
}

/// Messages after the last reply: the server has not seen them yet.
fn trailing(c: *const Chat) usize {
    var n: usize = 0;
    const msgs = c.convo.msgs.items;
    while (n < msgs.len and msgs[msgs.len - 1 - n].role != .assistant) n += 1;
    return n;
}

fn larger(_: void, x: view_zig.Row, y: view_zig.Row) bool {
    return x.n > y.n;
}

/// The five largest pieces; those of one name (a file read twice) are one.
fn largest(a: Allocator, all: []const Piece) ![]const view_zig.Row {
    var rows: std.ArrayList(view_zig.Row) = .empty;
    var parts: std.ArrayList(Part) = .empty;
    for (all) |x| {
        if (!x.part.loose()) continue;
        const i = for (rows.items, parts.items, 0..) |r, p, i| {
            if (p == x.part and std.mem.eql(u8, r.name, x.name)) break i;
        } else {
            try rows.append(a, .{ .name = x.name, .n = x.n });
            try parts.append(a, x.part);
            continue;
        };
        rows.items[i].n += x.n;
    }
    std.mem.sort(view_zig.Row, rows.items, {}, larger);
    return rows.items[0..@min(5, rows.items.len)];
}

/// The size of context from which on the chat is shortened by itself, as shorten.zig says; null:
/// not below `limit`.
pub fn shortenedAt(c: *Chat, limit: usize) ?usize {
    const last = &c.eng.remote.last;
    const was = last.context;
    const fresh = c.fresh;
    c.fresh = 0;
    defer {
        last.context = was;
        c.fresh = fresh;
    }
    var no: usize = 0;
    var yes = limit;
    last.context = yes;
    if (!shorten.soon(c) and !shorten.due(c)) return null;
    while (yes - no > 1) {
        last.context = no + (yes - no) / 2;
        if (shorten.soon(c) or shorten.due(c)) yes = last.context else no = last.context;
    }
    return yes;
}

/// On the chat's own thread, as every command: the box at the bottom is drawn by another.
pub fn run(c: *Chat) !void {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const v = try view(ar.allocator(), c);
    if (c.disp.docked) try c.disp.gap(.page);
    try view_zig.draw(ar.allocator(), c.log, v, .{
        .color = c.log_color,
        .margin = c.disp.margin(),
        .width = c.disp.textWidth(),
    });
    try c.log.flush();
}

test {
    _ = @import("context_test.zig");
    _ = view_zig;
}
