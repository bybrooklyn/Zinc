//! What a model is told of itself: which one it is, whose, where it runs, and how much it is set to
//! think. It stands in the system text as it was when the model came into the chat. What changes
//! later goes with the next message: another word further up costs the cache of all behind it, and
//! Claude Opus 5.6 refuses its own thinking then. The setting that is sent is what counts; this is
//! so that the model can say it when it is asked.
const std = @import("std");
const convo = @import("../convo.zig");
const takes = @import("../../other_ai_providers/models/takes.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");
const Conn = @import("../../other_ai_providers/connection/conn.zig").Conn;
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

const start = "You run on ";

/// Those that serve their own models. The others pass on what somebody else made.
const makers = std.StaticStringMap([]const u8).initComptime(.{
    .{ "anthropic", "Anthropic" }, .{ "openai", "OpenAI" },     .{ "chatgpt", "OpenAI, on a ChatGPT plan" },
    .{ "google", "Google" },       .{ "deepseek", "DeepSeek" }, .{ "moonshot", "Moonshot AI" },
    .{ "zai", "Z.ai" },            .{ "zai-coding", "Z.ai" },   .{ "xai", "xAI" },
    .{ "mistral", "Mistral" },     .{ "alibaba", "Alibaba" },   .{ "minimax", "MiniMax" },
    .{ "xiaomi", "Xiaomi" },
});

/// "You run on Claude Haiku 5.5 from Anthropic, and your thinking is set to low."
/// `far`: a provider's model; null: Zinc's own, which is called `own`.
/// `place`: where that one runs.
pub fn line(a: Allocator, own: []const u8, place: []const u8, far: ?*const Conn, l: think_level.Level) ![]const u8 {
    var b: [24]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, start);
    const x = far orelse {
        const n = think_level.name(&b, l);
        try out.print(a, "{s}, {s}, and your thinking is ", .{ try plain(a, own), place });
        switch (l) {
            .auto => try out.appendSlice(a, "set to auto, by the message."),
            .off => try out.appendSlice(a, "off."),
            .tokens => |k| if (std.ascii.isDigit(n[0])) try out.print(a, "set to {d} tokens at most.", .{k}) else try out.print(a, "set to {s}, {d} tokens at most.", .{ n, k }),
        }
        return out.items;
    };
    const m = &x.model;
    const e = &x.entry;
    try out.appendSlice(a, try plain(a, m.label()));
    // (an address of the user's own is not told: another model may read it later in this chat)
    if (makers.get(e.id)) |who| {
        try out.print(a, " from {s}", .{who});
    } else if (e.sign_in == .address) {
        try out.appendSlice(a, if (x.far()) ", at a private address" else ", on this computer");
    } else try out.print(a, "{s}{s}{s}", .{ if (x.far()) " through " else " in ", e.name, if (x.far()) "" else ", on this computer" });
    const told = m.efforts.len > 0 or m.adaptive or m.budget or m.can_off; // how much to think
    switch (takes.thinks(e, m, l)) {
        .itself => if (told) try out.appendSlice(a, ", and your thinking is set to auto, by the message"),
        .off => try out.appendSlice(a, ", and your thinking is off"),
        .effort => |y| try out.print(a, ", and your thinking is set to {t}", .{y}),
        .budget => |n| try out.print(a, ", and your thinking is set to {d} tokens at most", .{n}),
        .nothing => {},
    }
    try out.append(a, '.');
    return out.items;
}

/// A model's name comes from whoever serves it: a short one, in one line, without brackets.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    const t = try a.dupe(u8, @import("../screen/text.zig").completePrefix(s[0..@min(s.len, 80)]));
    for (t) |*x| if (x.* < 0x20 or x.* == 0x7f or x.* == '[' or x.* == ']') {
        x.* = ' ';
    };
    return std.mem.trim(u8, t, " ");
}

fn far_(c: *const Chat) ?*const Conn {
    return if (c.eng == .remote) c.eng.remote.far() else null;
}

/// What Zinc's own model is called.
pub fn ownName(c: *const Chat) []const u8 {
    if (c.eng == .remote) if (c.eng.remote.who) |w| return w.ownName();
    return if (c.info.model.len > 0) std.fs.path.basename(c.info.model) else "Zinc's own model";
}

fn now(c: *const Chat, a: Allocator) ![]const u8 {
    return line(a, ownName(c), where(c), far_(c), c.convo.think);
}

/// The model is told, so that it does not take the computer it runs on for the one it works on.
pub fn where(c: *const Chat) []const u8 {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return here;
    return if (@import("other_pc.zig").on(w)) "on another computer of the user's (your tools work on this one)" else here;
}
const here = "on this computer";

/// Whether the model that answers now has written in this chat.
pub fn wrote(c: *const Chat) bool {
    const by = if (far_(c)) |f| f.by else "";
    for (c.convo.msgs.items) |*m| if (m.role == .assistant and std.mem.eql(u8, m.by, by)) return true;
    return false;
}

/// The line for the system text: as it was when this model came, if it has written since.
pub fn inText(c: *Chat, a: Allocator) ![]const u8 {
    const f = far_(c);
    const was = if (f) |x| (if (c.convo.first(x.by)) |y| in(y.system) else "") else c.convo.own;
    const l = if (was.len > 0 and wrote(c)) was else try now(c, a);
    if (f == null) c.convo.own = try c.convo.arena.allocator().dupe(u8, l);
    return l;
}

/// The line in a system text; "": it has none.
pub fn in(s: []const u8) []const u8 {
    const at = if (std.mem.startsWith(u8, s, start)) 0 else (std.mem.indexOf(u8, s, "\n\n" ++ start) orelse return "") + 2;
    return s[at .. std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len];
}

/// What goes with a message of the user's: "" while all is as this model was last told, else
/// "[From here on you run on ...]".
pub fn news(c: *Chat, a: Allocator) ![]const u8 {
    if (c.coder == null) return "";
    if (!wrote(c)) try c.setSystemText(c.system_user); // (it has not been read yet: it says what holds)
    const l = try now(c, a);
    const note = try std.mem.concat(a, u8, &.{ convo.self_mark, l[start.len..], "]" });
    const by = if (far_(c)) |f| f.by else "";
    var others = false;
    var i = c.convo.msgs.items.len;
    while (i > 0) : (i -= 1) {
        const m = &c.convo.msgs.items[i - 1];
        if (m.toldSelf()) |x| return if (std.mem.eql(u8, x, l[start.len..])) "" else note;
        others = others or (m.role == .assistant and !std.mem.eql(u8, m.by, by));
    }
    const text = if (wrote(c)) (if (c.convo.first(by)) |x| x.system else c.convo.system) else c.convo.system;
    return if (!others and std.mem.eql(u8, in(text), l)) "" else note;
}

test "self: who it is, whose, where it runs and how much it thinks, in one sentence" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const table = @import("../../other_ai_providers/models/table.zig");
    const Level = think_level.Level;
    for ([_]struct { Level, []const u8 }{
        .{ .auto, "set to auto, by the message." },
        .{ .off, "off." },
        .{ .{ .tokens = 8192 }, "set to high, 8192 tokens at most." },
        .{ .{ .tokens = 3000 }, "set to 3000 tokens at most." },
    }) |x| try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ "You run on Qwen4-35B-A3B, on this computer, and your thinking is ", x[1] }), try line(a, "Qwen4-35B-A3B", here, null, x[0]));
    var c: Conn = undefined;
    c.away = null;
    c.model = .{ .id = "m", .name = "Claude Haiku 5.5", .efforts = &.{ .low, .high }, .adaptive = true, .can_off = true };
    for ([_]struct { []const u8, Level, []const u8 }{
        .{ "anthropic", .auto, " from Anthropic, and your thinking is set to auto, by the message." },
        .{ "anthropic", .{ .tokens = 512 }, " from Anthropic, and your thinking is set to low." },
        .{ "anthropic", .off, " from Anthropic, and your thinking is off." },
        .{ "chatgpt", .{ .tokens = 2048 }, " from OpenAI, on a ChatGPT plan, and your thinking is set to high." },
        .{ "openrouter", .{ .tokens = 512 }, " through OpenRouter, and your thinking is set to low." },
        .{ "ollama", .{ .tokens = 512 }, " in Ollama, on this computer, and your thinking is set to low." },
    }) |x| {
        c.entry = table.find(x[0]).?.*;
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ "You run on Claude Haiku 5.5", x[2] }), try line(a, "", here, &c, x[1]));
    }
    // one that cannot be told how much to think, at an address of the user's, with a name of any kind
    c.entry = .{ .id = "at-box", .name = "box:8000", .url = "http://box:8000/v1", .sign_in = .address };
    c.model = .{ .id = "m", .name = "Big]\n\nOne[" };
    for ([_]Level{ .auto, .off, .{ .tokens = 512 } }) |l| try t.expectEqualStrings("You run on Big   One, at a private address.", try line(a, "", here, &c, l));
    try t.expectEqualStrings("You run on X, and so on.", in("RULES\n\nYou run on X, and so on.\n\nMore"));
    try t.expectEqualStrings("", in("RULES: You run on X."));
}
