//! A chat as its model knows it, on disk: `<id>.sent` beside the stored conversation, a message a
//! line as it goes out, with what the store does not have: each call in the reply it came with, the
//! thinking and a provider's proof of it, which old output is out (trim.zig). A chat that goes on is
//! put together from it, so that its next request begins with every byte of the last one. The model
//! knows what it knew, and who has read all that before (a provider's cache, the K/V on disk) need
//! not read it again. It is written step by step, behind what is there.
//! The store has the last word on what was said and done: from the first message on that does not
//! fit it, its own stand there, an answer's steps as a line each (recap.zig), and the user hears it.
const std = @import("std");
const convo = @import("../convo.zig");
const wire = @import("../who_answers/wire.zig");
const saved = @import("saved.zig");
const journal = @import("journal.zig");
const held_zig = @import("sent_held.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");
const SampleParams = @import("../../../engine/text_generation/choosing_words/sampler.zig").SampleParams;
const Chat = @import("../repl.zig").Chat;
const Do = @import("../../../operating_systems/pen.zig").Do;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

/// Bytes that one chat may take, and all of them together: then the oldest go.
pub var most: u64 = 64 << 20;
pub var most_all: u64 = 512 << 20;

const head = "{\"zinc_sent\":1}\n";
const gen_head = "{\"zinc_gen\":"; // before the message that has it
const state_head = "{\"zinc_state\":";
const held_head = "{\"zinc_held\":"; // where in the messages the logins stand that were held back (sent_held.zig)
const firsts_head = "{\"zinc_firsts\":"; // what each provider's model was told at its start (Texts)
const notes_head = "{\"zinc_notes\":"; // what Zinc's own remembered then (Convo.notes): it may be another today

/// What a request has beside the messages that a user can set in a chat, and what the last one was
/// counted to.
const State = struct {
    think: think_level.Level = .auto,
    params: SampleParams = .{}, // (`given` says which count)
    seed: ?u64 = null,
    max: usize = 0,
    manual: bool = false, // it asks before each change
    bare: usize = 0, // providers/conn.zig
    sources: usize = 0, // the highest number a page has in it: the next one gets another
    by: []const u8 = "", // whose model answers; "": Zinc's own
    own: []const u8 = "", // what Zinc's own was told of itself at its start (Convo.own)
    context: usize = 0, // what it has read
    counted: usize = 0, // messages in that
};

/// A message in the file: what it was then, and where it ends there.
const Mark = struct { of: u64, end: u64 };

/// The file itself, for the thread that writes (Store.pen). The chat's thread only knows what has to
/// stand in it, and that it went wrong.
const File = struct { f: ?std.Io.File = null, p: []u8, bad: std.atomic.Value(bool) = .init(false) };

pub const Sent = struct {
    f: ?*File = null,
    at: std.ArrayList(Mark) = .empty,
    end: u64 = 0,
    state: u64 = 0, // the last state in it
    firsts: u64 = 0, // and the last firsts
    held: u64 = 0, // and the last logins' places
    notes: u64 = 0, // and the notes
    known: held_zig.Known = .{},
    off: bool = false, // not for this conversation: another window has it, it is too large, the drive is full

    pub fn close(s: *Sent, c: *Chat) void {
        if (s.f) |f| give(c, shut, f, "");
        s.at.deinit(c.gpa);
        s.known.deinit(c.gpa);
        s.* = .{};
    }

    fn write(s: *Sent, c: *Chat) !void {
        const id = c.conv_id orelse return;
        const dir = (c.store orelse return).dir;
        if (s.off) return;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "{s}/{s}.sent", .{ dir, id });
        if (s.f == null) {
            if (!swept.swap(true, .monotonic)) give(c, sweeps, null, dir);
            s.f = try open(c, p, null);
            s.at.clearRetainingCapacity();
            s.end = 0;
        }
        if (s.f.?.bad.load(.acquire)) return error.NotWritten;
        const msgs = c.convo.msgs.items;
        var same: usize = 0;
        while (same < @min(msgs.len, s.at.items.len) and s.at.items[same].of == mark(&msgs[same])) same += 1;
        if (s.end == 0 or same < s.at.items.len) { // taken back, or trimmed: anew from there on
            s.at.shrinkRetainingCapacity(same);
            s.end = if (same > 0) s.at.items[same - 1].end else 0;
            s.state = 0;
            s.firsts = 0;
            s.held = 0;
            s.notes = 0;
        }
        var out: std.Io.Writer.Allocating = .init(c.gpa);
        defer out.deinit();
        if (s.end == 0) try out.writer.writeAll(head);
        for (msgs[same..]) |*m| {
            try writeOne(&out.writer, m);
            try s.at.append(c.gpa, .{ .of = mark(m), .end = s.end + out.written().len });
            if (out.written().len > 1 << 20) try s.flush(c, &out);
        }
        if (c.convo.firsts.items.len > 0) try once(&out, &s.firsts, firsts_head, Texts{ .l = c.convo.firsts.items });
        if (c.convo.firsts.items.len > 0) {
            var ar: std.heap.ArenaAllocator = .init(c.gpa);
            defer ar.deinit();
            try s.known.follow(c.gpa, &c.convo, same);
            try once(&out, &s.held, held_head, try s.known.line(ar.allocator(), &c.convo));
        }
        if (c.convo.notes) |x| if (x.len > 0) try once(&out, &s.notes, notes_head, x);
        try once(&out, &s.state, state_head, stateOf(c));
        try s.flush(c, &out);
        if (s.end > most) return error.TooLarge;
    }

    /// A line that says it anew, unless the last one (`was`) said the same.
    fn once(out: *std.Io.Writer.Allocating, was: *u64, comptime h: []const u8, v: anytype) !void {
        const from = out.written().len;
        try out.writer.print("{s}{f}}}\n", .{ h, std.json.fmt(v, .{}) });
        const is = std.hash.Wyhash.hash(1, out.written()[from..]) | 1;
        if (is == was.*) out.shrinkRetainingCapacity(from);
        was.* = is;
    }

    /// What stands behind `end` goes, `out` stands there.
    fn flush(s: *Sent, c: *Chat, out: *std.Io.Writer.Allocating) !void {
        const b = try std.mem.concat(c.gpa, u8, &.{ std.mem.asBytes(&s.end), out.written() });
        defer c.gpa.free(b);
        give(c, put, s.f, b);
        s.end += out.written().len;
        out.clearRetainingCapacity();
    }
};

fn open(c: *Chat, p: []const u8, f: ?std.Io.File) !*File {
    const x = try c.gpa.create(File);
    errdefer c.gpa.destroy(x);
    x.* = .{ .p = try c.gpa.dupe(u8, p), .f = f };
    return x;
}

fn give(c: *Chat, do: Do, f: ?*File, bytes: []const u8) void {
    const name = std.mem.asBytes(&f);
    if (c.store) |st| if (st.pen) |p| return p.give(do, name, bytes);
    do(c.gpa, c.io, name, bytes) catch {};
}

fn of(name: []const u8) *File {
    return std.mem.bytesToValue(?*File, name[0..@sizeOf(?*File)]).?;
}

fn put(_: Allocator, io: std.Io, name: []const u8, b: []const u8) !void {
    const x = of(name);
    if (x.bad.load(.acquire)) return;
    into(x, io, std.mem.bytesToValue(u64, b[0..8]), b[8..]) catch x.bad.store(true, .release); // (the chat goes on without)
}

fn into(x: *File, io: std.Io, at: u64, bytes: []const u8) !void {
    if (x.f == null) x.f = try journal.mine(io, x.p) orelse return error.Busy;
    const f = x.f.?;
    if (try f.length(io) != at) try f.setLength(io, at);
    try f.writePositionalAll(io, bytes, at);
}

fn shut(gpa: Allocator, io: std.Io, name: []const u8, _: []const u8) !void {
    const x = of(name);
    if (x.f) |f| f.close(io);
    gpa.free(x.p);
    gpa.destroy(x);
}

fn gone(_: Allocator, io: std.Io, name: []const u8, _: []const u8) !void {
    cwd().deleteFile(io, of(name).p) catch {};
}

fn sweeps(gpa: Allocator, io: std.Io, _: []const u8, dir: []const u8) !void {
    sweep(gpa, io, dir) catch {};
}

/// A message, and with a provider's reply how many logins were known then (Msg.gen).
fn writeOne(w: *std.Io.Writer, m: *const convo.Msg) !void {
    if (m.gen > 0) try w.print("{s}{d}}}\n", .{ gen_head, m.gen });
    try convo.writeMsg(w, m, true);
    try w.writeByte('\n');
}

/// The texts and the yeses of convo.First, no number: what counts for this run only, a clock or a
/// place among the logins known in it, is not for a file.
const Texts = struct {
    l: []const First,

    const First = convo.Convo.First;

    fn is(comptime f: []const u8) bool {
        return @FieldType(First, f) == []const u8 or @FieldType(First, f) == bool;
    }

    pub fn jsonStringify(x: Texts, j: anytype) !void {
        try j.beginArray();
        for (x.l) |y| {
            try j.beginObject();
            inline for (@typeInfo(First).@"struct".field_names) |f| if (comptime is(f)) {
                try j.objectField(f);
                try j.write(@field(y, f));
            };
            try j.endObject();
        }
        try j.endArray();
    }

    fn put(v: *convo.Convo, y: First) !void {
        const a = v.arena.allocator();
        var z = y;
        inline for (@typeInfo(First).@"struct".field_names) |f| if (@FieldType(First, f) == []const u8) {
            @field(z, f) = try a.dupe(u8, @field(y, f));
        };
        try v.firsts.append(a, z);
    }
};

/// A message as it stands, for everyone it goes to (wire.zig: for Zinc's own model alone).
fn mark(m: *const convo.Msg) u64 {
    var h: std.hash.Wyhash = .init(wire.key(m));
    inline for (@typeInfo(convo.Msg).@"struct".field_names) |f| if (comptime convo.named(f) and !std.mem.eql(u8, f, "acted")) {
        const v = @field(m.*, f);
        if (@TypeOf(v) == bool) h.update(&.{@intFromBool(v)}) else {
            const t: []const u8 = if (@TypeOf(v) == ?[]const u8) v orelse "\x00none" else v;
            h.update(std.mem.asBytes(&[2]usize{ @intFromPtr(t.ptr), t.len }));
        }
    };
    return h.final() | 1;
}

fn stateOf(c: *const Chat) State {
    var x: State = .{ .think = c.convo.think, .own = c.convo.own, .context = c.eng.last().context, .counted = c.counted };
    switch (c.eng) {
        inline else => |e| {
            x.params = e.params;
            x.seed = e.seed;
            x.max = e.max_tokens;
        },
    }
    if (c.eng == .remote) {
        x.bare = c.eng.remote.bare;
        x.by = answers(c);
        x.sources = @max(c.eng.remote.sources, if (c.eng.remote.who) |w| w.web.sources else 0);
    }
    if (c.coder) |k| x.manual = k.mode == .manual;
    return x;
}

fn answers(c: *const Chat) []const u8 {
    if (c.eng != .remote) return "";
    return if (c.eng.remote.far()) |m| m.by else "";
}

/// Bring the file up to the chat: what came is written behind the rest, and from the first message
/// on that is another one now all is written anew. When that fails the chat goes on without it.
pub fn sync(c: *Chat) void {
    c.sent.write(c) catch |e| {
        // said here, once: `off` keeps write from trying again for this
        // conversation, and the chat must know its sent copy is not being kept
        if (c.store) |st| {
            if (c.conv_id) |id| {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&pb, "{s}/{s}.sent", .{ st.dir, id })) |p| {
                    c.note("The sent copy of this chat is not saved in {s}: {s}. Free space or fix that folder; the chat goes on, but a restart may lose how its last steps were sent.", .{ p, @errorName(e) }) catch {};
                } else |_| {}
            }
        }
        if (e == error.TooLarge) give(c, gone, c.sent.f, "");
        c.sent.close(c);
        c.sent.off = true;
    };
}

/// The file, read row by row (a row: saved.zig).
const Reader = struct {
    s: []const u8,
    i: usize = head.len, // so far
    row: usize = head.len, // where the last row begins
    ends: std.ArrayList(u64) = .empty, // of its messages
    state: []const u8 = "", // the last one seen
    behind: bool = false, // and nothing was written after it
    firsts: []const u8 = "", // the same
    held: []const u8 = "", // the same
    notes: []const u8 = "", // the same
    gen: usize = 0, // for the next message

    /// Null: there is no further whole one.
    fn next(r: *Reader, a: Allocator) !?[]const convo.Msg {
        var out: std.ArrayList(convo.Msg) = .empty;
        r.ends = .empty;
        r.row = r.i;
        while (std.mem.indexOfScalarPos(u8, r.s, r.i, '\n')) |end| : (r.i = end + 1) {
            const l = r.s[r.i..end];
            if (std.mem.startsWith(u8, l, state_head)) {
                r.state = l;
                r.behind = true;
                if (out.items.len == 0) r.row = end + 1;
                continue;
            }
            if (std.mem.startsWith(u8, l, firsts_head)) {
                r.firsts = l;
                if (out.items.len == 0) r.row = end + 1;
                continue;
            }
            if (std.mem.startsWith(u8, l, notes_head)) {
                r.notes = l;
                if (out.items.len == 0) r.row = end + 1;
                continue;
            }
            if (std.mem.startsWith(u8, l, held_head)) {
                r.held = l;
                if (out.items.len == 0) r.row = end + 1;
                continue;
            }
            if (std.mem.startsWith(u8, l, gen_head)) { // (it is of the message behind it, a model's)
                if (out.items.len > 0 and out.items[0].role == .user) break;
                r.gen = std.fmt.parseInt(usize, l[gen_head.len .. l.len - 1], 10) catch 0;
                continue;
            }
            const last = out.items.len > 0;
            if (last and (out.items[0].role == .user or std.mem.startsWith(u8, l, "{\"role\":\"user\""))) break;
            const v = js.view(a, l) catch |e| if (e == error.OutOfMemory) return e else break; // torn
            try out.append(a, (convo.Convo.read(a, v) catch |e| if (e == error.OutOfMemory) return e else break) orelse break);
            out.items[out.items.len - 1].gen = r.gen;
            r.gen = 0;
            try r.ends.append(a, end + 1);
            r.behind = false;
        }
        return if (out.items.len > 0) out.items else null;
    }
};

/// An answer whose steps are a line each.
fn recap(m: *const convo.Msg) bool {
    return m.role == .assistant and m.calls.len == 0 and m.brief != null;
}

/// Whether these messages of the file are that row of the store, and can be sent again.
fn fits(a: Allocator, mine: []const convo.Msg, theirs: saved.Row) !bool {
    const l = try saved.rows(a, mine);
    if (l.len != 1) return false;
    const x = l[0];
    if (x.m.role != theirs.m.role or !std.mem.eql(u8, x.m.content, theirs.m.content) or !std.mem.eql(u8, x.m.reasoning, theirs.m.reasoning)) return false;
    if (recap(&mine[0])) return true; // (so it was sent the last time, too)
    const ours = if (x.tools) |t| t.items else &.{};
    const stored = if (theirs.tools) |t| t.items else &.{};
    if (ours.len != stored.len) return false;
    for (ours, stored) |y, z| {
        if (y.object.get("summary") == null or z != .object) return false; // a call without its result
        const id = z.object.get("id") orelse return false;
        if (id != .string or !std.mem.eql(u8, y.object.get("id").?.string, id.string)) return false;
    }
    return true;
}

pub const Back = struct {
    whole: bool, // no answer's steps are gone but for a line each
    counted: bool = false, // the context is as large as the server last said
};

/// The chat was just read out of the store and the journal (its last `c.recovered` messages); here
/// it becomes what its model knew. `rows`: what the store says of each of its messages.
pub fn back(c: *Chat, id: []const u8, rows: []const saved.Row) Back {
    if (read(c, id, rows)) |b| return b else |_| c.sent.close(c);
    for (c.convo.msgs.items) |*m| if (recap(m)) return .{ .whole = false };
    return .{ .whole = true };
}

fn read(c: *Chat, id: []const u8, rows: []const saved.Row) !Back {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try std.fmt.allocPrint(a, "{s}/{s}.sent", .{ (c.store orelse return error.NoStore).dir, id });
    try cwd().access(c.io, p, .{});
    const f = try journal.mine(c.io, p) orelse return error.Busy;
    c.sent.f = open(c, p, f) catch |e| {
        f.close(c.io);
        return e;
    };
    const text = try cwd().readFileAlloc(c.io, p, a, .limited(most + (64 << 20)));
    if (!std.mem.startsWith(u8, text, head)) return error.Unknown; // another version's

    const had = c.convo.msgs.items;
    const stored = had.len - c.recovered;
    var next: convo.Convo = .init(c.gpa);
    errdefer next.deinit();
    try next.setSystem(c.convo.system);
    next.think = c.convo.think;
    var one: std.heap.ArenaAllocator = .init(c.gpa); // for one row
    defer one.deinit();
    const b = one.allocator();
    var r: Reader = .{ .s = text };
    var old: usize = 0; // messages of the store's rows
    var i: usize = 0; // in `had`
    while (i < had.len) {
        _ = one.reset(.retain_capacity);
        const mine = try r.next(b) orelse break;
        const theirs = if (i < stored) had[i .. i + 1] else saved.rowAt(had, i);
        if (!try fits(b, mine, if (i < stored) rows[i] else (try saved.rows(b, theirs))[0])) break;
        for (mine, r.ends.items, 0..) |m, end, k| {
            try next.add(m);
            next.msgs.items[next.msgs.items.len - 1].gen = m.gen;
            if (k == 0) next.msgs.items[next.msgs.items.len - 1].acted = m.acted or theirs[0].acted;
            try c.sent.at.append(c.gpa, .{ .of = @intFromBool(m.shed), .end = end });
        }
        if (i < stored) {
            old += mine.len;
            if (!recap(&mine[0])) c.saved.items[i].of = saved.hashAll(mine); // it is in there as it is
        }
        i += theirs.len;
    }
    const all = i == had.len and try r.next(b) == null; // (behind the last message its state is read)
    var lost = false;
    for (had[i..], i..) |m, k| {
        try next.add(m);
        lost = lost or recap(&m);
        old += @intFromBool(k < stored);
    }

    const st: State = if (r.state.len == 0) .{} else std.json.parseFromSliceLeaky(State, a, r.state[state_head.len .. r.state.len - 1], .{ .ignore_unknown_fields = true }) catch .{};
    const counted = all and r.behind and c.eng == .remote and st.context > 0 and st.counted <= next.msgs.items.len and std.mem.eql(u8, st.by, answers(c));
    if (r.firsts.len > 0) for (try std.json.parseFromSliceLeaky([]const convo.Convo.First, a, r.firsts[firsts_head.len .. r.firsts.len - 1], .{ .ignore_unknown_fields = true })) |x| try Texts.put(&next, x);
    // (else what is known today is held back in all of them, conn.zig)
    if (all and r.held.len > 0) {
        try held_zig.restore(&next, try std.json.parseFromSliceLeaky(held_zig.Line, a, r.held[held_head.len .. r.held.len - 1], .{ .ignore_unknown_fields = true }));
    } else {
        for (next.msgs.items) |*m| m.gen = 0;
    }
    if (c.eng == .remote) { // another model answers now, and it is too much for that one
        const n = c.eng.limit();
        if (n > 0 and (if (counted) st.context else weight(&next, answers(c).len > 0)) > n / 10 * 9) return error.TooLong;
    }
    try f.setLength(c.io, r.row);
    c.sent.end = r.row;
    for (c.sent.at.items, next.msgs.items[0..c.sent.at.items.len]) |*x, *m| x.of = if (x.of == @intFromBool(m.shed)) mark(m) else 0;
    c.convo.deinit();
    c.convo = next;
    c.recovered = next.msgs.items.len - old;
    if (r.state.len > 0) restore(c, &st);
    c.convo.own = try c.convo.arena.allocator().dupe(u8, st.own);
    if (c.memory.on) c.convo.notes = if (r.notes.len == 0) "" else try std.json.parseFromSliceLeaky([]const u8, c.convo.arena.allocator(), r.notes[notes_head.len .. r.notes.len - 1], .{ .allocate = .alloc_always });
    if (counted) {
        c.eng.remote.last.context = st.context;
        c.counted = st.counted;
    }
    if (all and c.eng == .remote) c.eng.remote.bare = @min(st.bare, next.msgs.items.len);
    if (c.eng == .remote) {
        c.eng.remote.sources = st.sources;
        if (c.eng.remote.who) |w| w.web.sources = @max(w.web.sources, st.sources);
    }
    if (c.coder) |k| if (st.manual) {
        k.mode = .manual; // (the other way round it is what the user wants from now on)
    };
    return .{ .whole = !lost, .counted = counted };
}

/// Whose model answered last in the chat `id`: "" is Zinc's own. Null: its file is not there, or
/// from before that stood in it.
pub fn whose(a: Allocator, io: std.Io, dir: []const u8, id: []const u8) !?[]const u8 {
    const f = cwd().openFile(io, try std.fmt.allocPrint(a, "{s}/{s}.sent", .{ dir, id }), .{}) catch return null;
    defer f.close(io);
    const all = f.length(io) catch return null;
    var n: u64 = 64 << 10; // (one message can be long, and stand behind it)
    while (true) : (n *= 16) {
        const b = try a.alloc(u8, @intCast(@min(n, all)));
        const s = b[0 .. f.readPositionalAll(io, b, all - b.len) catch return null];
        var end = s.len;
        while (std.mem.lastIndexOf(u8, s[0..end], "\n" ++ state_head)) |i| : (end = i) {
            const l = std.mem.sliceTo(s[i + 1 ..], '\n');
            if (l[l.len - 1] != '}') continue; // torn
            const st = std.json.parseFromSliceLeaky(struct { by: ?[]const u8 = null }, a, l[state_head.len .. l.len - 1], .{ .ignore_unknown_fields = true }) catch continue;
            return st.by;
        }
        if (n >= all) return null;
    }
}

/// Tokens, by the length. `far`: to a provider's model.
fn weight(v: *const convo.Convo, far: bool) usize {
    var n: usize = v.system.len;
    for (v.msgs.items) |*m| n += m.sentTo(far).len + if (m.muteTo(far)) 0 else m.reasoning.len;
    return n * 10 / 36;
}

/// The settings of the chat, as they were.
fn restore(c: *Chat, st: *const State) void {
    c.convo.think = st.think;
    switch (c.eng) {
        inline else => |e| {
            const p = st.params;
            for ([_]u32{ SampleParams.given_temperature, SampleParams.given_top_p, SampleParams.given_top_k, SampleParams.given_min_p, SampleParams.given_presence, SampleParams.given_frequency, SampleParams.given_repetition }) |bit| if (p.given & bit != 0) switch (bit) {
                SampleParams.given_temperature => e.params.temperature = p.temperature,
                SampleParams.given_top_p => e.params.top_p = p.top_p,
                SampleParams.given_top_k => e.params.top_k = p.top_k,
                SampleParams.given_min_p => e.params.min_p = p.min_p,
                SampleParams.given_presence => e.params.presence_penalty = p.presence_penalty,
                SampleParams.given_frequency => e.params.frequency_penalty = p.frequency_penalty,
                else => e.params.repetition_penalty = p.repetition_penalty,
            };
            e.params.given |= p.given;
            e.seed = st.seed;
            e.max_tokens = st.max;
        },
    }
}

/// What the user hears of it as the chat goes on, a line each; "": nothing. `idle`: ms since the
/// last word in it.
pub fn news(c: *const Chat, a: Allocator, b: Back, idle: i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!b.whole) try out.appendSlice(a, "Of the earlier steps the model has only a summary now. It reads again what it needs.");
    const cost = dear(c, idle) orelse return out.items;
    var mb: [24]u8 = undefined;
    var nb: [16]u8 = undefined;
    try out.print(a, "{s}This chat is long: the next message has {s} tokens read again, for about {s}. /compact makes the ones after it cheaper.", .{ if (out.items.len > 0) "\n" else "", @import("../screen/stats.zig").count(&nb, c.eng.remote.last.context), @import("../who_answers/who.zig").money(&mb, cost) });
    return out.items;
}

/// What the next message costs when the chat is long and its provider has forgotten it; else null.
pub fn dear(c: *const Chat, idle: i64) ?f64 {
    if (c.eng != .remote) return null;
    const m = c.eng.remote.far() orelse return null;
    if (idle < if (if (c.convo.first(m.by)) |f| f.hour else false) 12 * cached else cached) return null;
    const n = c.eng.remote.last.context;
    const cost = m.again(n, c.leave.on); // (-p has no pauses)
    return if (n < 200_000 or cost < 0.01) null else cost;
}

/// So long a provider keeps what it has read, at least.
const cached: i64 = 5 * 60_000;

var swept: std.atomic.Value(bool) = .init(false); // once a program

/// Past `most_all` those go that were not used for longest, and any whose conversation is gone.
pub fn sweep(gpa: Allocator, io: std.Io, dir: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var d = try cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    const One = struct { name: []const u8, at: i96, size: u64 };
    var all: std.ArrayList(One) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".sent")) {
        const name = try a.dupe(u8, e.name);
        const st = d.statFile(io, name, .{}) catch continue;
        const lost = if (d.access(io, try std.mem.concat(a, u8, &.{ name[0 .. name.len - ".sent".len], ".jsonl" }), .{})) false else |x| x == error.FileNotFound;
        if (lost) d.deleteFile(io, name) catch {} else try all.append(a, .{ .name = name, .at = st.mtime.nanoseconds, .size = st.size });
    };
    std.mem.sort(One, all.items, {}, struct {
        fn newer(_: void, x: One, y: One) bool {
            return x.at > y.at;
        }
    }.newer);
    var sum: u64 = 0;
    for (all.items) |x| {
        sum += x.size;
        if (sum > most_all) d.deleteFile(io, x.name) catch {};
    }
}

test {
    _ = @import("sent_test.zig");
}
