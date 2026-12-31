//! Whether a JSON text is nested deeper than anybody means it. std's writer has no room for
//! 200,000 brackets and ends the program (a reply's arguments can hold them), so what is this
//! deep is refused where it comes in.
const std = @import("std");

pub const most = 100;

/// Counts brackets outside of strings; a text that is no JSON is only counted.
pub fn tooDeep(s: []const u8) bool {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfAnyPos(u8, s, i, "[]{}\"")) |k| {
        i = k + 1;
        switch (s[k]) {
            '[', '{' => {
                n += 1;
                if (n > most) return true;
            },
            ']', '}' => n -|= 1,
            else => while (i < s.len) : (i += 1) switch (s[i]) {
                '\\' => i += 1,
                '"' => {
                    i += 1;
                    break;
                },
                else => {},
            },
        }
    }
    return false;
}

/// A call's arguments as they are kept: those that are too deep are no arguments, and the tool
/// tells the model so.
pub fn arguments(s: []const u8) []const u8 {
    return if (tooDeep(s)) "\"refused: nested deeper than 100\"" else s;
}

test "json: a hundred levels pass, more do not; brackets in strings do not count" {
    const a = std.testing.allocator;
    const open: [300]u8 = @splat('[');
    try std.testing.expect(!tooDeep(open[0..100]) and tooDeep(open[0..101]));
    const flat = try std.mem.concat(a, u8, &.{ "{\"a\\\"b\":\"", &open, "\",\"c\":[1,{\"d\":[]}]}" });
    defer a.free(flat);
    try std.testing.expect(!tooDeep(flat));
    try std.testing.expectEqualStrings("{\"a\":[]}", arguments("{\"a\":[]}"));
    try std.testing.expect(arguments(&open)[0] == '"');
    var many: [1000]u8 = undefined; // side by side is not deep
    for (&many, 0..) |*c, i| c.* = if (i % 2 == 0) '[' else ']';
    try std.testing.expect(!tooDeep(&many));
}
