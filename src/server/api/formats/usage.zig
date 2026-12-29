//! `usage` of a chat completion: also how much of the prompt was still held from earlier turns, and
//! how much of the reply was thinking (what clients show as cached and reasoning tokens).
const std = @import("std");

pub const Chat = struct {
    prompt_tokens: usize,
    completion_tokens: usize,
    total_tokens: usize,
    prompt_tokens_details: struct { cached_tokens: usize },
    completion_tokens_details: struct { reasoning_tokens: usize },

    pub fn of(prompt: usize, cached: usize, produced: usize, reasoning: usize) Chat {
        return .{
            .prompt_tokens = prompt,
            .completion_tokens = produced,
            .total_tokens = prompt + produced,
            .prompt_tokens_details = .{ .cached_tokens = @min(cached, prompt) },
            .completion_tokens_details = .{ .reasoning_tokens = @min(reasoning, produced) },
        };
    }
};

test "the usage object is OpenAI's" {
    var buf: [256]u8 = undefined;
    const want = "{\"prompt_tokens\":9,\"completion_tokens\":5,\"total_tokens\":14,\"prompt_tokens_details\":{\"cached_tokens\":7},\"completion_tokens_details\":{\"reasoning_tokens\":2}}";
    try std.testing.expectEqualStrings(want, try std.fmt.bufPrint(&buf, "{f}", .{std.json.fmt(Chat.of(9, 7, 5, 2), .{})}));
}
