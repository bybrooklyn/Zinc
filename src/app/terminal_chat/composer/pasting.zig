//! Text and pictures from the clipboard.
const std = @import("std");
pub const term = @import("../screen/term.zig");
pub const keys = @import("../typing/keys.zig");
pub const Waiting = @import("../typing/waiting.zig").Waiting;
const attach = @import("../typing/attach.zig");
const far_clip = @import("../typing/far_clip.zig");
const cmds = @import("../slash_commands/commands.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;

/// Pictures named before the cursor become words in the line (attach.zig): what was
/// pasted from `from` on, or each @path. The files are read without the lock.
pub fn pictures(b: *Composer, from: ?usize) !void {
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const at = @min(from orelse 0, b.ed.cur);
    const s = b.ed.line()[at..b.ed.cur];
    if (!attach.maybe(s)) return;
    const r = blk: {
        b.dock.unlock();
        defer b.dock.lock();
        const caps = b.c.eng.media();
        break :blk try if (from != null) b.c.attached.pasted(ar.allocator(), s, caps) else b.c.attached.mentioned(ar.allocator(), s, caps);
    };
    if (r.text) |t| try b.ed.put(at, t);
    if (r.no) |why| b.say(why);
}

/// Ctrl+V: the picture in the clipboard, or its text.
pub fn clip(b: *Composer) anyerror!void {
    if (b.far and b.clips.on) return b.askClip();
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const got = blk: {
        b.dock.unlock();
        defer b.dock.lock();
        break :blk attach.clipboard(ar.allocator(), b.c.io);
    };
    switch (got) {
        .no => |why| b.say(why),
        .out_of_reach => |why| if (b.clips.on) b.askClip() else b.say(why),
        .text => |t| try b.pasteText(t),
        .picture => |x| try b.pastePicture(ar.allocator(), x),
    }
}

/// The terminal can say what is in the clipboard of the computer the user sits at.
pub fn askClip(b: *Composer) void {
    b.dock.raw(b.clips.look(term.nowMs()));
    b.say("Reading the clipboard");
}

/// What came of it, or of a paste of the terminal's own (far_clip.zig).
pub fn clipped(b: *Composer, got: far_clip.Got) !void {
    switch (got) {
        .nothing => return,
        .send => |s| {
            b.dock.raw(s);
            if (!b.clips.pasted) b.say("Reading the clipboard. Your terminal may ask you first");
            return;
        },
        .no => |why| {
            if (b.clips.on and !b.clips.events) b.dock.raw(far_clip.events_off);
            try b.catchUp(false);
            b.say(why);
        },
        .text => |t| try b.pasteText(t),
        .picture => |x| {
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            b.said_n = 0;
            try b.pastePicture(ar.allocator(), x);
        },
    }
    b.clips.clear();
    try b.catchUp(true);
}

/// The keys that were typed behind a paste. Not `whole`: it did not come, and Enter would send the
/// message without it.
pub fn catchUp(b: *Composer, whole: bool) anyerror!void {
    var l = b.behind;
    b.behind = .empty;
    defer l.deinit(b.c.gpa);
    const was = b.clips.state;
    b.clips.state = .idle; // (they do not wait again)
    for (l.items) |k| if (whole or k != .enter) try b.key(k);
    if (b.clips.state == .idle) b.clips.state = was;
}

pub fn pasteText(b: *Composer, t: []const u8) !void {
    try b.key(.paste_begin);
    var p: keys.Parser = .{}; // (ours can stand in the middle of a sequence)
    for (t, 0..) |x, i| {
        if (x == '\n' and i > 0 and t[i - 1] == '\r') continue; // (one line end of two bytes)
        if ((x >= 0x20 and x != 0x7f) or x == '\n' or x == '\r' or x == '\t') if (p.feed(x)) |k| try b.key(k); // (no byte of it is a command)
    }
    try b.key(.paste_end);
}

pub fn pastePicture(b: *Composer, a: std.mem.Allocator, x: []const u8) !void {
    switch (if (b.c.eng.vision()) try b.c.attached.add(a, "", x, false) else attach.Attached.Added{ .no = attach.blind }) {
        .no => |why| b.say(why),
        .ok => |k| {
            try b.ed.put(b.ed.cur, k.word);
            try b.ed.insert(" ");
        },
    }
}

pub fn push(b: *Composer, x: Waiting.What) !void {
    if (x == .line) b.start.over();
    try b.waiting.push(x);
    // a message entered while a command is waited for slips in with its next result: the wait
    // ends now and the command goes on in the background (the Ctrl+B key, keys.zig), instead of
    // after its minutes. Esc instead stops the work (halt, keys.zig) and the message goes then.
    if (b.busy and x == .line and !x.line.ours and cmds.parse(x.line.shown) == null and cmds.own(x.line.shown) == null) {
        if (b.jobs()) |s| if (s.waits.load(.acquire)) s.key.store(true, .release);
    }
    b.cond.signal(b.c.io);
}
