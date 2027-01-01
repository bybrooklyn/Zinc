//! `zn chat` in the conversation store the server uses (docs/29): each conversation is saved
//! after every reply, `/history` lists them, `--resume [id]` and `/history N` continue one.
const std = @import("std");
const cs = @import("../../../server/chat_history/conv_store.zig");
const convo_zig = @import("../convo.zig");
const Chat = @import("../repl.zig").Chat;
const coder = @import("../coding/coder.zig");
const panel = @import("../screen/panel.zig");
const sent = @import("sent.zig");
const near = @import("../permissions/near.zig");
const last = @import("last.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const searches = @import("../../other_ai_providers/formats/searches.zig");
const Value = std.json.Value;
const tl = @import("../../../engine/text_generation/thinking/think_level.zig");

/// A stored message: its id, a hash of what it says, and one of the messages it was made of
/// (0: not known), so that a long chat is not put together again at every save.
pub const Saved = struct { id: []u8, hash: u64, of: u64 = 0 };

/// The level in the server's settings words (off, low, high, xhigh); "high" reads back as auto.
fn storedLevel(l: tl.Level) []const u8 {
    return switch (l) {
        .off => "off",
        .auto => "high",
        .tokens => |n| if (n >= tl.xhigh) "xhigh" else if (n <= tl.low) "low" else "high",
    };
}

fn hashOf(role: []const u8, content: []const u8, reasoning: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_][]const u8{ role, content, reasoning }) |p| {
        h.update(p);
        h.update("\x00");
    }
    return h.final();
}

/// The user's own part of a system text: what comes before a project-instructions block
/// ("[Instructions from ..." at the start or after a blank line), as 1.1.1 stored them joined.
pub fn userPart(s: []const u8) []const u8 {
    const marker = "[Instructions from ";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, s, from, marker)) |at| {
        if (at == 0 or std.mem.endsWith(u8, s[0..at], "\n\n")) return std.mem.trim(u8, s[0..at], " \t\r\n");
        from = at + marker.len;
    }
    return std.mem.trim(u8, s, " \t\r\n");
}

/// A message as it is stored. An exchange's replies and the terminal's tool steps between
/// them are one assistant message with `tools`, as the server stores its own.
/// `thoughts`: where in `reasoning` each reply's begins, and how many steps were done by then.
pub const Row = struct { m: convo_zig.Msg, tools: ?std.json.Array = null, thoughts: ?std.json.Array = null };

pub fn rows(a: std.mem.Allocator, msgs: []const convo_zig.Msg) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    for (msgs) |m| {
        const top: ?*Row = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
        switch (m.role) {
            .user => try out.append(a, .{ .m = m }),
            .assistant => {
                const r = if (top != null and top.?.m.role == .assistant) blk: {
                    top.?.m.content = try joined(a, top.?.m.content, m.content);
                    const r = top.?;
                    if (m.reasoning.len > 0) try thought(a, r, r.m.reasoning.len + @as(usize, if (r.m.reasoning.len > 0) 2 else 0));
                    r.m.reasoning = try joined(a, r.m.reasoning, m.reasoning);
                    break :blk r;
                } else blk: {
                    try out.append(a, .{ .m = m });
                    if (m.reasoning.len > 0) try thought(a, &out.items[out.items.len - 1], 0);
                    break :blk &out.items[out.items.len - 1];
                };
                const own = searches.read(a, m.searched); // Anthropic's own steps (they stand in its text)
                if (m.calls.len + own.len > 0 and r.tools == null) r.tools = .init(a);
                for (own) |*x| if (x.id.len == 0) try r.tools.?.append(.{ .object = try stepOf(a, x, r.m.content.len - m.content.len) });
                for (m.calls) |x| {
                    var s: std.json.ObjectMap = .empty;
                    try s.put(a, "at", .{ .integer = @intCast(r.m.content.len) }); // where in the text it came
                    try s.put(a, "id", .{ .string = x.id });
                    try s.put(a, "name", .{ .string = x.name });
                    try s.put(a, "args", js.parse(a, x.args) catch .null);
                    try s.put(a, "ok", .{ .bool = true });
                    try s.put(a, "ms", .{ .integer = 0 });
                    try r.tools.?.append(.{ .object = s });
                }
            },
            .tool => if (top) |t| if (t.tools) |*l| for (l.items) |*s| if (std.mem.eql(u8, s.object.get("id").?.string, m.call_id) and !s.object.contains("summary")) { // (some providers count the calls of each reply from 0)
                const line = m.content[0 .. std.mem.indexOfScalar(u8, m.content, '\n') orelse m.content.len];
                try s.object.put(a, "summary", .{ .string = if (m.step) |x| x.sum else line });
                if (m.step) |x| {
                    try s.object.put(a, "show", .{ .string = x.show });
                    try s.object.put(a, "ok", .{ .bool = x.ok });
                    try s.object.put(a, "ms", .{ .integer = x.ms });
                }
                try s.object.put(a, "preview", .{ .string = m.content });
                break;
            },
        }
    }
    return out.items;
}

fn stepOf(a: std.mem.Allocator, x: *const searches.One, from: usize) !std.json.ObjectMap {
    var s: std.json.ObjectMap = .empty;
    try s.put(a, "at", .{ .integer = @intCast(from + x.at) });
    try s.put(a, "id", .{ .string = "" });
    try s.put(a, "name", .{ .string = x.name() });
    try s.put(a, "args", try x.args(a));
    try s.put(a, "ok", .{ .bool = x.no.len == 0 });
    try s.put(a, "ms", .{ .integer = x.ms });
    try s.put(a, "summary", .{ .string = try x.line(a) });
    try s.put(a, "show", .{ .string = x.no });
    try s.put(a, "preview", .{ .string = try x.whole(a) });
    return s;
}

fn thought(a: std.mem.Allocator, r: *Row, at: usize) !void {
    if (r.thoughts == null) r.thoughts = .init(a);
    var x: std.json.Array = .init(a);
    try x.append(.{ .integer = @intCast(at) });
    try x.append(.{ .integer = @intCast(if (r.tools) |t| t.items.len else 0) });
    try r.thoughts.?.append(.{ .array = x });
}

/// The messages from `from` on that make one row: a user's own, or a reply with its steps.
pub fn rowAt(msgs: []const convo_zig.Msg, from: usize) []const convo_zig.Msg {
    var to = from + 1;
    if (msgs[from].role == .user) return msgs[from..to];
    while (to < msgs.len and msgs[to].role != .user) to += 1;
    return msgs[from..to];
}

/// All that `rows` makes of these messages, as a number.
pub fn hashAll(msgs: []const convo_zig.Msg) u64 {
    var h = std.hash.Wyhash.init(3);
    for (msgs) |m| {
        h.update(@tagName(m.role));
        for ([_][]const u8{ m.content, m.reasoning, m.call_id, m.searched }) |s| part(&h, s);
        for (m.calls) |x| for ([_][]const u8{ x.id, x.name, x.args }) |s| part(&h, s);
        if (m.step) |x| {
            part(&h, x.sum);
            part(&h, x.show);
            h.update(std.mem.asBytes(&[2]i64{ x.ms, @intFromBool(x.ok) }));
        }
    }
    return h.final() | 1;
}

fn part(h: *std.hash.Wyhash, s: []const u8) void {
    h.update(std.mem.asBytes(&s.len));
    h.update(s);
}

/// Where message `at` stands in the stored conversation.
pub fn rowOf(msgs: []const convo_zig.Msg, at: usize) usize {
    var n: usize = 0;
    var reply = false; // the row before is one: the next part of it joins it
    for (msgs[0..at]) |m| switch (m.role) {
        .user => {
            n += 1;
            reply = false;
        },
        .assistant => {
            n += @intFromBool(!reply);
            reply = true;
        },
        .tool => {},
    };
    return n;
}

/// The message that begins the row `row`.
pub fn atRow(msgs: []const convo_zig.Msg, row: usize) usize {
    var i: usize = 0;
    var n = row;
    while (n > 0 and i < msgs.len) {
        const own = rowAt(msgs, i);
        i += own.len;
        n -= rowOf(own, own.len);
    }
    return i;
}

fn joined(a: std.mem.Allocator, x: []const u8, y: []const u8) ![]const u8 {
    return if (x.len == 0) y else if (y.len == 0) x else std.mem.concat(a, u8, &.{ x, "\n\n", y });
}

/// Bring the store up to the conversation by appending: new messages, changed ones (a
/// retry) under their ids, dropped ones (/undo). What else the server stored on a message
/// (tools, stats, attachments) stays.
pub fn persist(c: *Chat) !void {
    const store = c.store orelse return;
    if (c.convo.msgs.items.len == 0 and c.conv_id == null) return; // an undo to nothing still drops the stored messages
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // what could not be written is given again, all of it: nothing says which lines are there
    const wrong = store.fault();
    if (wrong != null) {
        for (c.saved.items) |*x| x.* = .{ .id = x.id, .hash = ~x.hash };
        if (c.saved_system) |*x| x.hash = ~x.hash;
        if (c.conv_id) |id| try store.createAgain(a, id, firstWords(c.convo));
        c.placed = false;
    }
    if (c.conv_id == null) {
        c.conv_id = try store.create(c.gpa, firstWords(c.convo));
        if (c.coder) |k| k.undoNamed(c.conv_id.?) catch {}; // /undo then ends with this chat
        c.leave.make(c, c.conv_id.?);
    }
    defer store.settle(c.conv_id.?);
    c.leave.take(c, c.conv_id.?, false) catch {};
    if (c.coder) |k| if (!c.placed) {
        try store.place(a, c.conv_id.?, k.project.root, c.by);
        c.placed = true;
    };
    if (c.coder) |k| if (c.by == .user and c.last_file.len > 0 and c.convo.msgs.items.len > 0) last.keep(a, c.io, store.pen, c.last_file, k.project.root, c.conv_id.?) catch {}; // for -c
    const id = c.conv_id.?;
    // the store keeps the user's own system text, never the project-instructions block
    // (it is re-read from the files on every start, so an edit or another directory counts)
    // (nor a project's rules: they join it anew each time)
    const sys = userPart(if (c.system_user.len > 0 or c.coder != null) c.system_user else c.convo.system);
    if (sys.len > 0 or c.saved_system != null) {
        const h = hashOf("system", sys, "");
        if (c.saved_system == null or c.saved_system.?.hash != h) {
            const sid = if (c.saved_system) |x| x.id else try cs.newId(c.gpa, c.io, 'm');
            try store.putMsg(a, id, try cs.message(a, sid, "system", sys));
            c.saved_system = .{ .id = sid, .hash = h };
        }
    }
    const msgs = c.convo.msgs.items;
    while (c.saved.items.len > rowOf(msgs, msgs.len)) {
        const x = c.saved.items[c.saved.items.len - 1];
        try store.dropMsg(a, id, x.id); // forget it only once the store has
        _ = c.saved.pop();
        c.gpa.free(x.id);
    }
    var i: usize = 0;
    var at: usize = 0;
    while (at < msgs.len) {
        const own = rowAt(msgs, at);
        at += own.len;
        if (rowOf(own, own.len) == 0) continue; // a result without its call
        defer i += 1;
        const of = hashAll(own);
        if (i < c.saved.items.len and c.saved.items[i].of == of) continue;
        const row = (try rows(a, own))[0];
        const m = row.m;
        const steps = if (row.tools) |t| try js.text(a, .{ .array = t }) else "";
        // (without steps it is what resumeFrom reckons: what the server stored stays)
        const h = hashOf(@tagName(m.role), m.content, m.reasoning) ^ if (steps.len > 0) std.hash.Wyhash.hash(0, steps) else 0;
        if (i < c.saved.items.len and c.saved.items[i].hash == h) {
            c.saved.items[i].of = of;
            continue;
        }
        const is_new = i >= c.saved.items.len;
        const mid = if (!is_new) c.saved.items[i].id else try cs.newId(c.gpa, c.io, 'm');
        // a new id is kept before the write: a failed write retries under it, not under a second one
        if (is_new) c.saved.append(c.gpa, .{ .id = mid, .hash = ~h }) catch |e| {
            c.gpa.free(mid);
            return e;
        };
        var v = try cs.message(a, mid, @tagName(m.role), m.content);
        if (m.reasoning.len > 0) try v.object.put(a, "reasoning", .{ .string = m.reasoning });
        if (row.tools) |t| try v.object.put(a, "tools", .{ .array = t });
        if (row.tools != null) if (row.thoughts) |t| try v.object.put(a, "thoughts", .{ .array = t });
        if (m.aside) try v.object.put(a, "aside", .{ .bool = true });
        if (m.ours) try v.object.put(a, "ours", .{ .bool = true });
        if (m.role == .assistant and c.eng == .remote) if (c.eng.remote.who) |w| if (w.spent() > 0) try v.object.put(a, "paid", .{ .float = w.spent() }); // the chat's, up to here
        if (m.role == .assistant and c.eng == .remote) if (c.eng.remote.who) |w| if (w.planSpent() > 0) try v.object.put(a, "plan", .{ .float = w.planSpent() }); // and of its plan, up to here
        if (c.eng == .remote and c.eng.remote.web and m.role == .assistant) try v.object.put(a, "web", .{ .bool = true });
        if (c.coder) |k| if (k.private and m.role == .assistant) try v.object.put(a, "private", .{ .bool = true });
        if (m.role == .user) { // the effort, as the server's turns record it
            var st: std.json.ObjectMap = .empty;
            try st.put(a, "thinking", .{ .string = storedLevel(c.convo.think) });
            try v.object.put(a, "settings", .{ .object = st });
            var l: std.json.Array = .init(a);
            for (try c.pasted.in(a, m.content)) |t| { // where, not the text again
                var at_: std.json.Array = .init(a);
                try at_.append(.{ .integer = @intCast(std.mem.indexOf(u8, m.content, t).?) });
                try at_.append(.{ .integer = @intCast(t.len) });
                try l.append(.{ .array = at_ });
            }
            if (l.items.len > 0) try v.object.put(a, "pasted", .{ .array = l });
        }
        if (m.images.len + m.videos.len + m.audios.len > 0) {
            var list: std.json.Array = .init(a);
            for (m.images) |x| {
                var att: std.json.ObjectMap = .empty;
                try att.put(a, "kind", .{ .string = "image" });
                try att.put(a, "mime", .{ .string = x.mime });
                try att.put(a, "data", .{ .string = x.b64 });
                try list.append(.{ .object = att });
            }
            for (m.videos) |x| {
                var att: std.json.ObjectMap = .empty;
                try att.put(a, "kind", .{ .string = "video" });
                try att.put(a, "mime", .{ .string = x.mime });
                try att.put(a, "data", .{ .string = x.b64 });
                try list.append(.{ .object = att });
            }
            for (m.audios) |x| {
                var att: std.json.ObjectMap = .empty;
                try att.put(a, "kind", .{ .string = "audio" });
                try att.put(a, "mime", .{ .string = x.mime });
                try att.put(a, "data", .{ .string = x.b64 });
                try list.append(.{ .object = att });
            }
            try v.object.put(a, "attachments", .{ .array = list });
        }
        try store.putMsg(a, id, v);
        c.saved.items[i].hash = h;
        c.saved.items[i].of = of;
    }
    sent.sync(c);
    if (wrong) |e| return e;
    if (c.recovered > 0) @import("journal.zig").taken(c);
}

fn firstWords(cv: convo_zig.Convo) []const u8 {
    for (cv.msgs.items) |m| if (m.words()) {
        var end: usize = 0;
        var n: usize = 0;
        // under "/name arguments" stands the skill's text (repl.zig, sendSkill)
        const all = m.request();
        const text = if (std.mem.startsWith(u8, all, "/")) std.mem.sliceTo(all, '\n') else all;
        var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
        while (it.next()) |w| : (n += 1) {
            if (n == 6) break;
            end = @intFromPtr(w.ptr) - @intFromPtr(all.ptr) + w.len;
        }
        return all[0..cs.utf8Cut(all[0..end], 80)];
    };
    return "";
}

/// The message, then the error a --resume turns into a usage exit (never a fresh chat).
fn notFound(c: *Chat, comptime fmt: []const u8, args: anytype) !void {
    try c.fail(fmt, args);
    return error.NoConversation;
}

/// Continue a stored conversation: `id`, or the latest when empty.
pub fn resumeFrom(c: *Chat, id: []const u8) !void {
    const store = c.store orelse return notFound(c, "no conversation store", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const want = if (id.len > 0) id else blk: {
        const all = try store.list(arena.allocator(), "");
        if (all.len == 0) return notFound(c, "No earlier chat.", .{});
        break :blk all[0].id;
    };
    c.leave.take(c, want, true) catch return notFound(c, "Stopped waiting for the other terminal.", .{});
    var conv = store.load(c.gpa, want) catch return notFound(c, "No chat {s}. /resume lists them.", .{want});
    var kept = false;
    defer if (!kept) conv.deinit();
    try c.convo.clear();
    try c.convo.setSystem("");
    c.newConversation();
    const model = try @import("../who_answers/own_model.zig").keep(c, arena.allocator(), want); // (how much fits into it counts below)
    var open = false; // the last answer broke off after a step
    var had: std.ArrayList(Row) = .empty; // what the store says
    for (conv.msgs.items) |m| {
        const o = m.object;
        open = brokeOff(o);
        const role = cs.str(o, "role") orelse continue;
        const content = cs.str(o, "content") orelse "";
        const mid = cs.str(o, "id") orelse "";
        if (std.mem.eql(u8, role, "system")) {
            // no --system: the stored prompt's user part (a 1.1.1 save also holds the old
            // instructions block: dropped) is the session's own; the instructions loaded now
            // join it, and the store keeps only the user part
            if (c.system_user.len == 0 and !std.mem.startsWith(u8, content, coder.opening)) try c.setSystemText(userPart(content)) else try c.convo.setSystem(content);
            const sid = try c.gpa.dupe(u8, mid);
            if (c.saved_system) |x| c.gpa.free(x.id);
            c.saved_system = .{ .id = sid, .hash = hashOf("system", content, "") };
            continue;
        }
        if (o.get("settings")) |st| if (st == .object) if (cs.str(st.object, "thinking")) |t| {
            if (std.mem.eql(u8, t, "high")) c.convo.think = .auto else if (tl.parse(t)) |l| {
                c.convo.think = l;
            }
        };
        var msg: convo_zig.Msg = .{ .role = std.meta.stringToEnum(convo_zig.Role, role) orelse continue, .content = content, .reasoning = cs.str(o, "reasoning") orelse "" };
        var images: std.ArrayList(convo_zig.Image) = .empty;
        var videos: std.ArrayList(convo_zig.Media) = .empty;
        var audios: std.ArrayList(convo_zig.Media) = .empty;
        if (o.get("attachments")) |atts| if (atts == .array) for (atts.array.items) |at| if (at == .object) {
            const d = cs.str(at.object, "data") orelse continue;
            const mime = cs.str(at.object, "mime") orelse "image/png";
            const kind = cs.str(at.object, "kind") orelse "image";
            if (std.mem.eql(u8, kind, "video")) try videos.append(arena.allocator(), .{ .b64 = d, .mime = mime }) else if (std.mem.eql(u8, kind, "audio")) try audios.append(arena.allocator(), .{ .b64 = d, .mime = mime }) else try images.append(arena.allocator(), .{ .b64 = d, .mime = mime });
        };
        msg.images = images.items;
        msg.videos = videos.items;
        msg.audios = audios.items;
        msg.aside = o.get("aside") != null;
        msg.ours = o.get("ours") != null;
        if (o.get("pasted")) |l| if (l == .array) for (l.array.items) |p| {
            const at = if (p == .array and p.array.items.len == 2 and p.array.items[0] == .integer and p.array.items[1] == .integer) p.array.items else continue;
            const from = std.math.cast(usize, at[0].integer) orelse continue;
            const n = std.math.cast(usize, at[1].integer) orelse continue;
            if (from <= content.len and n <= content.len - from) try c.pasted.note(c.gpa, &.{content[from..][0..n]});
        };
        msg.acted = ran(o, &.{ "edit_file", "write_file", "run_command" });
        msg.mute = true; // an answer that is over: its thinking helps nobody now
        if (msg.role == .assistant) if (o.get("tools")) |t| if (c.coder) |k| {
            msg.brief = try @import("recap.zig").of(c.convo.arena.allocator(), content, t, k.project.root);
        };
        try c.convo.add(msg);
        if (c.eng == .remote and readWeb(o)) c.eng.remote.web = true;
        if (c.eng == .remote) if (c.eng.remote.who) |w| if (o.get("paid")) |x| switch (x) {
            .float => |f| w.owes(f),
            .integer => |n| w.owes(@floatFromInt(n)),
            else => {},
        };
        if (c.eng == .remote) if (c.eng.remote.who) |w| if (o.get("plan")) |x| switch (x) {
            .float => |f| w.planOwes(f),
            .integer => |n| w.planOwes(@floatFromInt(n)),
            else => {},
        };
        if (c.coder) |k| k.private = k.private or o.get("private") != null;
        const mid_own = try c.gpa.dupe(u8, mid);
        errdefer c.gpa.free(mid_own);
        try c.saved.append(c.gpa, .{ .id = mid_own, .hash = hashOf(role, msg.content, msg.reasoning) });
        try had.append(arena.allocator(), .{ .m = msg, .tools = if (o.get("tools")) |t| (if (t == .array) t.array else null) else null });
    }
    c.recovered = @import("journal.zig").recover(c, conv.id, stepsIn(conv.msgs.items));
    const back = sent.back(c, conv.id, had.items);
    // plan mode as the model was last told: here it goes on, or the model hears that it is over
    for (c.convo.msgs.items) |*m| if (m.role == .user) if (std.mem.lastIndexOf(u8, m.content, convo_zig.plan_mark)) |at| {
        c.told_plan = !std.mem.eql(u8, m.content[at..], convo_zig.plan_off);
        if (c.coder) |k| if (c.leave.on) { // (-p has nobody to end it)
            k.planning = std.mem.eql(u8, m.content[at..], convo_zig.plan_on);
        };
    };
    if (c.convo.last()) |m| if (m.role != .assistant or open) {
        c.failed = .here;
    };
    const until = c.convo.msgs.items.len;
    try c.leave.back(c, conv.id);
    const origin = try place(c, arena.allocator(), &conv);
    if (c.recovered > 0) c.recovered += c.convo.msgs.items.len - until; // (they are the last ones, replay.zig)
    if (c.coder != null) try c.setSystemText(c.system_user); // also where the stored one had none
    c.conv_id = try c.gpa.dupe(u8, conv.id);
    c.conv_title = try c.gpa.dupe(u8, conv.title);
    if (c.convo.system.len == 0) try c.setSystemText(c.system_user); // the rules and instructions of this chat
    if (c.coder) |k| try k.undoOpen(conv.id);
    c.convo.idle_ms = cs.nowMs() - conv.updated;
    if (back.counted) c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0) else c.weigh();
    const news = try sent.news(c, arena.allocator(), back, c.convo.idle_ms);
    var lines: std.ArrayList([]const u8) = .empty;
    const again = @import("redo.zig").restore(c, conv.id);
    const redo = if (again.len > 0) try std.fmt.allocPrint(arena.allocator(), "/redo still brings back \"{s}{s}\".", .{ again[0..cs.utf8Cut(again, 60)], if (again.len > 60) "…" else "" }) else "";
    for ([_][]const u8{ origin, model, redo, news }) |l| if (l.len > 0) try lines.append(arena.allocator(), l);
    c.returns = try std.mem.join(c.convo.arena.allocator(), "\n", lines.items);
    if (c.eng == .remote) if (c.eng.remote.who) |w| if (w.now.load(.acquire)) |x| {
        const whole = back.whole and if (c.convo.last()) |m| std.mem.eql(u8, m.by, x.by) else false;
        const hour = if (c.convo.first(x.by)) |f| f.hour else false;
        w.cached.again(if (whole) x else null, conv.updated, hour, c.convo.idle_ms, sent.dear(c, c.convo.idle_ms) != null);
    };
    const term = @import("../screen/term.zig");
    if (term.editable(0) and term.editable(1)) { // it is drawn next (replay.zig): not read a second time
        c.dropOpened();
        c.opened = conv;
        kept = true;
    } else {
        try c.note("resumed \"{s}\": {d} messages", .{ if (conv.title.len > 0) conv.title else conv.id, had.items.len });
        if (c.returns.len > 0) try c.note("{s}", .{c.returns});
    }
}

/// Where the chat is from, for the user and, when that is another folder, for the model: the paths
/// it knows are from there.
fn place(c: *Chat, a: std.mem.Allocator, conv: *const cs.Conv) ![]const u8 {
    const k = c.coder orelse return "";
    const root = k.project.root;
    const was = if (conv.folder.len > 0) conv.folder else (try last.Folders.read(a, c.io, c.last_file)).of(conv.id);
    const other = was.len > 0 and !std.mem.eql(u8, was, root);
    c.placed = std.mem.eql(u8, conv.folder, root) and (conv.by == .user or c.by != .user);
    if (other) try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo_zig.left_mark, "It goes on in another folder: ", root, ". Relative paths are from there now, and commands run there. The files you read and changed before are in ", was, ".]" }) });
    if (c.by != .user) return ""; // nobody to tell
    const who = switch (conv.by) {
        .user => "",
        .script => "A script began this chat (zinc -p).",
        .agent => "Another agent began this chat.",
    };
    if (!other) return who;
    return std.fmt.allocPrint(a, "This chat is from {s}, and goes on in {s} now.{s}{s}", .{ try near.short(a, k.home, was), try near.short(a, k.home, root), if (who.len > 0) " " else "", who });
}

/// The steps of the last exchange, as they are stored.
fn stepsIn(msgs: []const Value) @import("journal.zig").Had {
    var had: @import("journal.zig").Had = .{};
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const o = msgs[i].object;
        if (std.mem.eql(u8, cs.str(o, "role") orelse "", "user") and o.get("aside") == null) break;
        const t = o.get("tools") orelse continue;
        if (t != .array or t.array.items.len == 0) continue;
        had.steps += t.array.items.len;
        if (t.array.items[0] == .object) had.first = cs.str(t.array.items[0].object, "id") orelse "";
    }
    return had;
}

/// An answer that ends with a step: nothing was said after it.
fn brokeOff(o: std.json.ObjectMap) bool {
    const t = o.get("tools") orelse return false;
    if (t != .array or t.array.items.len == 0) return false;
    const x = t.array.items[t.array.items.len - 1];
    const at = (if (x == .object) x.object.get("at") else null) orelse return false;
    const text: []const u8 = cs.str(o, "content") orelse "";
    return at == .integer and at.integer == text.len;
}

fn ran(o: std.json.ObjectMap, tools: []const []const u8) bool {
    const t = o.get("tools") orelse return false;
    if (t == .array) for (t.array.items) |x| if (x == .object) if (cs.str(x.object, "name")) |n| for (tools) |y| if (std.mem.eql(u8, n, y)) return true;
    return false;
}

/// Whether text from the web or an MCP server came into a stored reply (coder.zig asks more then).
fn readWeb(o: std.json.ObjectMap) bool {
    if (o.get("web") != null) return true;
    const t = o.get("tools") orelse return false;
    if (t == .array) for (t.array.items) |x| if (x == .object) if (cs.str(x.object, "name")) |n| {
        for (coder.taken ++ [_][]const u8{ "search_files", "run_code" }) |own| {
            if (std.mem.eql(u8, n, own)) break;
        } else return true;
        if (std.mem.eql(u8, n, "web_search") or std.mem.eql(u8, n, "fetch_url")) return true;
    };
    return false;
}

/// /history in a running chat: a missing conversation was already said; the chat goes on.
fn inSession(c: *Chat, id: []const u8) !void {
    resumeFrom(c, id) catch |e| return if (e != error.NoConversation) e;
    try @import("replay.zig").all(c);
    if (c.leave.line.len > 0) try c.note("Typed there and not sent: {s}", .{c.leave.line});
}

/// This folder's chats first; those of others with their folder, and whose they are if not the user's.
pub const Listed = struct { e: cs.Entry, from: []const u8 };

/// Where the chat that asks for them stands.
pub const Place = struct {
    io: std.Io,
    last_file: []const u8,
    root: []const u8 = "",
    home: []const u8 = "",

    pub fn of(c: *const Chat) Place {
        return .{ .io = c.io, .last_file = c.last_file, .root = if (c.coder) |k| k.project.root else "", .home = if (c.coder) |k| k.home else "" };
    }
};

pub fn listed(p: Place, a: std.mem.Allocator, all: []const cs.Entry) ![]Listed {
    const folders = try last.Folders.read(a, p.io, p.last_file);
    const root = p.root;
    var out: std.ArrayList(Listed) = .empty;
    for ([_]bool{ true, false }) |here| for (all) |e| {
        const was = if (e.folder.len > 0) e.folder else folders.of(e.id);
        if (std.mem.eql(u8, was, root) != here) continue;
        const who = switch (e.by) {
            .user => "",
            .script => "by a script",
            .agent => "by another agent",
        };
        const at = if (here or was.len == 0) "" else try near.short(a, p.home, was);
        try out.append(a, .{ .e = e, .from = try std.mem.concat(a, u8, &.{ at, if (at.len > 0 and who.len > 0) ", " else "", who }) });
    };
    return out.items;
}

/// `/history`: choose one of the latest (a list where there is no panel); `/history N` or
/// `/history <id>` goes on with one.
pub fn history(c: *Chat, arg: []const u8) !void {
    const store = c.store orelse return c.fail("No saved chats: Zinc has no folder to keep them in.", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try listed(.of(c), a, try store.list(a, ""));
    if (arg.len > 0) {
        const n = std.fmt.parseInt(usize, arg, 10) catch return inSession(c, byTitle(all, arg, c.conv_id orelse "") orelse arg);
        if (all.len == 0) return c.note("No earlier chat.", .{});
        if (n == 0 or n > all.len) return c.note("{d} earlier chats: /resume 1 to /resume {d}.", .{ all.len, all.len });
        return inSession(c, all[n - 1].e.id);
    }
    const now = cs.nowMs();
    if (c.disp.panel) |show| {
        var list: std.ArrayList(panel.Choice) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        for (all) |x| {
            const e = x.e;
            if (list.items.len == panel.max_choices) break;
            if (c.conv_id) |here| if (std.mem.eql(u8, here, e.id)) continue;
            var ab: [16]u8 = undefined;
            try list.append(a, .{ .label = try std.fmt.allocPrint(a, "{s: >4}  {s}{s}{s}", .{ age(&ab, now - e.updated), titleOf(e.title), if (x.from.len > 0) "   " else "", x.from }) });
            try ids.append(a, e.id);
        }
        if (list.items.len == 0) return c.note("No earlier chat.", .{});
        const qs = [_]panel.Question{.{ .text = "Go on with which chat?", .choices = list.items, .other = "" }};
        var p: panel.Panel = .init(c.gpa, "", &qs);
        p.own = true;
        defer p.deinit();
        show.f(show.ctx, &p);
        return if (p.state == .done) inSession(c, ids.items[p.cur[0]]);
    }
    if (all.len == 0) return c.note("No earlier chat.", .{});
    for (all[0..@min(all.len, 20)], 1..) |x, i| {
        const e = x.e;
        var ab: [16]u8 = undefined;
        try c.note("{d:>2}. {s: >4}  {s} ({d} messages{s}{s})", .{ i, age(&ab, now - e.updated), titleOf(e.title), e.messages, if (x.from.len > 0) ", " else "", x.from });
    }
    try c.note("/resume N goes on with one", .{});
}

/// The id of the first chat with that title, but not `here`.
pub fn byTitle(all: []const Listed, title: []const u8, here: []const u8) ?[]const u8 {
    for (all) |x| if (std.ascii.eqlIgnoreCase(x.e.title, title) and !std.mem.eql(u8, x.e.id, here)) return x.e.id;
    return null;
}

/// Whether "/resume TITLE" can name it: a number is a place in the list, and the line is one row.
pub fn callable(title: []const u8) bool {
    if (title.len == 0 or std.mem.trim(u8, title, " \t").len < title.len or std.mem.indexOfAny(u8, title, "\r\n\t") != null) return false;
    return if (std.fmt.parseInt(usize, title, 10)) |_| false else |e| e == error.InvalidCharacter;
}

fn titleOf(t: []const u8) []const u8 {
    return if (t.len > 0) t else "(no title)";
}

/// "now", "5m", "3h", "12d".
pub fn age(b: []u8, ms: i64) []const u8 {
    const mins = @divTrunc(@max(0, ms), 60_000);
    if (mins == 0) return "now";
    const n, const unit: u8 = if (mins < 60) .{ mins, 'm' } else if (mins < 48 * 60) .{ @divTrunc(mins, 60), 'h' } else .{ @divTrunc(mins, 1440), 'd' };
    return std.fmt.bufPrint(b, "{d}{c}", .{ n, unit }) catch "";
}

test "saved: the rows of a chat one by one are the rows of all of it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]convo_zig.Call{.{ .id = "1", .name = "read_file", .args = "{\"path\":\"a\"}" }};
    const msgs = [_]convo_zig.Msg{
        .{ .role = .tool, .content = "lost", .call_id = "0" },
        .{ .role = .user, .content = "one" },
        .{ .role = .tool, .content = "lost", .call_id = "0" },
        .{ .role = .assistant, .content = "I look.", .calls = &calls },
        .{ .role = .tool, .content = "a.zig", .call_id = "1", .step = .{ .sum = "Read a", .show = "", .ok = true, .ms = 3 } },
        .{ .role = .assistant, .content = "Done.", .reasoning = "so" },
        .{ .role = .user, .content = "two" },
        .{ .role = .user, .content = "three" },
    };
    const all = try rows(a, &msgs);
    try std.testing.expectEqual(rowOf(&msgs, msgs.len), all.len);
    var at: usize = 0;
    var n: usize = 0;
    var seen: [8]u64 = undefined;
    while (at < msgs.len) {
        const own = rowAt(&msgs, at);
        at += own.len;
        if (rowOf(own, own.len) == 0) continue;
        const r = try rows(a, own);
        try std.testing.expectEqual(@as(usize, 1), r.len);
        try std.testing.expectEqualStrings(all[n].m.content, r[0].m.content);
        try std.testing.expectEqualStrings(all[n].m.reasoning, r[0].m.reasoning);
        if (all[n].tools) |t| try std.testing.expectEqualStrings(try js.text(a, .{ .array = t }), try js.text(a, .{ .array = r[0].tools.? }));
        seen[n] = hashAll(own);
        for (seen[0..n]) |x| try std.testing.expect(x != seen[n]);
        n += 1;
    }
    try std.testing.expectEqual(all.len, n);
}

test "saved: Anthropic's searches are steps where they stood in the text, and one that never ran is none" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const msgs = [_]convo_zig.Msg{
        .{ .role = .user, .content = "look" },
        .{ .role = .assistant, .content = "First.", .calls = &.{.{ .id = "c1", .name = "read_file", .args = "{}" }}, .searched = "[{\"id\":\"srvtoolu_1\",\"q\":\"waits\"}]" },
        .{ .role = .tool, .content = "x", .call_id = "c1" },
        .{ .role = .assistant, .content = "Then more.", .searched = "[{\"q\":\"zig\",\"at\":4,\"ms\":9,\"s\":[{\"n\":3,\"t\":\"Zig\",\"u\":\"https://ziglang.org\"}]},{\"q\":\"go\",\"at\":10,\"no\":\"it is busy\"}]" },
    };
    const r = (try rows(ar.allocator(), &msgs))[1];
    const l = r.tools.?.items;
    try std.testing.expect(l.len == 3 and std.mem.eql(u8, l[0].object.get("name").?.string, "read_file"));
    try std.testing.expectEqualStrings("Searched the web for zig", l[1].object.get("summary").?.string);
    try std.testing.expectEqualStrings("[3] Zig\nhttps://ziglang.org", l[1].object.get("preview").?.string);
    try std.testing.expectEqualStrings("First.\n\nThen", r.m.content[0..@intCast(l[1].object.get("at").?.integer)]);
    try std.testing.expect(!l[2].object.get("ok").?.bool and std.mem.eql(u8, l[2].object.get("summary").?.string, "Could not search the web: it is busy"));
}

test {
    _ = @import("saved_test.zig");
}

test "how long ago, in few letters" {
    var b: [16]u8 = undefined;
    for ([_]i64{ -5, 59_000, 60_000, 59 * 60_000, 3 * 3_600_000, 47 * 3_600_000, 50 * 3_600_000 }, [_][]const u8{ "now", "now", "1m", "59m", "3h", "47h", "2d" }) |ms, want| try std.testing.expectEqualStrings(want, age(&b, ms));
}

test "stored thinking levels at the boundaries; hashes are unambiguous" {
    try std.testing.expectEqualStrings("off", storedLevel(.off));
    try std.testing.expectEqualStrings("high", storedLevel(.auto)); // reads back as auto
    try std.testing.expectEqualStrings("low", storedLevel(.{ .tokens = 0 }));
    try std.testing.expectEqualStrings("low", storedLevel(.{ .tokens = tl.low }));
    try std.testing.expectEqualStrings("high", storedLevel(.{ .tokens = tl.low + 1 }));
    try std.testing.expectEqualStrings("high", storedLevel(.{ .tokens = tl.xhigh - 1 }));
    try std.testing.expectEqualStrings("xhigh", storedLevel(.{ .tokens = tl.xhigh }));
    try std.testing.expectEqualStrings("xhigh", storedLevel(.{ .tokens = tl.xhigh + 1 }));
    // the NUL separators keep field boundaries unambiguous
    try std.testing.expect(hashOf("ab", "c", "") != hashOf("a", "bc", ""));
    try std.testing.expect(hashOf("r", "c", "x") != hashOf("r", "c", "y"));
    try std.testing.expectEqual(hashOf("user", "hi", ""), hashOf("user", "hi", ""));
}

test "firstWords: six words, 80 UTF-8-safe bytes, first user message only" {
    const gpa = std.testing.allocator;
    var cv = convo_zig.Convo.init(gpa);
    defer cv.deinit();
    try std.testing.expectEqualStrings("", firstWords(cv));
    try cv.add(.{ .role = .assistant, .content = "not user" });
    try std.testing.expectEqualStrings("", firstWords(cv));
    try cv.add(.{ .role = .user, .content = "one two\tthree\nfour  five six seven" });
    try std.testing.expectEqualStrings("one two\tthree\nfour  five six", firstWords(cv));
    var cv2 = convo_zig.Convo.init(gpa);
    defer cv2.deinit();
    try cv2.add(.{ .role = .user, .content = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" });
    try std.testing.expectEqual(@as(usize, 80), firstWords(cv2).len);
    var cv3 = convo_zig.Convo.init(gpa);
    defer cv3.deinit();
    // 41 copies of a 2-byte é: the 80-byte cut lands on a boundary (40 copies)
    const many = "éééééééééé" ++ "éééééééééé" ++ "éééééééééé" ++ "éééééééééé" ++ "é";
    try cv3.add(.{ .role = .user, .content = many });
    try std.testing.expectEqual(@as(usize, 80), firstWords(cv3).len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(firstWords(cv3)));
    // Zinc's own opening (learn) is not the learner's message: the title comes from theirs
    var cv4 = convo_zig.Convo.init(gpa);
    defer cv4.deinit();
    try cv4.add(.{ .role = .user, .content = "Start teaching: say where I am", .ours = true });
    try std.testing.expectEqualStrings("", firstWords(cv4));
    try cv4.add(.{ .role = .assistant, .content = "You are at lesson 1, step predict." });
    try cv4.add(.{ .role = .user, .content = "I think it prints Pip" });
    try std.testing.expectEqualStrings("I think it prints Pip", firstWords(cv4));
}
