//! OpenAI's Responses, without anything kept on their side: the whole conversation goes along
//! each time, their own earlier output word for word (its thinking is sealed in it).
const std = @import("std");
const Want = @import("want.zig").Want;
const want = @import("want.zig");
const got = @import("got.zig");
const Got = got.Got;
const Allocator = std.mem.Allocator;
const fast = @import("../../../server/api/formats/json_fast.zig");

pub const path = "/responses";
const space = "zinc"; // on a ChatGPT plan tools have to stand in a namespace

pub fn send(a: Allocator, w: *std.Io.Writer, x: *const Want) !void {
    const plan = x.entry.plan;
    try w.writeByte('{');
    try want.field(w, "model", x.model.id);
    try w.writeAll("\"store\":false,\"stream\":true,");
    if (!plan) { // the plan's route refuses these
        try w.writeAll("\"include\":[\"reasoning.encrypted_content\"],");
        // (it takes no fewer than 16)
        if (x.max > 0 and (x.whole or x.model.efforts.len == 0)) try want.field(w, "max_output_tokens", @max(16, if (x.model.out > 0) @min(x.max, x.model.out) else x.max));
        if (x.params.given != 0 and x.model.efforts.len == 0) try want.sampling(w, &.{ .model = x.model, .entry = x.entry, .talk = x.talk, .params = .{ .temperature = x.params.temperature, .top_p = x.params.top_p, .given = x.params.given & 3 } });
        if (x.chat.len > 0) try want.field(w, "prompt_cache_key", x.chat);
    }
    if (x.model.efforts.len > 0) {
        try w.writeAll("\"reasoning\":{\"summary\":\"auto\"");
        if (x.model.effort(x.level)) |e| try w.print(",\"effort\":\"{t}\"", .{e});
        try w.writeAll("},");
    }
    if (x.tools.len > 0) {
        try w.writeAll("\"tools\":[");
        if (plan) try w.writeAll("{\"type\":\"namespace\",\"name\":\"" ++ space ++ "\",\"description\":\"The project's files, commands and the web.\",\"tools\":[");
        var it: want.Tools = try .of(a, x.tools);
        var first = true;
        while (it.next()) |t| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"type\":\"function\",\"strict\":false,");
            try want.field(w, "name", t.name);
            try want.field(w, "description", t.about);
            try w.writeAll("\"parameters\":");
            try std.json.Stringify.value(t.schema, .{}, w);
            try w.writeByte('}');
        }
        try w.writeAll(if (plan) "]}]," else "],");
        if (x.no_calls) try w.writeAll("\"tool_choice\":\"none\",");
    }
    if (x.talk.system.len > 0) try want.field(w, "instructions", x.talk.system);
    try w.writeAll("\"input\":[");
    var n: usize = 0;
    for (x.talk.items) |it| switch (it) {
        .user => |u| {
            try comma(w, &n);
            try w.writeAll("{\"type\":\"message\",\"role\":\"user\",\"content\":[");
            try content(w, u.text, u.images);
            try w.writeAll("]}");
        },
        .model => |r| {
            if (r.proof.len > 2) {
                try comma(w, &n);
                try w.writeAll(r.proof[1 .. r.proof.len - 1]);
                continue;
            }
            if (r.text.len > 0) {
                try comma(w, &n);
                try w.writeAll("{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":");
                try fast.string(w, r.text);
                try w.writeAll("}]}");
            }
            for (r.calls) |c| {
                try comma(w, &n);
                try w.writeAll("{\"type\":\"function_call\",");
                try want.field(w, "call_id", c.id);
                if (plan) try want.field(w, "namespace", space);
                try want.field(w, "name", c.name);
                try w.writeAll("\"arguments\":");
                try fast.string(w, c.args);
                try w.writeByte('}');
            }
        },
        .results => |rs| for (rs) |r| {
            try comma(w, &n);
            try w.writeAll("{\"type\":\"function_call_output\",");
            try want.field(w, "call_id", r.id);
            try w.writeAll("\"output\":");
            if (r.images.len == 0) try fast.string(w, r.text) else {
                try w.writeByte('[');
                try content(w, r.text, r.images);
                try w.writeByte(']');
            }
            try w.writeByte('}');
        },
    };
    try w.writeAll("]}");
}

fn comma(w: *std.Io.Writer, n: *usize) !void {
    if (n.* > 0) try w.writeByte(',');
    n.* += 1;
}

fn content(w: *std.Io.Writer, text: []const u8, images: []const @import("../../terminal_chat/convo.zig").Image) !void {
    for (images) |p| {
        try w.writeAll("{\"type\":\"input_image\",\"image_url\":");
        try want.picture(w, p.mime, p.b64);
        try w.writeAll("},");
    }
    try w.writeAll("{\"type\":\"input_text\",\"text\":");
    try fast.string(w, text);
    try w.writeByte('}');
}

pub const Reader = struct {
    items: std.ArrayList([]const u8) = .empty, // its output, finished pieces in their order, as JSON
    calls: std.ArrayList([]const u8) = .empty, // the item id of each call

    pub fn event(r: *Reader, g: *Got, data: []const u8) !bool {
        if (std.mem.eql(u8, data, "[DONE]")) return true;
        const o = got.event(g.ev, data) orelse return false;
        const t = got.str(o, "type");
        const eql = std.mem.eql;
        if (eql(u8, t, "response.output_text.delta")) {
            try g.say(got.str(o, "delta"));
        } else if (eql(u8, t, "response.refusal.delta")) {
            try g.no.appendSlice(g.a, got.str(o, "delta"));
        } else if (eql(u8, t, "response.reasoning_summary_text.delta") or eql(u8, t, "response.reasoning_text.delta")) {
            try g.ponder(got.str(o, "delta"));
        } else if (eql(u8, t, "response.reasoning_summary_part.added")) {
            if (g.think.items.len > 0) try g.ponder("\n\n");
        } else if (eql(u8, t, "response.output_item.added")) {
            const it = got.obj(o, "item") orelse return false;
            const k = got.str(it, "type");
            if (eql(u8, k, "function_call")) _ = try r.call(g, it) else if (eql(u8, k, "reasoning")) try g.thinks();
        } else if (eql(u8, t, "response.function_call_arguments.delta")) {
            for (r.calls.items, 0..) |id, i| if (eql(u8, id, got.str(o, "item_id"))) try g.write(&g.parts.items[i], got.str(o, "delta"));
        } else if (eql(u8, t, "response.output_item.done")) {
            const v = o.get("item") orelse return false;
            if (v != .object) return false;
            try r.items.append(g.a, try std.json.Stringify.valueAlloc(g.a, v, .{}));
            if (!eql(u8, got.str(v.object, "type"), "function_call")) return false;
            const p = try r.call(g, v.object);
            const whole = got.str(v.object, "arguments"); // all of it, also when no piece came
            if (whole.len > 0 and !eql(u8, whole, p.args.items)) {
                p.args.clearRetainingCapacity();
                try g.write(p, whole);
            }
        } else if (eql(u8, t, "response.completed") or eql(u8, t, "response.incomplete") or eql(u8, t, "response.failed")) {
            const x = got.obj(o, "response") orelse return false;
            if (got.obj(x, "usage")) |u| {
                const in = got.int(u, "input_tokens") orelse 0;
                const d = got.obj(u, "input_tokens_details");
                const read = (if (d) |y| got.int(y, "cached_tokens") else null) orelse 0;
                const write = (if (d) |y| got.int(y, "cache_write_tokens") else null) orelse 0;
                const plan_dollars = got.allowance(u);
                g.use = .{ .fresh = in -| (read + write), .read = read, .write = write, .out = got.int(u, "output_tokens") orelse 0, .thought = if (got.obj(u, "output_tokens_details")) |y| got.int(y, "reasoning_tokens") else null, .cost = got.num(u, "cost") orelse plan_dollars, .allowance = plan_dollars };
            }
            if (t[9] == 'f') {
                try g.wrong(data);
            } else {
                g.done = true;
                const why = if (got.obj(x, "incomplete_details")) |d| got.str(d, "reason") else "";
                if (@import("../connection/fault.zig").ended(why)) |k| try g.broke(k, why, "", "");
                g.end = if (t[9] == 'i') .length else .stop;
            }
            return true;
        } else if (eql(u8, t, "error")) {
            try g.wrong(data);
            return true;
        }
        return false;
    }

    /// The call of this item, made when it is new.
    fn call(r: *Reader, g: *Got, it: got.Obj) !*got.Part {
        const id = got.str(it, "id");
        for (r.calls.items, 0..) |x, i| if (id.len > 0 and std.mem.eql(u8, x, id)) return &g.parts.items[i];
        try r.calls.append(g.a, try g.a.dupe(u8, id));
        const p = try g.part(r.calls.items.len - 1);
        p.id = try g.a.dupe(u8, got.str(it, "call_id"));
        const n = got.str(it, "name");
        p.name = try g.a.dupe(u8, if (std.mem.startsWith(u8, n, space ++ ".")) n[space.len + 1 ..] else n);
        return p;
    }

    pub fn finish(r: *Reader, g: *Got) !void {
        const w = &g.proof.writer;
        for (r.items.items, 0..) |x, i| {
            try w.writeByte(if (i == 0) '[' else ',');
            try w.writeAll(x);
        }
        if (r.items.items.len > 0) try w.writeByte(']');
    }
};

test {
    _ = @import("formats_test.zig");
}
