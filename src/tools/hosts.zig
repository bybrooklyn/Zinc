//! Where a chat has been: the hosts it opened, those the user said yes to, and the addresses a
//! search gave it, for the rule in url_out.zig. Kept by the conversation's id while the program
//! runs, as the approvals are.
const std = @import("std");
const url_out = @import("url_out.zig");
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

/// The search engine gave this address: this one alone, not the rest of its site.
pub fn found(chat: []const u8, url: []const u8) void {
    if (chat.len > 0) put(chat, url, .allowed);
}

/// Another chat begins under the same id.
pub fn forget(chat: []const u8) void {
    take();
    defer lock.unlock();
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

/// Whether `url` is asked about first, and why.
pub fn asks(url: []const u8, l: Look) ?url_out.Why {
    var b: [260]u8 = undefined;
    var k: url_out.Known = .{ .foreign = l.foreign, .exact = l.chat.len > 0 and get(l.chat, url) == .allowed, .host = if (l.chat.len > 0) get(l.chat, url_out.hostOf(&b, url)) else .stranger };
    for (l.said) |w| switch (url_out.named(w, url)) {
        .exact => k.exact = true,
        .host => if (k.host == .stranger) {
            k.host = .seen;
        },
        .no => {},
    };
    return url_out.asks(url, k);
}

test "hosts: a yes and a visit hold for their chat alone" {
    const t = std.testing;
    defer for ([_][]const u8{ "h1", "h2" }) |c| forget(c);
    const u = "https://Some.example/a";
    const l: Look = .{ .chat = "h1", .foreign = true };
    try t.expect(asks(u, l) == .stranger);
    note("h1", "https://some.example/b", .seen);
    try t.expect(asks(u, l) == null and asks("https://some.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d", l) == .secret);
    note("h1", u, .allowed);
    note("h1", u, .seen); // takes no yes back
    try t.expect(asks("https://some.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d", l) == null);
    try t.expect(asks(u, .{ .chat = "h2", .foreign = true }) == .stranger and asks(u, .{ .chat = "", .foreign = true }) == .stranger);
    // what a search gave: that address as it is, and nothing else there
    const long = "https://news.example/p?id=4f9a8b7c6d5e4f3a2b1c0d9e";
    found("h2", long);
    try t.expect(asks(long, .{ .chat = "h2", .foreign = true }) == null and asks("https://news.example/other", .{ .chat = "h2", .foreign = true }) == .stranger);
    try t.expect(asks("https://news.example/p?id=4f9a8b7c6d5e4f3a2b1c0d9f", .{ .chat = "h2", .foreign = true }) == .secret);
    try t.expect(asks("https://docs.their.example/x", .{ .chat = "h2", .foreign = true, .said = &.{ "hello", "see their.example" } }) == null);
    forget("h1");
    try t.expect(asks(u, l) == .stranger);
}
