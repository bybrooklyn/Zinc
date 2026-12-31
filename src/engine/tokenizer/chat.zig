//! Qwen4 chat encoding: a request becomes a list of text segments, following the model
//! vendor's reference encoder (encoding_qwen4.py). Scaffolding segments may contain control
//! tokens; data segments (anything the user or a tool supplied) never do.
const std = @import("std");
const pyjson = @import("pyjson.zig");
const msgs_zig = @import("chat_msgs.zig");
const resp = @import("chat_resp.zig");
const ascii = @import("ascii.zig");
pub const Value = std.json.Value;
const Msg = msgs_zig.Msg;

pub const Api = msgs_zig.Api;
pub const Effort = msgs_zig.Effort;
pub const Segment = struct { text: []const u8, special: bool };

pub const Options = struct {
    /// Reduce message text to printable ASCII and basic whitespace.
    ascii_only: bool = false,
    /// The system turn's effort line says high whatever the effort (xhigh excepted): the
    /// level is a token budget then (think_level.zig), and changing it keeps the prefix.
    stable_effort: bool = false,
};

pub const Prompt = struct {
    segments: []const Segment,
    /// The images, in prompt order (base64); each is one <|image_pad|> in the segments,
    /// which the caller expands to the image's merged-patch count.
    images: []const []const u8 = &.{},
    effort: Effort,
    ascii_stats: ascii.Stats = .{},

    pub fn text(self: Prompt, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.segments) |s| try out.appendSlice(alloc, s.text);
        return out.toOwnedSlice(alloc);
    }
};

const Builder = struct {
    a: std.mem.Allocator,
    opts: Options = .{},
    segs: std.ArrayList(Segment) = .empty,
    images: std.ArrayList([]const u8) = .empty,
    ascii_stats: ascii.Stats = .{},

    fn sp(b: *Builder, t: []const u8) !void {
        if (t.len > 0) try b.segs.append(b.a, .{ .text = t, .special = true });
    }
    fn dt(b: *Builder, t: []const u8) !void {
        if (t.len > 0) try b.segs.append(b.a, .{ .text = t, .special = false });
    }

    fn part(b: *Builder, p: msgs_zig.Part) !void {
        if (p.image) |img| {
            try b.sp("<|vision_start|><|image_pad|><|vision_end|>");
            try b.images.append(b.a, img);
            return;
        }
        const t = if (b.opts.ascii_only and !p.structured)
            try ascii.filterWithStats(b.a, p.text, &b.ascii_stats)
        else
            p.text;
        try b.dt(t);
    }
};

/// Anthropic-defined server tools the client executes: their `type` names the
/// built-in input schema when the entry carries none (never `"parameters": {}`).
fn builtinSchema(t: std.json.ObjectMap) ?[]const u8 {
    const ty = t.get("type") orelse return null;
    if (ty != .string) return null;
    const s = ty.string;
    if (std.mem.startsWith(u8, s, "memory_"))
        return "{\"type\": \"object\", \"properties\": {\"command\": {\"type\": \"string\", \"enum\": [\"view\", \"create\", \"str_replace\", \"insert\", \"delete\"]}, \"path\": {\"type\": \"string\"}, \"file_text\": {\"type\": \"string\"}, \"old_str\": {\"type\": \"string\"}, \"new_str\": {\"type\": \"string\"}, \"insert_line\": {\"type\": \"integer\"}, \"view_range\": {\"type\": \"array\", \"items\": {\"type\": \"integer\"}}}, \"required\": [\"command\", \"path\"]}";
    if (std.mem.startsWith(u8, s, "bash_"))
        return "{\"type\": \"object\", \"properties\": {\"command\": {\"type\": \"string\"}, \"timeout\": {\"type\": \"number\"}, \"description\": {\"type\": \"string\"}, \"run_in_background\": {\"type\": \"boolean\"}, \"dangerouslyDisableSandbox\": {\"type\": \"boolean\"}}, \"required\": [\"command\"]}";
    if (std.mem.startsWith(u8, s, "text_editor_"))
        return "{\"type\": \"object\", \"properties\": {\"command\": {\"type\": \"string\", \"enum\": [\"view\", \"create\", \"str_replace\", \"insert\", \"undo_edit\"]}, \"path\": {\"type\": \"string\"}, \"file_text\": {\"type\": \"string\"}, \"old_str\": {\"type\": \"string\"}, \"new_str\": {\"type\": \"string\"}, \"insert_line\": {\"type\": \"integer\"}, \"view_range\": {\"type\": \"array\", \"items\": {\"type\": \"integer\"}}}, \"required\": [\"command\", \"path\"]}";
    return null;
}

fn toolJson(a: std.mem.Allocator, api: Api, tool: Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (tool != .object) return error.InvalidRequest;
    const t = tool.object;
    const wrap = "{\"type\": \"function\", \"function\": ";
    if (api == .anthropic) {
        try out.appendSlice(a, wrap ++ "{\"name\": ");
        try pyjson.dumps(a, &out, t.get("name") orelse Value{ .string = "" });
        try out.appendSlice(a, ", \"description\": ");
        try pyjson.dumps(a, &out, t.get("description") orelse Value{ .string = "" });
        try out.appendSlice(a, ", \"parameters\": ");
        if (t.get("input_schema")) |s| if (s != .null) try pyjson.dumps(a, &out, s) else try out.appendSlice(a, builtinSchema(t) orelse "{}") else if (builtinSchema(t)) |s| try out.appendSlice(a, s) else try out.appendSlice(a, "{}");
        try out.appendSlice(a, "}}");
    } else if (t.get("function")) |f| {
        const is_function = if (t.get("type")) |ty| ty == .string and std.mem.eql(u8, ty.string, "function") else false;
        if (is_function) try pyjson.dumps(a, &out, tool) else {
            try out.appendSlice(a, wrap);
            try pyjson.dumps(a, &out, f);
            try out.append(a, '}');
        }
    } else {
        try out.appendSlice(a, wrap);
        try pyjson.dumps(a, &out, tool);
        try out.append(a, '}');
    }
    return out.items;
}

fn toolsBlock(b: *Builder, api: Api, tools: []const Value) !void {
    try b.sp("# Tools\n\nYou may call one or more functions to assist with the user query.\n\n" ++
        "You are provided with function signatures within <tools></tools> XML tags:\n<tools>\n");
    for (tools) |t| {
        try b.dt(try toolJson(b.a, api, t));
        try b.sp("\n");
    }
    try b.sp("</tools>\n\nIf you choose to call a function, use exactly this format:\n");
    try b.sp("<tool_call>\n");
    try b.dt("<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n</parameter>\n</function>\n");
    try b.sp("</tool_call>");
}

fn assistant(b: *Builder, m: Msg) !void {
    try b.sp("<|im_start|>assistant\n");
    try b.sp("<think>");
    // what was generated, verbatim: the next round's prompt must extend this one byte for
    // byte, or the model sees a (truncated) stranger's reply and starts over
    try b.part(m.reasoning);
    try b.sp("</think>");
    for (m.parts) |p| try b.part(p);

    for (m.calls) |c| {
        var body: std.ArrayList(u8) = .empty;
        try body.print(b.a, "<function={s}>\n", .{c.name});
        if (c.args) |args| {
            var it = args.iterator();
            while (it.next()) |kv| {
                try body.print(b.a, "<parameter={s}>\n", .{kv.key_ptr.*});
                switch (kv.value_ptr.*) {
                    .string => |s| try body.appendSlice(b.a, s),
                    else => |v| try pyjson.dumps(b.a, &body, v),
                }
                try body.appendSlice(b.a, "\n</parameter>\n");
            }
        }
        try body.appendSlice(b.a, "</function>\n");
        try b.sp("<tool_call>\n");
        try b.dt(body.items);
        try b.sp("</tool_call>");
    }
    try b.sp("<|im_end|>");
    try b.sp("\n");
}

/// The request's tools; Responses tools come flattened into the chat-completions shape.
pub fn requestTools(arena: std.mem.Allocator, api: Api, root: std.json.ObjectMap) ![]const Value {
    if (api == .responses) return resp.tools(arena, root);
    const tv = root.get("tools") orelse return &.{};
    if (tv == .null) return &.{};
    return if (tv == .array) tv.array.items else error.InvalidRequest;
}

fn thinkingOption(root: std.json.ObjectMap, kwargs: std.json.ObjectMap, key: []const u8) !std.json.Value {
    const outer = root.get(key) orelse .null;
    const inner = kwargs.get(key) orelse .null;
    if (outer == .null) return inner;
    if (inner == .null) return outer;
    const same = switch (outer) {
        .string => inner == .string and std.mem.eql(u8, outer.string, inner.string),
        .bool => inner == .bool and outer.bool == inner.bool,
        else => false,
    };
    if (!same) return error.ConflictingThinkingSettings;
    return outer;
}

pub fn thinkingControls(api: Api, root: std.json.ObjectMap) !struct { effort: Effort, preserve: bool } {
    const kwargs_value = root.get("chat_template_kwargs") orelse .null;
    const kwargs: std.json.ObjectMap = switch (kwargs_value) {
        .null => .{},
        .object => kwargs_value.object,
        else => return error.InvalidChatTemplateKwargs,
    };

    const enable = try thinkingOption(root, kwargs, "enable_thinking");
    var enabled: ?bool = switch (enable) {
        .null => null,
        .bool => enable.bool,
        else => return error.InvalidEnableThinking,
    };
    if (api == .anthropic) {
        const thinking = root.get("thinking") orelse .null;
        const kind = if (thinking == .object) thinking.object.get("type") orelse .null else .null;
        if (kind == .string and std.mem.eql(u8, kind.string, "disabled")) {
            if (enabled == true) return error.ConflictingThinkingSettings;
            enabled = false;
        }
    }
    const requested = try thinkingOption(root, kwargs, "reasoning_effort");
    const efforts = std.StaticStringMap(Effort).initComptime(.{
        .{ "none", .off },    .{ "off", .off },   .{ "minimal", .low }, .{ "low", .low },
        .{ "medium", .high }, .{ "high", .high }, .{ "xhigh", .xhigh },
    });
    const explicit_effort: ?Effort = switch (requested) {
        .null => null,
        .string => efforts.get(requested.string) orelse return error.InvalidReasoningEffort,
        else => return error.InvalidReasoningEffort,
    };
    const native_effort = switch (api) {
        .openai => Effort.high,
        .anthropic => msgs_zig.anthropicEffort(root),
        .responses => resp.effort(root),
    };
    const effort = explicit_effort orelse if (enabled) |value|
        if (!value) Effort.off else if (native_effort == .off) Effort.high else native_effort
    else
        native_effort;
    if (enabled) |value| {
        if (value != (effort != .off)) return error.ConflictingThinkingSettings;
    }
    const preserve = try thinkingOption(root, kwargs, "preserve_thinking");
    const preserve_thinking = switch (preserve) {
        .null => true,
        .bool => preserve.bool,
        else => return error.InvalidPreserveThinking,
    };

    return .{ .effort = effort, .preserve = preserve_thinking };
}

/// Build the prompt for one request, ending ready for the model to answer.
/// Everything is allocated from `arena`.
pub fn encode(arena: std.mem.Allocator, api: Api, body: []const u8, opts: Options) !Prompt {
    const root_v = std.json.parseFromSliceLeaky(Value, arena, body, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    };
    if (root_v != .object or pyjson.deeperThan(root_v, pyjson.max_depth)) return error.InvalidRequest;
    const root = root_v.object;

    var msgs: std.ArrayList(Msg) = .empty;
    const thinking = try thinkingControls(api, root);
    const effort = thinking.effort;
    switch (api) {
        .openai => try msgs_zig.fromOpenAi(arena, root, &msgs),
        .anthropic => try msgs_zig.fromAnthropic(arena, root, &msgs),
        .responses => try resp.fromResponses(arena, root, &msgs),
    }
    try msgs_zig.reorderToolResults(arena, msgs.items);

    var b: Builder = .{ .a = arena, .opts = opts };
    try b.sp("<|im_start|>system\n");
    const line: Effort = if (opts.stable_effort and effort != .xhigh) .high else effort;
    try b.dt(switch (line) {
        .xhigh => "Reasoning effort is set to xhigh.",
        .high => "Reasoning effort is set to high.",
        .low => "Reasoning effort is set to low.",
        .off => "Reasoning effort is set to off.",
    });
    const tools = try requestTools(arena, api, root);
    if (tools.len > 0) {
        try b.sp("\n\n");
        try toolsBlock(&b, if (api == .responses) .openai else api, tools);
    }
    try b.sp("<|im_end|>\n");

    var last_user: usize = 0;
    if (!thinking.preserve) {
        for (msgs.items, 0..) |m, i| {
            if (m.role == .user) last_user = i;
        }
    }
    for (msgs.items, 0..) |m, i| switch (m.role) {
        .system, .user => {
            try b.sp(if (m.role == .system) "<|im_start|>system\n" else "<|im_start|>user\n");
            for (m.parts) |p| try b.part(p);
            try b.sp("<|im_end|>\n");
        },
        .tool => {
            try b.sp("<|im_start|>tool\n");
            for (m.parts) |p| try b.part(p);
            try b.sp("\n<|im_end|>\n");
        },
        .assistant => {
            var turn = m;
            if (i < last_user) turn.reasoning = .{ .text = "" };
            try assistant(&b, turn);
        },
    };

    try b.sp("<|im_start|>assistant\n");
    try b.sp("<think>");
    if (effort == .off) try b.sp("</think>");
    return .{ .segments = b.segs.items, .images = b.images.items, .effort = effort, .ascii_stats = b.ascii_stats };
}

test {
    _ = @import("chat_test.zig");
}
