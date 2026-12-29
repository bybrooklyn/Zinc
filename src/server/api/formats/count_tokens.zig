//! POST /v1/messages/count_tokens: how many tokens a request's prompt would be. Nothing is
//! generated; pictures are measured, not encoded.
const std = @import("std");
const http = @import("../http.zig");
const friendly = @import("../status/friendly_err.zig");

pub const path = "/v1/messages/count_tokens";

pub fn handle(alloc: std.mem.Allocator, cfg: http.ServerConfig, req: []const u8) !http.Response {
    const body = if (std.mem.indexOf(u8, req, "\r\n\r\n")) |o| req[o + 4 ..] else "";
    const n = count(alloc, cfg, body) catch |e| switch (e) {
        error.NoModel => return .{ .status = "503 Service Unavailable", .content_type = "application/json", .body = try friendly.noModelBody(alloc) },
        // over the context: about how long; pictures that alone pass it are not measured to the end
        error.ContextTooLong => @max(friendly.size.prompt, http.contextSize(cfg) + 1),
        error.OutOfMemory => return e,
        else => return http.refused(alloc, .anthropic, e),
    };
    return .{ .status = "200 OK", .content_type = "application/json", .body = try std.fmt.allocPrint(alloc, "{{\"input_tokens\":{d}}}", .{n}) };
}

fn count(alloc: std.mem.Allocator, cfg: http.ServerConfig, body: []const u8) !usize {
    const tok = cfg.tokenizer orelse return error.NoModel;
    var p = try http.promptIdsCapped(alloc, tok, .anthropic, body, cfg.chat, @max(http.contextSize(cfg), 1));
    defer p.deinit(alloc);
    return http.lengthWithImages(alloc, cfg, tok, &p);
}
