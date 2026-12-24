//! A pattern's tree (pattern_parse.zig) as a small program, and the machine that runs it over
//! one line: all the places the pattern could be at, together, one byte at a time (Pike's VM),
//! so the time is the line times the program and no input makes it grow faster.
const std = @import("std");
const parse = @import("pattern_parse.zig");
const Node = parse.Node;
const Set = parse.Set;
const Allocator = std.mem.Allocator;

pub const Inst = union(enum) {
    byte: [2]u8, // either of two (one letter in both cases)
    set: u32,
    split: [2]u32, // go to the first, else the second
    jmp: u32,
    assert: parse.Assert,
    match,
};

pub const Prog = struct {
    insts: []const Inst,
    sets: []const *const Set,
    first: ?Set, // the bytes a match can start with; null: it can be empty
};

const max_insts = 20000;

/// `a` keeps the program (an arena).
pub fn compile(a: Allocator, root: *const Node, fold: bool) !Prog {
    var c: C = .{ .a = a, .fold = fold };
    try c.emit(root);
    try c.push(.match);
    const p: Prog = .{ .insts = c.insts.items, .sets = c.sets.items, .first = null };
    return .{ .insts = p.insts, .sets = p.sets, .first = try firstBytes(a, p) };
}

const C = struct {
    a: Allocator,
    fold: bool,
    insts: std.ArrayList(Inst) = .empty,
    sets: std.ArrayList(*const Set) = .empty,

    fn push(c: *C, i: Inst) !void {
        if (c.insts.items.len >= max_insts) return error.TooBig;
        try c.insts.append(c.a, i);
    }

    fn here(c: *C) u32 {
        return @intCast(c.insts.items.len);
    }

    fn emit(c: *C, n: *const Node) anyerror!void {
        switch (n.*) {
            .empty => {},
            .byte => |b| try c.push(.{ .byte = .{ b, if (c.fold) flip(b) else b } }),
            .set => |s| {
                try c.sets.append(c.a, s);
                try c.push(.{ .set = @intCast(c.sets.items.len - 1) });
            },
            .cat => |l| for (l) |x| try c.emit(x),
            .assert => |k| try c.push(.{ .assert = k }),
            .alt => |l| {
                var jumps: std.ArrayList(u32) = .empty;
                for (l, 0..) |x, k| {
                    if (k + 1 == l.len) {
                        try c.emit(x);
                        break;
                    }
                    const s = c.here();
                    try c.push(.{ .split = .{ s + 1, 0 } });
                    try c.emit(x);
                    try jumps.append(c.a, c.here());
                    try c.push(.{ .jmp = 0 });
                    c.insts.items[s].split[1] = c.here();
                }
                for (jumps.items) |j| c.insts.items[j].jmp = c.here();
            },
            .rep => |r| {
                var k: u32 = 0;
                while (k < r.min) : (k += 1) try c.emit(r.sub);
                if (r.max == parse.inf) {
                    const s = c.here();
                    try c.push(.{ .split = .{ s + 1, 0 } });
                    try c.emit(r.sub);
                    try c.push(.{ .jmp = s });
                    c.insts.items[s].split[1] = c.here();
                } else {
                    var open: std.ArrayList(u32) = .empty;
                    k = r.min;
                    while (k < r.max) : (k += 1) {
                        const s = c.here();
                        try c.push(.{ .split = .{ s + 1, 0 } });
                        try open.append(c.a, s);
                        try c.emit(r.sub);
                    }
                    for (open.items) |s| c.insts.items[s].split[1] = c.here();
                }
            },
        }
    }
};

pub fn flip(b: u8) u8 {
    return if (std.ascii.isLower(b)) std.ascii.toUpper(b) else std.ascii.toLower(b);
}

/// The bytes a match can start with, or null when it can match nothing at all, or stand
/// on a zero-width test (then every place is tried).
fn firstBytes(a: Allocator, p: Prog) !?Set {
    var seen = try a.alloc(bool, p.insts.len);
    @memset(seen, false);
    var out: Set = .empty;
    var stack: std.ArrayList(u32) = .empty;
    try stack.append(a, 0);
    while (stack.pop()) |pc| {
        if (seen[pc]) continue;
        seen[pc] = true;
        switch (p.insts[pc]) {
            .byte => |b| {
                out.set(b[0]);
                out.set(b[1]);
            },
            .set => |s| out.setUnion(p.sets[s].*),
            .split => |t| {
                try stack.append(a, t[1]);
                try stack.append(a, t[0]);
            },
            .jmp => |t| try stack.append(a, t),
            .assert, .match => return null,
        }
    }
    return out;
}

const List = struct {
    pc: []u32,
    from: []u32,
    sparse: []u32,
    n: usize = 0,

    fn has(l: *const List, pc: u32) bool {
        const k = l.sparse[pc];
        return k < l.n and l.pc[k] == pc;
    }

    fn put(l: *List, pc: u32, from: u32) void {
        l.sparse[pc] = @intCast(l.n);
        l.pc[l.n] = pc;
        l.from[l.n] = from;
        l.n += 1;
    }
};

/// What one thread of work needs; made once and used for many lines.
pub const Vm = struct {
    prog: *const Prog,
    now: List,
    next: List,
    stack: []u32,

    pub fn init(a: Allocator, prog: *const Prog) !Vm {
        const n = prog.insts.len;
        var v: Vm = .{ .prog = prog, .now = undefined, .next = undefined, .stack = try a.alloc(u32, 2 * n + 4) };
        for ([_]*List{ &v.now, &v.next }) |l| {
            l.* = .{ .pc = try a.alloc(u32, n), .from = try a.alloc(u32, n), .sparse = try a.alloc(u32, n) };
            @memset(l.sparse, 0);
        }
        return v;
    }

    /// The first place the pattern fits in `text` (one line): where its match starts and
    /// ends. The first to end, not the longest.
    pub fn find(v: *Vm, text: []const u8) ?[2]usize {
        const p = v.prog;
        if (text.len > std.math.maxInt(u32) - 1) return null;
        var now = &v.now;
        var next = &v.next;
        now.n = 0;
        next.n = 0;
        var i: usize = 0;
        while (true) {
            if (now.n == 0) if (p.first) |f| { // nothing alive: jump to a byte it can start with
                while (i < text.len and !f.isSet(text[i])) i += 1;
                if (i >= text.len) return null;
            };
            v.add(now, 0, @intCast(i), i, text);
            const c: ?u8 = if (i < text.len) text[i] else null;
            var k: usize = 0;
            while (k < now.n) : (k += 1) {
                const from = now.from[k];
                switch (p.insts[now.pc[k]]) {
                    .byte => |b| if (c) |x| if (x == b[0] or x == b[1]) v.add(next, now.pc[k] + 1, from, i + 1, text),
                    .set => |s| if (c) |x| if (p.sets[s].isSet(x)) v.add(next, now.pc[k] + 1, from, i + 1, text),
                    .match => return .{ from, i },
                    else => {},
                }
            }
            if (i >= text.len) return null;
            const t = now;
            now = next;
            next = t;
            next.n = 0;
            i += 1;
        }
    }

    /// Thread at `pc`, and where it goes with no byte read, into `l`, in priority order.
    fn add(v: *Vm, l: *List, pc0: u32, from: u32, i: usize, text: []const u8) void {
        var sp: usize = 0;
        v.stack[0] = pc0;
        sp = 1;
        while (sp > 0) {
            sp -= 1;
            const pc = v.stack[sp];
            if (l.has(pc)) continue;
            l.put(pc, from);
            switch (v.prog.insts[pc]) {
                .jmp => |t| {
                    v.stack[sp] = t;
                    sp += 1;
                },
                .split => |t| {
                    v.stack[sp] = t[1];
                    v.stack[sp + 1] = t[0];
                    sp += 2;
                },
                .assert => |k| if (holds(k, text, i)) {
                    v.stack[sp] = pc + 1;
                    sp += 1;
                },
                else => {},
            }
        }
    }
};

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80; // a letter outside ASCII is a word's too
}

fn holds(k: parse.Assert, text: []const u8, i: usize) bool {
    return switch (k) {
        .bol => i == 0,
        .eol => i == text.len,
        .word, .nonword => blk: {
            const before = i > 0 and word(text[i - 1]);
            const after = i < text.len and word(text[i]);
            break :blk (before != after) == (k == .word);
        },
    };
}
