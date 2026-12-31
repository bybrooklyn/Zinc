//! The judge (cli/chat/judge.zig) for the web chat's addresses: asked on the turn's own
//! thread as one short side request, which the scheduler serves once and keeps nothing of.
//! It sees what the user wrote and the address.
const std = @import("std");
const http = @import("api/http.zig");
const Session = @import("../engine/chats/session.zig").Session;
const judge = @import("../app/terminal_chat/permissions/judge.zig");
const loop = @import("../agent_tools/loop.zig");
const link_gate = @import("../agent_tools/web/link_gate.zig");

/// From the question to a yes; past it the address is not opened.
const timeout_ms = 8000;
/// More of the user's own text than this and it is not asked (as judge.ask).
const said_max = 32 << 10;

pub const Web = struct {
    a: std.mem.Allocator,
    cfg: http.ServerConfig,
    sink: loop.Sink,

    pub fn judged(w: *Web) link_gate.Judge {
        return .{ .ctx = w, .f = allows };
    }
};

/// The question, from nothing but its arguments.
pub fn question(a: std.mem.Allocator, said: []const []const u8, url: []const u8, host: []const u8) ![]u8 {
    return judge.request(a, .{ .project = "", .said = said, .command = try std.fmt.allocPrint(a, "fetch_url {s}", .{url}), .web = true, .host = host });
}

const Gate = struct {
    end: i64,
    sink: loop.Sink,
    fn now() i64 {
        return @intCast(@divTrunc(Session.monoNs(), std.time.ns_per_ms));
    }
    fn hook(p: *anyopaque) anyerror!void {
        const g: *Gate = @ptrCast(@alignCast(p));
        if (now() >= g.end or g.sink.isStopped()) return error.Aborted;
    }
};

fn allows(ctx: *anyopaque, said: []const []const u8, conversation: []const u8, url: []const u8, host: []const u8) bool {
    const w: *Web = @ptrCast(@alignCast(ctx));
    return ask(w, said, conversation, url, host) catch false;
}

fn ask(w: *Web, said: []const []const u8, conversation: []const u8, url: []const u8, host: []const u8) !bool {
    const s = w.cfg.scheduler orelse return false; // one slot by hand: it would cost the chat its cache
    const tok = w.cfg.tokenizer orelse return false;
    var n: usize = 0;
    for (said) |t| n += t.len;
    if (n > said_max) return false;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const prompt = try http.promptIds(a, tok, .openai, try question(a, said, url, host), w.cfg.chat);
    // the answer is begun for it, as a string: what follows is one of the judge's words
    const ids = try std.mem.concat(a, u32, &.{ prompt.ids, try tok.encode(a, "\"") });
    // a handle of its own: the turn's (http.sessionFor) stays as it is
    var lm = Session.front(s.gpa, s.model, s.runner(), s.slots.settings.max_context);
    if (ids.len + 24 >= lm.max_context) return false;
    lm.once = true;
    lm.chat = http.chatMark(conversation);
    lm.limit = .secs(timeout_ms / 1000, timeout_ms / 1000);
    lm.cancel = http.request_cancel.currentFlag();
    var gate: Gate = .{ .end = Gate.now() + timeout_ms, .sink = w.sink };
    lm.st.chunk_hook = .{ .ctx = &gate, .f = Gate.hook };
    const out = try lm.generate(a, ids, 24, tok.special_to_id.get("<|im_end|>"), .{ .temperature = 0 });
    const text = try tok.decode(a, out);
    const end = std.mem.indexOfScalar(u8, text, '"') orelse return false;
    return !lm.truncated and judge.word(text[0..end]).allow;
}

test "link judge: its question holds the user's words and the address, and nothing else" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const q = try question(ar.allocator(), &.{"what is new in zig"}, "https://blog.example/post", "blog.example");
    for ([_][]const u8{ "what is new in zig", "fetch_url https://blog.example/post", "blog.example" }) |t|
        try std.testing.expect(std.mem.indexOf(u8, q, t) != null);
    try std.testing.expect(judge.word("allow").allow);
    for ([_][]const u8{ "", "Allow", "allow it", "ask: sends something out" }) |t| try std.testing.expect(!judge.word(t).allow);
}
