//! `/feedback`'s own parts: draft parsing, scrubbing, and the filled-in link.
//! Nothing here runs `gh` or touches the network.
const std = @import("std");
const fb = @import("feedback.zig");

test "/feedback: a draft stands between the marker lines, title first" {
    const t = std.testing;
    const d = fb.parseDraft("Here it is:\n--- ISSUE ---\nTitle: Crash on save\n\nIt loses the file.\n--- END ISSUE ---\nType /feedback send.").?;
    try t.expectEqualStrings("Crash on save", d.title);
    try t.expectEqualStrings("It loses the file.", d.body);
    // the last draft in a message is the current one
    const two = fb.parseDraft("--- ISSUE ---\nTitle: First\n\nOne.\n--- END ISSUE ---\n--- ISSUE ---\nTitle: Second\n\nTwo.\n--- END ISSUE ---").?;
    try t.expectEqualStrings("Second", two.title);
    try t.expect(fb.parseDraft("no markers here") == null);
    try t.expect(fb.parseDraft("--- ISSUE ---\nTitle: X\n\nNo end.\n") == null);
    try t.expect(fb.parseDraft("--- ISSUE ---\nNo title line.\nBody.\n--- END ISSUE ---") == null);
    try t.expect(fb.parseDraft("--- ISSUE ---\nTitle: \nBody.\n--- END ISSUE ---") == null);
}

test "/feedback: the task asks, never invents, and only the draft is between the markers" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = (try fb.expand(a, "/feedback the save crash")).?;
    try t.expect(std.mem.indexOf(u8, got, "Never invent details") != null);
    try t.expect(std.mem.indexOf(u8, got, "one or two questions at a time") != null);
    try t.expect(std.mem.indexOf(u8, got, fb.start_mark) != null and std.mem.indexOf(u8, got, fb.end_mark) != null);
    try t.expect(std.mem.indexOf(u8, got, "Title:") != null);
    try t.expect(std.mem.indexOf(u8, got, "What this is about: the save crash") != null);
    try t.expect(std.mem.indexOf(u8, got, "/feedback send") != null);
    try t.expect(try fb.expand(a, "/feedback send") == null);
    try t.expect(try fb.expand(a, "/feedbackx") == null);
    try t.expect(try fb.expand(a, "feedback") == null);
    try t.expect(fb.isSendMsg("/feedback send") and fb.isSendMsg("/feedback  SEND "));
    try t.expect(!fb.isSendMsg("/feedback send it") and !fb.isSendMsg("/feedback"));
}

test "/feedback: scrubbing takes out the home, the user name and things that look like keys" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const homes = [_][]const u8{"/home/brook"};
    const s = try fb.scrub(a, "in /home/brook/proj brook typed sk-1234567890abcdef and ghp_1234567890abcdef there", &homes, "brook");
    try t.expect(std.mem.indexOf(u8, s, "[home]/proj") != null);
    try t.expect(std.mem.indexOf(u8, s, "[user] typed") != null);
    try t.expect(std.mem.indexOf(u8, s, "[token]") != null);
    for ([_][]const u8{ "/home/brook", "brook", "sk-1234567890", "ghp_1234567890" }) |x| try t.expect(std.mem.indexOf(u8, s, x) == null);
    // the user name only as a word of its own
    const w = try fb.scrub(a, "brooklyn stays, brook goes", &homes, "brook");
    try t.expect(std.mem.indexOf(u8, w, "brooklyn stays") != null and std.mem.indexOf(u8, w, "[user] goes") != null);
    // assignments and bearer logins
    const v = try fb.scrub(a, "api_key=supersecretvalue and Authorization: Bearer abcdefghij1234 and password: hunter2x9", &homes, "brook");
    try t.expect(std.mem.indexOf(u8, v, "api_key=[token]") != null);
    try t.expect(std.mem.indexOf(u8, v, "abcdefghij1234") == null and std.mem.indexOf(u8, v, "hunter2x9") == null);
    // a long run with letters and digits is a token; plain words and links are not
    const h = try fb.scrub(a, "commit 0123456789abcdef0123456789abcdef0123 seen at https://github.com/bybrooklyn/Zinc/issues/42", &homes, "brook");
    try t.expect(std.mem.indexOf(u8, h, "0123456789abcdef") == null);
    try t.expect(std.mem.indexOf(u8, h, "https://github.com/bybrooklyn/Zinc/issues/42") != null);
    // an e-mail goes whole; only the login of a credentialed URL goes, the link stays
    const m = try fb.scrub(a, "mail brook@example.com or open https://user:hunter2x9@example.com/x", &homes, "brook");
    try t.expect(std.mem.indexOf(u8, m, "example.com or") == null and std.mem.indexOf(u8, m, "hunter2x9") == null);
    try t.expect(std.mem.indexOf(u8, m, "https://[token]@example.com/x") != null);
    const plain = "The save button ignores what I typed, every time.";
    try t.expectEqualStrings(plain, try fb.scrub(a, plain, &homes, "brook"));
}

test "/feedback: the link is encoded, and cut to fit without breaking an escape" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const link = try fb.issueLink(a, "a b&c?", "line one\nline two + plus", fb.url_max);
    try t.expect(std.mem.startsWith(u8, link, fb.new_url ++ "?title=a%20b%26c%3F&body=line%20one%0Aline%20two%20%2B%20plus"));
    try t.expect(std.mem.indexOfScalar(u8, link, ' ') == null);
    const long = try a.alloc(u8, 500);
    @memset(long, 'x');
    const cut = try fb.issueLink(a, "t", long, 200);
    try t.expect(cut.len <= 200);
    try t.expect(std.mem.startsWith(u8, cut, fb.new_url ++ "?title=t&body="));
    try t.expect(std.mem.endsWith(u8, cut, "%0A%0A%28truncated%29"));
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, cut, i, '%')) |at| {
        try t.expect(at + 2 < cut.len and std.ascii.isHex(cut[at + 1]) and std.ascii.isHex(cut[at + 2]));
        i = at + 3;
    }
    // a title too long for the room is cut too, to the same bound
    const big_title = try a.alloc(u8, 500);
    @memset(big_title, 'y');
    const cut2 = try fb.issueLink(a, big_title, long, 200);
    try t.expect(cut2.len <= 200);
}
