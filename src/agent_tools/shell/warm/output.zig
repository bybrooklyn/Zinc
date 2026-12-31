//! What a command prints, passed on as it comes.
const std = @import("std");
const warm = @import("../warm.zig");
pub const Emit = warm.Emit;
pub const Result = warm.Result;

pub const ExecOut = struct {
    result: Result,
    died: bool,
    /// Died before a single byte of output: a dead pipe, not the command's fault.
    /// run() retries once on a fresh shell.
    died_before_output: bool = false,
    /// Stdout bytes already handed to `emit` by this attempt.
    emitted: usize = 0,
};

/// Live stdout for streamed prefill: forwards chunks under `cap`, holding back
/// a tail that could be the start of the end marker (a marker straddling
/// reads) plus the marker's leading separator newline. `finish` drops the
/// marker line itself. Past the cap nothing is emitted, but scanning goes on.
pub const Emitter = struct {
    emit: ?Emit,
    cap: usize,
    marker: []const u8,
    fed: usize = 0, // bytes handed to emit
    buf: std.ArrayList(u8) = .empty, // held back, not yet emitted
    marked: bool = false, // the end marker was seen (and dropped)
    dead: bool = false, // a push failed: stop emitting (never a partial chunk)
    full: bool = false, // the cap was reached: nothing more is emitted or held

    pub fn deinit(e: *Emitter, a: std.mem.Allocator) void {
        e.buf.deinit(a);
    }

    fn take(e: *Emitter, n: usize) void {
        if (n == 0) return;
        const k = @min(n, e.buf.items.len);
        std.mem.copyForwards(u8, e.buf.items[0 .. e.buf.items.len - k], e.buf.items[k..]);
        e.buf.shrinkRetainingCapacity(e.buf.items.len - k);
    }

    /// `chunk` is fresh stdout (already counted in `out`); emit what is safe:
    /// everything but a tail that could be a marker straddling reads, and
    /// nothing from the marker on.
    pub fn push(e: *Emitter, a: std.mem.Allocator, chunk: []const u8) void {
        if (e.emit == null or e.cap == 0 or e.marked or e.dead or e.full or e.fed >= e.cap) return;
        // a dropped chunk would make the emitted text a hole in the result:
        // latch emission off instead (finish()'s prefix check then refuses)
        e.buf.appendSlice(a, chunk) catch {
            e.dead = true;
            e.buf.clearRetainingCapacity();
            return;
        };
        // hold back only a tail that is itself a prefix of the marker (it may
        // straddle reads); a short burst smaller than the marker still streams
        var hold: usize = 0;
        var h: usize = @min(e.buf.items.len, e.marker.len - 1);
        while (h > 0) : (h -= 1) {
            if (std.mem.eql(u8, e.buf.items[e.buf.items.len - h ..], e.marker[0..h])) {
                hold = h;
                break;
            }
        }
        // the separator newline before the marker is ours, not the command's:
        // hold one trailing newline too, so it never streams; finish puts it
        // back when no marker follows (the usual case). With a marker prefix
        // held, the newline before that prefix is the separator candidate:
        // hold it as well, or it streams before the marker completes.
        if (e.buf.items.len > hold and e.buf.items[e.buf.items.len - hold - 1] == '\n') hold += 1;
        var safe = e.buf.items.len - hold;
        if (std.mem.indexOf(u8, e.buf.items, e.marker)) |at| {
            // the marker line is preceded by our separator newline: only drop
            // it when it sits right before the marker (the held prefix check
            // above already kept a straddling marker's start out)
            safe = at;
            if (safe > 0 and e.buf.items[safe - 1] == '\n') safe -= 1; // our separator
            e.marked = true;
        }
        // cut like tool.capBytes: never inside a UTF-8 sequence, so the
        // streamed text stays a prefix of the shown (clipped) text
        const room = e.cap - e.fed;
        var cand = @min(safe, room);
        while (cand > 0 and cand < e.buf.items.len and (e.buf.items[cand] & 0xC0) == 0x80) cand -= 1;
        const n = cand;
        if (n > 0) e.emit.?.put(e.buf.items[0..n]);
        e.fed += n;
        // the cap binds (room <= safe): nothing past it can stream, even when a
        // sequence straddling it cut n short; stop, or buf keeps (and rescans)
        // every later chunk for the rest of the run
        if (room <= safe) e.full = true;
        if (e.marked or e.full or e.fed >= e.cap) {
            e.buf.clearRetainingCapacity();
        } else {
            e.take(n);
        }
    }

    /// End of stream: `final` is the result's stdout. Emits the held tail
    /// (nothing when the marker was seen: push stopped before it, and the
    /// separator is ours), so emit sees exactly the stdout, capped.
    pub fn finish(e: *Emitter, final: []const u8) void {
        if (e.emit == null or e.cap == 0 or e.marked or e.dead) return;
        const room = e.cap -| e.fed;
        if (room == 0) return;
        // cap on a UTF-8 boundary, as in push (never inside a sequence)
        var held_n = @min(e.buf.items.len, room);
        while (held_n > 0 and held_n < e.buf.items.len and (e.buf.items[held_n] & 0xC0) == 0x80) held_n -= 1;
        const held = e.buf.items[0..held_n];
        if (held.len == 0) return;
        if (final.len >= held.len and std.mem.eql(u8, final[final.len - held.len ..], held)) {
            e.emit.?.put(held);
            e.fed += held.len;
        }
    }
};

pub fn owned(a: std.mem.Allocator, items: []const u8) []u8 {
    return a.dupe(u8, items) catch @constCast(&[_]u8{});
}
