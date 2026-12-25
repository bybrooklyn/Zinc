//! One plain line on what a model is good for. It is text and nothing else: no choice in Zinc goes
//! by it, and a model without one works the same.
const std = @import("std");
const Model = @import("model.zig").Model;

const Own = struct { []const u8, []const u8 };
const own: []const Own = @import("says.zon");

/// `m.about` is models.dev's sentence. "": nobody says anything short of it.
pub fn of(buf: *[longest + 4]u8, m: *const Model) []const u8 {
    var best: ?Own = null;
    const id = m.id[if (std.mem.lastIndexOfScalar(u8, m.id, '/')) |i| i + 1 else 0..];
    for (own) |x| for ([_][]const u8{ m.family, id }) |s| if (begins(s, x[0]) and (best == null or best.?[0].len < x[0].len)) {
        best = x;
    };
    if (best) |x| return x[1];
    const s = short(m.about);
    return if (s.len > 0) std.fmt.bufPrint(buf, "For {s}", .{s}) catch "" else "";
}

/// "glm-5.2:cloud" and "gemma4" begin with "glm" and "gemma"; "glmv-turbo" does not.
fn begins(s: []const u8, key: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(s, key)) return false;
    return s.len == key.len or !std.ascii.isAlphabetic(s[key.len]);
}

pub const longest = 48;

/// "Advanced Gemini model for complex reasoning, coding, and multimodal analysis" -> "For complex
/// reasoning". What is it for, and of a list the first: that is still true. All else is left out.
fn short(s: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, s, " for ") orelse return "";
    if (std.mem.indexOfAny(u8, s[0..at], ".;") != null) return ""; // (it speaks of something else by then)
    const rest = s[at + 5 ..];
    var end = rest.len;
    for ([_][]const u8{ ",", ";", ".", " and ", " with ", " that ", " while ", " where " }) |x| end = @min(end, std.mem.indexOf(u8, rest, x) orelse rest.len);
    const part = std.mem.trim(u8, rest[0..end], " ");
    // (one word is mostly half of a list: "for slower, exact work")
    if (std.mem.indexOfScalar(u8, part, ' ') == null or part.len > longest or !std.unicode.utf8ValidateSlice(part)) return "";
    return part;
}

test "says: our own words for the known families, the longest key first; else a true part of the catalogue's" {
    const t = std.testing;
    for ([_]struct { Model, []const u8 }{
        .{ .{ .id = "claude-opus-5-6" }, "Long coding work and hard questions" },
        .{ .{ .id = "anthropic/claude-haiku-5.5" }, "Quick answers, searching, small jobs" },
        .{ .{ .id = "glm-5.2:cloud" }, "Long coding tasks" },
        .{ .{ .id = "glm-5.3-flash", .family = "glm-flash" }, "Coding, fast" },
        .{ .{ .id = "glmv-turbo" }, "" },
        .{ .{ .id = "gemma4:31b-cloud" }, "Chat and small jobs" },
        .{ .{ .id = "x-1", .about = "Advanced Gemini model for complex reasoning, coding, and multimodal analysis" }, "For complex reasoning" },
        .{ .{ .id = "x-2", .about = "Highest-accuracy tier for slower, precision-heavy reasoning" }, "" },
        .{ .{ .id = "x-3", .about = "DeepSeek V4 Pro snapshot with million-token context" }, "" },
        .{ .{ .id = "x-4", .about = "It costs less. Good for long documents" }, "" },
        .{ .{ .id = "x-5" }, "" },
    }) |x| {
        var b: [longest + 4]u8 = undefined;
        try t.expectEqualStrings(x[1], of(&b, &x[0]));
    }
    for (own) |x| try t.expect(x[1].len <= longest and std.ascii.isUpper(x[1][0]) and std.mem.indexOfAny(u8, x[1], ".!") == null);
}
