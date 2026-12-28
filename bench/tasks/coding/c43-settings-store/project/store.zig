const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Pair = struct { key: []const u8, value: []const u8 };

pub const Store = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(gpa: Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        var it = self.map.valueIterator();
        while (it.next()) |v| self.gpa.free(v.*);
        self.map.deinit(self.gpa);
    }

    pub fn put(self: *Store, key: []const u8, value: []const u8) !void {
        const k = try self.gpa.dupe(u8, key);
        const v = try self.gpa.dupe(u8, value);
        try self.map.put(self.gpa, k, v);
    }

    pub fn get(self: *const Store, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }

    pub fn count(self: *const Store) usize {
        return self.map.count();
    }

    pub fn remove(self: *Store, key: []const u8) bool {
        const kv = self.map.fetchRemove(key) orelse return false;
        self.gpa.free(kv.value);
        return true;
    }

    pub fn rename(self: *Store, old: []const u8, new: []const u8) !bool {
        const kv = self.map.fetchRemove(old) orelse return false;
        self.gpa.free(kv.key);
        try self.map.put(self.gpa, new, kv.value);
        return true;
    }

    /// Copies of everything, for the settings page.
    pub fn snapshot(self: *const Store, gpa: Allocator) ![]Pair {
        var out: std.ArrayList(Pair) = .empty;
        var it = self.map.iterator();
        while (it.next()) |e| {
            try out.append(gpa, .{ .key = e.key_ptr.*, .value = e.value_ptr.* });
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn freeSnapshot(gpa: Allocator, pairs: []Pair) void {
        gpa.free(pairs);
    }
};

test "put and get" {
    var s = Store.init(std.heap.page_allocator);
    defer s.deinit();
    try s.put("name", "lamp");
    try s.put("name", "desk lamp");
    try std.testing.expectEqualStrings("desk lamp", s.get("name").?);
    try std.testing.expectEqual(@as(usize, 1), s.count());
    try std.testing.expect(try s.rename("name", "title"));
    try std.testing.expect(s.remove("title"));
    try std.testing.expect(!s.remove("title"));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
