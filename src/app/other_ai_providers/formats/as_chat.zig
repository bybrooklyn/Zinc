//! OpenAI's chat completions, which nearly everybody speaks, each a little differently.
const std = @import("std");
const Want = @import("want.zig").Want;
const want = @import("want.zig");
const got = @import("got.zig");
const Got = got.Got;
const Image = @import("../../terminal_chat/convo.zig").Image;
const Media = @import("../../terminal_chat/convo.zig").Media;
const convo_zig = @import("../../terminal_chat/convo.zig");
const Allocator = std.mem.Allocator;
const fast = @import("../../../server/api/formats/json_fast.zig");

pub const path = "/chat/completions";

pub fn send(a: Allocator, w: *std.Io.Writer, x: *const Want) !void {
    const claude = x.entry.think == .openrouter and std.mem.indexOf(u8, x.model.id, "anthropic/") != null;
    try w.writeByte('{');
    try want.field(w, "model", x.model.id);
    try w.writeAll("\"stream\":true,\"stream_options\":{\"include_usage\":true},");
    if (x.max > 0) { // (its thinking counts, too)
        const n = if (x.whole or x.model.efforts.len == 0) x.max else x.max + 16384;
        try want.field(w, "max_tokens", if (x.model.out > 0) @min(n, x.model.out) else n);
    }
    try want.sampling(w, x);
    if (x.model.effort(x.level)) |e| switch (x.entry.think) {
        .effort => try want.field(w, "reasoning_effort", @tagName(e)),
        .openrouter => try w.print("\"reasoning\":{{\"effort\":\"{t}\"}},", .{e}),
    } else if (x.level == .off and x.model.can_off and x.entry.think == .openrouter) try w.writeAll("\"reasoning\":{\"enabled\":false},");
    if (x.entry.think == .openrouter) { // Claude's cache has to be asked for; the others do it by themselves
        if (claude) try w.writeAll("\"cache_control\":{\"type\":\"ephemeral\"},");
        if (x.chat.len > 0) try want.field(w, "session_id", x.chat); // one upstream for the chat: its cache is there
    }
    if (x.tools.len > 0) {
        try w.print("\"tools\":{s},", .{x.tools});
        // "none" only where it is known to work: others refuse the whole request (OpenCode Go: only "auto"),
        // and the last message says "no calls" anyway. (Claude: it would cost the cache, as_messages.zig.)
        if (x.no_calls and std.mem.eql(u8, x.entry.id, "openai")) try w.writeAll("\"tool_choice\":\"none\",");
    }
    try w.writeAll("\"messages\":[");
    var first = true;
    if (x.talk.system.len > 0) {
        try w.writeAll("{\"role\":\"system\",");
        try text(w, "content", x.talk.system);
        try w.writeByte('}');
        first = false;
    }
    for (x.talk.items) |*it| {
        if (!first) try w.writeByte(',');
        first = false;
        switch (it.*) {
            .user => |u| try user(w, u.text, u.images, u.videos, u.audios),
            .model => |*m| try reply(a, w, x, m),
            .results => |rs| {
                for (rs, 0..) |r, i| {
                    if (i > 0) try w.writeByte(',');
                    try w.writeAll("{\"role\":\"tool\",");
                    try want.field(w, "tool_call_id", r.id);
                    try text(w, "content", r.text);
                    try w.writeByte('}');
                }
                // a result has no place for a picture here: they follow as the user's
                var n: usize = 0;
                for (rs) |r| n += r.images.len;
                if (n == 0) continue;
                const all = try a.alloc(Image, n);
                n = 0;
                for (rs) |r| for (r.images) |p| {
                    all[n] = p;
                    n += 1;
                };
                try w.writeByte(',');
                try user(w, "[What the tool showed]", all, &.{}, &.{});
            },
        }
    }
    try w.writeAll("]}");
}

fn text(w: *std.Io.Writer, key: []const u8, s: []const u8) !void {
    try w.print("\"{s}\":", .{key});
    try fast.string(w, s);
}

fn user(w: *std.Io.Writer, s: []const u8, images: []const Image, videos: []const Media, audios: []const Media) !void {
    try w.writeAll("{\"role\":\"user\",");
    if (images.len + videos.len + audios.len == 0) try text(w, "content", s) else {
        try w.writeAll("\"content\":[");
        for (images) |p| {
            try w.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":");
            try want.picture(w, p.mime, p.b64);
            try w.writeAll("}},");
        }
        for (videos) |p| {
            try w.writeAll("{\"type\":\"video_url\",\"video_url\":{\"url\":");
            try want.picture(w, p.mime, p.b64);
            try w.writeAll("}},");
        }
        for (audios) |p| {
            const fmt = convo_zig.audioNativeFormat(p.mime) orelse continue;
            try w.writeAll("{\"type\":\"input_audio\",\"input_audio\":{\"data\":\"");
            try want.plain(w, p.b64);
            try w.print("\",\"format\":\"{s}\"}}}},", .{fmt});
        }
        try w.writeAll("{\"type\":\"text\",");
        try text(w, "text", s);
        try w.writeAll("}]");
    }
    try w.writeByte('}');
}

fn reply(a: Allocator, w: *std.Io.Writer, x: *const Want, m: anytype) !void {
    try w.writeAll("{\"role\":\"assistant\",");
    const p = if (m.proof.len > 0) got.parse(a, m.proof) else null;
    const key = if (p) |o| got.str(o, "field") else "";
    if (key.len > 0 and m.think.len > 0) try want.field(w, key, m.think) else if (x.entry.echo and m.calls.len > 0) try w.writeAll("\"reasoning_content\":\" \",");
    if (p) |o| if (o.get("details")) |d| try want.field(w, "reasoning_details", d);
    try text(w, "content", m.text);
    if (m.calls.len > 0) {
        const more = if (p) |o| got.list(o, "calls") else &.{};
        try w.writeAll(",\"tool_calls\":[");
        for (m.calls, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeByte('{');
            try want.field(w, "id", c.id);
            if (i < more.len and more[i] == .object) try want.field(w, "extra_content", more[i]);
            try w.writeAll("\"type\":\"function\",\"function\":{");
            try want.field(w, "name", c.name);
            try text(w, "arguments", c.args);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

/// One chunk.
pub const Reader = struct {
    field: []const u8 = "", // the name its thinking comes under
    details: std.ArrayList(Detail) = .empty,
    at: std.ArrayList(usize) = .empty, // the index it counts a call by -> its place in `parts`

    pub fn event(r: *Reader, g: *Got, data: []const u8) !bool {
        if (std.mem.eql(u8, data, "[DONE]")) {
            g.done = true;
            return true;
        }
        const o = got.event(g.ev, data) orelse return false;
        if (got.obj(o, "usage")) |u| use(g, u);
        if (o.get("error")) |e| if (e != .null) {
            try g.wrong(data);
            return true;
        };
        var end: []const u8 = "";
        for (got.list(o, "choices")) |c| {
            if (c != .object) continue;
            if (c.object.get("error")) |e| if (e != .null) { // OpenRouter, beside what came so far
                try g.wrong(data);
                return true;
            };
            const f = got.str(c.object, "finish_reason");
            if (f.len > 0) {
                g.done = true; // some send no [DONE]
                g.end = if (std.ascii.eqlIgnoreCase(f, "length") or std.mem.eql(u8, f, "model_length") or std.mem.eql(u8, f, "MAX_TOKENS")) .length else .stop;
                end = f;
            }
            const d = got.obj(c.object, "delta") orelse got.obj(c.object, "message") orelse continue;
            for ([_][]const u8{ "reasoning_content", "reasoning" }) |k| {
                const t = got.str(d, k);
                if (t.len == 0) continue;
                if (r.field.len == 0) r.field = k;
                if (std.mem.eql(u8, r.field, k)) try g.ponder(t); // (some send it under both)
            }
            for (got.list(d, "reasoning_details")) |x| if (x == .object) try r.detail(g, x.object);
            if (d.get("content")) |v| switch (v) {
                .string => |s| try g.say(s),
                .array => |l| for (l.items) |x| if (x == .object) { // Mistral
                    const inner = got.list(x.object, "thinking");
                    for (inner) |y| if (y == .object) try g.ponder(got.str(y.object, "text"));
                    if (inner.len == 0) try g.say(got.str(x.object, "text"));
                },
                else => {},
            };
            try g.no.appendSlice(g.a, got.str(d, "refusal"));
            for (got.list(d, "tool_calls")) |x| if (x == .object) try r.call(g, x.object);
        }
        if (@import("../connection/fault.zig").ended(end)) |k| {
            try g.broke(k, end, "", "");
            g.fault.?.from = try g.a.dupe(u8, got.str(o, "provider")); // OpenRouter: who answered
        }
        return false;
    }

    fn call(r: *Reader, g: *Got, o: got.Obj) !void {
        const id = got.str(o, "id");
        const i = got.int(o, "index") orelse if (id.len > 0) r.at.items.len else r.at.items.len -| 1;
        if (i > 255) return;
        while (r.at.items.len <= i) {
            try r.at.append(g.a, g.parts.items.len);
            _ = try g.part(g.parts.items.len);
        }
        const old = &g.parts.items[r.at.items[i]];
        if (id.len > 0 and old.id.len > 0 and !std.mem.eql(u8, id, old.id)) { // another call under the same number
            r.at.items[i] = g.parts.items.len;
            _ = try g.part(g.parts.items.len);
        }
        const p = &g.parts.items[r.at.items[i]];
        if (id.len > 0) p.id = try g.a.dupe(u8, id);
        if (o.get("extra_content")) |e| if (e == .object) {
            p.extra = try got.own(g.a, e);
        };
        const f = got.obj(o, "function") orelse return;
        if (got.str(f, "name").len > 0) p.name = try g.a.dupe(u8, got.str(f, "name"));
        if (f.get("arguments")) |v| switch (v) {
            .string => |s| try g.write(p, s),
            .object => try g.write(p, try std.json.Stringify.valueAlloc(g.ev, v, .{})), // whole, as an object
            else => {},
        };
    }

    /// Sealed thinking in pieces: those of one index and kind are one.
    fn detail(r: *Reader, g: *Got, o: got.Obj) !void {
        const kind = got.str(o, "type");
        const last = if (r.details.items.len > 0) &r.details.items[r.details.items.len - 1] else null;
        const more = last != null and std.mem.eql(u8, got.str(last.?.o, "type"), kind) and got.int(last.?.o, "index") == got.int(o, "index") and !std.mem.endsWith(u8, kind, "encrypted");
        if (!more) try r.details.append(g.a, .{});
        const d = &r.details.items[r.details.items.len - 1];
        for (o.keys(), o.values()) |k, v| {
            if ((std.mem.eql(u8, k, "text") or std.mem.eql(u8, k, "summary")) and v == .string) {
                d.key = if (k[0] == 't') "text" else "summary";
                try d.text.appendSlice(g.a, v.string);
            } else if (v != .null and (!more or !std.mem.eql(u8, k, "type"))) try d.o.put(g.a, try g.a.dupe(u8, k), try got.own(g.a, v));
        }
    }

    const Detail = struct { o: got.Obj = .empty, key: []const u8 = "", text: std.ArrayList(u8) = .empty };

    fn use(g: *Got, u: got.Obj) void {
        const in = got.int(u, "prompt_tokens") orelse 0;
        const d = got.obj(u, "prompt_tokens_details");
        const read = (if (d) |x| got.int(x, "cached_tokens") else null) orelse got.int(u, "prompt_cache_hit_tokens") orelse 0;
        const write = (if (d) |x| got.int(x, "cache_write_tokens") else null) orelse 0;
        const plan_dollars = got.allowance(u);
        g.use = .{ .fresh = in -| (read + write), .read = read, .write = write, .out = got.int(u, "completion_tokens") orelse 0, .thought = if (got.obj(u, "completion_tokens_details")) |x| got.int(x, "reasoning_tokens") else null, .cost = got.num(u, "cost") orelse plan_dollars, .allowance = plan_dollars };
    }

    pub fn finish(r: *Reader, g: *Got) !void {
        var extra = false;
        for (g.parts.items) |p| extra = extra or p.extra != null;
        if (r.field.len == 0 and r.details.items.len == 0 and !extra) return;
        const w = &g.proof.writer;
        try w.writeByte('{');
        if (r.details.items.len > 0) {
            try w.writeAll("\"details\":[");
            for (r.details.items, 0..) |*d, i| {
                if (i > 0) try w.writeByte(',');
                if (d.key.len > 0) try d.o.put(g.a, d.key, .{ .string = d.text.items });
                try std.json.Stringify.value(std.json.Value{ .object = d.o }, .{}, w);
            }
            try w.writeAll("],");
        }
        if (extra) {
            const l = try g.a.alloc(std.json.Value, g.parts.items.len);
            for (l, g.parts.items) |*y, p| y.* = p.extra orelse .null;
            try want.field(w, "calls", l);
        }
        // the sealed form holds the text too
        try text(w, "field", if (r.details.items.len > 0) "" else r.field);
        try w.writeByte('}');
    }
};

test {
    _ = @import("formats_test.zig");
}
