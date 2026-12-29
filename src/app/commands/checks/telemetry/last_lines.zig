//! The last lines the program wrote, kept for a report.
const std = @import("std");
const telemetry_zig = @import("../telemetry.zig");
const keep_lines = telemetry_zig.keep_lines;
const keep_bytes = telemetry_zig.keep_bytes;

var ring_spin: std.atomic.Value(bool) = .init(false);

var ring: [keep_lines][1024]u8 = undefined;

var ring_len: [keep_lines]u16 = @splat(0);

pub var ring_pos: usize = 0;

pub var ring_count: usize = 0;

var ring_cur: [1024]u8 = undefined;

pub var ring_cur_len: usize = 0;

pub var ring_cut = false; // ring_cur outgrew its slot: the rest of the line is dropped

const cut_mark = "[cut]";

pub fn ringFeed(bytes: []const u8) void {
    // The ring feeds from stderr writes on any thread; a spinlock (no io needed) is
    // enough: the critical section is a few hundred bytes of copying.
    while (ring_spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer ring_spin.store(false, .release);
    ringFeedLocked(bytes);
}

fn ringFeedLocked(bytes: []const u8) void {
    for (bytes) |b| {
        if (b == '\n') {
            ringPush(ring_cur[0..ring_cur_len]);
            ring_cur_len = 0;
            ring_cut = false;
        } else if (ring_cut) {
            continue;
        } else if (ring_cur_len < ring_cur.len) {
            ring_cur[ring_cur_len] = b;
            ring_cur_len += 1;
        } else cutLong();
    }
}

/// A line longer than its slot keeps its start, up to the last blank before any path: scrub()
/// must never get half a path or name, and a home folder's name may hold a blank.
fn cutLong() void {
    const room = ring_cur[0 .. ring_cur.len - cut_mark.len];
    const path = std.mem.indexOfAny(u8, room, "/\\") orelse room.len;
    const keep = if (std.mem.lastIndexOfAny(u8, room[0..path], " \t")) |i| i + 1 else 0;
    @memcpy(ring_cur[keep..][0..cut_mark.len], cut_mark);
    ring_cur_len = keep + cut_mark.len;
    ring_cut = true;
}

fn ringPush(line: []const u8) void {
    // (a long line arrives already cut: only its start is kept, by cutLong)
    @memcpy(ring[ring_pos][0..line.len], line);
    ring_len[ring_pos] = @intCast(line.len);
    ring_pos = (ring_pos + 1) % keep_lines;
    ring_count = @min(ring_count + 1, keep_lines);
}

/// Up to `keep_lines` last lines, oldest first, joined with '\n'.
pub fn ringText(alloc: std.mem.Allocator) ![]u8 {
    while (ring_spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer ring_spin.store(false, .release);
    return ringTextLocked(alloc);
}

fn ringTextLocked(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var total: usize = ring_cur_len;
    var i: usize = 0;
    while (i < ring_count) : (i += 1) total += ring_len[i] + 1;
    if (total > keep_bytes) {
        // keep the tail: it holds the error's context
        const start = (ring_pos + keep_lines - ring_count) % keep_lines;
        var lines: [keep_lines][]const u8 = undefined;
        var kept: usize = 0;
        var used: usize = 0;
        i = ring_count;
        while (i > 0) {
            i -= 1;
            const l = ring[(start + i) % keep_lines][0..ring_len[(start + i) % keep_lines]];
            if (used + l.len + 1 > keep_bytes and kept > 0) break;
            lines[kept] = l;
            kept += 1;
            used += l.len + 1;
        }
        var j = kept;
        while (j > 0) {
            j -= 1;
            try out.appendSlice(alloc, lines[j]);
            try out.append(alloc, '\n');
        }
        if (ring_cur_len > 0 and used + ring_cur_len + 1 <= keep_bytes) {
            try out.appendSlice(alloc, ring_cur[0..ring_cur_len]);
            try out.append(alloc, '\n');
        }
        return out.toOwnedSlice(alloc);
    }
    const start = (ring_pos + keep_lines - ring_count) % keep_lines;
    i = 0;
    while (i < ring_count) : (i += 1) {
        try out.appendSlice(alloc, ring[(start + i) % keep_lines][0..ring_len[(start + i) % keep_lines]]);
        try out.append(alloc, '\n');
    }
    if (ring_cur_len > 0) {
        try out.appendSlice(alloc, ring_cur[0..ring_cur_len]);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// A Writer that forwards everything it receives to `next` (after feeding the ring)
/// and to nobody else. It has its OWN buffer: `next`'s buffered bytes are fed by the
/// final flush, in order, so nothing is ever reordered or duplicated.
pub const Tee = struct {
    w: std.Io.Writer,
    next: *std.Io.Writer,

    fn drainNext(next: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        return next.vtable.drain(next, data, splat);
    }

    fn drain(tw: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Tee = @fieldParentPtr("w", tw);
        const next = self.next;
        // 1) flush our own buffered bytes into next (its drain includes its buffer)
        if (tw.end > 0) {
            const n1 = try drainNext(next, &.{tw.buffered()}, 1);
            if (n1 < tw.end) return error.WriteFailed; // partial: caller keeps its bytes verbatim
            ringFeed(tw.buffered());
            _ = tw.consumeAll();
        }
        // 2) forward the new data (next drains its buffer first, then data). A zero
        //    return means "nothing taken" (next wants a flush/retry): report 0 so the
        //    caller buffers the bytes instead of losing them.
        const n2 = try drainNext(next, data, splat);
        if (n2 == 0) return 0;
        var left = n2;
        for (data) |d| {
            if (left == 0) break;
            const t = @min(d.len, left);
            ringFeed(d[0..t]);
            left -= t;
        }
        if (splat > 1 and left > 0 and data.len > 0) {
            const last = data[data.len - 1];
            var rep: usize = 0;
            while (rep + 1 < splat and left > 0) : (rep += 1) {
                const t = @min(last.len, left);
                ringFeed(last[0..t]);
                left -= t;
            }
        }
        return n2;
    }

    pub fn init(target: *std.Io.Writer, buffer: []u8) Tee {
        return .{ .w = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .next = target };
    }
};

/// A Writer that forwards to `next` WITHOUT feeding the ring: for output that can
/// carry user content (a rejected flag/command name, a model path, a server's error
/// text). Callers keep their own buffer, like Tee's. Over a Tee (main's stderr, as
/// badFlag gets it) it writes to the Tee's own target, after flushing the Tee so
/// earlier lines stay first: wrapping the Tee itself would feed the ring anyway.
pub const Unmirrored = struct {
    w: std.Io.Writer,
    next: *std.Io.Writer,
    tee: ?*std.Io.Writer = null,

    // Through `next`'s public write API, not its vtable: a fixed/allocating target
    // buffers via writeAll (Tee's drainNext is only safe on main's file writer).
    fn forward(self: *Unmirrored, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.tee) |t| try t.flush();
        try self.next.writeAll(bytes);
    }

    fn drain(uw: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Unmirrored = @fieldParentPtr("w", uw);
        if (uw.end > 0) {
            try self.forward(uw.buffered());
            _ = uw.consumeAll();
        }
        if (data.len == 0) return 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.forward(d);
            total += d.len;
        }
        for (0..splat) |_| {
            try self.forward(data[data.len - 1]);
            total += data[data.len - 1].len;
        }
        return total;
    }

    pub fn flush(uw: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Unmirrored = @fieldParentPtr("w", uw);
        if (self.tee) |t| try t.flush();
        if (uw.end > 0) {
            try self.next.writeAll(uw.buffered());
            _ = uw.consumeAll();
        }
        try self.next.flush();
    }

    pub fn init(target: *std.Io.Writer, buffer: []u8) Unmirrored {
        const w: std.Io.Writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = buffer };
        if (target.vtable.drain == &Tee.drain) {
            const t: *Tee = @fieldParentPtr("w", target);
            return .{ .w = w, .next = t.next, .tee = target };
        }
        return .{ .w = w, .next = target };
    }
};

/// `out` with the ring bypassed (wraps a target already chained into the Tee).
pub fn unmirrored(out: *std.Io.Writer, buffer: []u8) Unmirrored {
    return Unmirrored.init(out, buffer);
}
