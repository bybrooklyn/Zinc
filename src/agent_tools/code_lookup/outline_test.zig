//! outline.zig on small files of each language. On thousands of real ones it was held against
//! the languages' own parsers (docs/29 has the numbers).
const std = @import("std");
const outline = @import("outline.zig");
const Project = @import("../files/project.zig").Project;
const testing = std.testing;

/// "3-5 func f, 4 value x": a dot for each level.
fn told(a: std.mem.Allocator, path: []const u8, text: []const u8) ![]const u8 {
    const f = (try outline.decls(a, path, text)).?;
    var out: std.ArrayList(u8) = .empty;
    for (f.all, 0..) |d, i| {
        try out.appendSlice(a, if (i == 0) "" else ", ");
        try out.appendNTimes(a, '.', d.level);
        if (d.to > d.from) try out.print(a, "{d}-{d} {t} {s}", .{ d.from, d.to, d.kind, d.name }) else try out.print(a, "{d} {t} {s}", .{ d.from, d.kind, d.name });
    }
    return out.items;
}

test "outline: what a file declares, in each language, with its lines" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, []const u8, []const u8 };
    for ([_]T{
        .{
            "a.zig",
            \\//! What the file is.
            \\const std = @import("std");
            \\
            \\/// A shop.
            \\pub const Shop = struct {
            \\    n: u32 = 0,
            \\    const max = 3;
            \\
            \\    /// Sells.
            \\    pub fn sell(
            \\        s: *Shop,
            \\    ) !void {
            \\        const local = 1;
            \\        _ = local;
            \\    }
            \\};
            \\
            \\const text =
            \\    \\fn not_one() void {}
            \\;
            \\fn List(comptime T: type) type {
            \\    return struct {
            \\        const Self = @This();
            \\        fn add(_: *Self, _: T) void {}
            \\    };
            \\}
            \\// fn neither() {}
            \\pub export fn last() void {}
            \\test "sells" {
            \\    try x();
            \\}
            ,
            "2 import std, 5-16 type Shop, .7 value max, .10-15 func sell, 18-20 value text, 21-26 func List, .23 value Self, .24 func add, 28 func last, 29-31 trial sells",
        },
        .{
            "b.c",
            \\MV(BF16, bf16)
            \\MV(F32, f32)
            \\static void f(int a) {
            \\    for (;;) {
            \\        goto found;
            \\    }
            \\found:;
            \\    a++;
            \\}
            ,
            "3-9 func f",
        },
        .{
            "b.zig",
            \\pub extern "c" var environ: [*]u8;
            \\const a = if (x)
            \\    1
            \\else if (y)
            \\    2
            \\else
            \\    3;
            \\const b = switch (x) {
            \\    1 => 2,
            \\} else {
            \\    3;
            \\};
            ,
            "1 value environ, 2-7 value a, 8-12 value b",
        },
        .{
            "a.c",
            \\/* int no(void) {
            \\} */
            \\#include <stdio.h>
            \\#define TWICE(x) \
            \\    ((x) * 2)
            \\typedef struct {
            \\    int a;
            \\} pair_t;
            \\struct shop;
            \\static int
            \\old_way(int a)
            \\{
            \\#ifdef X
            \\    a++;
            \\#endif
            \\out:
            \\    return a;
            \\}
            \\int sum(const struct pair *p,
            \\        int n) {
            \\    if (n) { return 1; }
            \\    return 0;
            \\}
            \\int declared(int);
            \\enum kind { A, B };
            ,
            "3 import , 4 value TWICE, 6-8 type pair_t, 10-18 func old_way, 19-23 func sum, 25 type kind",
        },
        .{
            "a.go",
            \\package p
            \\import (
            \\    "fmt"
            \\)
            \\const text = `
            \\func no() {
            \\`
            \\type Shop struct {
            \\    n int
            \\}
            \\func (s *Shop) Sell(n int) error {
            \\    f := func() {}
            \\Loop:
            \\    for { break Loop }
            \\    return nil
            \\}
            \\func Map[T any](x T) {}
            ,
            "2-4 import , 5-7 value text, 8-10 type Shop, 11-16 func Sell, 17 func Map",
        },
        .{
            "a.rs",
            \\use std::fmt;
            \\#[derive(Debug)]
            \\pub(crate) struct Shop<'a> {
            \\    n: &'a str,
            \\}
            \\impl<'a> fmt::Display for Shop<'a> {
            \\    fn fmt(&self) -> String {
            \\        "a \" b
            \\fn no() {".into()
            \\    }
            \\    pub const fn two() -> u8 { 2 }
            \\}
            \\pub async fn run<T>(t: T)
            \\where
            \\    T: Send,
            \\{
            \\    t;
            \\}
            \\macro_rules! m { () => {} }
            ,
            "1 import std, 3-5 type Shop, 6-12 type <'a> fmt::Display for Shop<'a>, .7-10 func fmt, .11 func two, 13-18 func run, 19 func m",
        },
        .{
            "a.py",
            \\"""What it is.
            \\
            \\def no(): pass
            \\"""
            \\import os
            \\from a import b
            \\LIMIT = 3
            \\@cached
            \\class Shop(Base):
            \\    """A shop."""
            \\    def sell(self,
            \\             n):
            \\        def inner(): pass
            \\        return """
            \\def neither(): pass
            \\"""
            \\    async def close(self): pass
            \\if X:
            \\    def late(): pass
            ,
            "5 import os, 6 import a, 7 value LIMIT, 9-17 type Shop, .11-16 func sell, .17 func close, 19 func late",
        },
        .{
            "a.ts",
            \\import { a } from './a';
            \\export interface Cart { n: number }
            \\export type Id = string;
            \\const re = /[`"']/g;
            \\export class Shop extends Base {
            \\  private n = 0;
            \\  constructor(readonly a: A) {
            \\    super();
            \\  }
            \\  async sell<T>(x: T): Promise<void> {
            \\    if (x) { return; }
            \\  }
            \\  get size() { return 1; }
            \\}
            \\export const total = (c: Cart) => {
            \\  return `function no() {
            \\}`;
            \\};
            \\export default function main() {}
            \\describe('shop', () => {
            \\  it('sells', () => {});
            \\});
            ,
            "1 import , 2 type Cart, 3 type Id, 4 value re, 5-14 type Shop, .7-9 func constructor, .10-12 func sell, .13 func size, 15-18 func total, 19 func main, 20-22 trial shop, .21 trial sells",
        },
        .{
            "A.java",
            \\package shop;
            \\public class A extends B {
            \\    private int n = f(3);
            \\    @Override
            \\    public <T> List<T> all(int a) throws E {
            \\        for (int i = 0; i < 3; i++) { }
            \\    }
            \\    A() { }
            \\    interface Inner { void f(); }
            \\}
            ,
            "1 import shop, 2-10 type A, .5-7 func all, .8 func A, .9 type Inner",
        },
        .{
            "a.cs",
            \\namespace Shop
            \\{
            \\    public class A
            \\    {
            \\        public int N { get; set; }
            \\        public object Clone() => null;
            \\        void F()
            \\        {
            \\            if (N > 0) { }
            \\        }
            \\    }
            \\}
            ,
            "1-12 type Shop, .3-11 type A, ..6 func Clone, ..7-10 func F",
        },
        .{
            "a.gd",
            \\class_name Hero extends Node
            \\@export var hp := 3
            \\signal died(who)
            \\func _ready() -> void:
            \\    var x = 1
            \\    print(x)
            \\static func make(): return Hero.new()
            ,
            "1 value Hero, 2 value hp, 3 value died, 4-6 func _ready, 7 func make",
        },
        .{ "a.sh", "#!/bin/bash\nsell() {\n  echo\n}\nfunction close {\n  :\n}\nsell\n", "2-4 func sell, 5-7 func close" },
        .{ "a.lua", "local function f(a)\n  if a then return end\nend\nfunction M.g()\nend\n", "1-3 func f, 4-5 func M.g" },
        .{ "a.rb", "class Shop\n  def self.sell?(a)\n    a\n  end\nend\n", "1-5 type Shop, .2-4 func self.sell?" },
        .{ "a.md", "# One\ntext\n## Two\n```\n# no\n```\n### Three\n## Four\n#hash\n", "1-9 heading One, .3-7 heading Two, ..7 heading Three, .8-9 heading Four" },
    }) |t| testing.expectEqualStrings(t[2], try told(a, t[0], t[1])) catch |e| {
        std.debug.print("in {s}\n", .{t[0]});
        return e;
    };
    try testing.expect(try outline.decls(a, "a.json", "{}") == null and try outline.decls(a, "Makefile", "a:\n") == null);
}

/// A long Zig file: 60 functions, imports, constants and tests.
fn long(a: std.mem.Allocator) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "//! The till of a shop.\nconst std = @import(\"std\");\nconst b = @import(\"b.zig\");\n\n");
    for (0..5) |i| try s.print(a, "const limit{d} = {d};\n", .{ i, i });
    for (0..60) |i| {
        try s.print(a, "\n/// Counts the {d}. drawer.\npub fn drawer{d}(a: u32) u32 {{\n", .{ i, i });
        for (0..25) |_| try s.appendSlice(a, "    total = total + a * 3; // and so on\n");
        try s.appendSlice(a, "}\n");
    }
    for (0..4) |i| try s.print(a, "test \"case {d}\" {{}}\n", .{i});
    return s.items;
}

test "outline: a long file's says at once that it is one, and how to get the text" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = try long(a);
    const s = (try outline.write(a, "src/till.zig", text)).?;
    try testing.expect(std.mem.startsWith(u8, s, "src/till.zig, 1753 lines: too long to show at once, so this is its outline: what it declares, each with its lines. No other text of it is shown.\nFor a part of it: read_file src/till.zig:12-38, or several parts at once in paths. To get all of it, ask for src/till.zig again"));
    try testing.expect(std.mem.indexOf(u8, s, "\n//! The till of a shop.\n2-3 imports\n5-9 5 values: limit0, limit1, limit2, limit3, limit4\n12-38 pub fn drawer0(a: u32) u32  // Counts the 0. drawer.\n") != null);
    try testing.expect(std.mem.endsWith(u8, s, " 4 tests: case 0, case 1, case 2, case 3\n"));
    try testing.expect(s.len < 7 << 10 and s.len * 8 < text.len);
    // where it would say little the text is the better answer
    try testing.expect(try outline.write(a, "a.zig", text[0..std.mem.indexOf(u8, text, "const limit2").?]) == null);
    try testing.expect(try outline.write(a, "a.txt", text) == null);
    // and where nothing is further in, the last lines are not to be had
    var flat: std.ArrayList(u8) = .empty;
    for (0..200) |i| try flat.print(a, "void f{d}(int a) {{\nint b = a * 3; // some text to make the file long enough\nuse(b);\n}}\n", .{i});
    try testing.expect(try outline.write(a, "a.c", flat.items) == null);
}

test "outline: once for a file, then all of it; lines asked for are lines; it does not count as read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    const text = try long(a);
    try t.dir.writeFile(testing.io, .{ .sub_path = "till.zig", .data = text });
    var p = try Project.open(testing.allocator, testing.io, try t.dir.realPathFileAlloc(testing.io, ".", a));
    defer p.deinit();
    var g: outline.Given = .{ .least = 24 << 10 };
    defer g.deinit(testing.allocator);
    const every = std.math.maxInt(u32);
    try testing.expect(std.mem.startsWith(u8, (try p.read(a, "till.zig", 0, every)).text, "till.zig, lines 1-")); // off: as ever
    p.outline = &g;
    try testing.expect(std.mem.startsWith(u8, (try p.read(a, "till.zig", 1, every)).text, "till.zig, lines 1-"));
    try testing.expect(std.mem.startsWith(u8, (try p.read(a, "till.zig", 0, 10)).text, "till.zig, lines 1-10 of"));
    p.gpa.free(p.seen.fetchRemove("till.zig").?.key); // (as if none of these had been)
    const r = try p.read(a, "till.zig", 0, every);
    try testing.expect(std.mem.indexOf(u8, r.text, "this is its outline") != null);
    try testing.expectEqualStrings("till.zig, the outline of 1753 lines", r.summary);
    try testing.expect((try p.planWrite(a, "till.zig", "x\n")) == .no); // it did not see the text
    try testing.expect(std.mem.startsWith(u8, (try p.read(a, "till.zig", 0, every)).text, "till.zig, lines 1-"));
    try testing.expect((try p.planWrite(a, "till.zig", "x\n")) == .no); // only its first part
    while ((try p.planWrite(a, "till.zig", "x\n")) == .no) try testing.expect((try p.read(a, "till.zig", p.seen.get("till.zig").?.to + 1, every)).ok);
    try t.dir.writeFile(testing.io, .{ .sub_path = "till.zig", .data = try std.mem.concat(a, u8, &.{ text, "// more\n" }) });
    try testing.expect(std.mem.indexOf(u8, (try p.read(a, "till.zig", 0, every)).text, "this is its outline") != null); // another text by now
}
