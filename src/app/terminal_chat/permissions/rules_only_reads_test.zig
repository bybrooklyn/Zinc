const std = @import("std");
const reads_only = @import("rules/only_reads.zig");
const places = @import("places.zig");

test "only reads: a plain loop over reads runs; what writes, sends or hides a command does not" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const at: places.Places = .{ .io = std.testing.io, .root = "/tmp/p", .home = "/tmp/h", .auto = true };
    for ([_][]const u8{
        "for f in a.txt b.txt; do head -3 \"$f\"; done",
        "for r in a/b c/d; do gh api repos/$r --jq .name; done",
        "for r in a/b; do gh repo view $r; done",
        "for f in ~/.claude/projects/P/a.jsonl ~/.claude/projects/P/b.jsonl; do tail -n 1 \"$f\"; done",
        "for f in ~/.claude/projects/P/*.jsonl; do wc -l \"$f\"; done",
        "for f in \"$HOME/.claude/projects/P/a.jsonl\"; do tail -n 1 $f; done",
        "f=~/.claude/projects/P/a.jsonl; tail -n 1 \"$f\" > /tmp/one.txt",
        "for f in ~/.claude/projects/P/a.jsonl; do tail -n 1 \"$f\"; done > /tmp/all.txt",
    }) |c| std.testing.expect(try reads_only.run(a, &at, c)) catch |e| {
        std.debug.print("should run: {s}\n", .{c});
        return e;
    };
    for ([_][]const u8{
        "for f in a; do rm $f; done",
        "for f in a; do cat $f > out; done",
        "for f in a; do echo $(id); done",
        "for f in a; do test -v 'x[$(id)]'; done",
        "for f in a; do printf -v 'x[$(id)]' 1; done",
        "for f in a; do echo $'\\''; done",
        "for PATH in .; do ls; done",
        "for https_proxy in e.example:80; do gh api user; done",
        "for r in a/b; do gh repo view $r --web; done",
        "for r in a/b; do gh api repos/$r -f x=1; done",
        "for r in a/b; do gh api -X DELETE repos/$r; done",
        "for f in a; do sed -i s/a/b/ $f; done",
        "for f in a; do find . -name $f -delete; done",
        "for f in a; do sort -o $f b; done",
        "for f in a; do awk 'BEGIN{system(\"id\")}'; done",
        "for f in *; do cat $f; done",
        "for f in ~/.ssh/id_ed25519; do cat \"$f\"; done",
        "for f in ~/auth.json; do cat \"$f\"; done",
        "f=~/.ssh/id_ed25519; cat \"$f\"",
    }) |c| std.testing.expect(!try reads_only.run(a, &at, c)) catch |e| {
        std.debug.print("should not run: {s}\n", .{c});
        return e;
    };
}
