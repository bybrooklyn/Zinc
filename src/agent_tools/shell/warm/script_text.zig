//! Is a script whole: its quotes and its here-documents?
const std = @import("std");
const sb = @import("../../sandbox/sandbox.zig");
const warm = @import("../warm.zig");
const output = @import("output.zig");
pub const Shell = warm.Shell;
pub const ExecOut = output.ExecOut;
pub const owned = output.owned;

/// A bash syntax error from the parse check: prompt, shell alive (died=false).
pub fn syntaxErrorExec(a: std.mem.Allocator, s: *Shell) ExecOut {
    const msg = "bash: syntax error (unbalanced quote, heredoc or bracket); the command was not run\n";
    return .{ .died = false, .result = .{
        .stdout = owned(a, ""),
        .stderr = owned(a, msg),
        .exit_code = 2,
        .files = &.{},
        .ms = 0,
        .timed_out = false,
        .killed_oom = false,
        .truncated = false,
        .quota_full = false,
        .scoped = s.cg != null,
    } };
}

/// Parse check for a bash command: true when it parses cleanly. `bash -n` on the
/// command (rc 0 plus no "here-document" warning) and a heredoc scan: `bash -n`
/// passes `cat <<EOF` with no terminator (warning only, rc 0), yet inside the
/// warm shell that swallows the marker line. Runs host-side (the command text
/// only; nothing executes). No bash found: true (the warm shell will judge).
pub fn bashSyntaxOk(a: std.mem.Allocator, io: std.Io, code: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    if (heredocsClosed(code)) {
        // still let bash -n judge quotes/brackets below
    } else return false;
    const bash = sb.which(ar, io, "bash") orelse return true;
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const path = std.fmt.allocPrint(ar, "/tmp/zinc-parse-{x}.sh", .{rnd}) catch return true;
    {
        const f = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch return true;
        defer f.close(io);
        f.writeStreamingAll(io, code) catch return true;
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const r = std.process.run(ar, io, .{ .argv = &.{ bash, "-n", path } }) catch return true;
    if (r.term != .exited or r.term.exited != 0) return false;
    if (std.mem.indexOf(u8, r.stderr, "here-document") != null) return false;
    return true;
}

/// True when every `<<DELIM`/`<<-DELIM` heredoc in `code` (outside quotes and
/// comments, approximately) has its terminator line. A `<<<` here-string is not
/// a heredoc. False negatives only cost the parse check above.
pub fn heredocsClosed(code: []const u8) bool {
    var open: std.ArrayList([]const u8) = .empty;
    defer open.deinit(std.heap.page_allocator);
    var i: usize = 0;
    var line_start = true;
    var word: [256]u8 = undefined;
    while (i < code.len) {
        const c = code[i];
        // a terminator line closes the oldest open heredoc
        if (line_start) {
            var j = i;
            while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
            var k = j;
            while (k < code.len and code[k] != '\n') k += 1;
            const line = std.mem.trim(u8, code[j..k], " \t\r");
            if (open.items.len > 0) {
                // a heredoc body is text: only its terminator matters (an apostrophe or '<<' in it is not shell)
                if (std.mem.eql(u8, line, open.items[0])) std.heap.page_allocator.free(open.orderedRemove(0));
                i = if (k < code.len) k + 1 else k;
                line_start = true;
                continue;
            }
        }
        if (c == '$' and std.mem.startsWith(u8, code[i..], "$((")) { // arithmetic: its '<<' is a shift
            var depth: usize = 0;
            while (i < code.len) : (i += 1) {
                if (code[i] == '(') depth += 1;
                if (code[i] == ')') {
                    depth -|= 1;
                    if (depth == 0) {
                        i += 1;
                        break;
                    }
                }
            }
            line_start = false;
            continue;
        }
        if (c == '#' and (i == 0 or code[i - 1] == '\n' or code[i - 1] == ' ' or code[i - 1] == '\t' or code[i - 1] == ';')) {
            while (i < code.len and code[i] != '\n') i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            const q = c;
            i += 1;
            while (i < code.len and code[i] != q) {
                if (q == '"' and code[i] == '\\' and i + 1 < code.len) i += 1;
                i += 1;
            }
            if (i < code.len) i += 1;
            line_start = false;
            continue;
        }
        if (c == '<' and i + 1 < code.len and code[i + 1] == '<') {
            if (i + 2 < code.len and code[i + 2] == '<') {
                i += 3; // here-string
                line_start = false;
                continue;
            }
            var j = i + 2;
            if (j < code.len and code[j] == '-') j += 1;
            while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
            var n: usize = 0;
            if (j < code.len and (code[j] == '\'' or code[j] == '"')) {
                const q = code[j];
                j += 1;
                while (j < code.len and code[j] != q and n < word.len) : (j += 1) {
                    word[n] = code[j];
                    n += 1;
                }
                if (j < code.len) j += 1;
            } else {
                while (j < code.len and code[j] != '\n' and code[j] != ' ' and code[j] != '\t' and code[j] != ';' and code[j] != '|' and code[j] != '&' and code[j] != '<' and code[j] != '>' and n < word.len) : (j += 1) {
                    word[n] = code[j];
                    n += 1;
                }
            }
            if (n > 0) {
                const delim = std.heap.page_allocator.dupe(u8, word[0..n]) catch return true;
                open.append(std.heap.page_allocator, delim) catch {
                    std.heap.page_allocator.free(delim);
                    return true;
                };
            }
            i = j;
            line_start = false;
            continue;
        }
        line_start = c == '\n';
        i += 1;
    }
    for (open.items) |d| std.heap.page_allocator.free(d);
    return open.items.len == 0;
}
