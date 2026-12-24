//! Measuring only (never for dev): saved chats run again, every reply forced to the saved text, so each drafter
//! guesses the same tokens. A line a reply: {"name", "req": the request as text, "ext": the same with the reply added}.
const std = @import("std");
const engine = @import("../engine/model.zig");
const sampler = @import("../tok/sampler.zig");
const chat = @import("../tok/chat.zig");
const meas = @import("../engine/ds2_meas.zig");

const Sink = struct {
    n: usize = 0,
    fn on(s: *Sink, _: u32) !void {
        s.n += 1;
    }
};

pub fn run(io: std.Io, gpa: std.mem.Allocator, session: *engine.Session, tok: anytype, path: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
    defer gpa.free(text);
    const im_end = tok.special_to_id.get("<|im_end|>").?;
    meas.on = true;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const v = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        const name = v.get("name").?.string;
        const ids = try tok.encodeSegments(a, (try chat.encode(a, .openai, v.get("req").?.string, .{ .stable_effort = true })).segments);
        const ext = try tok.encodeSegments(a, (try chat.encode(a, .openai, v.get("ext").?.string, .{ .stable_effort = true })).segments);
        var end = ext.len;
        while (end > ids.len and ext[end - 1] != im_end) end -= 1;
        if (end <= ids.len or !std.mem.eql(u32, ids, ext[0..ids.len])) {
            std.debug.print("replay {s}: the prompt is not the start of the chat with the reply ({d}, {d} tokens): left out\n", .{ name, ids.len, ext.len });
            continue;
        }
        const want = ext[ids.len..end];
        sampler.forced = want;
        sampler.forced_at = 0;
        meas.hist = @splat(@splat(0));
        meas.sums = @splat(.{});
        meas.n = 0;
        var sink: Sink = .{};
        const t0 = engine.Gpu.now();
        _ = session.generateStream(a, ids, want.len, null, .{ .temperature = 1, .top_p = 0.95, .top_k = 20 }, &sink, Sink.on) catch |e| {
            std.debug.print("replay {s}: {s}\n", .{ name, @errorName(e) });
            continue;
        };
        std.debug.print("replay {s}: prompt {d} reply {d} got {d} ms {d};", .{ name, ids.len, want.len, sink.n, (engine.Gpu.now() - t0) / 1_000_000 });
        for (meas.hist, 0..) |r, k| for (r, 0..) |c, n| if (c > 0) std.debug.print(" {d}:{d}:{d}", .{ k, n, c });
        std.debug.print("\n", .{});
        meas.rounds = 0;
        meas.tell(ids.len);
    }
}
