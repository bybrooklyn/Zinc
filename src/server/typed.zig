//! "X-Zinc-Typed" (docs/29, read-ahead): `zn chat` sends the message being typed, in the same
//! request the send will make. It is prefilled as a draft and answered with nothing. The text
//! was not sent: none of it may reach the drive or a log (Ticket.typed, Session.unsent).
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const http = @import("http.zig");
const lane = @import("lane.zig");
const draft = @import("draft.zig");
const bpe = @import("../tok/bpe.zig");

pub const header = "X-Zinc-Typed";

pub fn is(req: []const u8) bool {
    const head = req[0 .. std.mem.indexOf(u8, req, "\r\n\r\n") orelse req.len];
    return std.ascii.findIgnoreCase(head, "\r\n" ++ header ++ ":") != null;
}

/// `ids`: the whole prompt; `before`: where the message's words begin in it.
pub fn read(cfg: http.ServerConfig, tok: *const bpe.Tokenizer, ids: []const u32, images: anytype, before: usize, chat: u32, fd: libc.fd_t) void {
    const sched = cfg.scheduler orelse return reply(fd, "skipped");
    const end_id = tok.special_to_id.get("<|im_end|>") orelse return reply(fd, "skipped");
    const n = draft.words(ids, end_id) orelse return reply(fd, "skipped");
    if (before == 0 or n <= before or n >= sched.slots.settings.max_context) return reply(fd, "skipped");
    var t: lane.Ticket = .{ .prompt = ids[0..n], .images = images, .max_tokens = 0, .stop_id = null, .params = .{}, .prng = .init(0), .spec = true, .typed = before, .chat = chat };
    defer t.out.deinit(sched.gpa);
    if (draft.run(sched, &t, fd)) return;
    reply(fd, if (t.err != null) "skipped" else if (t.ended) "done" else "cut");
}

fn reply(fd: libc.fd_t, status: []const u8) void {
    var buf: [256]u8 = undefined;
    const r = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{{\"status\":\"{s}\"}}", .{ status.len + 13, status }) catch return;
    http.writeAll(fd, r) catch {};
}

test {
    _ = @import("typed_test.zig");
}
