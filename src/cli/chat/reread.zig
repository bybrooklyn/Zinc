//! The same cut read again: the model has those lines already, so it gets a line instead of them.
//! Only while the first answer is whole in what it is sent (trim.zig takes old output out) and the
//! file is the same. Else the text again.
const std = @import("std");
const Coder = @import("coder.zig").Coder;
const Result = @import("../../tools/tool.zig").Result;
const Allocator = std.mem.Allocator;

pub const Cuts = struct {
    /// The last cut reads: the answer's hash, and the whole file's.
    at: [8][2]u64 = @splat(.{ 0, 0 }),
    n: usize = 0,
};

pub fn answer(c: *Coder, a: Allocator, r: Result) !Result {
    // (a subagent's conversation is another one)
    if (!r.ok or r.version == 0 or c.helper) return r;
    const more = std.mem.lastIndexOf(u8, r.text, "[more: read_file ") orelse return r;
    const head = std.mem.indexOfScalar(u8, r.text, '\n') orelse return r;
    const key: [2]u64 = .{ std.hash.Wyhash.hash(0, r.text), r.version };
    for (c.cuts.at) |k| if (std.meta.eql(k, key) and shown(c, r.text)) {
        var out = r;
        out.text = try std.fmt.allocPrint(a, "{s}: the same as your read above, which you still have; the file has not changed.\n{s}", .{ std.mem.trimEnd(u8, r.text[0..head], ":"), r.text[more..] });
        return out;
    };
    c.cuts.at[c.cuts.n % c.cuts.at.len] = key;
    c.cuts.n += 1;
    return r;
}

fn shown(c: *const Coder, text: []const u8) bool {
    const x = c.chat orelse return false;
    for (x.convo.msgs.items) |m|
        if (m.role == .tool and m.near == null and m.brief == null and std.mem.startsWith(u8, m.content, text)) return true;
    return false;
}
