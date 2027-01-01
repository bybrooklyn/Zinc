//! show in the terminal chat: the project's pictures (kitty where the terminal draws them,
//! a numbered list in the step either way), a choice through ask_user's panel, and a chart
//! or diagram the display draws from the call's own arguments (charts/). The parse, the
//! web-picture rules and the list's words are show.zig's, shared with the web chat.
const std = @import("std");
const coder = @import("../coder.zig");
const Coder = coder.Coder;
pub const Result = coder.Result;
pub const Sink = coder.Sink;
const panel = @import("../../screen/panel.zig");
const show_core = @import("../../../../agent_tools/show/show.zig");
const picture = @import("../../../../agent_tools/files/picture.zig");
const Picture = picture.Picture;
const files = @import("../../../../agent_tools/files/files.zig");
const hosts = @import("../../../../agent_tools/permissions/hosts.zig");
const links = @import("../../../../agent_tools/web/links.zig");
const Allocator = coder.Allocator;
const Obj = std.json.ObjectMap;

const max_local = 8 << 20;

/// One picture resolved: where it is named from, what stands beside its number, and the
/// picture itself when this terminal can draw it (never a GIF: no decoder here).
const Resolved = struct { item: show_core.Item, source: []const u8, name: []const u8, pic: ?Picture = null };

fn bad(text: []const u8) Result {
    return .{ .ok = false, .text = text, .summary = "Showed nothing" };
}

/// The conversation this chat's server knows (hosts.zig's key for its web pictures).
fn convOf(c: *Coder) []const u8 {
    const chat = c.chat orelse return "";
    return chat.server.chat orelse "";
}

/// A web address this conversation's fetched or searched pages actually showed: the
/// server's image record (hosts.zig), or the tool results standing in this chat.
fn webSeen(c: *Coder, a: Allocator, url: []const u8) ?[]const u8 {
    const conv = convOf(c);
    if (hosts.imageUrl(a, conv, url)) |u| return u;
    const chat = c.chat orelse return null;
    for (chat.convo.msgs.items) |m| {
        if (m.call_id.len == 0) continue;
        var is_web = false;
        for (chat.convo.msgs.items) |before| for (before.calls) |call| {
            if (std.mem.eql(u8, call.id, m.call_id) and (std.mem.eql(u8, call.name, "fetch_url") or std.mem.eql(u8, call.name, "web_search"))) is_web = true;
        };
        if (is_web and links.stands(m.content, url)) return url;
    }
    return null;
}

const Got = union(enum) { pic: Resolved, no: []const u8 };

fn localGot(c: *Coder, a: Allocator, item: show_core.Item) !Got {
    const path = item.path.?;
    const name = try item.shownName(a);
    const r = try c.readFile(a, path, 0, 0);
    if (r.picture) |p| {
        if (p.bytes.len > max_local) return .{ .no = try std.fmt.allocPrint(a, "{s}: larger than {d} MB, too large to show here.", .{ path, max_local >> 20 }) };
        return .{ .pic = .{ .item = item, .source = path, .name = name, .pic = p } };
    }
    // a GIF, or a picture read_file would not name: the project's own bytes, by content
    var rel = path;
    const root = c.project.root;
    if (std.fs.path.isAbsolute(path) and std.mem.startsWith(u8, path, root) and path.len > root.len and std.fs.path.isSep(path[root.len])) {
        rel = std.mem.trimStart(u8, path[root.len..], "/\\");
    }
    const clean = files.cleanPath(a, rel) catch return .{ .no = r.text };
    const bytes = c.project.loadMax(a, clean, max_local + 1) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .no = if (e == error.FileNotFound) try std.fmt.allocPrint(a, "{s}: no such file.", .{path}) else r.text };
    };
    if (bytes.len > max_local) return .{ .no = try std.fmt.allocPrint(a, "{s}: larger than {d} MB, too large to show here.", .{ path, max_local >> 20 }) };
    if (show_core.isSvg(bytes)) return .{ .no = try std.fmt.allocPrint(a, "{s}: an SVG is not shown here (only PNG, JPEG, GIF and WebP).", .{path}) };
    const got = show_core.sniff(bytes) orelse return .{ .no = try std.fmt.allocPrint(a, "{s}: not a PNG, JPEG, GIF or WebP by its content.", .{path}) };
    if (got.kind == .gif) return .{ .pic = .{ .item = item, .source = path, .name = name } }; // listed, not drawn
    return switch (picture.open(path, bytes)) {
        .ok => |p| .{ .pic = .{ .item = item, .source = path, .name = name, .pic = p } },
        .no => |why| .{ .no = try std.fmt.allocPrint(a, "{s} {s}.", .{ path, why }) },
    };
}

fn webGot(c: *Coder, a: Allocator, item: show_core.Item) !Got {
    const url = item.url.?;
    const name = try item.shownName(a);
    const given = webSeen(c, a, url) orelse return .{ .no = try std.fmt.allocPrint(a, "{s}: that address was not on a page this chat fetched or searched. Fetch its page first, then show it.", .{url}) };
    return switch (try show_core.fetchImage(a, c.project.io, given, .{}, null)) {
        .no => |why| .{ .no = why },
        .ok => |got| blk: {
            if (got.got.kind == .gif) break :blk .{ .pic = .{ .item = item, .source = given, .name = name } };
            break :blk switch (picture.open(given, got.bytes)) {
                .ok => |p| .{ .pic = .{ .item = item, .source = given, .name = name, .pic = p } },
                .no => |why| .{ .no = try std.fmt.allocPrint(a, "{s} {s}.", .{ given, why }) },
            };
        },
    };
}

fn resolveAll(c: *Coder, a: Allocator, items: []const show_core.Item) !union(enum) { ok: []const Resolved, no: []const u8 } {
    var out: std.ArrayList(Resolved) = .empty;
    var web_n: usize = 0;
    for (items) |it| {
        if (it.isUrl()) {
            web_n += 1;
            if (web_n > show_core.max_web) return .{ .no = try std.fmt.allocPrint(a, "show: {s}: at most {d} web pictures in one call. Nothing was shown.", .{ it.url.?, show_core.max_web }) };
        }
        const got = if (it.isUrl()) try webGot(c, a, it) else try localGot(c, a, it);
        switch (got) {
            .pic => |r| try out.append(a, r),
            .no => |why| return .{ .no = try std.fmt.allocPrint(a, "show: {s} Nothing was shown.", .{why}) },
        }
    }
    return .{ .ok = out.items };
}

fn entries(a: Allocator, done: []const Resolved) ![]show_core.Entry {
    const out = try a.alloc(show_core.Entry, done.len);
    for (done, out) |r, *e| e.* = .{ .source = r.source, .name = r.name };
    return out;
}

fn picsOf(a: Allocator, done: []const Resolved) ![]const Picture {
    var out: std.ArrayList(Picture) = .empty;
    for (done) |r| if (r.pic) |p| try out.append(a, p);
    return out.items;
}

/// The answer to a choose, in words: the number and label of the picture taken.
fn choseText(a: Allocator, question: []const u8, done: []const Resolved, answer: []const u8) !struct { text: []const u8, summary: []const u8 } {
    for (done, 0..) |r, i| {
        if (std.mem.eql(u8, answer, r.item.label) or std.mem.eql(u8, answer, try std.fmt.allocPrint(a, "{d}", .{i + 1}))) {
            return .{
                .text = try std.fmt.allocPrint(a, "You asked \"{s}\". The person chose: {d}. {s} ({s})", .{ question, i + 1, r.item.label, r.source }),
                .summary = try std.fmt.allocPrint(a, "Chose {d}. {s}", .{ i + 1, r.item.label }),
            };
        }
    }
    return .{
        .text = try std.fmt.allocPrint(a, "You asked \"{s}\". The person answered instead of choosing a picture: {s}", .{ question, answer }),
        .summary = "Answered in words",
    };
}

/// show in `zn chat` (coder/running.zig calls it). Draw's rows are the display's to make
/// from the arguments; the text here is what the model reads back.
pub fn show(c: *Coder, a: Allocator, o: Obj, sink: Sink) !Result {
    const req = switch (try show_core.parse(a, o)) {
        .ok => |r| r,
        .no => |why| return .{ .ok = false, .text = why, .summary = "Showed nothing" },
    };
    if (req.mode == .draw) {
        const what = if (req.chart != null) "a chart" else "a diagram";
        const text = try std.fmt.allocPrint(a, "Drew {s} for the person{s}.", .{ what, if (req.title.len > 0) try std.fmt.allocPrint(a, " ({s})", .{req.title}) else "" });
        return .{ .text = text, .summary = try std.fmt.allocPrint(a, "Drew {s}", .{what}), .preview = text };
    }
    const done = switch (try resolveAll(c, a, req.items)) {
        .ok => |d| d,
        .no => |why| return bad(why),
    };
    const list = try show_core.shownText(a, req.mode, try entries(a, done));
    const pics = try picsOf(a, done);
    if (req.mode != .choose) {
        const sum = try std.fmt.allocPrint(a, "{s} {d} picture{s}", .{ if (req.mode == .compare) "Compared" else "Showed", done.len, if (done.len == 1) "" else "s" });
        return .{ .text = list, .summary = sum, .preview = list, .pics = pics };
    }
    // choose: ask_user's panel, the pictures above it where the terminal draws them
    const ask = sink.questions orelse return .{ .ok = false, .text = "show choose: nobody is here to choose. Decide yourself and say which picture you took.", .summary = "Asked nothing", .preview = req.question, .pics = pics };
    var drew = false;
    if (sink.pictures) |f| if (pics.len > 0) {
        f(sink.ctx, pics) catch {};
        drew = true;
    };
    var choices: std.ArrayList(panel.Choice) = .empty;
    for (done) |r| try choices.append(a, .{ .label = r.item.label, .note = r.item.caption });
    const qs = [_]panel.Question{.{ .text = req.question, .head = "Show", .choices = choices.items }};
    const got = try ask(sink.ctx, a, &qs) orelse {
        const text = try std.fmt.allocPrint(a, "{s}\nThe person closed the question without choosing. Go on with the picture you think best and say which it was, or stop if you cannot.", .{list});
        return .{ .text = text, .summary = "Asked, no choice", .preview = req.question, .pics = if (drew) &.{} else pics };
    };
    const picked = try choseText(a, req.question, done, got[0]);
    return .{ .text = picked.text, .summary = picked.summary, .preview = try std.fmt.allocPrint(a, "{s}\nChosen: {s}", .{ req.question, got[0] }), .pics = if (drew) &.{} else pics };
}

test "show in the terminal: the list and the choice carry their number and label" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const done = [_]Resolved{
        .{ .item = .{ .path = "a.png", .label = "Red door" }, .source = "a.png", .name = "Red door" },
        .{ .item = .{ .path = "b.png", .label = "Blue door" }, .source = "b.png", .name = "Blue door" },
    };
    const got = try choseText(a, "Which door?", &done, "Blue door");
    try std.testing.expectEqualStrings("You asked \"Which door?\". The person chose: 2. Blue door (b.png)", got.text);
    try std.testing.expectEqualStrings("Chose 2. Blue door", got.summary);
    const by_num = try choseText(a, "Which door?", &done, "1");
    try std.testing.expect(std.mem.indexOf(u8, by_num.text, "chose: 1. Red door") != null);
    const typed = try choseText(a, "Which door?", &done, "neither, the green one");
    try std.testing.expect(std.mem.indexOf(u8, typed.text, "answered instead of choosing") != null);
    const list = try show_core.shownText(a, .compare, try entries(a, &done));
    try std.testing.expectEqualStrings("Shown side by side to the person:\n1. Red door (a.png)\n2. Blue door (b.png)", list);
}

test "show in the terminal: a web address nobody fetched is refused before any download" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Coder = .{ .project = undefined };
    const got = webSeen(&c, a, "https://x.example/never-fetched.png");
    try std.testing.expect(got == null);
}
