//! A message on its way, and the reply to it.
const std = @import("std");
const text_mod = @import("../screen/text.zig");
const Title = @import("../screen/title.zig");
const convo_zig = @import("../convo.zig");
pub const turn = @import("../turn.zig");
const info = @import("../who_answers/remote_info.zig");
const theme_zig = @import("../screen/theme.zig");
const stats_line = @import("../screen/stats.zig");
pub const Renderer = @import("../screen/render.zig").Renderer;
const saved = @import("../saved_chats/saved.zig");
const shorten = @import("../saved_chats/shorten.zig");
const takeback = @import("../saved_chats/takeback.zig");
const btw = @import("../slash_commands/btw.zig");
const cmds = @import("../slash_commands/commands.zig");
const trim = @import("../saved_chats/trim.zig");
const journal = @import("../saved_chats/journal.zig");
const panel = @import("../screen/panel.zig");
const coder_zig = @import("../coding/coder.zig");
const shell_zig = @import("../../../agent_tools/shell/shell.zig");
const skills_zig = @import("../extensions/skills.zig");
const mcp_zig = @import("../extensions/mcp.zig");
pub const picture = @import("../../../agent_tools/files/picture.zig");
const media = @import("../typing/media.zig");
const attach_zig = @import("../typing/attach.zig");
const self_zig = @import("../who_answers/self.zig");
const subagent = @import("../subagents/subagent.zig");
const repl = @import("../repl.zig");
const stepThink = repl.stepThink;
const Chat = repl.Chat;

/// What this exchange did to files, in a sentence.
pub fn filesNow(c: *Chat, a: std.mem.Allocator) ![]const u8 {
    const k = c.coder orelse return "";
    const row = saved.rowOf(c.convo.msgs.items, c.lastExchange() orelse return "");
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var more = false; // of what commands did there is no whole account
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try k.parts(a)) |p| for (p.p.undo.steps.items) |s| if (s.row >= row) {
        more = more or s.left.len > 0 or s.stays.len > 0;
        for (s.changes) |x| {
            const path = try std.mem.concat(a, u8, &.{ p.name, x.path });
            if ((try seen.getOrPut(a, path)).found_existing) continue;
            n += 1;
            if (n <= 3) try out.print(a, "{s}{s}", .{ if (n > 1) ", " else "", path });
        }
    };
    if (n == 0) return if (more) "What commands did before stays. " else "No file was changed. ";
    if (n > 3) try out.print(a, " and {d} more", .{n - 3});
    return std.fmt.allocPrint(a, "Changed before, and still so: {s}{s} (/undo takes it back). ", .{ out.items, if (more) ", and what commands did besides" else "" });
}

pub fn fail(c: *Chat, comptime fmt: []const u8, args: anytype) !void {
    if (c.tee) |tee| {
        const s = try std.fmt.allocPrint(c.gpa, fmt, args);
        defer c.gpa.free(s);
        try tee.fail(s);
    }
    if (c.notes_to) |l| return l.print(c.gpa, " " ++ fmt, args);
    const w = c.log;
    if (c.disp.docked) try c.disp.gap(.note);
    const s = try std.fmt.allocPrint(c.gpa, fmt, args);
    defer c.gpa.free(s);
    if (c.log_color) {
        var arena = std.heap.ArenaAllocator.init(c.gpa); // the word is red; what it says wraps beside it
        defer arena.deinit();
        const margin = c.disp.margin();
        for (try Renderer.lines(arena.allocator(), s, @max(c.disp.textWidth(), margin + 28) - margin - 8, .{ .out = undefined, .cell = true, .markdown = false }), 0..) |l, i| {
            try w.print("{s}{s}{s}" ++ theme_zig.reset ++ "\n", .{ if (i == 0) c.disp.dotted(c.disp.alone) else "  "[0..@min(margin, 2)], if (i == 0) theme_zig.bad ++ "error:" ++ theme_zig.reset ++ " " else "       ", l });
        }
    } else {
        try w.writeAll(c.disp.dotted(c.disp.alone));
        try w.print("error: {f}\n", .{text_mod.safe(s)});
    }
    try w.flush();
}

pub fn banner(c: *Chat) !void {
    if (c.seamless) return; // (a restart kept the screen: nothing is said anew)
    if (!try @import("../permissions/logo.zig").open(c)) try c.head();
    if (c.eng == .remote) {
        const said = if (c.own_start != .no) "" else try @import("../who_answers/who.zig").banner(c.gpa, c.eng.remote);
        defer c.gpa.free(said);
        if (said.len > 0) try c.note("{s}", .{said});
    }
    if (c.coder) |k| if (k.no_run.len > 0) try c.note("{s}.", .{k.no_run});
    if (c.coder) |k| if (k.whole) try c.fail("{s}", .{coder_zig.whole_text});
    try mcp_zig.offer(c);
    try c.offerHooks();
    if (c.coder) |k| for (k.plugins.faults) |f| try c.fail("{s}", .{f});
    try c.offerPlugins();
}

/// The first lines of a chat: who answers, and where.
pub fn head(c: *Chat) !void {
    const w = c.log;
    const bold, const dim, const off = if (c.disp.color) .{ theme_zig.bold, theme_zig.dim, theme_zig.reset } else .{ "", "", "" };
    if (c.disp.flows) try w.writeAll("\n"); // (at the top of the window)
    try w.splatByteAll(' ', c.disp.margin());
    var v: [48]u8 = undefined;
    try w.print("{s}Zinc{s} {s}{s}{s}", .{ bold, off, dim, info.build(&v, @import("build_info").version, @import("build_info").commit), off });
    if (!c.disp.docked and c.info.model.len > 0) try w.print(text_mod.sep ++ "{f}", .{text_mod.safe(c.info.model)}); // (else it stands under the line)
    var b: [600]u8 = undefined;
    if (c.coder) |k| try w.print(text_mod.sep ++ "{f}", .{text_mod.safe(info.short(&b, k.project.root))});
    try w.writeAll("\n");
    try w.flush(); // (nothing may follow it for a while)
    c.disp.last = .note;
    if (c.eng == .remote) try info.banner(c) else try c.note("experts {s}, trunk {s}, context {d}, images {s}{s}", .{
        c.info.experts,                         c.info.trunk, c.eng.limit(), if (c.eng.vision()) "on" else "off",
        if (c.info.mtp) ", MTP drafts" else "",
    });
}

/// A message of the user's, with the pictures it names (attach.zig); they show under it.
/// A video goes native where the model takes one, else as frames; sound only where the
/// model hears, else nowhere, and both are said in the message and under it.
pub fn addUser(c: *Chat, msg: []const u8, aside: bool, ours: bool) !void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // (a finished job, a hook and a skill name files too, and it is not the user who speaks there)
    const own_ = if (std.mem.startsWith(u8, msg, convo_zig.job_mark)) 0 else @min(std.mem.indexOf(u8, msg, convo_zig.hook_mark) orelse msg.len, std.mem.indexOf(u8, msg, convo_zig.skill_mark) orelse msg.len);
    const caps = c.eng.media();
    const new = try c.attached.mentioned(a, msg[0..own_], caps);
    if (new.no) |why| try c.note("{s}", .{why});
    const got = try c.attached.take(a, if (new.text) |t| try std.mem.concat(a, u8, &.{ t, msg[own_..] }) else msg, if (c.coder) |k| k.project.root else null);
    var images: std.ArrayList(convo_zig.Image) = .empty;
    for (got.pics) |p| try images.append(a, try imageOf(a, p));
    var shown: std.ArrayList(picture.Picture) = .empty; // the pictures drawn under the message
    try shown.appendSlice(a, got.pics);
    var videos: std.ArrayList(convo_zig.Media) = .empty;
    var audios: std.ArrayList(convo_zig.Media) = .empty;
    var media_text: std.ArrayList(u8) = .empty; // what the model is told of its videos and sounds
    var media_notes: std.ArrayList([]const u8) = .empty; // and what the user is told, under the message
    for (got.videos) |v| {
        if (caps.video and convo_zig.videoNative(v.mime) and v.bytes.len <= media.max_native) {
            try videos.append(a, try mediaOf(a, v.bytes, v.mime));
            try media_notes.append(a, try std.fmt.allocPrint(a, "{s}: sent as a video", .{v.path}));
            continue;
        }
        if (caps.eyes) {
            switch (try media.frames(a, c.io, media.real(), v.src)) {
                .ok => |fr| {
                    for (fr) |p| {
                        try images.append(a, try imageOf(a, p));
                        try shown.append(a, p);
                    }
                    try media_text.print(a, "\n[The video {s} is shown as {d} evenly spaced frames; its sound is not included.]", .{ v.path, fr.len });
                    try media_notes.append(a, try std.fmt.allocPrint(a, "{s}: {d} frames from the video, no sound", .{ v.path, fr.len }));
                },
                .no => |why| {
                    try media_text.print(a, "\n[The video {s} was not sent: {s}.]", .{ v.path, why });
                    try media_notes.append(a, try std.fmt.allocPrint(a, "{s} was not sent: {s}", .{ v.path, why }));
                },
            }
            continue;
        }
        const why = notSentWhy(.video, v.bytes.len, caps);
        try media_text.print(a, "\n[The video {s} was not sent: {s}.]", .{ v.path, why });
        try media_notes.append(a, try std.fmt.allocPrint(a, "{s} was not sent: {s}", .{ v.path, why }));
    }
    for (got.audios) |v| {
        if (caps.audio and convo_zig.audioNativeFormat(v.mime) != null and v.bytes.len <= media.max_native) {
            try audios.append(a, try mediaOf(a, v.bytes, v.mime));
            try media_notes.append(a, try std.fmt.allocPrint(a, "{s}: sent as audio", .{v.path}));
            continue;
        }
        const why = notSentWhy(.audio, v.bytes.len, caps);
        try media_text.print(a, "\n[The audio file {s} was not sent: {s}.]", .{ v.path, why });
        try media_notes.append(a, try std.fmt.allocPrint(a, "{s} was not sent: {s}", .{ v.path, why }));
    }
    const planning = if (c.coder) |k| k.planning else false;
    const note_: []const u8 = if (planning) c.coder.?.plan_note else if (c.told_plan) convo_zig.plan_off else "";
    const skill = if (c.names_skills) try skills_zig.named(c, a, try c.pasted.without(a, msg[0..own_])) else ""; // (not what a pasted text names)
    {
        const held = c.lockCrew();
        defer c.unlockCrew(held);
        try c.convo.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ got.text, media_text.items, if (skill.len > 0) convo_zig.skill_mark else "", skill, if (c.coder != null) @import("../permissions/status.zig").hint(msg) else "", if (c.coder) |k| k.sudo.news() else "", try self_zig.news(c, a), note_ }), .images = images.items, .videos = videos.items, .audios = audios.items, .aside = aside, .ours = ours });
    }
    c.told_plan = planning;
    if (c.coder) |k| k.wish.heard(try c.pasted.without(a, c.convo.last().?.said()));
    for (media_notes.items) |n| try c.note("{s}", .{n});
    if (c.to != null or try c.disp.pictures(shown.items)) return;
    var b: [64]u8 = undefined;
    for (got.pics[got.noted..]) |p| try c.note("{s}, {s}", .{ p.path, p.facts(&b) });
}

/// Why a video or sound that goes nowhere goes nowhere, in a clause.
fn notSentWhy(kind: media.Kind, bytes_len: usize, caps: attach_zig.Caps) []const u8 {
    if (bytes_len > media.max_native and (caps.eyes or caps.video or caps.audio)) return "it is too large to send as it is";
    return switch (kind) {
        .video => if (!caps.video and !caps.eyes) "this model cannot take a video" else "this model does not take this kind of video",
        .audio => if (!caps.audio) "this model cannot hear audio" else "this model takes sound only as MP3 or WAV",
    };
}

/// A call's result as the model gets it, a picture it read with it.
pub fn resultOf(c: *Chat, a: std.mem.Allocator, id: []const u8, r: coder_zig.Coder.Answer) !convo_zig.Msg {
    var m: convo_zig.Msg = .{ .role = .tool, .content = r.text, .call_id = id, .step = r.step };
    if (r.picture) |p| {
        if (c.eng.vision()) m.images = try a.dupe(convo_zig.Image, &.{try imageOf(a, p)}) else m.content = try std.mem.concat(a, u8, &.{ r.text, " You cannot see it: this model has no vision. The user sees it." });
    }
    return m;
}

pub fn imageOf(a: std.mem.Allocator, p: picture.Picture) !convo_zig.Image {
    const s = try picture.send(a, p);
    return .{ .b64 = s.b64, .mime = s.mime };
}

pub fn mediaOf(a: std.mem.Allocator, bytes: []const u8, mime: []const u8) !convo_zig.Media {
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(bytes.len));
    return .{ .b64 = enc.encode(b64, bytes), .mime = mime };
}

/// The Stop hooks want it to go on: their reason is the next message. At most 8 times, and
/// never when it was the user who stopped it, or nobody is there any more.
pub fn heldBack(c: *Chat) !bool {
    if (!c.hooks.any(.Stop) or c.nags == 8 or c.leave.now()) return false;
    const s_ = c.sink();
    if (s_.stop(s_.ctx)) return false;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const last = if (c.convo.last()) |m| m.content else "";
    const s = c.hook(a, .Stop, "last_assistant_message", .{ .string = last }) catch |e| return if (e == error.ReplyFailed) false else e;
    const why = s.deny orelse if (s.context.len > 0) s.context else return false;
    if (s.stop) return false;
    c.nags += 1;
    try c.note("A hook keeps it going: {s}", .{why});
    {
        const held = c.lockCrew();
        defer c.unlockCrew(held);
        try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo_zig.hook_mark, why }) });
    }
    return true;
}

/// A user message: send it, stream the reply.
pub fn send(c: *Chat, msg_: []const u8) !void {
    const ours = c.next_ours;
    c.next_ours = false;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    if (c.disp.docked) c.disp.doing(""); // (else the last reply's words stand there until the request goes out)
    const said = c.hook(arena.allocator(), .UserPromptSubmit, "prompt", .{ .string = msg_ }) catch |e| {
        if (e == error.ReplyFailed) c.failed = .{ .held = try c.convo.arena.allocator().dupe(u8, msg_) };
        return e;
    };
    if (said.deny) |why| {
        c.failed = .{ .held = try c.convo.arena.allocator().dupe(u8, msg_) };
        try c.fail("a hook stopped this message: {s}", .{why});
        c.broke = true;
        return error.ReplyFailed;
    }
    const extra = if (c.hook_start.len > 0 and said.context.len > 0) try std.mem.concat(arena.allocator(), u8, &.{ c.hook_start, "\n", said.context }) else if (c.hook_start.len > 0) c.hook_start else said.context;
    c.hook_start = "";
    const msg = if (extra.len > 0) try std.mem.concat(arena.allocator(), u8, &.{ msg_, convo_zig.hook_mark, extra }) else msg_;
    c.nags = 0;
    _ = try c.madeRoom();
    const at = c.convo.msgs.items.len;
    try c.addUser(msg, false, ours);
    if (c.coder) |k| k.begin(saved.rowOf(c.convo.msgs.items, at));
    takeback.forget(c);
    c.began();
    c.tell();
    if (!c.disp.docked) c.disp.last = .none;
    if (c.coder != null) try c.save(); // the message is safe before the work begins
    try @import("../permissions/new_dirs.zig").look(c);
    try c.work(at);
    try @import("../permissions/new_dirs.zig").look(c);
}

/// Replies until the exchange ends. One that breaks stays as far as it came: the files are
/// changed, and the model has to know. /retry goes on from there. `new`: where a message
/// stands that goes out for the first time. It leaves the chat only when it was refused itself.
pub fn work(c: *Chat, new: ?usize) !void {
    c.working.store(true, .release);
    defer c.working.store(false, .release);
    defer subagent.finishAll(c); // still owed when the user stopped: join them, report nothing more
    const cuts = c.shortened;
    c.failed = .none;
    if (c.still) |s| s.take(c);
    defer if (c.still) |s| s.drop(c.io);
    defer if (!c.leave.mid) journal.done(c);
    defer c.disp.turnOver() catch {}; // (also one that was stopped, or broke)
    c.generate() catch |e| {
        if (c.leave.mid) return e; // its steps are in the journal, for the chat that goes on
        if (c.unfit and new != null and c.convo.msgs.items.len == new.? + 1 and c.shortened == cuts) {
            c.failed = .{ .out = c.convo.pop().? }; // refused once, it would be with every message after it
            return e;
        }
        c.failed = .here;
        try c.save();
        return e;
    };
}

/// /retry: what got no answer is asked again as it stands, and nothing that was done goes. An
/// exchange that came to its end begins anew, from the files as they were before it.
pub fn retry(c: *Chat) !void {
    const gone: ?convo_zig.Msg = switch (c.failed) {
        .out => |x| x,
        .here => c.convo.last(),
        else => null,
    };
    if (gone) |x| if (x.no_to.len > 0 and c.eng == .remote) if (c.eng.remote.far()) |f| if (std.mem.eql(u8, f.by, x.no_to))
        return c.note("{s} would stop the same again. Say it another way, or pick another model with /model first.", .{f.model.label()});
    switch (c.failed) {
        .none => {},
        .held => |t| {
            const t_ = try c.gpa.dupe(u8, t);
            defer c.gpa.free(t_);
            return c.send(t_);
        },
        .out => |m| {
            const at = c.convo.msgs.items.len;
            try c.convo.msgs.append(c.convo.arena.allocator(), m);
            if (c.coder) |k| k.begin(saved.rowOf(c.convo.msgs.items, at));
            if (c.coder != null) try c.save();
            takeback.forget(c);
            c.began();
            return c.work(at);
        },
        .here => {
            const last = c.convo.last() orelse return c.note("Nothing to retry.", .{});
            if (last.role == .assistant) { // (a stored exchange that broke off: its steps are in that one)
                try c.disp.said("go on");
                return c.send("go on");
            }
            takeback.forget(c);
            c.began();
            return c.work(null);
        },
    }
    const last = c.convo.last() orelse return c.note("Nothing to retry.", .{});
    if (c.coder == null) {
        const prev = if (last.role == .assistant) c.convo.pop() else null;
        c.generate() catch |err| {
            // the failed retry keeps the old reply, on any error (unless a new one was added)
            if (prev) |m| if (c.convo.last()) |l| if (l.role != .assistant) try c.convo.add(m);
            return err;
        };
        return;
    }
    const at = c.lastAsked() orelse return c.note("That message is in the summary now. /undo brings the full chat back.", .{});
    const cuts = c.shortened;
    try takeback.again(c, at);
    c.began();
    c.work(null) catch |e| {
        // nothing came of it: all is as it was, the files too
        if (!c.leave.mid and c.convo.msgs.items.len == at + 1 and c.shortened == cuts) {
            _ = c.convo.pop();
            c.failed = .none;
            try takeback.redo(c);
        } else takeback.forget(c);
        return e;
    };
    takeback.forget(c);
}

/// The context's size from the text, until a reply counts it.
pub fn weigh(c: *Chat) void {
    if (c.eng != .remote) return;
    const r = c.eng.remote;
    r.last.context = c.guess() + c.beyond;
    c.counted = c.convo.msgs.items.len;
    c.fresh = 0;
    c.disp.seedMeters(r.last.context, r.n_ctx, 0);
}

pub fn guess(c: *Chat) usize {
    const far = c.eng.remote.far() != null;
    var bytes: usize = c.convo.system.len + c.eng.remote.project.len;
    for (c.convo.msgs.items) |*m| bytes += m.sentTo(far).len + if (m.muteTo(far)) 0 else m.reasoning.len;
    return bytes * 10 / 36;
}

pub fn began(c: *Chat) void {
    c.t0 = std.Io.Clock.awake.now(c.io).nanoseconds;
    c.steps = 0;
    if (c.eng == .remote) c.spent0 = if (c.eng.remote.who) |w| w.spent() else 0;
    c.disp.began();
}

/// The answer that just ended, with what is known of it. (One with calls: only its own time.)
pub fn kept(c: *Chat, r: *const turn.Reply) void {
    const who = if (c.eng == .remote) c.eng.remote.who else null;
    const far = c.eng == .remote and c.eng.remote.far() != null;
    var cost: [24]u8 = undefined;
    const alone: i64 = @intCast((r.stats.prefill_ns + r.stats.decode_ns) / std.time.ns_per_ms);
    c.disp.keep(.{
        .text = c.convo.last().?.content,
        .name = if (who) |w| w.label() else c.info.model,
        .ms = if (r.calls.len > 0) alone else c.since(),
        .tokens = r.stats.tokens,
        .rate = if (far) 0 else r.stats.tokPerS(),
        .cost = if (far) who.?.price(&cost, if (r.calls.len > 0) r.stats.cost else who.?.spent() - c.spent0) else "",
    });
}

/// ms since the exchange began.
pub fn since(c: *const Chat) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(c.io).nanoseconds - c.t0, std.time.ns_per_ms));
}

/// Replies, and the terminal's own tools between them, until one ends without a call.
pub fn generate(c: *Chat) !void {
    var n: usize = 1;
    var room = true;
    c.disp.metered = !(c.eng == .remote and c.eng.remote.far() != null);
    defer c.step_level = null;
    c.awake.hold();
    defer c.awake.let();
    if (c.coder) |k| k.sudo.working(true);
    defer if (c.coder) |k| if (k.sudo.over()) c.note("sudo is off again.", .{}) catch {};
    var end: Title.State = .failed;
    c.tells(.working);
    defer c.tells(end);
    defer c.times.add(c.since(), if (c.eng == .remote) if (c.eng.remote.who) |w| w.spent() - c.spent0 else 0 else 0);
    var from = c.begins();
    var cuts = c.shortened;
    c.owed = false;
    defer if (c.eng == .remote) {
        c.eng.remote.no_calls = false;
    };
    while (true) : (n += 1) {
        c.lastWords();
        if (try c.reply(false)) {
            _ = try subagent.take(c, false); // finished meanwhile: with the model before it thinks again
        } else {
            // a subagent is still owed: the turn does not end. Wait for the next report, append it, go on.
            if (c.teams.items.len > 0 and (c.max_replies == 0 or n < c.max_replies) and try subagent.take(c, true)) {
                if (c.coder != null) journal.step(c, from);
                continue;
            }
            if (!try c.heldBack()) {
                try @import("../permissions/audit_run.zig").feed(c, true);
                const s_ = c.sink();
                if (s_.stop(s_.ctx) or c.leave.now() or !try @import("../permissions/audit_run.zig").deliver(c, true, null)) break; // (else it goes on with what was found)
            }
        }
        if (c.coder != null) journal.step(c, from);
        if (c.leave.now()) return c.leaves();
        if (c.owed) {
            c.step_level = .off; // the thinking is done: a call now, or the answer
            continue;
        }
        if (c.convo.think == .auto) c.step_level = .{ .tokens = stepThink(c.convo.changedSince(from), c.troubled()) };
        c.fresh = trim.since(c, c.counted);
        {
            const held = c.lockCrew(); // a subagent starting reads the chat under it
            const trimmed = trim.run(c, trim.full(c)) catch |e| {
                c.unlockCrew(held);
                return e;
            };
            const fitted = trim.fit(c) catch |e| {
                c.unlockCrew(held);
                return e;
            };
            c.unlockCrew(held);
            if (trimmed) try c.note("Old output left out to stay fast: about {d}K tokens now.", .{(c.eng.last().context + c.fresh) / 1024});
            if (fitted) try c.note("That was more than fits into this chat, so its middle was left out.", .{});
        }
        if (n == c.max_replies) {
            try c.lastTurn();
            c.cut = true;
            try c.save();
            end = .stopped;
            return c.note("Stopped after {d} step{s} (--max-turns).", .{ n, if (n == 1) "" else "s" });
        }
        if (room) room = try c.madeRoom(); // (once it failed, not at every step again)
        if (c.leave.now()) return c.leaves();
        if (cuts != c.shortened) { // it goes on in another conversation
            cuts = c.shortened;
            from = c.begins();
        }
        const told = try @import("../permissions/audit_run.zig").deliver(c, false, null);
        if ((try c.steered() or told) and c.coder != null) journal.step(c, from); // (it is seen, so it is kept, also if this is killed)
        try @import("../permissions/audit_run.zig").feed(c, false);
    }
    end = .done;
    try c.startPlan();
}

pub fn tells(c: *Chat, s: Title.State) void {
    const t = c.told orelse return;
    const l = c.convo.last();
    t.f(t.ctx, s, if (l != null and l.?.role == .assistant) l.?.content else "");
}

/// The steps of -p are used up: one more reply without tools, so that what it found is not lost.
pub fn lastTurn(c: *Chat) !void {
    const s = c.sink();
    if (c.coder == null or s.stop(s.ctx)) return;
    {
        const held = c.lockCrew();
        defer c.unlockCrew(held);
        try c.convo.add(.{ .role = .user, .aside = true, .content = "[This run has reached its step limit: no tool runs any more. Answer now: what you found, what you did, and what is still open or not checked.]" });
    }
    c.ending = true;
    defer c.ending = false;
    c.step_level = .off;
    c.owed = true; // (it is not asked once more)
    if (c.eng == .remote) c.eng.remote.no_calls = true;
    _ = c.reply(false) catch |e| {
        if (e != error.ReplyFailed) return e;
        _ = c.convo.pop();
    };
}

/// The last part of a run with a time limit: an answer, no tool and no more thinking.
pub fn lastWords(c: *Chat) void {
    const k = c.coder orelse return;
    if (!k.time.closing(c.io)) return;
    k.time.last = true;
    c.step_level = .off;
    if (c.eng == .remote) c.eng.remote.no_calls = true;
}

/// The chat ends in the middle of the exchange, which is in the journal.
pub fn leaves(c: *Chat) error{ReplyFailed} {
    c.leave.mid = true;
    return error.ReplyFailed;
}

/// Where the replies of the running exchange begin.
pub fn begins(c: *const Chat) usize {
    return if (c.lastExchange()) |i| i + 1 else c.convo.msgs.items.len;
}

/// A command of the last step failed: it may think longer about the next. (A search without
/// a hit ends with 1 too, and is none.)
pub fn troubled(c: *const Chat) bool {
    const l = c.convo.msgs.items;
    var i = l.len;
    while (i > 0 and l[i - 1].role == .tool) : (i -= 1) {
        const s = l[i - 1].step orelse continue;
        if (!s.ok and std.mem.indexOf(u8, l[i - 1].content, "[exit ") != null) return true;
    }
    return false;
}

/// The reply holds a plan: start it, change it, or go on planning.
pub fn startPlan(c: *Chat) anyerror!void {
    const k = c.coder orelse return;
    const ask_ = c.disp.panel orelse return;
    const last = c.convo.last() orelse return;
    if (!k.planning or !last.plans()) return;
    const q = [_]panel.Question{.{ .text = "Start with this plan?", .choices = &.{
        .{ .label = "Start in Auto", .note = "It works by itself." },
        .{ .label = "Start in Manual", .note = "It asks before every change and command." },
        .{ .label = "Keep planning" },
    }, .other = "Say what should be different" }};
    var box: panel.Panel = .init(c.gpa, "", &q);
    defer box.deinit();
    ask_.f(ask_.ctx, &box);
    if (box.state != .done or box.chose(0, 2)) return;
    const typed = try c.gpa.dupe(u8, box.words(0));
    defer c.gpa.free(typed);
    if (typed.len == 0) {
        k.planning = false;
        k.mode = if (box.chose(0, 1)) .manual else .auto;
    }
    const go = if (typed.len > 0) typed else "Go ahead with the plan.";
    try c.disp.said(go);
    try c.send(go);
}

/// False: there had to be room and there is none (it was said). The message or the step it
/// was for goes on all the same: a fifth of the context is left.
pub fn madeRoom(c: *Chat) !bool {
    c.fresh = trim.since(c, c.counted);
    if (!shorten.due(c)) return true;
    if (c.still) |s| s.drop(c.io); // another conversation takes this one's place
    shorten.run(c, "", null, false) catch |e| return if (e == error.ReplyFailed) false else e;
    return true;
}

pub fn tell(c: *Chat) void {
    if (c.told == null) return; // no box
    if (c.still) |s| s.take(c);
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const s = btw.account(arena.allocator(), &c.convo) catch return;
    const copy_ = c.gpa.dupe(u8, s) catch return;
    c.account_mu.lockUncancelable(c.io);
    defer c.account_mu.unlock(c.io);
    c.gpa.free(c.account);
    c.account = copy_;
}

/// A message taken from those that wait, that did not go on to the model, stands in the line
/// again (next in loop.zig). One already there stays in front of it: none is lost, in order.
fn refillLine(c: *Chat, t: []const u8) void {
    const old = c.refill orelse {
        c.refill = c.gpa.dupe(u8, t) catch null;
        return;
    };
    const joined = std.mem.concat(c.gpa, u8, &.{ old, "\n", t }) catch return;
    c.gpa.free(old);
    c.refill = joined;
}

/// The commands that only show or set, typed while the exchange ran: run them here, on the
/// chat's thread, between two steps. A panel stands here as a tool's question does; the request
/// that is running is already sent and is never broken, and what is set counts from the next
/// one. True: there was one. A failure is said, as a line's is (oneLine in loop.zig), and the
/// exchange goes on.
pub fn applyNow(c: *Chat) !bool {
    if (c.ctl) |ctl| ctl.reap(c); // (/remote stopped beside the turn: its Tee is free only here)
    const p = c.now_cmd orelse return false;
    if (c.leave.now()) return false; // (the chat is going: nothing more is taken up)
    if (c.in_now) return false; // (one of them asks again: it is taken at the next step)
    c.in_now = true;
    defer c.in_now = false;
    var any = false;
    while (p.f(p.ctx)) |t| {
        defer c.gpa.free(t);
        const cmd = cmds.parse(t) orelse continue;
        if (cmd == .exit) continue; // (never put here; /exit at once is the box's, in submit)
        any = true;
        const go = c.run(cmd) catch |e| blk: {
            if (e == error.WriteFailed) return e;
            c.fail("That was not applied ({s}). Type it again once nothing runs, or leave it.", .{@errorName(e)}) catch {};
            break :blk true;
        };
        if (!go) { // (/restart: the chat goes now, not at the turn's end)
            c.leave.set(.closed);
            break;
        }
    }
    return any;
}

/// What the user typed meanwhile, for the next reply to see. It stands in the text as the
/// model's next words are read (said, below), not before: taken here, it is there now.
pub fn steered(c: *Chat) !bool {
    c.tell();
    const now_applied = try c.applyNow();
    if (c.leave.now()) return now_applied;
    const s = c.steer orelse return now_applied;
    const n = c.convo.msgs.items.len;
    while (s.f(s.ctx)) |l| {
        defer l.deinit(c.gpa);
        const t = try l.full(c.gpa);
        defer c.gpa.free(t);
        c.pasted.note(c.gpa, l.pastes) catch |e| {
            refillLine(c, t);
            return e;
        };
        c.disp.said(l.shown) catch |e| {
            refillLine(c, t);
            return e;
        };
        if (c.tee) |tee| {
            tee.user(t) catch |e| {
                refillLine(c, t);
                return e;
            };
        }
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const said = c.hook(ar.allocator(), .UserPromptSubmit, "prompt", .{ .string = t }) catch |e| {
            refillLine(c, t); // back into the line
            return e;
        };
        const with = std.mem.concat(ar.allocator(), u8, &.{ t, if (said.context.len > 0) convo_zig.hook_mark else "", said.context, if (c.aside_note) convo_zig.aside_note else "" }) catch |e| {
            refillLine(c, t);
            return e;
        };
        if (said.deny) |why| {
            refillLine(c, t);
            try c.fail("a hook stopped this message: {s}", .{why});
        } else {
            const at = c.convo.msgs.items.len;
            c.addUser(with, true, false) catch |e| {
                if (c.convo.msgs.items.len == at) refillLine(c, t); // (not in the chat yet)
                return e;
            };
        }
    }
    return now_applied or c.convo.msgs.items.len > n;
}

/// Reply to the conversation as it stands (it ends with a user message or tool results).
/// True: the reply called tools, they ran, and it goes on.
pub fn reply(c: *Chat, more: bool) !bool {
    _ = try c.applyNow(); // (what was set while the last request ran counts from this one)
    if (c.eng == .remote) c.eng.remote.resumed_conv_id = c.conv_id;
    if (c.eng == .remote) c.eng.remote.keptAs(c.conv_id);
    if (c.eng == .remote) c.eng.remote.foreign = @import("../coding/web_here.zig").foreign(c);
    if (c.eng == .remote) c.eng.remote.calm = if (c.coder) |k| @import("../permissions/quiet.zig").on(k, c.sink()) else false;
    if (c.eng == .remote) c.eng.remote.own = .{ .pasted = &c.pasted };
    if (c.eng == .remote) c.eng.remote.keep = &c.convo; // (what its own tools read goes in as they end)
    defer if (c.eng == .remote) {
        c.eng.remote.keep = null;
    };
    c.cut = false;
    c.unfit = false;
    // seed the status-line context meter from the last reply's usage
    c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0);
    c.disp.fresh = for (c.convo.msgs.items) |*m| {
        if (m.role == .assistant) break false;
    } else true;
    c.disp.begin();
    const level = c.convo.think;
    // (a provider's model has one level for a whole exchange, or its cache is lost)
    if (c.step_level) |l| if (c.eng != .remote or c.eng.remote.far() == null) {
        c.convo.think = l;
    };
    const stepped = c.convo.think; // (a /think typed at once during the reply stands: not restored over)
    if (c.tee) |t| {
        t.cols = c.disp.width;
        try t.begin(c.info.model);
    }
    if (c.coder) |k| k.time.asks = true;
    const got = if (more) c.eng.local.cont(c.sink()) else if (c.eng == .remote) trim.reply(c, c.sink()) else c.eng.reply(&c.convo, c.sink());
    if (std.meta.eql(c.convo.think, stepped)) c.convo.think = level; // (unchanged here: undo the step's own level)
    if (c.coder) |k| k.time.asks = false;
    var r = got catch |e| {
        c.disp.end() catch {};
        c.broke = e != error.Interrupted;
        c.unfit = switch (e) {
            error.Server => c.eng == .remote and c.eng.remote.bad,
            error.ContextTooLong, error.ContextTooLargeForMemory, error.NoVision, error.InvalidImage => true,
            else => false,
        };
        switch (e) {
            error.ContextTooLong => try c.fail("The chat is longer than the context of {d} tokens. /compact shortens it, /clear starts a new one. For more room start zinc again with {s}.", .{ c.eng.limit(), if (@import("../../../server/api/status/friendly_err.zig").ctx_from_ram) "more RAM (--ram N), which sets the context" else "a larger --ctx" }),
            error.Server => if (c.eng == .remote and c.eng.remote.wrong.kind != null) try c.trouble() else try c.fail("{s}", .{c.eng.remote.err_msg}),
            error.ContextTooLargeForMemory => {
                var buf: [512]u8 = undefined;
                try c.fail("{s}", .{@import("../../../server/api/status/friendly_err.zig").kvRefusedText(c.eng.fit(), .harness, &buf)});
            },
            error.OutOfMemory => try c.fail("Not enough memory. Close other programs, or start zinc --lite. zn doctor shows what fits.", .{}),
            error.NoVision => try c.fail("this model has no vision encoder; images are refused", .{}),
            else => try c.fail("Zinc did not answer ({s}). /retry tries again; zn doctor shows what to fix.", .{@errorName(e)}),
            error.InvalidImage => try c.fail("the image could not be read (PNG, JPEG or WebP only)", .{}),
            error.Interrupted => if (!c.restart_pending.load(.acquire)) try c.note("Stopped.", .{}),
        }
        if (e == error.Interrupted) @import("../extensions/hook_more.zig").interrupted(c) else @import("../extensions/hook_more.zig").failed(c, e);
        return error.ReplyFailed;
    };
    defer r.deinit(c.gpa);
    if (c.tee) |t| try t.end(r.calls, r.stats.tokens, r.stats.truncated);
    try c.disp.end();
    c.disp.counted(r.stats.tokens);
    try @import("../who_answers/worse.zig").tell(c, r.stats.worse);
    if (c.eng == .remote) if (c.eng.remote.far()) |x| {
        var lb: [320]u8 = undefined;
        const s = x.little(&lb);
        if (s.len > 0) try c.note("{s}", .{s});
    };
    if (c.eng == .remote) if (c.eng.remote.who) |w| {
        const s = w.trouble();
        if (s.len > 0) try c.note("{s}, so it did not search. /config, Web search, puts that right.", .{s});
    };
    const calls: []const convo_zig.Call = if (c.ending) &.{} else r.calls;
    c.counted = c.convo.msgs.items.len + @intFromBool(!more); // with this reply
    c.fresh = 0;
    if (c.eng == .remote) c.beyond = r.stats.prompt -| c.guess();
    // (a few words that came in one piece have no speed)
    c.disp.seedMeters(r.stats.context, c.eng.limit(), if (r.stats.tokens >= 24 and r.stats.decode_ns > 300 * std.time.ns_per_ms) r.stats.tokPerS() else 0);
    defer c.diag.flush(c.gpa, c.log, c.log_color);
    const asked = c.owed; // this is the answer it was asked for; what comes after thinks again
    c.owed = false;
    if (r.stats.interrupted and c.restart_pending.load(.acquire)) {
        // (/restart stopped this reply to take the chat over at once: the part that
        // came is not kept as the answer, so it is asked again after the exec)
        return false;
    }
    if (!more and calls.len == 0 and !r.stats.interrupted and !r.stats.context_full and !r.stats.truncated and std.mem.trim(u8, r.text, " \r\n").len == 0 and std.mem.trim(u8, r.reasoning, " \r\n").len == 0) {
        c.broke = true;
        try c.fail("{s} sent an empty answer.{s}", .{ if (c.info.model.len > 0) c.info.model else "The model", if (c.to == null) " /retry asks again." else "" });
        return error.ReplyFailed;
    }
    if (more) { // onto the reply it continues
        const was = c.convo.last().?;
        const t = try std.mem.concat(c.gpa, u8, &.{ was.content, r.text });
        defer c.gpa.free(t);
        const rs = try std.mem.concat(c.gpa, u8, &.{ was.reasoning, r.reasoning });
        defer c.gpa.free(rs);
        {
            const held = c.lockCrew();
            defer c.unlockCrew(held);
            _ = c.convo.pop(); // only now: an allocation failure above keeps the old reply
            try c.convo.add(.{ .role = .assistant, .content = t, .reasoning = rs });
        }
    } else {
        const held = c.lockCrew();
        defer c.unlockCrew(held);
        try c.convo.add(.{ .role = .assistant, .content = r.text, .reasoning = r.reasoning, .calls = calls, .by = r.by, .proof = r.proof, .searched = r.searched, .brief = if (calls.len > 0) try convo_zig.gist(c.convo.arena.allocator(), r.text, calls) else null });
    }
    c.kept(&r);
    // (a reply cut short because the time was nearly over is nobody's Esc)
    if (r.stats.interrupted and !(if (c.coder) |k| k.time.closing(c.io) else false)) @import("../extensions/hook_more.zig").interrupted(c);
    if (calls.len > 0) {
        if (c.still) |s| s.take(c); // (the calls can take long)
        if (try c.runCalls(&r)) return true;
        try c.save();
        try c.note("Stopped.", .{});
        const sk = c.sink();
        if (!r.stats.interrupted and sk.stop(sk.ctx)) @import("../extensions/hook_more.zig").interrupted(c);
        return false;
    }
    const cut_off = if (c.coder) |k| r.stats.interrupted and !k.time.last and k.time.closing(c.io) else false; // it still thought when the time for its answer came
    if (cut_off or (c.coder != null and !asked and !r.stats.interrupted and !r.stats.context_full and r.reasoning.len > 0 and std.mem.trim(u8, r.text, " \n").len == 0)) {
        _ = c.convo.pop();
        const ask = try convo_zig.answerNow(c.gpa, r.reasoning, cut_off);
        defer c.gpa.free(ask);
        {
            const held = c.lockCrew();
            defer c.unlockCrew(held);
            try c.convo.add(.{ .role = .user, .aside = true, .content = ask });
        }
        c.owed = true;
        return true;
    }
    try c.save();
    if (c.disp.docked) {
        var cost: [24]u8 = undefined;
        var ended: [96]u8 = undefined;
        const paid = if (c.eng == .remote) if (c.eng.remote.who) |w| w.price(&cost, w.spent() - c.spent0) else "" else "";
        try c.disp.finished(stats_line.brief(&ended, c.since(), paid, r.stats));
    } else try c.status(r.stats);
    if (r.stats.looped) try c.note("It began to repeat itself, so the answer was ended there. /retry asks again.", .{});
    if (r.stats.truncated) {
        c.cut = true;
        const more_ = if (c.to != null) "." else if (c.eng.knobs().max.* > 0) ". /retry goes on, /max auto allows longer ones." else ". /retry goes on.";
        try c.note("Cut off after {d} tokens{s}", .{ r.stats.tokens, more_ });
    }
    c.tell();
    return false;
}

/// Where the last exchange starts: its user message.
pub fn lastExchange(c: *const Chat) ?usize {
    var i = c.convo.msgs.items.len;
    while (i > 0) : (i -= 1) if (c.convo.msgs.items[i - 1].role == .user and !c.convo.msgs.items[i - 1].aside) return i - 1;
    return null;
}

/// Where the user's last message stands, for /undo and /retry. The end of a job in the
/// background is an exchange of its own, and what followed from it goes with the message that
/// began the job. Null: all of the user's are in the summary.
pub fn lastAsked(c: *const Chat) ?usize {
    var i = c.convo.msgs.items.len;
    while (i > 0) : (i -= 1) {
        const m = &c.convo.msgs.items[i - 1];
        if (m.role == .user and !m.aside and !std.mem.startsWith(u8, m.content, convo_zig.job_mark)) return i - 1;
    }
    return c.lastExchange();
}

pub fn status(c: *Chat, s: turn.Stats) !void {
    var buf: [256]u8 = undefined;
    var b: [24]u8 = undefined;
    const w = if (c.eng == .remote and c.eng.remote.far() != null) c.eng.remote.who else null;
    try c.note("{s}", .{if (w) |x| stats_line.far(&buf, s, x.bill(&b)) else stats_line.line(&buf, s, c.disp.width -| 1)});
}

/// "!git status": the user's own command, as they would type it in their shell. What it
/// says stands in the chat for the next reply to see.
pub fn own(c: *Chat, cmd: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = if (c.coder) |k| k.project.root else try std.process.currentPathAlloc(c.io, a);
    const s = c.sink();
    if (s.tool_start) |f| try f(s.ctx, try std.mem.concat(a, u8, &.{ "Running ", cmd }));
    const ran = shell_zig.run(a, c.io, .{ .root = root, .command = cmd, .cache = "", .outside = true, .timeout_s = 1800, .stop = s.stop, .stop_ctx = s.ctx });
    c.disp.stopLive(); // (without the box its line has a thread, which the next reply waited for without end)
    const r = ran catch |e| return c.fail("{s} did not start ({s}). Check the command exists on this machine, then send it again.", .{ cmd, @errorName(e) });
    const text = std.mem.trimEnd(u8, r.text, " \r\n");
    try c.disp.printed(text);
    const end = switch (r.end) {
        .exited => if (r.code == 0) "" else try std.fmt.allocPrint(a, "exit {d}", .{r.code}),
        .timeout => "stopped after half an hour",
        .stopped => "stopped",
    };
    if (end.len > 0) try c.note("{s}", .{end});
    try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo_zig.ran_mark, "$ ", cmd, "\n", text, if (end.len > 0) "\n[" else "", end, if (end.len > 0) "]" else "" }) });
    if (c.conv_id != null) try c.save(); // the chat may end before the next message
}
