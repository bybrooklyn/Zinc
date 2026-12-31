//! A tool call shown while the model writes it (docs/29): `tool_writing` events for the web
//! chat. A picture only: it runs nothing, and what the call is stays tool_call.zig's to say,
//! once the call is whole. It reads the decoder's buffer, which only grows, so a token, a tag
//! or a character cut anywhere waits for the rest.
const std = @import("std");
const loop = @import("../agent_tools/loop.zig");
const tool = @import("../agent_tools/tool.zig");
const tool_call = @import("api/formats/tool_call.zig");
const approvals = @import("../agent_tools/permissions/approvals.zig");
const libc = @import("../operating_systems/pc.zig").c;
const Allocator = std.mem.Allocator;

/// A long value is sent at most this often.
pub const every_ms = 50;
const close = "</parameter>";
const open = "<parameter=";
const ws = " \t\r\n";

pub const Writing = struct {
    a: Allocator,
    sink: loop.Sink,
    reg: *const tool.Registry,
    clock: *const fn () u64 = nowMs,
    /// Content parts written before this step (docs/29).
    after: usize = 0,
    id: []const u8 = "", // set once the tool is named
    at: enum { name, seek, value, off } = .name,
    pos: usize = 0, // where the next parameter is looked for
    key: []const u8 = "",
    value: usize = 0, // right after the parameter's `>`
    sent: usize = 0, // the value is sent up to here
    looked: usize = 0, // no end of the value before this
    last: u64 = 0,

    /// What is written of the call so far (the decoder's buffer).
    pub fn feed(w: *Writing, raw: []const u8) !void {
        try w.read(std.mem.trimStart(u8, raw, ws), false);
    }

    /// The call is whole: the rest of it goes out. Its id, "" when it was never announced.
    pub fn done(w: *Writing, raw: []const u8) ![]const u8 {
        try w.read(std.mem.trimStart(u8, raw, ws), true);
        const id = w.id;
        w.reset();
        return id;
    }

    /// The call that was being written will not be one.
    pub fn drop(w: *Writing, reason: []const u8) !void {
        if (w.id.len > 0) try sendDrop(w.a, w.sink, w.id, reason);
        w.reset();
    }

    fn reset(w: *Writing) void {
        w.* = .{ .a = w.a, .sink = w.sink, .reg = w.reg, .clock = w.clock, .after = w.after };
    }

    fn read(w: *Writing, body: []const u8, whole: bool) !void {
        while (true) switch (w.at) {
            .off => return,
            .name => {
                if (body.len == 0) return;
                if (body[0] == '{') break; // the JSON form: shown when it starts
                const tag = "<function=";
                const from = (std.mem.indexOf(u8, body, tag) orelse return) + tag.len;
                const end = std.mem.indexOfAnyPos(u8, body, from, ">\n<") orelse if (whole) body.len else return;
                const name = std.mem.trim(u8, body[from..end], ws);
                if (w.reg.find(name) == null) break;
                var idb: [approvals.id_len]u8 = undefined;
                w.id = try w.a.dupe(u8, approvals.nextId(&idb));
                try w.send(.{ .type = "tool_writing", .id = w.id, .name = name, .after = w.after });
                w.pos = end + @intFromBool(end < body.len and body[end] == '>');
                w.at = .seek;
            },
            .seek => {
                const rest = body[w.pos..];
                const p = tool_call.paramStart(rest, 0) orelse return;
                if (std.mem.indexOf(u8, rest, "</function>")) |f| if (f < p) break;
                const gt = std.mem.indexOfScalarPos(u8, rest, p + open.len, '>') orelse return;
                w.key = try clean(w.a, std.mem.trim(u8, rest[p + open.len .. gt], ws));
                w.value = w.pos + gt + 1;
                w.sent = w.value;
                w.looked = w.value;
                w.at = .value;
            },
            .value => if (!try w.more(body, whole)) return,
        };
        w.at = .off;
    }

    /// Where the value's text begins: after the one newline the format puts there.
    fn begins(w: *const Writing, body: []const u8) usize {
        if (std.mem.startsWith(u8, body[w.value..], "\r\n")) return w.value + 2;
        return w.value + @intFromBool(std.mem.startsWith(u8, body[w.value..], "\n"));
    }

    const End = union(enum) {
        /// The `<` of the tag that ends the value.
        at: usize,
        /// Not ended: what may still turn out to be its end starts here.
        open: usize,
    };

    /// As tool_call.paramEnd reads it, on a value that is still growing: the end is a
    /// `</parameter>` on its own line, or one that the next parameter or the end follows.
    fn find(w: *Writing, body: []const u8) End {
        const anchored: ?usize = if (std.mem.indexOfPos(u8, body, w.looked, "\n" ++ close)) |i| i + 1 else null;
        var from = w.looked;
        while (std.mem.indexOfPos(u8, body, from, close)) |bare| : (from = bare + 1) {
            if (anchored) |x| if (x <= bare) return .{ .at = x };
            const after = std.mem.trimStart(u8, body[bare + close.len ..], ws);
            if (std.mem.startsWith(u8, after, open) or std.mem.startsWith(u8, after, "</function>")) return .{ .at = bare };
            if (std.mem.startsWith(u8, open, after) or std.mem.startsWith(u8, "</function>", after)) return .{ .open = bare };
        }
        // a tail that could be the start of the closing tag
        var n = @min(close.len - 1, body.len - w.value);
        while (n > 0 and !std.mem.endsWith(u8, body, close[0..n])) n -= 1;
        return .{ .open = body.len - n };
    }

    /// Send what is new of the value. True: it ended, the next one may follow.
    fn more(w: *Writing, body: []const u8, whole: bool) !bool {
        if (!whole and body.len < w.value + 2) return false; // the first newline may not be whole
        const short = for ([_][]const u8{ "path", "language", "description" }) |s| {
            if (std.mem.eql(u8, w.key, s)) break true;
        } else false;
        const start = w.begins(body);
        var end = w.find(body);
        if (whole) if (tool_call.paramEnd(body[w.value..])) |e| {
            end = .{ .at = w.value + e };
        };
        const to = switch (end) {
            .at => |x| x,
            .open => |x| x,
        };
        // the newline before the closing tag is the format's
        var upto = @max(start, to);
        if (upto > start and body[upto - 1] == '\n') upto -= 1;
        if (upto > start and body[upto - 1] == '\r') upto -= 1;
        if (end == .open) {
            upto = start + wholeChars(body[start..upto]);
            w.looked = @max(w.value, to -| 1);
            if (short or w.clock() -| w.last < every_ms) return false;
            try w.delta(body, start, upto);
            return false;
        }
        try w.delta(body, start, upto);
        w.pos = to + close.len;
        w.at = .seek;
        return true;
    }

    fn delta(w: *Writing, body: []const u8, start: usize, upto: usize) !void {
        const from = @max(start, w.sent);
        if (upto <= from) return;
        try w.send(.{ .type = "tool_writing", .id = w.id, .field = w.key, .delta = try clean(w.a, body[from..upto]), .after = w.after });
        w.sent = upto;
        w.last = w.clock();
    }

    fn send(w: *Writing, value: anytype) !void {
        try w.sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(w.a, value, .{}) });
    }
};

pub fn sendDrop(a: Allocator, sink: loop.Sink, id: []const u8, reason: []const u8) !void {
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_drop", .id = id, .reason = reason }, .{}) });
}

/// The bytes of `s` that do not end inside a character.
pub fn wholeChars(s: []const u8) usize {
    var i = s.len;
    while (i > 0 and s.len - i < 3 and s[i - 1] & 0xc0 == 0x80) i -= 1;
    if (i == 0) return s.len;
    const n = std.unicode.utf8ByteSequenceLength(s[i - 1]) catch return s.len;
    return if (n > s.len - (i - 1)) i - 1 else s.len;
}

/// Valid UTF-8 for a JSON string (else Stringify writes an array of numbers).
pub fn clean(a: Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(s)});
}

fn nowMs() u64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

test {
    _ = @import("live_call_test.zig");
}
