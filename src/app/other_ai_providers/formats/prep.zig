//! The conversation as a provider takes it: who said what, in turns, before any format. Other
//! programs' APIs are strict where Zinc's server is not: each call has one result and each
//! result a call, ids are of a certain look, and thinking goes back only to who wrote it.
const std = @import("std");
const convo_zig = @import("../../terminal_chat/convo.zig");
const Convo = convo_zig.Convo;
const Msg = convo_zig.Msg;
const Image = convo_zig.Image;
const Media = convo_zig.Media;
const hold_zig = @import("../keep_private/hold.zig");
const Hold = hold_zig.Hold;
const Allocator = std.mem.Allocator;

pub const Call = struct { id: []const u8, name: []const u8, args: []const u8 };
pub const Res = struct { id: []const u8, text: []const u8, images: []const Image = &.{}, failed: bool = false };
pub const Item = union(enum) {
    user: struct { text: []const u8, images: []const Image = &.{}, videos: []const Media = &.{}, audios: []const Media = &.{}, effort: []const u8 = "" },
    model: struct { text: []const u8, think: []const u8 = "", proof: []const u8 = "", calls: []const Call = &.{} },
    results: []const Res,
};

pub const How = struct {
    by: []const u8, // the provider's id
    bare: usize = 0, // the first messages go without their thinking (conn.zig, `again`)
    hold: ?*const Hold = null, // null: it runs on this computer
    held: ?@import("../connection/conn.zig").Held = null, // a message that went out before a login was known stays as it was
    eyes: bool = false,
    video: bool = false, // as a video (the caller has found its format takes one)
    audio: bool = false, // as sound, likewise
};

const unseen = "\n[A picture was here. This model cannot see pictures.]";
const unseen_video = "\n[A video was here. This model cannot take a video.]";
const unseen_audio = "\n[An audio file was here. This model cannot hear audio.]";
const shed = "\n[Its picture is no longer in this chat.]";
/// In place of what a safety system stopped at: while it stands in the chat, every later request
/// is stopped, too.
const left_out = "[Left out: your provider's safety system stopped the reply to this.]";

pub const Talk = struct { system: []const u8, items: []const Item };

/// What holds for a message that this model got when `gen` - 1 logins were known; 0: it is new to it, or that is not known.
fn holds(a: Allocator, how: How, gen: usize) !How {
    const h = how.held orelse return how;
    if (how.hold == null or gen == 0 or gen > h.all.len) return how;
    var x = how;
    const some = try a.create(Hold);
    some.* = try .these(a, h.all[0 .. gen - 1]);
    x.hold = some;
    return x;
}

pub fn talk(a: Allocator, c: *const Convo, how_: How) !Talk {
    var how = how_;
    var out: std.ArrayList(Item) = .empty;
    const msgs = c.msgs.items;
    // each message went to it for the first time before its next reply
    const gens = try a.alloc(usize, msgs.len + 1);
    gens[msgs.len] = 0;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        gens[i] = if (i + 1 < msgs.len and std.mem.eql(u8, msgs[i + 1].by, how_.by)) msgs[i + 1].gen else gens[i + 1];
    }
    while (i < msgs.len) {
        const m = &msgs[i];
        const at = i;
        i += 1;
        if (at == 0 or gens[at] != gens[at - 1]) how = try holds(a, how_, gens[at]);
        switch (m.role) {
            .user => try out.append(a, try user(a, m, m.sentTo(true), how)),
            .tool => try out.append(a, try user(a, m, try std.mem.concat(a, u8, &.{ "[The result of a tool]\n", m.sentTo(true) }), how)), // its call is gone
            .assistant => {
                const own = m.by.len > 0 and std.mem.eql(u8, m.by, how.by);
                const calls = try a.alloc(Call, m.calls.len);
                for (m.calls, calls, 0..) |x, *y, k| y.* = .{
                    // ids from elsewhere may come twice or in a form it refuses; these nine signs suit all
                    .id = if (own and x.id.len > 0) x.id else try std.fmt.allocPrint(a, "z{d:0>5}{d:0>3}", .{ at % 100_000, k % 1000 }),
                    .name = x.name,
                    .args = try arguments(a, x, how.hold),
                };
                const keep = own and at >= how.bare and !m.mute;
                // (its text goes whole: a short form of it would not fit its thinking)
                const text = try clean(a, how.hold, if (m.content.len == 0 and calls.len == 0 and !keep) "(no answer)" else m.content);
                try out.append(a, .{ .model = .{ .text = text, .think = if (keep) m.reasoning else "", .proof = if (keep) m.proof else "", .calls = calls } });
                if (calls.len == 0) continue;
                const rs = try a.alloc(Res, calls.len);
                for (rs, calls) |*r, x| r.* = .{ .id = x.id, .text = "Not run." };
                var k: usize = 0;
                while (i < msgs.len and msgs[i].role == .tool and k < rs.len) : (i += 1) {
                    const t = &msgs[i];
                    const j = for (m.calls, 0..) |x, j| {
                        if (x.id.len > 0 and std.mem.eql(u8, x.id, t.call_id)) break j;
                    } else k;
                    rs[j].text = if (barred(t, how)) left_out else try result(a, m.calls[j], t, try holds(a, how_, gens[i]));
                    if (how.eyes and !barred(t, how)) rs[j].images = t.images;
                    if (t.step) |x| rs[j].failed = !x.ok;
                    k += 1;
                }
                try out.append(a, .{ .results = rs });
            },
        }
    }
    return .{ .system = try clean(a, (if (how_.held) |h| try holds(a, how_, h.start) else how_).hold, c.system), .items = out.items };
}

fn barred(m: *const Msg, how: How) bool {
    return m.no_to.len > 0 and std.mem.eql(u8, m.no_to, how.by);
}

fn user(a: Allocator, m: *const Msg, said: []const u8, how: How) !Item {
    if (barred(m, how)) return .{ .user = .{ .text = left_out } };
    var s = said;
    if (how.hold != null) {
        // what a command of the user's own printed: "$ cat .env"
        if (std.mem.startsWith(u8, s, convo_zig.ran_mark)) {
            const l = s[convo_zig.ran_mark.len..];
            const cmd = l[0 .. std.mem.indexOfScalar(u8, l, '\n') orelse l.len];
            if (try @import("../keep_private/reads.zig").inCommand(a, cmd)) |f| s = try std.mem.concat(a, u8, &.{ convo_zig.ran_mark, cmd, "\n", try notSent(a, f) });
        }
    }
    s = try clean(a, how.hold, s);
    if (m.shed) s = try std.mem.concat(a, u8, &.{ s, shed });
    if (m.images.len > 0 and !how.eyes) s = try std.mem.concat(a, u8, &.{ s, unseen });
    const videos = try kept(a, m.videos, how.video, convo_zig.videoNative);
    if (m.videos.len > videos.len) s = try std.mem.concat(a, u8, &.{ s, unseen_video });
    const audios = try kept(a, m.audios, how.audio, struct {
        fn f(mime: []const u8) bool {
            return convo_zig.audioNativeFormat(mime) != null;
        }
    }.f);
    if (m.audios.len > audios.len) s = try std.mem.concat(a, u8, &.{ s, unseen_audio });
    return .{ .user = .{ .text = if (std.mem.trim(u8, s, " \r\n\t").len == 0) "(empty)" else s, .images = if (how.eyes) m.images else &.{}, .videos = videos, .audios = audios, .effort = m.effort } };
}

/// The media of `list` that go native: all of them where `take` is off and every kind is
/// refused, else those whose kind is taken. What is left out is said in the text (user).
fn kept(a: Allocator, list: []const Media, take: bool, native: *const fn ([]const u8) bool) ![]const Media {
    if (!take) return &.{};
    var n: usize = 0;
    for (list) |x| n += @intFromBool(native(x.mime));
    if (n == list.len) return list;
    const out = try a.alloc(Media, n);
    n = 0;
    for (list) |x| if (native(x.mime)) {
        out[n] = x;
        n += 1;
    };
    return out;
}

fn notSent(a: Allocator, file: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "[Held back: {s} can hold logins, and those are not sent to a provider. The user sees them. Go on without, or ask the user for what you need to know about it.]", .{file});
}

/// Told that its output was held back, a model took the command itself for blocked, and looked for
/// another way for nine minutes (2026-12-29).
fn notShown(a: Allocator, file: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "[The command ran, and the user sees what it printed. You do not: it names {s}, which can hold logins, and those are not sent to a provider. To use a key without reading it, write ssh -i ~/KEY, or curl -H \"Name: $(cat ~/FILE)\" without -v: what these print is shown to you.]", .{file});
}

fn result(a: Allocator, x: convo_zig.Call, t: *const Msg, how: How) ![]const u8 {
    var s = t.sentTo(true);
    if (how.hold != null) {
        if (try hold_zig.named(a, x.name, x.args)) |f| return if (std.mem.eql(u8, x.name, "run_command")) notShown(a, f) else notSent(a, f);
        if (std.mem.eql(u8, x.name, "search")) s = try hold_zig.search(a, s);
    }
    s = try clean(a, how.hold, s);
    if (t.shed) s = try std.mem.concat(a, u8, &.{ s, shed });
    if (t.images.len > 0 and !how.eyes) s = try std.mem.concat(a, u8, &.{ s, unseen });
    return if (s.len == 0) "(no output)" else s;
}

/// The arguments as a JSON object, whatever was written.
fn arguments(a: Allocator, x: convo_zig.Call, hold: ?*const Hold) ![]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch return "{}";
    if (v != .object) return "{}";
    const h = hold orelse return x.args;
    if (!std.mem.eql(u8, x.name, "run_command")) if (try hold_zig.named(a, x.name, x.args)) |f| {
        return std.json.Stringify.valueAlloc(a, .{ .path = f, .content = hold_zig.mark }, .{});
    };
    const c = try h.clean(a, x.args);
    if (c.ptr == x.args.ptr) return c;
    // (a cut may take an escape apart)
    _ = std.json.parseFromSliceLeaky(std.json.Value, a, c, .{}) catch return "{}";
    return c;
}

/// Without logins, and whole UTF-8: a tool can print anything, and no request may hold it.
fn clean(a: Allocator, hold: ?*const Hold, s_: []const u8) ![]const u8 {
    const s = if (std.unicode.utf8ValidateSlice(s_)) s_ else try @import("../../terminal_chat/screen/text.zig").utf8Clean(a, s_);
    return if (hold) |h| h.clean(a, s) else s;
}

test "prep: each call has its result, ids are made anew for others, logins stay here" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Convo = .init(a);
    try c.setSystem("Be brief.");
    try c.add(.{ .role = .user, .content = "go", .images = &.{.{ .b64 = "QUJD" }} });
    // Qwen4's: its ids come again in every reply, one result is missing
    try c.add(.{ .role = .assistant, .content = "", .reasoning = "mine", .calls = &.{ .{ .id = "call_0", .name = "read_file", .args = "{\"path\":\".env\"}" }, .{ .id = "call_1", .name = "search", .args = "not json" } } });
    try c.add(.{ .role = .tool, .content = "KEY=abc", .call_id = "call_0" });
    try c.add(.{ .role = .user, .content = "also this", .aside = true });
    // the provider's own
    try c.add(.{ .role = .assistant, .content = "ok", .reasoning = "why", .by = "p", .proof = "{}", .calls = &.{.{ .id = "toolu_9", .name = "run_command", .args = "{\"command\":\"ls\"}" }} });
    try c.add(.{ .role = .tool, .content = "", .call_id = "toolu_9" });
    try c.add(.{ .role = .tool, .content = "lost", .call_id = "gone" });
    const h: Hold = .{};
    const t = try talk(a, &c, .{ .by = "p", .hold = &h });
    try std.testing.expectEqual(@as(usize, 7), t.items.len);
    try std.testing.expect(std.mem.endsWith(u8, t.items[0].user.text, "cannot see pictures.]") and t.items[0].user.images.len == 0);
    const m = t.items[1].model;
    try std.testing.expectEqualStrings("", m.think);
    try std.testing.expectEqualStrings("z00001000", m.calls[0].id);
    try std.testing.expectEqualStrings("{}", m.calls[1].args);
    const r = t.items[2].results;
    try std.testing.expect(r.len == 2 and std.mem.startsWith(u8, r[0].text, "[Held back: .env") and std.mem.eql(u8, r[1].text, "Not run."));
    try std.testing.expectEqualStrings("z00001001", r[1].id);
    const own = t.items[4].model;
    try std.testing.expect(std.mem.eql(u8, own.think, "why") and std.mem.eql(u8, own.proof, "{}") and std.mem.eql(u8, own.calls[0].id, "toolu_9"));
    try c.add(.{ .role = .user, .content = "caf\xe9" });
    const x = try talk(a, &c, .{ .by = "p" });
    try std.testing.expect(std.unicode.utf8ValidateSlice(x.items[x.items.len - 1].user.text));
    try std.testing.expectEqualStrings("(no output)", t.items[5].results[0].text);
    try std.testing.expect(std.mem.endsWith(u8, t.items[6].user.text, "lost"));
    // what its safety system stopped at goes to others only
    c.msgs.items[0].no_to = "p";
    c.msgs.items[2].no_to = "p";
    const v = try talk(a, &c, .{ .by = "p", .eyes = true });
    try std.testing.expect(std.mem.startsWith(u8, v.items[0].user.text, "[Left out") and v.items[0].user.images.len == 0 and std.mem.startsWith(u8, v.items[2].results[0].text, "[Left out"));
    const o = try talk(a, &c, .{ .by = "q" });
    try std.testing.expect(std.mem.startsWith(u8, o.items[0].user.text, "go") and std.mem.eql(u8, o.items[2].results[0].text, "KEY=abc"));
    for (c.msgs.items) |*y| y.no_to = "";
    // on this computer nothing is held back; and thinking that was refused stays out
    const u = try talk(a, &c, .{ .by = "p", .bare = 99, .eyes = true });
    try std.testing.expectEqualStrings("KEY=abc", u.items[2].results[0].text);
    try std.testing.expect(u.items[4].model.proof.len == 0 and u.items[0].user.images.len == 1);
}

test "prep: a video and sound go only to a model that takes them, in a kind it takes" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Convo = .init(a);
    try c.setSystem("Be brief.");
    try c.add(.{ .role = .user, .content = "watch and listen", .videos = &.{ .{ .b64 = "QUJD", .mime = "video/mp4" }, .{ .b64 = "REVG", .mime = "video/x-matroska" } }, .audios = &.{ .{ .b64 = "R0hJ", .mime = "audio/mpeg" }, .{ .b64 = "SktM", .mime = "audio/ogg" } } });
    const takes = try talk(a, &c, .{ .by = "p", .video = true, .audio = true });
    try std.testing.expectEqual(@as(usize, 1), takes.items[0].user.videos.len);
    try std.testing.expectEqual(@as(usize, 1), takes.items[0].user.audios.len);
    try std.testing.expect(std.mem.indexOf(u8, takes.items[0].user.text, "cannot take a video") != null and std.mem.indexOf(u8, takes.items[0].user.text, "cannot hear audio") != null); // the kinds left out are said
    const takes_none = try talk(a, &c, .{ .by = "p" });
    try std.testing.expect(takes_none.items[0].user.videos.len == 0 and takes_none.items[0].user.audios.len == 0);
    try std.testing.expect(std.mem.endsWith(u8, takes_none.items[0].user.text, "cannot hear audio.]"));
}
