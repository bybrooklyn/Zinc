//! The commands that change or tell something.
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const convo_zig = @import("../convo.zig");
const info = @import("../who_answers/remote_info.zig");
const stats_line = @import("../screen/stats.zig");
const clip = @import("../typing/clip.zig");
const panel = @import("../screen/panel.zig");
const setting = @import("../slash_commands/setting.zig");
pub const Attached = @import("../typing/attach.zig").Attached;
const attach_zig = @import("../typing/attach.zig");
const picture_zig = @import("../../../agent_tools/files/picture.zig");
const repl = @import("../repl.zig");
const Chat = repl.Chat;

/// A line typed at the prompt. False: quit.
pub fn line(c: *Chat, text: []const u8) !bool {
    return runLine(c, text, false);
}

/// Zinc's own opening line (learn): sent, but shown and kept as nobody's message.
pub fn lineOurs(c: *Chat, text: []const u8) !bool {
    return runLine(c, text, true);
}

fn runLine(c: *Chat, text: []const u8, ours: bool) !bool {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return true;
    if (!ours) if (c.tee) |tee| try tee.user(t);
    const cmd = cmds.parse(text);
    const theirs = c.asSkill(t);
    if (cmd) |x| if (x != .unknown and (theirs == null or cmds.taken(c.skills.all[theirs.?].name))) return c.run(x);
    if (cmds.own(t)) |x| {
        try c.own(x);
        return true;
    }
    if (cmd) |x| if (!c.isMessage(t)) return c.run(x); // it says so
    if (c.cut and std.ascii.eqlIgnoreCase(t, "continue")) return c.run(.cont);
    c.next_ours = ours;
    const r = if (cmd != null) c.sendSkill(t) else c.send(if (std.mem.startsWith(u8, t, "//")) t[1..] else t);
    c.next_ours = false;
    r catch |e| if (e != error.ReplyFailed) return e;
    return true;
}

/// "/review", or the name of a skill: a message for the model.
pub fn isMessage(c: *const Chat, t: []const u8) bool {
    return c.asSkill(t) != null or (c.coder != null and cmds.isTask(t));
}

/// The skill that "/name arguments" runs.
pub fn asSkill(c: *const Chat, t: []const u8) ?usize {
    if (t.len < 2 or t[0] != '/') return null;
    const i = c.skills.find(t[1 .. std.mem.indexOfAny(u8, t, " \t\n") orelse t.len]) orelse return null;
    return if (c.skills.all[i].user) i else null;
}

/// Send "/name arguments": the line as typed, then the skill's text. No skill: a task's
/// message (/review), or the line as it is.
pub fn sendSkill(c: *Chat, t: []const u8) !void {
    const i = c.asSkill(t) orelse {
        const task = if (c.coder != null) try cmds.taskOf(c.gpa, t) else null;
        defer if (task) |x| c.gpa.free(x);
        return c.send(task orelse t);
    };
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const args = std.mem.trim(u8, t[1 + c.skills.all[i].name.len ..], " \t\n");
    const body = c.skills.load(arena.allocator(), i, args) catch |e| {
        try c.fail("{s}/{s} cannot be read ({s})", .{ c.skills.all[i].dir, c.skills.all[i].file, @errorName(e) });
        return error.ReplyFailed;
    };
    try c.send(try std.mem.concat(arena.allocator(), u8, &.{ t, convo_zig.skill_mark, body }));
}

/// /image (also /video, /audio) and --image: false when it was refused, and it was said why.
pub fn attach(c: *Chat, path: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const caps = c.eng.media();
    const refused = if (picture_zig.named(path) and !caps.eyes)
        "this model has no vision encoder; images are refused"
    else
        attach_zig.refusedFor(path, caps);
    const why = if (refused) |w| w else switch (try c.attached.file(a, path, true) orelse Attached.Added{ .no = try std.fmt.allocPrint(a, "cannot read {s}", .{path}) }) {
        .no => |why| why,
        .ok => |k| {
            try c.note("attached {s} ({s}); it goes with the next message", .{ path, k.facts });
            return true;
        },
    };
    try c.fail("{s}", .{why});
    return false;
}

/// The last answer, or one of its code blocks, as it was written: no margin, no wrapping.
pub fn copy(c: *Chat) !void {
    const all = for (0..c.convo.msgs.items.len) |i| {
        const m = c.convo.msgs.items[c.convo.msgs.items.len - 1 - i];
        if (m.role == .assistant and std.mem.trim(u8, m.content, " \n").len > 0) break std.mem.trim(u8, m.content, " \n");
    } else return c.note("Nothing to copy yet.", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = try clip.codeBlocks(a, all);
    var what = all;
    if (blocks.len > 0) if (c.disp.panel) |p| {
        const cs = try a.alloc(panel.Choice, @min(blocks.len, panel.max_choices - 1) + 1);
        cs[0] = .{ .label = "The whole answer" };
        for (cs[1..], blocks[0 .. cs.len - 1]) |*x, b| x.* = .{ .label = try std.fmt.allocPrint(a, "{s}, {d} line{s}: {s}", .{ if (b.lang.len > 0) b.lang else "code", b.lines, if (b.lines == 1) "" else "s", b.first }) };
        const q = [_]panel.Question{.{ .text = "Copy what?", .choices = cs, .other = "", .at = if (blocks.len == 1) 1 else 0 }};
        var box: panel.Panel = .init(c.gpa, "", &q);
        box.own = true;
        defer box.deinit();
        p.f(p.ctx, &box);
        if (box.state != .done) return;
        if (box.cur[0] > 0) what = blocks[box.cur[0] - 1].text;
    };
    if (c.disp.raw) |r| {
        var w: std.Io.Writer.Allocating = .init(a);
        try clip.copy(a, c.io, &w.writer, what);
        r.f(r.ctx, w.written());
    } else try clip.copy(c.gpa, c.io, c.disp.out, what);
    try c.note("Copied {d} line{s}.", .{ std.mem.count(u8, what, "\n") + 1, if (std.mem.indexOfScalar(u8, what, '\n') == null) "" else "s" });
}

/// /usage: this chat, what it cost, the last answer. The speed is Zinc's own model's: how fast
/// a provider's answer came says nothing about it.
pub fn stats(c: *Chat) !void {
    const n = stats_line.count;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    const s = c.eng.last();
    const far = if (c.eng == .remote) c.eng.remote.far() else null;
    const msgs = c.convo.msgs.items.len;
    try c.note("this chat     {s} of {s} tokens, {d} message{s}", .{ n(&b1, s.context), stats_line.size(&b2, c.eng.limit()), msgs, if (msgs == 1) "" else "s" });
    var tb: [96]u8 = undefined;
    if (c.times.n > 0) try c.note("time          {s}", .{c.times.words(&tb)});
    if (c.eng == .remote) try info.cost(c.eng.remote, c);
    if (c.eng == .remote) try info.quota(c.eng.remote, c);
    if (s.tokens > 0) {
        const first = @as(f64, @floatFromInt(if (s.ttft_ns > 0) s.ttft_ns else s.prefill_ns)) / 1e9;
        if (far == null) {
            try c.note("last answer   {d} tokens at {d:.0} tok/s, the first after {d:.1} s", .{ s.tokens, s.tokPerS(), first });
            try c.note("              {s} tokens read for it, {s} more were known already", .{ n(&b1, s.prompt -| s.reused), n(&b2, s.reused) });
        } else try c.note("last answer   {d} tokens; {s} read for it, {s} of them from the cache", .{ s.tokens, n(&b1, s.prompt), n(&b2, s.reused) });
        if (s.drafted > 0) try c.note("              {d}% of the drafted tokens held", .{s.accepted * 100 / s.drafted});
    }
    const k = c.eng.knobs();
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    try c.note("thinking      {s}", .{setting.inRow(try setting.thinking(ar.allocator(), far, c.convo.think))});
    if (k.max.* > 0) try c.note("at most       {d} tokens in an answer", .{k.max.*});
    if (far != null) return; // (the rest is about this computer)
    switch (c.eng) {
        .local => |e| try c.note("this program  {s} tokens written, {d} saved states ({d:.1} MiB)", .{ n(&b1, e.session.tokens_generated), e.marks.items.len, @as(f64, @floatFromInt(e.markBytes())) / (1 << 20) }),
        .remote => |r| try info.stats(r, c),
    }
    const p = k.params.*;
    var sb: [24]u8 = undefined;
    const seed = if (k.seed.*) |v| std.fmt.bufPrint(&sb, "{d}", .{v}) catch "?" else "random";
    try c.note("sampling      temp {d}, top_p {d}, top_k {d}, seed {s}", .{ p.temperature, p.top_p, p.top_k, seed });
    if (p.hasPenalties()) try c.note("              presence {d}, frequency {d}, repetition {d}", .{ p.presence_penalty, p.frequency_penalty, p.repetition_penalty });
}

pub fn model(c: *Chat) !void {
    if (c.eng == .remote) return info.model(c.eng.remote, c);
    const m = c.eng.local.session.model;
    try c.note("model {s}: {d} layers, {d} experts ({d} a token), vocab {d}", .{ c.info.model, m.cfg.numLayers(), m.cfg.num_experts, m.cfg.top_k, m.cfg.vocab_size });
    try c.note("experts {s}, trunk {s}, context {d}, images {s}, MTP {s}", .{
        c.info.experts, c.info.trunk, c.eng.limit(), if (c.eng.vision()) "on" else "off", if (c.info.mtp) "on" else "off",
    });
}
