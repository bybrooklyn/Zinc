//! The sentence behind a status, per thread. No Zig error name crosses the line.
const std = @import("std");
const zinc = @import("zinc");
const Status = @import("types.zig").Status;

threadlocal var text: [640:0]u8 = @splat(0);

pub fn clear() void {
    text[0] = 0;
}

pub fn get() [*:0]const u8 {
    return &text;
}

pub fn set(status: Status, comptime fmt: []const u8, args: anytype) Status {
    var w: std.Io.Writer = .fixed(&text);
    w.print(fmt, args) catch {};
    var n = w.end;
    while (n > 0 and !std.unicode.utf8ValidateSlice(text[0..n])) n -= 1; // cut inside a character
    text[n] = 0;
    return status;
}

/// Why loading failed: the loader's own last line, when it said something.
pub fn fromLoad(err: anyerror, stage: []const u8, line: []const u8, diag: []const u8) Status {
    const status: Status = switch (err) {
        error.Stopped => return set(.cancelled, "loading was stopped by the progress callback", .{}),
        error.OutOfMemory, error.ContextTooLargeForMemory, error.ContextTooLargeForVram => .memory,
        error.NoGpu, error.GpuDead, error.GpuOom, error.GpuLaunchFailed, error.GpuSyncFailed, error.GpuTransferFailed => .device,
        else => if (std.mem.eql(u8, stage, "device")) .device else .model,
    };
    const why = if (line.len > 0) line else if (diag.len > 0) diag else if (status == .memory) "not enough memory" else if (err == error.FileNotFound) "a file is missing" else "a file is damaged or not supported";
    return set(status, "loading failed ({s}): {s}", .{ stage, why });
}

/// Why a call failed, in the server's words.
pub fn fromCall(arena: std.mem.Allocator, err: anyerror, fit: ?usize) Status {
    const status: Status = switch (err) {
        error.RequestCancelled => return set(.cancelled, "cancelled", .{}),
        error.OutOfMemory => return set(.memory, "not enough memory for this request", .{}),
        error.MemoryBusy => .memory,
        error.ContextTooLong, error.ContextTooLargeForVram, error.AttentionNotInVram, error.ContextTooLargeForMemory => .context,
        error.GpuOom, error.GpuSyncFailed, error.GpuTransferFailed, error.GpuLaunchFailed, error.GpuGraphFailed, error.GpuEventFailed, error.GpuDead => return set(.device, "the graphics card failed during the reply; close the engine and open it again", .{}),
        error.InvalidRequest, error.InvalidChatTemplateKwargs, error.InvalidEnableThinking, error.InvalidPreserveThinking, error.InvalidReasoningEffort, error.ConflictingThinkingSettings, error.UnsupportedContent, error.InvalidToolArguments, error.UnsupportedRole, error.EmptyPrompt, error.InvalidContextLimit, error.InvalidResponseFormat, error.UnsupportedN, error.InvalidMaxTokens, error.TooManyStops, error.InvalidSampling => .argument,
        else => .internal,
    };
    return set(status, "{s}", .{zinc.http.failureText(arena, err, fit)});
}
