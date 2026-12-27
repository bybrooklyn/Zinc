//! A write_file of a file that the model has not read is refused after it sent all of the text.
//! The text is held: once the file has been read, the path alone writes it.
const std = @import("std");
const Project = @import("project.zig").Project;
const Allocator = std.mem.Allocator;

pub const Kept = struct { rel: []const u8, text: []const u8 };

pub fn set(p: *Project, rel: []const u8, text: []const u8) !void {
    drop(p);
    const r = try p.gpa.dupe(u8, rel);
    errdefer p.gpa.free(r);
    p.kept = .{ .rel = r, .text = try p.gpa.dupe(u8, text) };
}

pub fn drop(p: *Project) void {
    const k = p.kept orelse return;
    p.gpa.free(k.rel);
    p.gpa.free(k.text);
    p.kept = null;
}
