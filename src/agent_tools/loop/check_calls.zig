//! Is a call right: does the tool exist, do its arguments fit?
const std = @import("std");
const tool = @import("../tool.zig");
const approvals = @import("../permissions/approvals.zig");
const loop = @import("../loop.zig");
const run_calls = @import("run_calls.zig");
pub const Value = loop.Value;
pub const Sink = loop.Sink;
pub const Env = loop.Env;
pub const Step = loop.Step;
pub const Outcome = loop.Outcome;
pub const Called = loop.Called;
const sendEnd = run_calls.sendEnd;

/// `name` is among the turn's tools (OpenAI {function:{name}}, or Anthropic/Responses
/// with a top-level name); no list: every built-in.
/// A schema mismatch for `name`: required property missing, a declared
/// property of the wrong JSON type, or (closed schema) an undeclared key.
/// Returns an owned detail string the model can act on, or null when it fits.
/// The schema comes from the registry tool (its real schema), so deferred
/// stubs (additionalProperties) never mismatch.
pub fn schemaProblem(a: std.mem.Allocator, env: Env, name: []const u8, args: Value) !?[]u8 {
    const t = env.reg.find(name) orelse return null;
    if (t.deferred and !t.loaded) return null; // unloaded stubs are open schemas
    var schema = std.json.parseFromSlice(Value, a, if (t.loaded and t.full_schema.len > 0) t.full_schema else t.schema, .{}) catch return null;
    defer schema.deinit();
    const root = schema.value;
    const props = if (root == .object) root.object.get("properties") orelse return null else return null;
    if (props != .object or args != .object) return null;
    if (root.object.get("required")) |req| {
        if (req == .array) {
            for (req.array.items) |r| {
                if (r != .string) continue;
                if (!args.object.contains(r.string)) return try std.fmt.allocPrint(a, "missing required argument '{s}'", .{r.string});
            }
        }
    }
    var it = args.object.iterator();
    while (it.next()) |kv| {
        const spec = props.object.get(kv.key_ptr.*);
        if (spec == null) {
            const closed = if (root.object.get("additionalProperties")) |ap| ap == .bool and !ap.bool else false;
            if (closed) return try std.fmt.allocPrint(a, "unknown argument '{s}' for {s}", .{ kv.key_ptr.*, name });
            continue;
        }
        if (typeMismatch(spec.?, kv.value_ptr.*)) return try std.fmt.allocPrint(a, "argument '{s}' has the wrong type (expected {s})", .{ kv.key_ptr.*, typeName(spec.?) });
    }
    return null;
}

/// The declared types of a property ("null" allowed, unions split), empty
/// when it declares none (any value fits).
fn typeNames(spec: Value, out: *[2][]const u8) []const []const u8 {
    if (spec != .object) return &.{};
    const ty = spec.object.get("type") orelse return &.{};
    if (ty == .string) {
        out[0] = ty.string;
        return out[0..1];
    }
    if (ty == .array) {
        var n: usize = 0;
        for (ty.array.items) |alt| {
            if (alt != .string) continue;
            if (n < 2) {
                out[n] = alt.string;
                n += 1;
            } else return &.{}; // 3+ alternatives: any mismatched reading is ours to get wrong; let it run
        }
        return out[0..n];
    }
    return &.{};
}

fn typeMismatch(spec: Value, v: Value) bool {
    var buf: [2][]const u8 = undefined;
    const wants = typeNames(spec, &buf);
    if (wants.len == 0) return false;
    for (wants) |want| {
        const ok = switch (v) {
            .null => std.mem.eql(u8, want, "null"),
            .string => std.mem.eql(u8, want, "string"),
            .integer => std.mem.eql(u8, want, "integer") or std.mem.eql(u8, want, "number"),
            .float => std.mem.eql(u8, want, "number"),
            .bool => std.mem.eql(u8, want, "boolean"),
            .array => std.mem.eql(u8, want, "array"),
            .object => std.mem.eql(u8, want, "object"),
            else => false,
        };
        if (ok) return false;
    }
    return true;
}

fn typeName(spec: Value) []const u8 {
    var buf: [2][]const u8 = undefined;
    for (typeNames(spec, &buf)) |t| if (!std.mem.eql(u8, t, "null")) return t;
    return "string";
}

/// The error text + Step for a call that never ran (schema mismatch): the
/// model sees it as a tool result and the turn continues.
pub fn schemaStep(o: *Outcome, sink: Sink, id_in: ?[]const u8, name: []const u8, arguments: []const u8, problem: []const u8, available: []const []const u8) !Called {
    const a = o.arena.allocator();
    @import("../../server/api/formats/tool_fail.zig").note(.schema_mismatch, name);
    const text = try @import("../../server/api/formats/tool_fail.zig").message(a, .schema_mismatch, name, problem, available);
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "Arguments do not match the schema", .ms = 0, .preview = try tool.clip(a, text, 300), .text = text };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = text };
}

/// Strictly listed in the turn's tools (a null list lists nothing, unlike
/// `offered` where null means unrestricted).
pub fn listed(tools: ?Value, name: []const u8) bool {
    const t = tools orelse return false;
    if (t != .array) return false;
    return offered(tools, name);
}

pub fn availableNames(a: std.mem.Allocator, env: Env, tools: ?Value) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const seen = tools orelse .null;
    if (seen == .array) {
        for (seen.array.items) |x| {
            if (x != .object) continue;
            const holder = if (x.object.get("function")) |f| f else x;
            const n = if (holder == .object) holder.object.get("name") orelse continue else continue;
            if (n == .string) try names.append(a, n.string);
        }
    }
    for (env.reg.list.items) |t| {
        var dup = false;
        for (names.items) |n| if (std.mem.eql(u8, n, t.name)) {
            dup = true;
            break;
        };
        if (!dup) try names.append(a, t.name);
    }
    return names.items;
}

pub fn offered(tools: ?Value, name: []const u8) bool {
    const t = tools orelse return true;
    if (t != .array) return true;
    for (t.array.items) |x| {
        if (x != .object) continue;
        const holder = if (x.object.get("function")) |f| f else x;
        const n = if (holder == .object) holder.object.get("name") orelse continue else continue;
        if (n == .string and std.mem.eql(u8, n.string, name)) return true;
    }
    return false;
}
