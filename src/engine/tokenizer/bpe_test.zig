//! Tests of bpe.zig.
const std = @import("std");
const bpe = @import("bpe.zig");
const byte_unicode = bpe.byte_unicode;
const rev_table = bpe.rev_table;
const unicodeToByte = bpe.unicodeToByte;
const Tokenizer = bpe.Tokenizer;

test "BPE tokenizer: Qwen4 GPT-2 byte-level unicode (spaces Ġ, newlines Ċ, special tokens) exact round-trip" {
    const alloc = std.testing.allocator;
    const hf_json =
        \\{"added_tokens":[{"id":7,"content":"<|im_end|>","special":true}],
        \\ "model":{"type":"BPE","vocab":{"h":0,"i":1,"\u0120":2,"g":3,"o":4,"\u010a":5,"\u0120go":6},
        \\ "merges":["\u0120 g","\u0120g o"]}}
    ;
    var tok = try Tokenizer.loadHuggingFaceJson(alloc, hf_json);
    defer tok.deinit();
    try std.testing.expect(tok.byte_level_unicode);

    const ids = try tok.encode(alloc, "hi go\n<|im_end|>");
    defer alloc.free(ids);
    const dec = try tok.decode(alloc, ids);
    defer alloc.free(dec);
    try std.testing.expectEqualStrings("hi go\n<|im_end|>", dec);
}

test "merges: [left, right] arrays load, and the list order decides, not the merged id (#181, #182)" {
    const alloc = std.testing.allocator;
    // "bc" has the lower id but the later merge: "abc" must give [ab, c]
    const vocab = "\"vocab\":{\"a\":0,\"b\":1,\"c\":2,\"bc\":3,\"ab\":4}";
    inline for (.{ "[\"a b\",\"b c\"]", "[[\"a\",\"b\"],[\"b\",\"c\"]]" }) |list| {
        var tok = try Tokenizer.loadHuggingFaceJson(alloc, "{\"model\":{" ++ vocab ++ ",\"merges\":" ++ list ++ "}}");
        defer tok.deinit();
        var got: std.ArrayList(u32) = .empty;
        defer got.deinit(alloc);
        try tok.bpePiece(alloc, "abc", &got);
        try std.testing.expectEqualSlices(u32, &.{ 4, 2 }, got.items);
        var want: std.ArrayList(u32) = .empty;
        defer want.deinit(alloc);
        try tok.bpeRef(alloc, "abc", &want);
        try std.testing.expectEqualSlices(u32, &.{ 4, 2 }, want.items);
    }
    try std.testing.expectError(error.InvalidTokenizerJson, Tokenizer.loadHuggingFaceJson(alloc, "{\"model\":{\"vocab\":{},\"merges\":[[\"a\"]]}}"));
}

test "ASCII raw input keeps existing special tokens and cannot create new ones" {
    const alloc = std.testing.allocator;
    var tok = try Tokenizer.loadHuggingFaceJson(alloc,
        \\{"added_tokens":[{"id":5,"content":"<ok>","special":true},{"id":6,"content":"<é>","special":true}],
        \\ "model":{"type":"BPE","vocab":{"<":0,"o":1,"k":2,">":3,"e":4},"merges":[]}}
    );
    defer tok.deinit();
    const ids = try tok.encodeAscii(alloc, "<é><ok><o🙂k>é");
    defer alloc.free(ids);
    try std.testing.expectEqualSlices(u32, &.{ 6, 5, 0, 1, 2, 3, 4 }, ids);
}

fn loadAndCheck(alloc: std.mem.Allocator, json: []const u8) !void {
    var tok = try Tokenizer.loadHuggingFaceJson(alloc, json);
    defer tok.deinit();
    // every reverse-map key is the live string of the id it maps to
    var it = tok.bytes_to_id.iterator();
    while (it.next()) |kv| try std.testing.expect(kv.key_ptr.ptr == tok.id_to_bytes[kv.value_ptr.*].ptr);
}

test "added tokens and repeated ids leave no dangling reverse-map keys" {
    const json =
        \\{"added_tokens":[{"id":1,"content":"<x>"},{"id":2,"content":"c"},{"id":4,"content":"<y>"}],
        \\ "model":{"vocab":{"a":0,"b":1,"c":2,"d":3,"e":3},"merges":["a b"]}}
    ;
    try loadAndCheck(std.testing.allocator, json);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loadAndCheck, .{json});
}

test "heap BPE agrees with the quadratic reference" {
    const alloc = std.testing.allocator;
    // synthetic vocab with chains and ties: ids a=0,b=1,c=2,aa=3,ab=4,ba=5,aaa=6,aab=7,abc=8,aaaa=9,baba=10,abab=11
    const vocab = [_][]const u8{ "a", "b", "c", "aa", "ab", "ba", "aaa", "aab", "abc", "aaaa", "baba", "abab" };
    const merges = [_][3]u32{ .{ 0, 0, 3 }, .{ 0, 1, 4 }, .{ 1, 0, 5 }, .{ 3, 0, 6 }, .{ 3, 1, 7 }, .{ 4, 2, 8 }, .{ 3, 3, 9 }, .{ 5, 5, 10 }, .{ 4, 4, 11 } };
    var tok = try Tokenizer.init(alloc, &vocab, &merges, &.{});
    defer tok.deinit();
    var rng = std.Random.DefaultPrng.init(0xB9E5);
    const rnd = rng.random();
    const alpha = "abc";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var it: usize = 0;
    while (it < 5000) : (it += 1) {
        text.clearRetainingCapacity();
        const len = rnd.intRangeLessThan(usize, 0, 64);
        var k: usize = 0;
        while (k < len) : (k += 1) try text.append(alloc, alpha[rnd.intRangeLessThan(usize, 0, alpha.len)]);
        var got: std.ArrayList(u32) = .empty;
        defer got.deinit(alloc);
        var want: std.ArrayList(u32) = .empty;
        defer want.deinit(alloc);
        try tok.bpePiece(alloc, text.items, &got);
        try tok.bpeRef(alloc, text.items, &want);
        std.testing.expectEqualSlices(u32, want.items, got.items) catch |e| {
            std.debug.print("mismatch on {s}\n", .{text.items});
            return e;
        };
    }
}

test "encodeStable: every committed token is a prefix of the one-shot tokenization" {
    const testing = std.testing;
    const alloc = std.testing.allocator;
    var tok = try Tokenizer.init(alloc, &.{ "a", "b", "c", " ", "\n", "ab", "abc", "bc", "Ġa", "Ċ" }, &.{ .{ 0, 1, 6 }, .{ 6, 2, 7 }, .{ 3, 0, 8 } }, &.{});
    defer tok.deinit();
    const texts = [_][]const u8{
        "abcabcab abc\nabc a",
        "aaaa bbbb\n\ncccc aaaa",
        "don't stop believin' hold on",
        "123 4567\n89 0 abcabc",
        "a b c a b c connecting words here",
    };
    for (texts) |text| {
        const full = try tok.encodeOrdinary(alloc, text);
        defer alloc.free(full);
        var from: usize = 0;
        var committed: std.ArrayList(u32) = .empty;
        defer committed.deinit(alloc);
        var cut: usize = 0;
        while (cut < text.len) : (cut += 7) {
            const n = @min(text.len, cut + 7);
            const r = try tok.encodeStable(alloc, from, text[0..n]);
            defer alloc.free(r.ids);
            try committed.appendSlice(alloc, r.ids);
            from = r.end;
            try testing.expect(std.mem.startsWith(u32, full, committed.items));
        }
        const tail = try tok.encodeOrdinary(alloc, text[from..]);
        defer alloc.free(tail);
        try committed.appendSlice(alloc, tail);
        try testing.expectEqualSlices(u32, full, committed.items); // the tail at the end joins up
    }
}

test "audit-timing: 64KiB run of one letter" {
    const a = std.testing.allocator;
    var vocab: std.ArrayList([]const u8) = .empty;
    defer vocab.deinit(a);
    var merges: std.ArrayList([3]u32) = .empty;
    defer merges.deinit(a);
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(a);
    try s.append(a, 'a');
    try vocab.append(a, try a.dupe(u8, s.items));
    var id: u32 = 0;
    while (s.items.len < 65536) {
        const cur = s.items.len;
        try s.ensureTotalCapacity(a, cur * 2);
        s.appendNTimesAssumeCapacity('a', cur);
        try vocab.append(a, try a.dupe(u8, s.items));
        try merges.append(a, .{ id, id, id + 1 });
        id += 1;
    }
    var tok = try Tokenizer.init(a, vocab.items, merges.items, &.{});
    defer tok.deinit();
    for (vocab.items) |v| a.free(v);
    const text = try a.alloc(u8, 65536);
    defer a.free(text);
    @memset(text, 'a');
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    const ids = try tok.encode(a, text);
    defer a.free(ids);
    const ms = @divTrunc(t0.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).nanoseconds, std.time.ns_per_ms);
    std.debug.print("audit-timing bpe: 64KiB one-letter {d} ms, {d} ids\n", .{ ms, ids.len });
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(u32, 16), ids[0]);
    try std.testing.expect(ms < 1000);
}

test "ignore_merges: a piece that is a vocabulary token encodes to that one token" {
    const alloc = std.testing.allocator;
    var tok = try Tokenizer.loadHuggingFaceJson(alloc,
        \\{"model":{"type":"BPE","ignore_merges":true,"vocab":{"a":0,"b":1,"c":2,"bc":3,"abc":4},"merges":["b c"]}}
    );
    defer tok.deinit();
    const ids = try tok.encodeOrdinary(alloc, "abc");
    defer alloc.free(ids);
    try std.testing.expectEqualSlices(u32, &.{4}, ids);

    var tok2 = try Tokenizer.loadHuggingFaceJson(alloc,
        \\{"model":{"type":"BPE","vocab":{"a":0,"b":1,"c":2,"bc":3,"abc":4},"merges":["b c"]}}
    );
    defer tok2.deinit();
    const ids2 = try tok2.encodeOrdinary(alloc, "abc");
    defer alloc.free(ids2);
    try std.testing.expectEqualSlices(u32, &.{ 0, 3 }, ids2);

    var tok3 = try Tokenizer.loadHuggingFaceJson(alloc,
        \\{"model":{"type":"BPE","ignore_merges":true,"vocab":{"Ġ":0,"a":1,"b":2,"Ġab":3},"merges":[]}}
    );
    defer tok3.deinit();
    try std.testing.expect(tok3.byte_level_unicode);
    const ids3 = try tok3.encodeOrdinary(alloc, " ab");
    defer alloc.free(ids3);
    try std.testing.expectEqualSlices(u32, &.{3}, ids3);
}

test "unicodeToByte: O(1) reverse table inverts every byte and rejects others" {
    try std.testing.expectEqual(@as(usize, 324), rev_table.len);
    for (0..256) |b| {
        const byte: u8 = @intCast(b);
        try std.testing.expectEqual(@as(?u8, byte), unicodeToByte(byte_unicode.codepoints[b]));
        try std.testing.expectEqual(@as(?u8, byte), rev_table[byte_unicode.codepoints[b]]);
    }
    try std.testing.expectEqual(@as(?u8, null), unicodeToByte(0x4E00));
}

test "ASCII output uses decoded bytes and keeps ASCII control tokens and EOS" {
    const alloc = std.testing.allocator;
    const json =
        \\{"added_tokens":[{"id":8,"content":"<|im_start|>"},{"id":9,"content":"<|im_end|>"},
        \\ {"id":10,"content":"<think>"},{"id":11,"content":"</think>"},
        \\ {"id":12,"content":"<tool_call>"},{"id":13,"content":"</tool_call>"},
        \\ {"id":14,"content":"\u0001"},{"id":15,"content":"é"},{"id":18,"content":"<|endoftext|>"}],
        \\ "model":{"vocab":{"":0,"\u0120hi":1,"\u010a\u010d\u0109":2,"\u0100":3,"é":4,
        \\ "hello":5,"\u0120":6,"\u0121":7}}}
    ;
    var tok = try Tokenizer.loadHuggingFaceJson(alloc, json);
    defer tok.deinit();
    const allowed = try tok.asciiOutputIds(alloc, 18, 16);
    defer alloc.free(allowed);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 5, 6, 8, 9, 10, 11, 12, 13, 14, 16 }, allowed);
}
