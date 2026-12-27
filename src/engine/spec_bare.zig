//! Numbered listings ("  12\ttext", "12: text", "12|text", "12→text") found in a chat's text,
//! and their lines without the numbers: a second source for the long copy (spec_copy), as the
//! model writes such a file back without them. Only drafts come from it, so a wrong guess
//! about what is a number costs speed alone. The listing itself stays a source as before.
const std = @import("std");

/// Lines counting up by one with the same separator that make a listing.
const least_lines = 3;

pub const Listing = struct {
    line: std.ArrayList(u8) = .empty, // the unfinished line
    body: std.ArrayList(u8) = .empty, // the listing's lines from their separator on
    lines: usize = 0,
    next: u64 = 0,
    sep: []const u8 = "",
    spaced: bool = true, // every line so far has a space after its separator, or nothing

    pub fn deinit(l: *Listing, gpa: std.mem.Allocator) void {
        l.line.deinit(gpa);
        l.body.deinit(gpa);
    }

    pub fn reset(l: *Listing) void {
        l.line.clearRetainingCapacity();
        l.clear();
    }

    fn clear(l: *Listing) void {
        l.body.clearRetainingCapacity();
        l.lines = 0;
        l.spaced = true;
    }

    const Numbered = struct { n: u64, sep: []const u8, rest: []const u8 };

    fn parse(s: []const u8) ?Numbered {
        var i: usize = 0;
        while (i < s.len and i < 12 and (s[i] == ' ' or s[i] == '\t')) i += 1;
        const first = i;
        var n: u64 = 0;
        while (i < s.len and i - first < 9 and std.ascii.isDigit(s[i])) : (i += 1) n = 10 * n + (s[i] - '0');
        if (i == first) return null;
        while (i < s.len and s[i] == ' ') i += 1;
        for ([_][]const u8{ "\t", ":", "|", "→" }) |sep|
            if (std.mem.startsWith(u8, s[i..], sep)) return .{ .n = n, .sep = sep, .rest = s[i + sep.len ..] };
        return null;
    }

    /// The next text of the chat. A listing that ended is added to out without its numbers.
    pub fn feed(l: *Listing, gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u8)) !void {
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
            try l.line.appendSlice(gpa, rest[0..end]);
            rest = rest[end + 1 ..];
            try l.whole(gpa, out);
            l.line.clearRetainingCapacity();
        }
        try l.line.appendSlice(gpa, rest);
    }

    fn whole(l: *Listing, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const x = parse(l.line.items);
        if (l.lines > 0 and (x == null or x.?.n != l.next or !std.mem.eql(u8, x.?.sep, l.sep))) {
            if (l.lines >= least_lines) try l.emit(gpa, out);
            l.clear();
        }
        const y = x orelse return;
        l.sep = y.sep;
        l.next = y.n + 1;
        l.lines += 1;
        // (a tab or an arrow is followed by the line itself; ":" and "|" often by a space more)
        const bare_rest = std.mem.trimEnd(u8, y.rest, "\r");
        if (y.sep[0] != ':' and y.sep[0] != '|' or (bare_rest.len > 0 and bare_rest[0] != ' ')) l.spaced = false;
        try l.body.appendSlice(gpa, y.rest);
        try l.body.append(gpa, '\n');
    }

    fn emit(l: *Listing, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        var it = std.mem.splitScalar(u8, l.body.items[0 .. l.body.items.len - 1], '\n');
        while (it.next()) |s| {
            try out.appendSlice(gpa, s[@intFromBool(l.spaced and s.len > 0 and s[0] == ' ')..]);
            try out.append(gpa, '\n');
        }
    }
};

const testing = std.testing;

fn strip(text: []const u8, step: usize) ![]u8 {
    var l: Listing = .{};
    defer l.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var i: usize = 0;
    while (i < text.len) : (i += step) try l.feed(testing.allocator, text[i..@min(text.len, i + step)], &out);
    return out.toOwnedSlice(testing.allocator);
}

test "numbered listing: the usual formats lose their numbers, other text gives nothing" {
    const long_c: *const [20_000]u8 = &@splat('x');
    for ([_][2][]const u8{
        .{ "a:\n     1\tfn f() {\n     2\t\n     3\t    x\n     4\t}\ndone\n", "fn f() {\n\n    x\n}\n" },
        .{ "9→a\n10→  b\n11→c\n\n", "a\n  b\nc\n" },
        .{ "00001| a\n00002|   b\n00003| \n00004| c\n\n", "a\n  b\n\nc\n" },
        .{ "1: a\n2:\n3:     b\n\n", "a\n\n    b\n" },
        .{ "7:a\n8:    b\n9:}\n\n", "a\n    b\n}\n" },
        .{ "1 | a\n2 | b\n3 | c\n\n", "a\nb\nc\n" },
        .{ "1\ta\r\n2\t\r\n3\tc\r\n\r\n", "a\r\n\r\nc\r\n" },
        // lines that begin with digits themselves lose the listing's number only
        .{ "1\t2024 was\n2\t2025: is\n3\t12\t13\n\n", "2024 was\n2025: is\n12\t13\n" },
        .{ "1\t" ++ long_c ++ "\n2\tb\n3\tc\n\n", long_c ++ "\nb\nc\n" },
        // a number missing or out of order ends the listing: each part on its own
        .{ "1\ta\n2\tb\n3\tc\n5\te\n6\tf\n7\tg\n\n", "a\nb\nc\ne\nf\ng\n" },
        .{ "1\ta\n2\tb\nthree\n4\td\n5: e\n6\tf\n\n", "" },
        .{ "1. a\n2. b\n3. c\n2024 x\n2025 y\n2026 z\n1\n2\n3\n\n", "" },
        .{ "1\ta\n2\tb\n3\tc", "" }, // (not ended yet)
    }) |c| for ([_]usize{ 1, 7, 1 << 20 }) |step| {
        const got = try strip(c[0], step);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[1], got);
    };
}
