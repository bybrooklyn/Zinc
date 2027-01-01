//! "May I?": the question before a command, a change, a page or another tool, for the panel. The title
//! says what it is, the grey line why it asks, and the command itself stands right above the answers.
const std = @import("std");
const panel = @import("../screen/panel.zig");
const tools = @import("../coding/tools.zig");
const plainly = @import("plainly.zig");
const unread = @import("rules.zig").unread;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// What Zinc itself says about its question (coder.zig, `question`). The arguments of a tool that is
/// called are the model's: nothing in them is read as this.
pub const Say = struct {
    ask: []const u8 = "", // the title
    why: []const u8 = "",
    yes: []const u8 = "",
    no: []const u8 = "",
    then: []const u8 = "", // what a yes leads to, beside it
    always: []const u8 = "", // what an "always" covers; "": it is not offered
    path: []const u8 = "",
    logins: bool = false, // it is to run outside the sandbox
    cmd: []const u8 = "", // the command, whole
    hot: []const [2]u32 = &.{}, // the bytes of it that made Zinc ask (hot.zig)
};

pub const Asked = struct { q: panel.Question, always: ?usize = null, no: usize };

/// `own`: `args` are a Say. `about`: what was told of it right before. `cols`: the window's.
pub fn of(a: Allocator, name: []const u8, args: []const u8, own: bool, about_: []const u8, cols: usize) !Asked {
    const say: Say = if (own) std.json.parseFromSliceLeaky(Say, a, args, .{ .ignore_unknown_fields = true }) catch .{} else .{};
    const once = eql(u8, name, @import("../turn.zig").once);
    const command = once or eql(u8, name, "run_command");
    const change = eql(u8, name, "edit_file") or eql(u8, name, "write_file");
    const page = if (eql(u8, name, "fetch_url")) tools.address(a, args) else null; // whole: what would go out shows
    // all that it covers for good can be read, or it is not offered
    const always = if (command and say.always.len > 0) try std.fmt.allocPrint(a, "Run it, and always allow {s}", .{say.always}) else "";
    const all = page == null and (if (always.len > 0) panel.Panel.holds(always, cols) and (try plainly.of(a, always)).ptr == always.ptr else !once);
    // what each answer is called: what then happens, not only yes or no
    const Words = struct { title: []const u8, yes: []const u8, always: []const u8 = "", no: []const u8 };
    const w: Words = if (say.ask.len > 0 and say.cmd.len == 0)
        .{ .title = say.ask, .yes = "Yes", .no = "No" }
    else if (command)
        .{ .title = "Can I run this?", .yes = "Run it", .always = if (always.len > 0) always else "Run it, always in this chat", .no = "Do not run it" }
    else if (change)
        .{ .title = try changeTitle(a, say.path), .yes = "Change it", .always = "Change it, and all others in this chat", .no = "Leave it as it is" }
    else if (page != null)
        .{ .title = "Open this page?", .yes = "Open it", .no = "Do not open it" }
    else
        .{ .title = try std.fmt.allocPrint(a, "Use {s}?", .{name}), .yes = "Use it", .always = "Use it, always in this chat", .no = "Do not use it" };
    const cs = try a.alloc(panel.Choice, 3);
    var n: usize = 1;
    cs[0] = .{ .label = if (say.yes.len > 0) say.yes else w.yes, .note = say.then, .letter = 'y' };
    if (all) {
        cs[n] = .{ .label = w.always, .letter = 'a' };
        n += 1;
    }
    cs[n] = .{ .label = if (say.no.len > 0) say.no else w.no, .letter = 'n' };
    const title = if (say.ask.len > 0) say.ask else w.title;
    var about = std.mem.trimEnd(u8, about_, "\n");
    if (std.mem.startsWith(u8, title, about) and title.len == about.len + 1) about = ""; // (the title says it)
    const block = if (say.cmd.len > 0) say.cmd else if (page) |p| p else if (about.len > 0) about else if (own or change) "" else args;
    const shown = try plainly.of(a, block); // (written out, its bytes are elsewhere: then none is bold)
    return .{
        .q = .{
            .text = try plainly.of(a, title),
            .note = if (page) |p| (if (@import("../../../agent_tools/permissions/url_out.zig").carries(p)) "Its address holds something that looks like a key. Nothing of yours should go out in it." else "You have not named this site. A yes holds for it in this chat.") else try plainly.of(a, why(say)),
            .also = if (std.mem.endsWith(u8, say.why, unread)) unread[1..] else "",
            .block = shown,
            .hot = if (shown.ptr == block.ptr) say.hot else &.{},
            .choices = cs[0 .. n + 1],
            .other = "Say what to do instead",
        },
        .always = if (all) 1 else null,
        .no = n,
    };
}

/// "Can I change FILE in FOLDER?"; a path with no folder keeps its whole name.
fn changeTitle(a: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0) return "Can I change this file?";
    const where = if (std.fs.path.dirnamePosix(path)) |d| if (d.len > 0 and !std.mem.eql(u8, d, ".")) try std.fmt.allocPrint(a, " in {s}", .{d}) else "" else "";
    return std.fmt.allocPrint(a, "Can I change {s}{s}?", .{ std.fs.path.basenamePosix(path), where });
}

/// Why it asks; where there is no reason, that it has the user's logins.
fn why(say: Say) []const u8 {
    const s = if (std.mem.endsWith(u8, say.why, unread)) say.why[0 .. say.why.len - unread.len] else say.why; // (a row of its own)
    if (!say.logins) return s;
    return if (s.len == 0) "It runs with your logins." else s;
}

test "the question before a command says what it is, why, and shows it whole; what a tool is called with says nothing" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cmd = "{\"ask\":\"Run this with sudo?\",\"why\":\"It asks for more rights.\",\"always\":\"\",\"logins\":true,\"cmd\":\"sudo x\",\"hot\":[[0,4]]}";
    const x = try of(a, @import("../turn.zig").once, cmd, true, "With your logins:\nsudo x", 100);
    try t.expectEqualStrings("Run this with sudo?", x.q.text);
    try t.expectEqualStrings("It asks for more rights.", x.q.note);
    try t.expectEqualStrings("sudo x", x.q.block);
    try t.expectEqualDeep(@as([]const [2]u32, &.{.{ 0, 4 }}), x.q.hot);
    try t.expect(x.q.choices.len == 2 and x.always == null and x.no == 1);
    try t.expectEqualStrings("Run it", x.q.choices[0].label);
    // the same words from a tool's arguments, which the model writes, are only shown
    const evil = try of(a, "mcp__a__b", cmd, false, "", 100);
    try t.expectEqualStrings("Use mcp__a__b?", evil.q.text);
    try t.expectEqualStrings("", evil.q.note);
    try t.expectEqualStrings(cmd, evil.q.block);
    const always = try of(a, "run_command", "{\"why\":\"\",\"always\":\"git push\",\"logins\":true,\"cmd\":\"git push\"}", true, "", 100);
    try t.expectEqualStrings("Can I run this?", always.q.text);
    try t.expectEqualStrings("It runs with your logins.", always.q.note);
    try t.expectEqualStrings("Run it, and always allow git push", always.q.choices[always.always.?].label);
    const file = try of(a, "edit_file", "{\"path\":\"a.py\",\"always\":\"x\"}", true, "", 30);
    try t.expect(eql(u8, file.q.text, "Can I change a.py?") and file.q.block.len == 0 and file.q.choices.len == 3);
    // what the title says is not said twice
    const read = try of(a, @import("../turn.zig").once, "{\"ask\":\"Read ~/.zshrc?\",\"why\":\"w\",\"always\":\"\"}", true, "Read ~/.zshrc", 100);
    try t.expect(read.q.block.len == 0 and eql(u8, read.q.choices[0].label, "Yes"));
}
