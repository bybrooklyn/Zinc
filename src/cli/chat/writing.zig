//! ZINC_CHAT_AHEAD=1 (off by default): while a message is written, Zinc's own server reads it
//! (Remote.typed), so less is left to read after Enter. Nothing on screen changes, and none of
//! it is kept: not the words here, and nothing there on the drive (server/typed.zig).
const std = @import("std");
const cmds = @import("commands.zig");
const attach = @import("attach.zig");
const Composer = @import("loop.zig").Composer;
const cutAtWhitespace = @import("../../server/draft.zig").cutAtWhitespace;

/// Shorter than this is read in no time, and so is what a message grew by.
const least = 200;
const pause_ms = 400;
const never = std.math.maxInt(i32);

pub fn wanted() bool {
    const v = std.c.getenv("ZINC_CHAT_AHEAD") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "1");
}

/// The part of `text` to send, a start of the message it will be; null: nothing is won.
pub fn part(text: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, text, " \t\r\n"); // (as `line` sends it; a space at the end says the word is whole)
    if (t.len < least or t[0] == '/' or t[0] == '!') return null;
    if (cmds.parse(t) != null or cmds.own(t) != null or attach.maybe(t)) return null;
    const cut = cutAtWhitespace(t) orelse return null;
    return if (cut.len < least) null else cut;
}

/// Under the dock's lock, all of it. The box's thread looks; the chat's sends.
pub const Writing = struct {
    on: bool = false,
    due: bool = false, // the chat's thread is to send, or to take back
    line: u64 = 0, // of the line at the last look
    since: i64 = 0, // it stands so since then; 0: it has been dealt with
    len: usize = 0, // of what was sent, and its hash: the words themselves are not kept
    hash: u64 = 0,

    pub fn look(w: *Writing, b: *Composer, now: i64) void {
        if (!w.on) return;
        if (b.busy or b.tidy or b.panel != null or b.waiting.any() or b.eof or b.view != null or b.pasting()) {
            w.line = 0; // (looked at again when all is still)
            w.since = 0;
            return;
        }
        const h = std.hash.Wyhash.hash(1, b.ed.line()) | 1;
        if (h != w.line) {
            w.line = h;
            w.since = now;
            if (w.len > 0 and !w.stands(b)) w.wake(b); // changed before what was sent: at once
        } else if (w.since > 0 and now - w.since >= pause_ms) {
            w.since = 0;
            w.wake(b);
        }
    }

    /// ms until there is something to do.
    pub fn in(w: *const Writing, now: i64) i32 {
        return if (w.since == 0) never else @intCast(std.math.clamp(w.since + pause_ms - now, 0, pause_ms));
    }

    fn wake(w: *Writing, b: *Composer) void {
        w.due = true;
        b.cond.signal(b.c.io);
    }

    /// Whether the line still begins with what was sent.
    fn stands(w: *const Writing, b: *Composer) bool {
        const all = b.ed.full(b.c.gpa) catch return false;
        defer b.c.gpa.free(all);
        const t = std.mem.trim(u8, all, " \t\r\n");
        return t.len >= w.len and std.hash.Wyhash.hash(0, t[0..w.len]) == w.hash;
    }

    /// The message goes, or waits its turn.
    pub fn sent(w: *Writing, b: *Composer) void {
        if (!w.on) return;
        w.* = .{ .on = true };
        if (b.c.eng == .remote) b.c.eng.remote.hushTyped();
    }

    /// The chat's thread, between two messages.
    pub fn send(w: *Writing, b: *Composer) void {
        w.due = false;
        if (b.c.eng != .remote) return;
        const r = b.c.eng.remote;
        if (w.len > 0 and !w.stands(b)) {
            w.len = 0;
            r.hushTyped();
        }
        const all = b.ed.full(b.c.gpa) catch return;
        defer b.c.gpa.free(all);
        const p = part(all) orelse return;
        if (p.len < w.len + least or b.c.attached.items.items.len > 0) return;
        if (!r.mayType()) {
            w.line = 0; // (the start is still being read: looked at again)
            return;
        }
        w.len = p.len;
        w.hash = std.hash.Wyhash.hash(0, p);
        b.dock.unlock(); // the keys go on meanwhile
        defer b.dock.lock();
        r.typed(&b.c.convo, p) catch {};
    }
};

test {
    _ = @import("writing_test.zig");
}
