// expect: has no member named 'io'
const std = @import("std");
test { _ = std.io.getStdOut(); }
