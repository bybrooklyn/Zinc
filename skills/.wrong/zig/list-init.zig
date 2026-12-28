// expect: has no member named 'init'
const std = @import("std");
test { _ = std.ArrayList(u8).init(std.testing.allocator); }
