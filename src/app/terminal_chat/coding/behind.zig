//! What a command does to files once it runs in the background. /undo's look at the project ended
//! when it was handed over, and `sleep 3; rm -r x` was lost: gone from the project, not in /undo, and
//! not told. So the project stays watched from then on until the command has ended.
const std = @import("std");
const undo_zig = @import("../../../agent_tools/undo/undo.zig");
const undo_watch = @import("../../../agent_tools/undo/undo_watch.zig");
const Jobs = @import("../../../agent_tools/shell/jobs.zig").Jobs;
const Allocator = std.mem.Allocator;

pub const Behind = struct {
    list: std.ArrayList(One) = .empty,

    const One = struct { w: *undo_watch.Watch, u: *undo_zig.Undo, job: u32 };

    /// Job `id` goes on by itself. False: nothing can be kept of what it does.
    pub fn add(b: *Behind, gpa: Allocator, u: *undo_zig.Undo, id: u32) !bool {
        const w = (undo_watch.begin(u) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false) orelse return false;
        errdefer undo_watch.drop(w);
        w.since = u.steps.items.len;
        try b.list.append(gpa, .{ .w = w, .u = u, .job = id });
        return true;
    }

    /// What those did that have ended by now goes into /undo, with the exchange that is on. True: one still runs.
    pub fn settle(b: *Behind, jobs: ?*Jobs) bool {
        var i: usize = 0;
        while (i < b.list.items.len) {
            const x = b.list.items[i];
            if (jobs) |s| if (s.get(x.job)) |j| if (!j.done.load(.acquire)) {
                i += 1;
                continue;
            };
            undo_watch.end(x.u, x.w, &.{}) catch {};
            _ = b.list.orderedRemove(i);
        }
        return b.list.items.len > 0;
    }

    /// Another chat: its account is not for what they did.
    pub fn forget(b: *Behind) void {
        for (b.list.items) |x| undo_watch.drop(x.w);
        b.list.clearRetainingCapacity();
    }

    pub fn deinit(b: *Behind, gpa: Allocator) void {
        b.forget();
        b.list.deinit(gpa);
    }
};
