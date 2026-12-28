// expect: root_source_file
const std = @import("std");
test {
    const o: std.Build.ExecutableOptions = .{ .name = "a", .root_source_file = undefined };
    _ = o;
}
