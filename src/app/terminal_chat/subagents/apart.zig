//! Several subagents have one Coder, one Project, one account for /undo. Their calls take turns with
//! those, under a lock (subagent.zig). But a call mostly waits: for a command, a page, the user's answer. For so
//! long it stands aside (Sink.apart), and the others work. Here is what is a call's own in the Coder: it is
//! taken out as it goes and put back as it returns.
const std = @import("std");
const Coder = @import("../coding/coder.zig").Coder;
const ground = @import("../permissions/ground.zig");
const Sink = @import("../turn.zig").Sink;

pub const Own = struct {
    sink: ?Sink,
    waited: i96,
    rest: @FieldType(Coder, "rest"),
    root: @FieldType(Coder, "root"),
    by_plugin: bool,
    failed: bool, // (quiet.zig)
    second: bool,
    spot: ?[]const u8 = null,
    room: ?*ground.Room = null, // the project below that the call works in

    /// The Coder is as between two calls afterwards.
    pub fn out(k: *Coder) Own {
        var o: Own = .{ .sink = k.sink, .waited = k.waited, .rest = k.rest, .root = k.root, .by_plugin = k.by_plugin, .failed = k.quiet.failed, .second = k.quiet.second };
        k.sink = null; // (between calls: nobody's sink stands there for the next call to restore)
        k.root = null;
        k.by_plugin = false;
        k.quiet.failed = false;
        k.quiet.second = false;
        const g = k.ground orelse return o;
        o.room = g.stepOut(k);
        o.spot = g.spot;
        g.spot = null;
        return o;
    }

    pub fn back(o: *const Own, k: *Coder) void {
        if (k.ground) |g| {
            if (o.room) |r| g.stepIn(k, r);
            g.spot = o.spot;
        }
        k.sink = o.sink;
        k.waited = o.waited;
        k.rest = o.rest;
        k.root = o.root;
        k.by_plugin = o.by_plugin;
        k.quiet.failed = o.failed;
        k.quiet.second = o.second;
    }
};

/// The call waits (`out`), or goes on.
pub fn wait(sink: Sink, out_: bool) void {
    if (sink.apart) |f| f(sink.ctx, out_);
}

pub fn nap(k: *Coder, sink: Sink, ms: u32) void {
    const io = k.project.io; // (the project can be another one meanwhile)
    wait(sink, true);
    std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
    wait(sink, false);
}

/// A command that may write waits for the one before it in the same project (shell). `no`: the user broke in.
pub fn turn(k: *Coder, sink: Sink) enum { at_once, waited, no } {
    if (!k.project.writing) return .at_once;
    if (sink.tool_start) |f| f(sink.ctx, "Waiting for another subagent's command") catch {};
    k.project.turn_wait += 1; // (the chat waits for these too, subagent.zig `waitSome`)
    defer k.project.turn_wait -= 1;
    while (k.project.writing) {
        nap(k, sink, 20);
        if (sink.stop(sink.ctx)) return .no;
    }
    return .waited;
}
