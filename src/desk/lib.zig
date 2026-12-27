//! A system library's functions, looked up when first wanted (no build dependency).
const libc = @import("../sys/pc.zig").c;

/// Every field of T is a pointer to the function of its name. Null: the library or one is missing.
pub fn load(comptime T: type, name: [*:0]const u8) ?T {
    const lib = libc.dlopen(name, .{ .LAZY = true }) orelse return null;
    var t: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |f| {
        @field(t, f) = @ptrCast(@alignCast(libc.dlsym(lib, f ++ "") orelse return null));
    }
    return t;
}
