//! What a command did to files that were here before the chat, said right after it (coder.zig):
//! which it deleted, who has a copy, and which nothing has a copy of. The model has deleted a
//! test file whose name it wanted for a script of its own, so it hears of it at once.
const std = @import("std");

/// The user has to see this, whatever else is folded away (display.zig).
pub const lost = "Gone for good, /undo has no copy: ";
const shell = @import("../../../agent_tools/shell/shell.zig");
const undo_zig = @import("../../../agent_tools/undo/undo.zig");
const Undo = undo_zig.Undo;
const Allocator = std.mem.Allocator;

const max_files = 500; // put back into the sandbox's /tmp for the model; /undo has the rest too
const max_bytes = 256 << 20;

pub const Said = struct { model: []const u8 = "", user: []const u8 = "" };

const Names = struct {
    list: std.ArrayList([]const u8) = .empty,

    fn add(n: *Names, a: Allocator, x: undo_zig.Change) !void {
        try n.list.append(a, x.path);
    }

    fn text(n: *const Names, a: Allocator, most: usize) ![]const u8 {
        const l = n.list.items;
        const k = if (l.len > most + 1) most else l.len;
        const names = try std.mem.join(a, ", ", l[0..k]);
        return if (k == l.len) names else std.fmt.allocPrint(a, "{s} and {d} more", .{ names, l.len - k });
    }
};

/// Of the steps from `since` on. `tmp`: the sandbox's /tmp, where copies of the deleted go.
pub fn tell(a: Allocator, u: *Undo, tmp: ?[]const u8, since: usize) !Said {
    var all: Names = .{};
    var here: Names = .{}; // in /tmp/deleted now
    var git: Names = .{};
    var undo: Names = .{};
    var none: Names = .{};
    var bytes: u64 = 0;
    for (try u.lost(a, since)) |x| {
        try all.add(a, x);
        const f = x.was.file;
        if (f.kept()) {
            const fits = here.list.items.len < max_files and (f.big != 0 or bytes + f.size <= max_bytes);
            if (fits and put(a, u, tmp, x)) {
                if (f.big == 0) bytes += f.size;
                try here.add(a, x);
            } else try undo.add(a, x);
        } else if (f.oid != null) try git.add(a, x) else try none.add(a, x);
    }
    var over: Names = .{};
    for (try u.overwritten(a, since)) |x| try over.add(a, x);

    var out: std.ArrayList(u8) = .empty;
    if (all.list.items.len > 0) {
        try out.print(a, "\n[This deleted files that were here before you: {s}.", .{try all.text(a, 10)});
        if (none.list.items.len < all.list.items.len) {
            try out.appendSlice(a, " Unless the user asked for that, bring them back now: ");
            const n = all.list.items.len;
            var parts: std.ArrayList([]const u8) = .empty;
            if (here.list.items.len == n) try parts.append(a, "copies are in " ++ @import("../../../agent_tools/shell/shell.zig").own_tmp ++ "/deleted") else if (here.list.items.len > 0)
                try parts.append(a, try std.fmt.allocPrint(a, "copies of {s} are in " ++ @import("../../../agent_tools/shell/shell.zig").own_tmp ++ "/deleted", .{try here.text(a, 10)}));
            if (git.list.items.len == n) try parts.append(a, "git restore has them") else if (git.list.items.len > 0)
                try parts.append(a, try std.fmt.allocPrint(a, "git restore has {s}", .{try git.text(a, 10)}));
            if (undo.list.items.len > 0) try parts.append(a, try std.fmt.allocPrint(a, "only /undo, which the user types, has {s}", .{try undo.text(a, 10)}));
            try out.appendSlice(a, try std.mem.join(a, ", ", parts.items));
            try out.appendSlice(a, ". Either way say in your answer that they were deleted or restored.");
        }
        if (none.list.items.len > 0) try out.print(a, " Nothing has a copy of {s}, not even /undo: gone for good. Tell the user exactly that.", .{try none.text(a, 20)});
        try out.append(a, ']');
    }
    if (over.list.items.len > 0) try out.print(a, "\n[This changed {s}, and nothing has a copy of what was in there before, not even /undo. Tell the user exactly that.]", .{try over.text(a, 20)});

    try none.list.appendSlice(a, over.list.items);
    return .{ .model = out.items, .user = if (none.list.items.len == 0) "" else try std.fmt.allocPrint(a, lost ++ "{s}", .{try none.text(a, 6)}) };
}

/// A copy in the sandbox's /tmp.
fn put(a: Allocator, u: *Undo, tmp: ?[]const u8, x: undo_zig.Change) bool {
    const path = std.fs.path.join(a, &.{ "deleted", x.path }) catch return false;
    const f = shell.into(u.io, tmp orelse return false, path) catch return false;
    defer f.close(u.io);
    u.give(x.was.file, f) catch return false;
    return true;
}
