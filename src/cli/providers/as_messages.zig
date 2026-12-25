//! Anthropic's Messages.
const std = @import("std");
const Want = @import("want.zig").Want;
const want = @import("want.zig");
const got = @import("got.zig");
const Got = got.Got;
const Allocator = std.mem.Allocator;
const fast = @import("../../sys/json_fast.zig");

pub const path = "/messages";
pub const version = "2026-10-21";
/// Short lines that say what it thinks about while it does. (A summary comes only when the
/// thinking is over with the newest models: a long wait with nothing to see.)
pub const titles = "thinking-display-titles-2026-12-01";
/// How much it has thought so far, about: else that is known only when the reply is whole.
pub const counts = "thinking-token-count-2026-05-13";
pub const betas = titles ++ "," ++ counts ++ "," ++ later;
pub var home: []const u8 = "https://api.anthropic.com/"; // (a test has its own)
var no_titles: std.atomic.Value(bool) = .init(false);

/// A new effort in the middle of a chat, as a message of its own: the cache and the thinking stay.
pub const later = "mid-conversation-output-config-2026-07-01";

/// Whether this model takes that: "claude-opus-5" and what came after it.
pub fn turns(e: *const @import("table.zig").Entry, id: []const u8) bool {
    const v = version_(id) orelse return false;
    return own(e) and (v >= 501 or (v >= 500 and std.mem.startsWith(u8, id, "claude-opus-")));
}

/// The effort it has when nobody says one.
pub fn usual(id: []const u8) []const u8 {
    const v = version_(id) orelse return "high";
    const from: usize = if (std.mem.startsWith(u8, id, "claude-opus-") or std.mem.startsWith(u8, id, "claude-haiku-")) 505 else if (std.mem.startsWith(u8, id, "claude-sonnet-")) 506 else return "high";
    return if (v >= from) "medium" else "high";
}

/// The same where that is Anthropic's own word: "" for a Claude that somebody else passes on.
pub fn default(e: *const @import("table.zig").Entry, id: []const u8) []const u8 {
    return if (own(e) and version_(id) != null) usual(id) else "";
}

/// "claude-opus-5-6" -> 506; "claude-opus-5" -> 500.
fn version_(id: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, id, '-');
    if (!std.mem.eql(u8, it.next().?, "claude")) return null;
    _ = it.next() orelse return null;
    const major = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch 0;
    return if (major < 100) major * 100 + if (minor < 100) minor else 0 else null; // (a date is no version)
}

pub fn its(e: *const @import("table.zig").Entry) bool {
    return std.mem.startsWith(u8, e.url, home);
}

/// Others speak this format too, and may not know what is in a beta.
pub fn own(e: *const @import("table.zig").Entry) bool {
    return its(e) and !no_titles.load(.acquire);
}

/// This account may not use the beta: it goes without from now on. False: that is not what is wrong.
pub fn untitled(e: *const @import("table.zig").Entry, say: []const u8) bool {
    if (e.format != .messages or !own(e)) return false;
    for ([_][]const u8{ "anthropic-beta", "thinking-display-titles", "thinking-token-count", "mid-conversation", "display" }) |w| {
        if (std.ascii.findIgnoreCase(say, w) != null) break;
    } else return false;
    no_titles.store(true, .release);
    return true;
}

pub fn titledAgain() void { // tests
    no_titles.store(false, .release);
}
const usual_max = 32_000; // where the model's own is not known

pub fn send(a: Allocator, w: *std.Io.Writer, x: *const Want) !void {
    const m = x.model;
    try w.writeByte('{');
    try want.field(w, "model", m.id);
    const max = if (m.out > 0) @min(m.out, 128_000) else usual_max;
    try want.field(w, "max_tokens", if (x.max > 0 and !m.adaptive) @min(x.max, max) else max); // (its thinking counts, too: a short answer would be cut in it)
    const keep: []const u8 = if (x.hour and its(x.entry)) "\"cache_control\":{\"type\":\"ephemeral\",\"ttl\":\"1h\"}" else "\"cache_control\":{\"type\":\"ephemeral\"}";
    try w.print("\"stream\":true,{s},", .{keep});
    if (x.level == .off and m.can_off) {
        try w.writeAll("\"thinking\":{\"type\":\"disabled\"},");
    } else if (m.adaptive) {
        try w.print("\"thinking\":{{\"type\":\"adaptive\",\"display\":\"{s}\"}},", .{if (own(x.entry)) "titles" else "summarized"});
        // (with `began` the later changes stand among the messages)
        const e: []const u8 = x.began orelse if (m.effort(x.level)) |e| @tagName(e) else "";
        if (e.len > 0) try w.print("\"output_config\":{{\"effort\":\"{s}\"}},", .{e});
    } else if (m.budget and x.level != .off) {
        const n: usize = switch (x.level) {
            .tokens => |n| n,
            else => 8192,
        };
        try w.print("\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}}},", .{std.math.clamp(n, 1024, max / 2)});
    }
    if (x.tools.len > 0) {
        try w.writeAll("\"tools\":[");
        var it: want.Tools = try .of(a, x.tools);
        var first = true;
        while (it.next()) |t| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeByte('{');
            try want.field(w, "name", t.name);
            try want.field(w, "description", t.about);
            // (else a file comes in one piece when all of it is written: a minute with nothing to see)
            if (its(x.entry)) try w.writeAll("\"eager_input_streaming\":true,");
            try w.writeAll("\"input_schema\":");
            try std.json.Stringify.value(t.schema, .{}, w);
            try w.writeByte('}');
        }
        try w.writeAll("],"); // (no_calls: a tool_choice would cost the cache of the whole chat. Its last message says so)
    }
    if (x.talk.system.len > 0 and its(x.entry)) { // (marked: a new chat and every subagent begin with the same tools and text)
        try w.writeAll("\"system\":[{\"type\":\"text\",\"text\":");
        try fast.string(w, x.talk.system);
        try w.print(",{s}}}],", .{keep});
    } else if (x.talk.system.len > 0) try want.field(w, "system", x.talk.system);
    try w.writeAll("\"messages\":[");
    for (x.talk.items, 0..) |it, i| {
        if (i > 0) try w.writeByte(',');
        switch (it) {
            .user => |u| {
                if (x.began != null and u.effort.len > 0) try w.print("{{\"role\":\"system\",\"content\":[],\"output_config\":{{\"effort\":\"{s}\"}}}},", .{u.effort});
                try w.writeAll("{\"role\":\"user\",\"content\":[");
                for (u.images) |p| {
                    try picture(w, p);
                    try w.writeByte(',');
                }
                try words(w, u.text);
                try w.writeAll("]}");
            },
            .model => |r| {
                try w.writeAll("{\"role\":\"assistant\",\"content\":");
                if (r.proof.len > 2) { // word for word, or its thinking does not count
                    try w.writeAll(r.proof);
                    try w.writeByte('}');
                    continue;
                }
                try w.writeByte('[');
                var n: usize = 0;
                if (std.mem.trim(u8, r.text, " \r\n\t").len > 0) {
                    try words(w, r.text);
                    n += 1;
                }
                for (r.calls) |c| {
                    if (n > 0) try w.writeByte(',');
                    n += 1;
                    try w.writeAll("{\"type\":\"tool_use\",");
                    try want.field(w, "id", c.id);
                    try want.field(w, "name", c.name);
                    try w.print("\"input\":{s}}}", .{c.args}); // an object: prep.zig saw to it
                }
                if (n == 0) try words(w, "(no answer)");
                try w.writeAll("]}");
            },
            .results => |rs| {
                try w.writeAll("{\"role\":\"user\",\"content\":[");
                for (rs, 0..) |r, k| {
                    if (k > 0) try w.writeByte(',');
                    try w.writeAll("{\"type\":\"tool_result\",");
                    try want.field(w, "tool_use_id", r.id);
                    if (r.failed and r.images.len == 0) try w.writeAll("\"is_error\":true,");
                    try w.writeAll("\"content\":[");
                    for (r.images) |p| {
                        try picture(w, p);
                        try w.writeByte(',');
                    }
                    try words(w, r.text);
                    try w.writeAll("]}");
                }
                try w.writeAll("]}");
            },
        }
    }
    try w.writeAll("]}");
}

fn words(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeAll("{\"type\":\"text\",\"text\":");
    try fast.string(w, s);
    try w.writeByte('}');
}

fn picture(w: *std.Io.Writer, p: @import("../chat/convo.zig").Image) !void {
    try w.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"");
    try want.plain(w, p.mime);
    try w.writeAll("\",\"data\":\"");
    try want.plain(w, p.b64);
    try w.writeAll("\"}}");
}

pub const Reader = struct {
    kinds: std.ArrayList(Block) = .empty, // by the index of the content block

    const Block = struct {
        kind: enum { other, text, thinking, sealed, call } = .other,
        part: usize = 0,
        text: std.ArrayList(u8) = .empty,
        sign: std.ArrayList(u8) = .empty,
    };

    pub fn event(r: *Reader, g: *Got, data: []const u8) !bool {
        const o = got.event(g.ev, data) orelse return false;
        const t = got.str(o, "type");
        if (std.mem.eql(u8, t, "message_start")) {
            if (got.obj(o, "message")) |m| if (got.obj(m, "usage")) |u| use(g, u);
        } else if (std.mem.eql(u8, t, "content_block_start")) {
            const c = got.obj(o, "content_block") orelse return false;
            const b = try r.block(g, o) orelse return false;
            const k = got.str(c, "type");
            if (std.mem.eql(u8, k, "tool_use")) {
                b.kind = .call;
                b.part = g.parts.items.len;
                const p = try g.part(b.part);
                p.id = try g.a.dupe(u8, got.str(c, "id"));
                p.name = try g.a.dupe(u8, got.str(c, "name"));
                if (got.obj(c, "input")) |in| if (in.count() > 0) try g.write(p, try std.json.Stringify.valueAlloc(g.ev, std.json.Value{ .object = in }, .{}));
            } else if (std.mem.eql(u8, k, "thinking")) {
                b.kind = .thinking;
                try g.thinks();
                if (g.think.items.len > 0) try g.ponder("\n\n");
                try b.text.appendSlice(g.a, got.str(c, "thinking"));
                try b.sign.appendSlice(g.a, got.str(c, "signature"));
                try g.ponder(got.str(c, "thinking"));
            } else if (std.mem.eql(u8, k, "redacted_thinking")) {
                b.kind = .sealed;
                try g.thinks();
                try b.text.appendSlice(g.a, got.str(c, "data"));
            } else if (std.mem.eql(u8, k, "text")) {
                b.kind = .text;
                try b.text.appendSlice(g.a, got.str(c, "text"));
                try g.say(got.str(c, "text"));
            }
        } else if (std.mem.eql(u8, t, "content_block_delta")) {
            const d = got.obj(o, "delta") orelse return false;
            const b = try r.block(g, o) orelse return false;
            const k = got.str(d, "type");
            if (std.mem.eql(u8, k, "text_delta")) {
                try b.text.appendSlice(g.a, got.str(d, "text"));
                try g.say(got.str(d, "text"));
            }
            if (std.mem.eql(u8, k, "thinking_delta")) {
                try b.text.appendSlice(g.a, got.str(d, "thinking"));
                g.thought += got.int(d, "estimated_tokens") orelse 0;
                try g.ponder(got.str(d, "thinking"));
                g.count();
            }
            if (std.mem.eql(u8, k, "signature_delta")) try b.sign.appendSlice(g.a, got.str(d, "signature"));
            if (std.mem.eql(u8, k, "input_json_delta") and b.kind == .call) try g.write(&g.parts.items[b.part], got.str(d, "partial_json"));
        } else if (std.mem.eql(u8, t, "message_delta")) {
            if (got.obj(o, "usage")) |u| use(g, u);
            const d = got.obj(o, "delta") orelse return false;
            const s = got.str(d, "stop_reason");
            if (std.mem.eql(u8, s, "refusal")) {
                const why = got.obj(d, "stop_details");
                try g.broke(.refused, s, if (why) |w| got.str(w, "category") else "", if (why) |w| got.str(w, "explanation") else "");
            }
            if (s.len > 0) g.end = if (std.mem.eql(u8, s, "max_tokens")) .length else if (std.mem.eql(u8, s, "model_context_window_exceeded")) .full else .stop;
        } else if (std.mem.eql(u8, t, "message_stop")) {
            g.done = true;
            return true;
        } else if (std.mem.eql(u8, t, "error")) {
            try g.wrong(data);
            return true;
        }
        return false;
    }

    fn block(r: *Reader, g: *Got, o: got.Obj) !?*Block {
        const i = got.int(o, "index") orelse return null;
        if (i > 4096) return null;
        while (r.kinds.items.len <= i) try r.kinds.append(g.a, .{});
        return &r.kinds.items[i];
    }

    /// (message_start has what was read, message_delta all or only what was written)
    fn use(g: *Got, u: got.Obj) void {
        const s = &g.use;
        if (got.int(u, "input_tokens")) |n| s.fresh = n;
        if (got.int(u, "cache_read_input_tokens")) |n| s.read = n;
        if (got.int(u, "cache_creation_input_tokens")) |n| s.write = n;
        if (got.obj(u, "cache_creation")) |x| s.hour = got.int(x, "ephemeral_1h_input_tokens") orelse 0;
        if (got.int(u, "output_tokens")) |n| s.out = n;
        if (got.num(u, "cost")) |n| s.cost = n;
    }

    /// A reply with thinking goes back exactly as it came: every block, in its order.
    pub fn finish(r: *Reader, g: *Got) !void {
        for (r.kinds.items) |*b| {
            if (b.kind == .sealed or (b.kind == .thinking and b.sign.items.len > 0)) break;
        } else return;
        const w = &g.proof.writer;
        var n: usize = 0;
        for (r.kinds.items) |*b| {
            if (b.kind == .other or (b.kind == .thinking and b.sign.items.len == 0) or (b.kind == .text and std.mem.trim(u8, b.text.items, " \r\n\t").len == 0)) continue;
            try w.writeByte(if (n == 0) '[' else ',');
            n += 1;
            switch (b.kind) {
                .other => unreachable,
                .text => {
                    try words(w, b.text.items);
                    continue;
                },
                .sealed => {
                    try w.writeAll("{\"type\":\"redacted_thinking\",\"data\":");
                    try fast.string(w, b.text.items);
                },
                .thinking => {
                    try w.writeAll("{\"type\":\"thinking\",");
                    try want.field(w, "thinking", b.text.items);
                    try w.writeAll("\"signature\":");
                    try fast.string(w, b.sign.items);
                },
                .call => {
                    const p = &g.parts.items[b.part];
                    try w.writeAll("{\"type\":\"tool_use\",");
                    try want.field(w, "id", p.id);
                    try want.field(w, "name", p.name);
                    const args = if (got.parse(g.a, p.args.items) != null) p.args.items else "{}";
                    try w.print("\"input\":{s}", .{args});
                },
            }
            try w.writeByte('}');
        }
        if (n > 0) try w.writeByte(']');
    }
};

test {
    _ = @import("formats_test.zig");
}
