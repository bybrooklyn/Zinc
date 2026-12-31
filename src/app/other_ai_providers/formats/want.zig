//! What is asked of a provider, before its format; and small helpers to write JSON.
const std = @import("std");
const Talk = @import("prep.zig").Talk;
const Model = @import("../models/model.zig").Model;
const Entry = @import("../models/table.zig").Entry;
const SampleParams = @import("../../../engine/text_generation/choosing_words/sampler.zig").SampleParams;
const Level = @import("../../../engine/text_generation/thinking/think_level.zig").Level;
const fast = @import("../../../server/api/formats/json_fast.zig");

pub const Want = struct {
    model: *const Model,
    entry: *const Entry,
    talk: Talk,
    tools: []const u8 = "", // as OpenAI's chat completions have them, a JSON list
    level: Level = .auto,
    began: ?[]const u8 = null, // the effort this chat began with ("": none was said); null: `level` holds for all of it
    max: usize = 0, // the longest answer (0: as long as it likes)
    whole: bool = false, // `max` holds for all that it writes, its thinking too; else that gets room on top
    params: SampleParams = .{},
    seed: ?u64 = null,
    hour: bool = false, // its cache is kept for an hour, where that can be asked for
    no_calls: bool = false, // its last message asks for words alone: where it costs nothing the tools are switched off, too
    search: bool = false, // its own web search in place of Zinc's, where it has one (own_search.zig)
    chat: []const u8 = "", // one name for the whole conversation: its cache is found by it
};

/// `"key":value,`
pub fn field(w: *std.Io.Writer, key: []const u8, v: anytype) !void {
    try w.print("\"{s}\":", .{key});
    if (@TypeOf(v) == []const u8) try fast.string(w, v) else try std.json.Stringify.value(v, .{}, w);
    try w.writeByte(',');
}

/// The sampling the user set themselves; the rest is the provider's own.
pub fn sampling(w: *std.Io.Writer, x: *const Want) !void {
    const p = x.params;
    const S = SampleParams;
    if (p.given & S.given_temperature != 0) try field(w, "temperature", p.temperature);
    if (p.given & S.given_top_p != 0) try field(w, "top_p", p.top_p);
    if (p.given & S.given_presence != 0) try field(w, "presence_penalty", p.presence_penalty);
    if (p.given & S.given_frequency != 0) try field(w, "frequency_penalty", p.frequency_penalty);
    if (x.seed) |s| try field(w, "seed", s & 0x7fff_ffff);
}

/// Each function of an OpenAI tool list.
pub const Tools = struct {
    items: []const std.json.Value,
    i: usize = 0,

    pub const Tool = struct { name: []const u8, about: []const u8, schema: std.json.Value };

    pub fn of(a: std.mem.Allocator, json: []const u8) !Tools {
        if (json.len == 0) return .{ .items = &.{} };
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        return .{ .items = if (v == .array) v.array.items else &.{} };
    }

    pub fn next(t: *Tools) ?Tool {
        while (t.i < t.items.len) {
            const x = t.items[t.i];
            t.i += 1;
            if (x != .object) continue;
            const f = x.object.get("function") orelse continue;
            if (f != .object) continue;
            const n = f.object.get("name") orelse continue;
            const d = f.object.get("description") orelse std.json.Value{ .string = "" };
            if (n != .string or d != .string) continue;
            return .{ .name = n.string, .about = d.string, .schema = f.object.get("parameters") orelse .{ .object = .empty } };
        }
        return null;
    }
};

pub fn picture(w: *std.Io.Writer, mime: []const u8, b64: []const u8) !void {
    try w.writeAll("\"data:");
    try plain(w, mime);
    try w.writeAll(";base64,");
    try plain(w, b64);
    try w.writeByte('"');
}

/// Text that has no business holding anything but these signs, out of a file somebody may have written.
pub fn plain(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "+/=.-_", c) != null) try w.writeByte(c);
}
