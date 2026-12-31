//! Anthropic's own web search, in place of Zinc's for its models: which of them have it, how it
//! stands in a request, and what Zinc does where it is switched off. (docs/29)
const std = @import("std");
const Entry = @import("../models/table.zig").Entry;
const Model = @import("../models/model.zig").Model;
const as_messages = @import("as_messages.zig");
const find = std.ascii.findIgnoreCase;

/// Zinc's search goes under this name beside it. (To take one away and give the other in the
/// middle of a chat would cost the chat its cache.)
pub const spare = "web_search_zinc";
const spare_about = "Zinc's own web search. Only for when web_search gives an error: then use this one, and do not try that one again.";
pub const dollars = 0.01; // for one search; one that failed costs nothing
const most = 20; // of one request: it could go on for long

/// `sorts`: it searches from code that keeps what counts, and the rest never comes into the chat.
/// `whole`: it reads all that was found, about 9,000 tokens a search.
pub const Way = enum { none, whole, sorts };

var off: std.atomic.Value(bool) = .init(false); // not allowed for this account
var whole_only: std.atomic.Value(bool) = .init(false);
var news: std.atomic.Value(News) = .init(.none);
const News = enum(u8) { none, off, failed, told };

pub fn way(e: *const Entry, m: *const Model, wanted: bool) Way {
    if (!wanted or !as_messages.its(e) or off.load(.acquire)) return .none;
    const v = as_messages.version_(m.id) orelse 0;
    if (!(m.search orelse (v >= 405))) return .none;
    return if ((m.sorts orelse (v >= 406)) and !whole_only.load(.acquire)) .sorts else .whole;
}

/// The model has two computers then, and one of them is not the user's.
pub const rule = "\n\nweb_search runs at Anthropic. Code execution (Python, bash) belongs to it alone, to sort what a search found (await web_search({\"query\": q}) gives JSON as text there: json.loads it): that is Anthropic's computer. The user's project is not there, and no file written there reaches the user. Files and commands go through Zinc's tools. Sources: what you take from a direct web_search is marked with its page by itself, so write no numbers and no list of sources for it. For what came through code, put a link behind it: [title](address).";

pub fn tool(w: *std.Io.Writer, how: Way) !void {
    try w.print("{{\"type\":\"web_search_20260318\",\"name\":\"web_search\",\"max_uses\":{d}{s}}}", .{ most, if (how == .whole) ",\"allowed_callers\":[\"direct\"]" else "" });
}

pub fn about(name: []const u8, how: Way, its_: []const u8) struct { []const u8, []const u8 } {
    return if (how != .none and std.mem.eql(u8, name, "web_search")) .{ spare, spare_about } else .{ name, its_ };
}

/// A request was refused for the search in it: it goes on in another way. False: that is not what is wrong.
pub fn refused(how: Way, say: []const u8) bool {
    if (how == .none) return false;
    if (how == .sorts and find(say, "allowed_callers") != null) {
        whole_only.store(true, .release);
        return true;
    }
    if (find(say, "web search") == null and find(say, "web_search") == null) return false;
    for ([_][]const u8{ "not enabled", "disabled", "not available", "not supported", "does not support", "not allowed" }) |x| {
        if (find(say, x) != null) break;
    } else return false;
    if (!off.swap(true, .acq_rel)) news.store(.off, .release);
    return true;
}

/// The model took Zinc's.
pub fn stepsIn() void {
    _ = news.cmpxchgStrong(.none, .failed, .acq_rel, .monotonic);
}

/// What the user is to know of it, once.
pub fn told() []const u8 {
    const x = news.load(.acquire);
    if (x == .none or x == .told) return "";
    news.store(.told, .release);
    return if (x == .off) "Web search is switched off for your Anthropic account, so Zinc searches itself. platform.claude.com/settings/capabilities switches it on." else "Anthropic's web search gave an error, so Zinc searched itself.";
}

pub fn again() void { // tests
    off.store(false, .release);
    whole_only.store(false, .release);
    news.store(.none, .release);
}

test "own search: who has it, and what is said once when it is off" {
    defer again();
    const e = @import("../models/table.zig").find("anthropic").?.*;
    const eql = std.testing.expectEqual;
    try eql(Way.sorts, way(&e, &.{ .id = "claude-opus-5-6" }, true));
    try eql(Way.none, way(&e, &.{ .id = "claude-opus-5-6" }, false));
    try eql(Way.whole, way(&e, &.{ .id = "claude-haiku-4-5-20251001" }, true));
    try eql(Way.none, way(&e, &.{ .id = "claude-opus-5-6", .search = false }, true)); // what Anthropic says of it counts
    try eql(Way.whole, way(&e, &.{ .id = "claude-new", .search = true, .sorts = false }, true));
    var other = e;
    other.url = "https://openrouter.ai/api/v1";
    try eql(Way.none, way(&other, &.{ .id = "claude-opus-5-6" }, true));
    try std.testing.expect(!refused(.sorts, "messages.1: `web_search` tool use with id `s` was found without a corresponding `web_search_tool_result` block"));
    try std.testing.expect(refused(.sorts, "tools.1: set allowed_callers to [\"direct\"]"));
    try eql(Way.whole, way(&e, &.{ .id = "claude-opus-5-6" }, true));
    stepsIn();
    try std.testing.expect(told().len > 0 and told().len == 0 and refused(.whole, "Web search is not enabled for this organization."));
    try eql(Way.none, way(&e, &.{ .id = "claude-opus-5-6" }, true));
    try std.testing.expect(told().len > 0 and told().len == 0);
}
