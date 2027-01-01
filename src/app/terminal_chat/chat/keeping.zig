//! A chat's place on disk: saved, begun anew, kept.
const std = @import("std");
const text_mod = @import("../screen/text.zig");
const theme_zig = @import("../screen/theme.zig");
pub const Renderer = @import("../screen/render.zig").Renderer;
const saved = @import("../saved_chats/saved.zig");
const repl = @import("../repl.zig");
const Chat = repl.Chat;

/// The next save starts a new stored conversation, and nothing leads back to this one.
pub fn newConversation(c: *Chat) void {
    c.back.drop(c.gpa);
    c.reset();
    if (c.eng == .remote) if (c.eng.remote.who) |w| w.owes(0);
    if (c.coder) |k| k.undoLeave();
}

/// The next save starts a new stored conversation. The chat goes on (shorten.zig): what came
/// into it, what the user allowed and the loaded skills stay.
pub fn storeAnew(c: *Chat) void {
    c.sent.close(c);
    if (c.conv_id) |id| {
        c.leave.left(c, id);
        c.gpa.free(id);
    }
    if (c.conv_title.len > 0) c.gpa.free(c.conv_title);
    c.conv_id = null;
    c.placed = false;
    c.conv_title = "";
    for (c.saved.items) |x| c.gpa.free(x.id);
    c.saved.clearAndFree(c.gpa);
    if (c.saved_system) |x| c.gpa.free(x.id);
    c.saved_system = null;
    c.cut = false;
    c.failed = .none;
    // the next reply names a new server conversation (workspace, approvals)
    if (c.eng == .remote) {
        c.eng.remote.conv_id = "";
        c.eng.remote.resumed_conv_id = null;
    }
}

/// Another chat.
pub fn reset(c: *Chat) void {
    c.storeAnew();
    c.mates.clear(c.gpa);
    c.counted = 0;
    c.fresh = 0;
    c.beyond = 0;
    if (c.eng == .remote) {
        c.eng.remote.web = false;
        c.eng.remote.last.context = 0; // that was the other one's
        c.disp.seedMeters(0, c.eng.remote.n_ctx, 0);
    }
    @import("../coding/web_here.zig").forget();
    c.told_plan = false;
    if (c.coder) |k| k.forget();
    c.skills.forget();
    // the instructions stand in the next chat's prompt still: so does their taint
    if (c.coder) |k| {
        if (@import("../extensions/instructions.zig").fromProject(c.instructions.labels) or c.skills.fromProject() or c.agents.fromProject()) {
            k.web = true;
        }
    }
    c.disp.dropPictures();
    c.disp.crew.clear();
    if (c.coder) |k| if (k.jobs) |s| {
        c.disp.crew.jobs = s.last;
        s.before.store(s.last, .release);
    };
}

/// What the drive refused meanwhile is said now, not with the next message, and given once more.
pub fn unsaved(c: *Chat) !void {
    const p = (if (c.store) |s| s.pen else null) orelse return;
    if (p.within(100) and p.failed()) try c.save();
}

pub fn save(c: *Chat) !void {
    saved.persist(c) catch |e| {
        // once an episode, with the folder: a healthy-looking chat whose
        // replies only live in memory must not hide where they are not saved
        if (c.unsaved_said) return;
        c.unsaved_said = true;
        const dir = if (c.store) |s| s.dir else "(no store)";
        try c.fail("Not saved in {s}: {s}. This chat goes on here, but a restart resumes the older saved copy. Free space or fix that folder, and it saves again at the next message.", .{ dir, @errorName(e) });
        return;
    };
    c.unsaved_said = false;
}

/// Persist the conversation as it stands (headless runs use this after the reply).
pub fn persist(c: *Chat) !void {
    try c.save();
}

pub fn note(c: *Chat, comptime fmt: []const u8, args: anytype) !void {
    if (c.tee) |tee| {
        const s = try std.fmt.allocPrint(c.gpa, fmt, args);
        defer c.gpa.free(s);
        try tee.note(s);
    }
    if (c.notes_to) |l| return l.print(c.gpa, " " ++ fmt, args);
    const w = c.log;
    if (c.disp.docked) try c.disp.gap(.note);
    if (c.log_color) { // dim, word-wrapped to the terminal
        const s = try std.fmt.allocPrint(c.gpa, fmt, args);
        defer c.gpa.free(s);
        var r: Renderer = .{ .out = w, .width = c.disp.textWidth(), .margin = c.disp.margin(), .flows = c.disp.flows, .markdown = false, .base = theme_zig.dim, .mark = if (c.disp.docked and c.disp.alone) theme_zig.dot ++ " " else "", .mark_look = theme_zig.dim };
        try r.feed(s);
        try r.finish();
    } else {
        const s = try std.fmt.allocPrint(c.gpa, fmt, args);
        defer c.gpa.free(s);
        try w.print("{f}\n", .{text_mod.safe(s)});
    }
    try w.flush();
}

/// What went wrong at a provider: a line of what it is and what to do, and dim under it what
/// the provider says. After a refusal also what became of the files.
pub fn trouble(c: *Chat) !void {
    const r = c.eng.remote;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var one = r.wrong.text();
    if (r.wrong.kind == .refused) if (r.far()) |x| {
        // what it stopped at came after the last reply; that one was let through
        const by = try c.convo.arena.allocator().dupe(u8, x.by);
        var i = c.convo.msgs.items.len;
        while (i > 0 and c.convo.msgs.items[i - 1].role != .assistant) : (i -= 1) c.convo.msgs.items[i - 1].no_to = by;
        one = try std.mem.concat(a, u8, &.{ one, " ", try c.filesNow(a), "Say it another way, or pick another model with /model, then /retry." });
    };
    if (c.tee) |tee| {
        try tee.fail(one);
        const more = r.wrong.more();
        if (more.len > 0) try tee.fail(more);
    }
    const w = c.log;
    if (c.disp.docked) try c.disp.gap(.note);
    const margin = c.disp.margin();
    for ([_][]const u8{ one, r.wrong.more() }, 0..) |s, k| {
        if (s.len == 0) continue;
        if (!c.log_color) {
            try w.print("{s}{f}\n", .{ if (k == 0) "error: " else "", text_mod.safe(s) });
            continue;
        }
        for (try Renderer.lines(a, s, @max(c.disp.textWidth(), margin + 28) - margin - 2, .{ .out = undefined, .cell = true, .markdown = false, .base = if (k == 1) theme_zig.dim else theme_zig.bad }), 0..) |l, i| {
            try w.print("{s}{s}" ++ theme_zig.reset ++ "\n", .{ if (i == 0 and k == 0) c.disp.dotted(c.disp.alone) else "  "[0..@min(margin, 2)], l });
        }
    }
    try w.flush();
}
