//! The web chat's switches (docs/29): which groups of tools a turn has. Reading what was
//! attached is always there.
const std = @import("std");

pub const Groups = struct {
    web: bool = true, // web_search, fetch_url
    code: bool = true, // run_code
    files: bool = true, // write_file, edit_file
    apps: bool = true, // MCP servers' tools

    pub fn all(g: Groups) bool {
        return g.web and g.code and g.files and g.apps;
    }

    pub fn allows(g: Groups, name: []const u8) bool {
        const is = struct {
            fn of(n: []const u8, names: []const []const u8) bool {
                for (names) |x| if (std.mem.eql(u8, n, x)) return true;
                return false;
            }
        }.of;
        if (is(name, &.{ "web_search", "fetch_url" })) return g.web;
        if (is(name, &.{"run_code"})) return g.code;
        if (is(name, &.{ "write_file", "edit_file" })) return g.files;
        if (std.mem.startsWith(u8, name, "mcp__") or is(name, &.{"tool_search"})) return g.apps;
        return true;
    }

    /// The names switched off, as a body carries them ("zinc_groups_off").
    pub fn off(g: Groups, buf: *[4][]const u8) []const []const u8 {
        var n: usize = 0;
        inline for (.{ "web", "code", "files", "apps" }) |k| if (!@field(g, k)) {
            buf[n] = k;
            n += 1;
        };
        return buf[0..n];
    }

    pub fn fromOff(v: ?std.json.Value) Groups {
        var g: Groups = .{};
        const l = v orelse return g;
        if (l == .array) for (l.array.items) |x| if (x == .string) {
            inline for (.{ "web", "code", "files", "apps" }) |k| if (std.mem.eql(u8, x.string, k)) {
                @field(g, k) = false;
            };
        };
        return g;
    }
};

test "switches: what each takes away, and what none takes" {
    var buf: [4][]const u8 = undefined;
    var g: Groups = .{};
    try std.testing.expect(g.all() and g.off(&buf).len == 0);
    g = .{ .web = false, .files = false };
    try std.testing.expect(!g.allows("web_search") and !g.allows("fetch_url") and !g.allows("edit_file"));
    try std.testing.expect(g.allows("run_code") and g.allows("mcp__a__b") and g.allows("read_file") and g.allows("search_files"));
    var list: std.json.Array = .init(std.testing.allocator);
    defer list.deinit();
    for (g.off(&buf)) |k| try list.append(.{ .string = k });
    try std.testing.expectEqual(g, Groups.fromOff(.{ .array = list }));
    try std.testing.expect(!(Groups{ .apps = false }).allows("tool_search"));
}
