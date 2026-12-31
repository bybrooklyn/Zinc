//! Tests of headless.zig.
const std = @import("std");
const loop = @import("../../agent_tools/loop.zig");
const tools_mod = @import("../../agent_tools/tools.zig");
const tools_settings = @import("../../agent_tools/permissions/settings.zig");
const headless = @import("headless.zig");
const Format = headless.Format;
const parseFormat = headless.parseFormat;
const Deadline = headless.Deadline;
const Headless = headless.Headless;
const collectRefused = headless.collectRefused;
const allowedList = headless.allowedList;
const useSavedTools = headless.useSavedTools;
const toolsPlan = headless.toolsPlan;

test "formats, allowed-tools lists, deadlines" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    try std.testing.expectEqual(Format.text, parseFormat("text").?);
    try std.testing.expectEqual(Format.json, parseFormat("json").?);
    try std.testing.expectEqual(Format.stream_json, parseFormat("stream-json").?);
    try std.testing.expectEqual(null, parseFormat("ndjson"));
    try std.testing.expectEqual(null, parseFormat("JSON"));

    try std.testing.expect(try allowedList(aa, null) == null);
    const l = (try allowedList(aa, "read_file, run_code,,web_search")).?;
    try std.testing.expectEqual(@as(usize, 3), l.len);
    try std.testing.expectEqualStrings("read_file", l[0]);
    try std.testing.expectEqualStrings("run_code", l[1]);
    try std.testing.expectEqualStrings("web_search", l[2]);
    try std.testing.expectEqual(@as(usize, 0), (try allowedList(aa, "")).?.len);

    const io = std.testing.io;
    try std.testing.expect(!Deadline.init(io, 0).expired(io));
    try std.testing.expect(!Deadline.init(io, 3600).expired(io));
    var past: Deadline = .{ .end_ns = 0 };
    try std.testing.expect(past.expired(io));
}

test "stream-json events and the json final object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var h: Headless = .{ .fmt = .stream_json, .out = &out.writer, .gpa = a };
    try h.sink().send(.{ .reasoning = "think \"x\"" });
    try h.sink().send(.{ .content = "hello\nworld" });
    try h.sink().send(.{ .zinc = "{\"type\":\"tool_start\",\"id\":\"t1\",\"name\":\"read_file\"}" });
    try h.sink().send(.{ .step = .{ .id = "t1", .name = "read_file", .ok = true, .summary = "Read 1 page", .ms = 12, .preview = "hi", .args = .null } });
    try h.finish("final answer", "why", .{ .prompt = 100, .reused = 40, .tokens = 9, .prefill_ns = 1, .decode_ns = 2 }, .ok);
    const got = out.written();
    var lines = std.mem.splitScalar(u8, got, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        try std.testing.expect(v.object.get("type") != null);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"text_delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"final\"") != null);

    var out2: std.Io.Writer.Allocating = .init(a);
    defer out2.deinit();
    var hj: Headless = .{ .fmt = .json, .out = &out2.writer, .gpa = a };
    try hj.finish("the answer", "", .{ .prompt = 10, .tokens = 3 }, .ok);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, std.mem.trim(u8, out2.written(), "\n"), .{});
    try std.testing.expectEqualStrings("the answer", v.object.get("answer").?.string);
    try std.testing.expectEqual(@as(i64, 13), v.object.get("usage").?.object.get("total_tokens").?.integer);
    // B6: json carries an (empty) refused list even when nothing was refused
    try std.testing.expectEqual(@as(usize, 0), v.object.get("refused").?.array.items.len);
}

test "B6: refused steps are collected; the note names them; clean runs stay silent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var h: Headless = .{ .fmt = .stream_json, .out = &out.writer, .gpa = a };
    // a refused run_code (manual mode) and a blocked MCP call are named;
    // an ok step and an ordinary error are not
    try h.sink().send(.{ .step = .{ .id = "t1", .name = "run_code", .ok = false, .summary = "Needs approval (stream the request to approve)", .ms = 0, .preview = "", .args = .null } });
    try h.sink().send(.{ .step = .{ .id = "t2", .name = "mcp__x__y", .ok = false, .summary = "Blocked (tainted turn)", .ms = 0, .preview = "", .args = .null } });
    try h.sink().send(.{ .step = .{ .id = "t3", .name = "read_file", .ok = true, .summary = "Needs approval", .ms = 1, .preview = "", .args = .null } });
    try h.sink().send(.{ .step = .{ .id = "t4", .name = "read_file", .ok = false, .summary = "boom", .ms = 1, .preview = "", .args = .null } });
    try std.testing.expectEqual(@as(usize, 2), h.refused.items.len);
    try std.testing.expectEqualStrings("run_code", h.refused.items[0]);
    try std.testing.expectEqualStrings("mcp__x__y", h.refused.items[1]);
    try h.finish("ans", "", .{}, .ok);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"refused\":[\"run_code\",\"mcp__x__y\"]") != null);
    // the json shape carries the same list
    var out2: std.Io.Writer.Allocating = .init(a);
    defer out2.deinit();
    var hj: Headless = .{ .fmt = .json, .out = &out2.writer, .gpa = a };
    try hj.sink().send(.{ .step = .{ .id = "t1", .name = "run_code", .ok = false, .summary = "Needs approval (stream the request to approve)", .ms = 0, .preview = "", .args = .null } });
    try hj.finish("ans", "", .{}, .ok);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "\"refused\":[\"run_code\"]") != null);
    // the stderr note: names + counts, one line (exit code unchanged, B6/D5a)
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    try h.noteRefused(&err.writer);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "refused") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "run_code") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "mcp__x__y") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "--allowed-tools") != null);
    // auto mode / nothing refused: no note at all
    var err2: std.Io.Writer.Allocating = .init(a);
    defer err2.deinit();
    var hc: Headless = .{ .fmt = .text, .out = &out.writer, .gpa = a };
    try hc.noteRefused(&err2.writer);
    try std.testing.expectEqual(@as(usize, 0), err2.written().len);
    // textSink collects too (the path .text format takes through Chat)
    try std.testing.expect(collectRefused(&h, "fetch_url", "Blocked (tainted turn)"));
    try std.testing.expect(!collectRefused(&h, "read_file", "Read 1 page"));
    try std.testing.expectEqual(@as(usize, 3), h.refused.items.len);
}

test "B6: manual mode refuses a scripted run_code through the real loop; auto runs it clean" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tok = try @import("chat_test.zig").tinyTokenizer(a);
    defer tok.deinit();
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    const Call = struct {
        fn call(_: *const tools_mod.tool.Tool, c: *tools_mod.tool.Ctx, _: std.json.ObjectMap) anyerror!tools_mod.tool.Result {
            return .{ .text = try std.fmt.allocPrint(c.arena, "ran", .{}), .summary = "Ran" };
        }
    };
    try reg.add(.{ .name = "run_code", .description = "run", .schema = "{}", .call = Call.call });
    const Script = struct {
        tok: *const @import("../../engine/tokenizer/bpe.zig").Tokenizer,
        replies: []const []const u8,
        n: usize = 0,
        fn step(ctx: *anyopaque, alloc: std.mem.Allocator, _: []const u32, _: loop.Choice, sink: loop.Sink) anyerror!loop.StepOut {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const text = s.replies[@min(s.n, s.replies.len - 1)];
            s.n += 1;
            var calls: std.ArrayList([]const u8) = .empty;
            var rest = text;
            while (std.mem.indexOf(u8, rest, "<tool_call>")) |at| {
                const end = std.mem.indexOf(u8, rest, "</tool_call>").?;
                try calls.append(alloc, rest[at + "<tool_call>".len .. end]);
                rest = rest[end + "</tool_call>".len ..];
            }
            if (std.mem.indexOf(u8, text, "<tool_call>") != 0) try sink.send(.{ .content = std.mem.sliceTo(text, '<') });
            return .{ .ids = try s.tok.encode(alloc, text), .calls = calls.items };
        }
    };
    const tenv: tools_mod.tool.Env = .{};
    // manual mode: run_code is refused (can_ask=false) and names itself in refused
    {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var h: Headless = .{ .fmt = .json, .out = &out.writer, .gpa = a };
        var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>\n<function=run_code>\n<parameter=code>\nprint(1)\n</parameter>\n</function>\n</tool_call>", "done" } };
        var o: loop.Outcome = .{ .arena = .init(gpa) };
        defer o.deinit();
        const prompt = try tok.encode(a, "run it");
        try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = .manual, .max_steps = 8 }, .{ .prompt = prompt, .thinking = false, .conversation = "b6test" }, h.sink());
        try std.testing.expectEqual(@as(usize, 1), h.refused.items.len);
        try std.testing.expectEqualStrings("run_code", h.refused.items[0]);
        try h.finish("done", "", .{}, .ok);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"refused\":[\"run_code\"]") != null);
        var err: std.Io.Writer.Allocating = .init(a);
        defer err.deinit();
        try h.noteRefused(&err.writer);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "refused") != null);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "run_code") != null);
    }
    // auto mode: the call runs, nothing refused, no note
    {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var h: Headless = .{ .fmt = .json, .out = &out.writer, .gpa = a };
        var script: Script = .{ .tok = &tok, .replies = &.{ "<tool_call>\n<function=run_code>\n<parameter=code>\nprint(1)\n</parameter>\n</function>\n</tool_call>", "done" } };
        var o: loop.Outcome = .{ .arena = .init(gpa) };
        defer o.deinit();
        const prompt = try tok.encode(a, "run it");
        try loop.runInto(&o, .{ .tok = &tok, .gen = .{ .ctx = &script, .step = Script.step }, .reg = &reg, .tenv = &tenv, .mode = .auto, .max_steps = 8 }, .{ .prompt = prompt, .thinking = false, .conversation = "b6test" }, h.sink());
        try std.testing.expectEqual(@as(usize, 0), h.refused.items.len);
        var err: std.Io.Writer.Allocating = .init(a);
        defer err.deinit();
        try h.noteRefused(&err.writer);
        try std.testing.expectEqual(@as(usize, 0), err.written().len);
    }
}

test "-p honours the saved tools switch and approval mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer tools_settings.source = tools_settings.defaults;
    const api = @import("../../server/api/settings/settings_api.zig");
    defer api.loadTools(io, "/nonexistent");
    try std.testing.expect(useSavedTools(io, home)); // nothing saved: on, auto
    try std.testing.expectEqual(tools_settings.Mode.auto, tools_settings.get().mode);
    _ = (try api.handle(a, io, home, "PUT", "/zinc/settings", "{\"tools\":{\"mode\":\"manual\",\"enabled\":false}}", null, .{ .peer = .loopback, .keyed = true })).?;
    try std.testing.expect(!useSavedTools(io, home));
    try std.testing.expectEqual(tools_settings.Mode.manual, tools_settings.get().mode);
}

test "a tool argument that says tool_approval does not end a stream-json run; binary output stays a string" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var h: Headless = .{ .fmt = .stream_json, .out = &out.writer, .gpa = a };
    defer h.refused.deinit(a);
    try h.zinc("{\"type\":\"tool_start\",\"id\":\"1\",\"name\":\"x\",\"args\":{\"v\":\"tool_approval\"}}");
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"type\":\"tool_call\"") != null);
    try std.testing.expectError(error.ToolApproval, h.zinc("{\"type\":\"tool_approval\",\"id\":\"1\"}"));
    out.clearRetainingCapacity();
    try h.sink().f(h.sink().ctx, .{ .content = "a\xffb\xe6\x97" });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), std.mem.trim(u8, out.written(), "\n"), .{});
    try std.testing.expectEqualStrings("a\u{fffd}b\u{fffd}\u{fffd}", v.object.get("text").?.string);
}

test "-p tools plan: saved off or manual says so; --allowed-tools wins for what it names" {
    const off = toolsPlan(false, .auto, false, false);
    try std.testing.expect(!off.on and off.note != null and std.mem.indexOf(u8, off.note.?, "--allowed-tools") != null);
    const named = toolsPlan(false, .manual, false, true);
    try std.testing.expect(named.on and named.note == null);
    const manual = toolsPlan(true, .manual, false, false);
    try std.testing.expect(manual.on and manual.note != null);
    try std.testing.expect(toolsPlan(true, .manual, false, true).note == null);
    try std.testing.expect(!toolsPlan(true, .auto, true, true).on); // --no-tools beats everything
    const auto = toolsPlan(true, .auto, false, false);
    try std.testing.expect(auto.on and auto.note == null);
}
