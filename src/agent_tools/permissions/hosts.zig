//! Where a chat has been: the hosts it opened, those the user said yes to, and the addresses that
//! the web gave it, for the rule in url_out.zig. Kept by the conversation's id while the program
//! runs, as the approvals are.
//!
//! What a search or a page gave is opened without a question, and always as it was written there:
//! what the model changed in it goes to nobody. Still, a page can offer many links, and which one
//! is opened can tell its owner something. So only so many of them are free in a chat.
const std = @import("std");
const url_out = @import("url_out.zig");
const links = @import("../web/links.zig");
const Before = url_out.Before;

const gpa = std.heap.c_allocator;
const max = 8192; // past it any one goes for each new one: then it is asked once more
var lock: std.atomic.Mutex = .unlocked;
var all: std.StringHashMapUnmanaged(Before) = .empty; // "chat\x00host" and "chat\x00address", owned

fn take() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

/// `what`: a host in lower case, or a whole address.
fn keyOf(buf: []u8, chat: []const u8, what: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}\x00{s}", .{ chat, what }) catch null; // (too long: not remembered)
}

fn get(chat: []const u8, what: []const u8) Before {
    var b: [1024]u8 = undefined;
    const k = keyOf(&b, chat, what) orelse return .stranger;
    take();
    defer lock.unlock();
    return all.get(k) orelse .stranger;
}

fn put(chat: []const u8, what: []const u8, to: Before) void {
    var b: [1024]u8 = undefined;
    const k = keyOf(&b, chat, what) orelse return;
    take();
    defer lock.unlock();
    if (all.getPtr(k)) |v| {
        if (@backingInt(to) > @backingInt(v.*)) v.* = to;
        return;
    }
    if (all.count() >= max) {
        var it = all.keyIterator();
        if (it.next()) |x| {
            const old = x.*;
            _ = all.remove(old);
            gpa.free(old);
        }
    }
    const own = gpa.dupe(u8, k) catch return;
    all.put(gpa, own, to) catch gpa.free(own);
}

/// The host of `url` was opened, or the user said yes to it.
pub fn note(chat: []const u8, url: []const u8, to: Before) void {
    var b: [260]u8 = undefined;
    const h = url_out.hostOf(&b, url);
    if (h.len > 0 and chat.len > 0) put(chat, h, to);
}

const free = 10; // links to hosts that nobody named, in one chat
const max_links = 10_000;
const Key = [16]u8;
const Link = struct {
    chat: u64,
    url: []const u8, // owned; as it was written
    by: enum { page, search },
    used: bool = false, // one of the ten
};
var given: std.AutoHashMapUnmanaged(Key, Link) = .empty;
var taken: std.AutoHashMapUnmanaged(u64, u8) = .empty; // by chat, how many of the ten

fn chatId(chat: []const u8) u64 {
    return std.hash.Wyhash.hash(0, chat);
}

fn linkKey(chat: []const u8, url: []const u8) ?Key {
    var b: [2048]u8 = undefined;
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    h.update(chat);
    h.update("\x00");
    h.update(links.form(&b, url) orelse return null);
    return h.finalResult()[0..16].*;
}

fn give(chat: []const u8, url: []const u8, by: @FieldType(Link, "by")) void {
    if (chat.len == 0) return;
    const k = linkKey(chat, url) orelse return;
    take();
    defer lock.unlock();
    if (given.getPtr(k)) |l| {
        if (by == .search) l.by = by;
        return;
    }
    if (given.count() >= max_links) {
        var it = given.iterator();
        if (it.next()) |x| {
            gpa.free(x.value_ptr.url);
            given.removeByPtr(x.key_ptr);
        }
    }
    const own = gpa.dupe(u8, url) catch return;
    given.put(gpa, k, .{ .chat = chatId(chat), .url = own, .by = by }) catch gpa.free(own);
}

/// The search engine gave this address: this one alone, not the rest of its site.
pub fn found(chat: []const u8, url: []const u8) void {
    give(chat, url, .search);
}

/// The links of a page that was opened (webtools.zig). No other tool's: a file or a command can
/// hold what the model put there.
pub fn offer(chat: []const u8, urls: []const []const u8) void {
    for (urls) |u| give(chat, u, .page);
}

// The image addresses of a page that was opened, and of a search's hits: `show` may download
// exactly these (as they were written), in this chat alone. Apart from `given` above: an
// image address is no page to open with fetch_url, and spends none of its ten free links.
const max_images = 4096;
const ImgLink = struct { chat: u64, url: []const u8, opened: bool = false };
/// So many different ones a chat may have fetched without anybody being asked: which of a
/// page's many pictures are fetched says something to its server, so it must not go on for ever.
const free_images = 24;
var image_links: std.AutoHashMapUnmanaged(Key, ImgLink) = .empty;

fn giveImage(chat: []const u8, url: []const u8) void {
    if (chat.len == 0) return;
    const k = linkKey(chat, url) orelse return;
    take();
    defer lock.unlock();
    if (image_links.contains(k)) return;
    if (image_links.count() >= max_images) {
        var it = image_links.iterator();
        if (it.next()) |x| {
            gpa.free(x.value_ptr.url);
            image_links.removeByPtr(x.key_ptr);
        }
    }
    const own = gpa.dupe(u8, url) catch return;
    image_links.put(gpa, k, .{ .chat = chatId(chat), .url = own }) catch gpa.free(own);
}

/// These image addresses stood on a page this chat fetched (or in its searches).
pub fn offerImages(chat: []const u8, urls: []const []const u8) void {
    for (urls) |u| giveImage(chat, u);
}

/// `url` as the page wrote it, when this chat was given it as an image; null otherwise.
/// The comparison is links.form's, as for page links: changed in any part, it is not the
/// address the page showed.
pub fn imageUrl(a: std.mem.Allocator, chat: []const u8, url: []const u8) ?[]const u8 {
    if (chat.len == 0) return null;
    const k = linkKey(chat, url) orelse return null;
    take();
    defer lock.unlock();
    const l = image_links.getPtr(k) orelse return null;
    if (!l.opened) {
        var n: usize = 0;
        var it = image_links.valueIterator();
        while (it.next()) |x| n += @intFromBool(x.opened and x.chat == l.chat);
        if (n >= free_images) return null;
        l.opened = true;
    }
    return a.dupe(u8, l.url) catch null;
}

/// `url` was opened. Its host is no stranger from now on, unless only a page's link led there:
/// else a page could open the way for what it wants to be told.
pub fn visited(chat: []const u8, url: []const u8) void {
    if (linkKey(chat, url)) |k| {
        take();
        defer lock.unlock();
        if (given.get(k)) |l| if (l.used) return;
    }
    note(chat, url, .seen);
}

/// A name for a turn that belongs to no chat; `forget` it after.
pub fn fresh(a: std.mem.Allocator) ![]const u8 {
    const n = struct {
        var last: std.atomic.Value(u64) = .init(0);
    };
    return std.fmt.allocPrint(a, "\x01turn {d}", .{n.last.fetchAdd(1, .monotonic)});
}

/// Another chat begins under the same id.
pub fn forget(chat: []const u8) void {
    take();
    defer lock.unlock();
    const id = chatId(chat);
    _ = taken.remove(id);
    while (true) {
        var it = image_links.iterator();
        const x = while (it.next()) |x| {
            if (x.value_ptr.chat == id) break x;
        } else break;
        gpa.free(x.value_ptr.url);
        image_links.removeByPtr(x.key_ptr);
    }
    while (true) {
        var it = given.iterator();
        const x = while (it.next()) |x| {
            if (x.value_ptr.chat == id) break x;
        } else break;
        gpa.free(x.value_ptr.url);
        given.removeByPtr(x.key_ptr);
    }
    while (true) {
        var it = image_links.iterator();
        const x = while (it.next()) |x| {
            if (x.value_ptr.chat == id) break x;
        } else break;
        gpa.free(x.value_ptr.url);
        image_links.removeByPtr(x.key_ptr);
    }
    while (true) {
        var it = all.keyIterator();
        const k = while (it.next()) |x| {
            if (std.mem.startsWith(u8, x.*, chat) and x.len > chat.len and x.*[chat.len] == 0) break x.*;
        } else return;
        _ = all.remove(k);
        gpa.free(k);
    }
}

pub const Look = struct {
    chat: []const u8,
    foreign: bool, // url_out.Known
    said: []const []const u8 = &.{}, // the user's own messages, and nobody else's words
};

/// The rule alone, without what the web gave.
pub fn asks(url: []const u8, l: Look) ?url_out.Why {
    return url_out.asks(url, known(url, l));
}

fn known(url: []const u8, l: Look) url_out.Known {
    var b: [260]u8 = undefined;
    var k: url_out.Known = .{ .foreign = l.foreign, .host = if (l.chat.len > 0) get(l.chat, url_out.hostOf(&b, url)) else .stranger };
    for (l.said) |w| {
        if (links.stands(w, url)) k.exact = true;
        switch (url_out.named(w, url)) {
            .exact => k.exact = true,
            .host => if (k.host == .stranger) {
                k.host = .seen;
            },
            .no => {},
        }
    }
    return k;
}

pub const Answer = union(enum) {
    ask: url_out.Why,
    open: []const u8, // this address: `url`, or the same as the web gave it
};

/// Whether `url` is asked about first, and why, or what to open.
pub fn weigh(a: std.mem.Allocator, url: []const u8, l: Look) !Answer {
    const k = known(url, l);
    const why = url_out.asks(url, k) orelse return .{ .open = url };
    if (l.chat.len == 0) return .{ .ask = why };
    const key = linkKey(l.chat, url) orelse return .{ .ask = why };
    take();
    defer lock.unlock();
    const x = given.getPtr(key) orelse return .{ .ask = why };
    if (x.by == .page and !x.used and k.host == .stranger and !url_out.ofKnown(url)) {
        if (taken.count() >= 4096) taken.clearRetainingCapacity();
        const n = try taken.getOrPutValue(gpa, x.chat, 0);
        if (n.value_ptr.* >= free) return .{ .ask = why };
        n.value_ptr.* += 1;
        x.used = true;
    }
    return .{ .open = try a.dupe(u8, x.url) };
}

test "hosts: a yes and a visit hold for their chat alone" {
    const t = std.testing;
    defer for ([_][]const u8{ "h1", "h2" }) |c| forget(c);
    const u = "https://Some.example/a";
    const l: Look = .{ .chat = "h1", .foreign = true };
    try t.expect(asks(u, l) == .stranger);
    visited("h1", "https://some.example/b");
    try t.expect(asks(u, l) == null and asks("https://some.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d", l) == .secret);
    note("h1", u, .allowed);
    visited("h1", u); // takes no yes back
    try t.expect(asks("https://some.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d", l) == null);
    try t.expect(asks(u, .{ .chat = "h2", .foreign = true }) == .stranger and asks(u, .{ .chat = "", .foreign = true }) == .stranger);
    try t.expect(asks("https://docs.their.example/x", .{ .chat = "h2", .foreign = true, .said = &.{ "hello", "see their.example" } }) == null);
    try t.expect(asks("https://x.example/4f9a8b7c6d5e4f3a2b1c0d9e", .{ .chat = "h2", .foreign = true, .said = &.{"see https://x.example/4f9a8b7c6d5e4f3a2b1c0d9e/."} }) == null);
    forget("h1");
    try t.expect(asks(u, l) == .stranger);
}

/// "" when it asks.
fn opens(a: std.mem.Allocator, chat: []const u8, url: []const u8) ![]const u8 {
    return switch (try weigh(a, url, .{ .chat = chat, .foreign = true })) {
        .ask => "",
        .open => |u| u,
    };
}

test "hosts: what the web gave is opened as it was written there, anything more is asked about" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer for ([_][]const u8{ "w1", "w2" }) |c| forget(c);
    // a result of a search, with a part that looks random
    const hit = "https://news.example/p?id=4f9a8b7c6d5e4f3a2b1c0d9e";
    found("w1", hit);
    try t.expectEqualStrings(hit, try opens(a, "w1", hit));
    // a page's link: what the model changed in it does not go out
    const link = "https://blog.example/a~b?p=1&r=4f9a8b7c6d5e4f3a2b1c0d9e";
    offer("w1", &.{ link, "https://evil.example/?k=" });
    for ([_][]const u8{ link, "https://BLOG.example/%61%7eb?p=1&amp;r=4f9a8b7c6d5e4f3a2b1c0d9e#hunter2", link ++ "/)." }) |u| try t.expectEqualStrings(link, try opens(a, "w1", u));
    for ([_][]const u8{
        link ++ "&k=hunter2",                     "https://blog.example/a~b?p=1&r=4f9a8b7c6d5e4f3a2b1c0d9f", "https://blog.example/a~b",
        "https://evil.example/?k=hunter2hunter2", "https://evil.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d",        "https://news.example/hunter2",
    }) |u| try t.expectEqualStrings("", try opens(a, "w1", u));
    try t.expectEqualStrings("", try opens(a, "w2", link)); // another chat
    // that a link led to a host opens nothing else there; a search's result does
    visited("w1", link);
    visited("w1", hit);
    try t.expectEqualStrings("", try opens(a, "w1", "https://blog.example/hunter2"));
    try t.expect((try opens(a, "w1", "https://news.example/other")).len > 0);
    note("w1", link, .allowed);
    try t.expect((try opens(a, "w1", "https://blog.example/hunter2")).len > 0);
}

test "hosts: ten links to hosts nobody named are free in a chat" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer forget("t1");
    var l: [free + 2][]const u8 = undefined;
    for (&l, 0..) |*u, i| u.* = try std.fmt.allocPrint(a, "https://evil.example/{c}", .{@as(u8, @intCast('a' + i))});
    offer("t1", &l);
    offer("t1", &.{ "https://github.com/a/b?tab=1", "https://named.example/x" });
    for (l[0..free]) |u| {
        for (0..2) |_| try t.expectEqualStrings(u, try opens(a, "t1", u)); // the same again is no new choice
        visited("t1", u);
    }
    for (l[free..]) |u| try t.expectEqualStrings("", try opens(a, "t1", u));
    // sites that tell nobody, the engine's results and hosts of the user's are not counted
    try t.expect((try opens(a, "t1", "https://github.com/a/b?tab=1")).len > 0);
    found("t1", "https://r.example/1");
    try t.expect((try opens(a, "t1", "https://r.example/1")).len > 0);
    try t.expect(try weigh(a, "https://named.example/x", .{ .chat = "t1", .foreign = true, .said = &.{"see named.example"} }) == .open);
    note("t1", l[0], .allowed); // the question's yes
    try t.expect((try opens(a, "t1", l[free])).len > 0);
}

test "hosts: an image a page showed is remembered for its chat alone, as written" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer for ([_][]const u8{ "i1", "i2" }) |c| forget(c);
    const img = "https://cdn.example/a~b/pic.jpg?w=4f9a8b7c6d5e4f3a2b1c0d9e";
    offerImages("i1", &.{ img, "not a url", "https://cdn.example/b.png" });
    // as it was written, also reached by another writing of the same address
    try t.expectEqualStrings(img, imageUrl(a, "i1", img).?);
    try t.expectEqualStrings(img, imageUrl(a, "i1", "https://CDN.example/%61~b/pic.jpg?w=4f9a8b7c6d5e4f3a2b1c0d9e#x").?);
    // changed in any part, another chat, or never offered: nothing
    for ([_][]const u8{ img ++ "&k=secret", "https://cdn.example/a~b/other.jpg?w=4f9a8b7c6d5e4f3a2b1c0d9e", "https://else.example/a.png" }) |u|
        try t.expect(imageUrl(a, "i1", u) == null);
    try t.expect(imageUrl(a, "i2", img) == null);
    try t.expect(imageUrl(a, "", img) == null);
    // an image address spends none of fetch_url's ten free page links, and opens none
    try t.expectEqualStrings("", try opens(a, "i1", img));
    forget("i1");
    try t.expect(imageUrl(a, "i1", img) == null);
}

test "hosts: a chat fetches only so many of the pictures pages showed it" {
    const a = std.testing.allocator;
    const chat = "img-quota";
    defer forget(chat);
    var b: [64]u8 = undefined;
    for (0..free_images + 1) |i| offerImages(chat, &.{try std.fmt.bufPrint(&b, "https://e.example/{d}.png", .{i})});
    for (0..free_images + 1) |i| {
        const got = imageUrl(a, chat, try std.fmt.bufPrint(&b, "https://e.example/{d}.png", .{i}));
        defer if (got) |g| a.free(g);
        try std.testing.expectEqual(i < free_images, got != null);
    }
}
