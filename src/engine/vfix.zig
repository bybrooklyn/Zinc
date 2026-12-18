//! ZINC_VFIX=1: cheaper multi-row verify rounds (reports/2026-12-18-18-mtp-verify.md), off
//! by default. Each part changes host work only, never a computed value:
//!   ple  - a round's PLE rows read ahead on the helper threads (ple.prefetchRound, as
//!          ZINC_PLE_ROUND_AHEAD=1), the pending token's before the drafts are made;
//!   row  - a greedy round brings back no logits row when plain greedy would not either;
//!   gets - a cached layer's router logits and x come down behind one wait, not two.
//! ZINC_VFIX_PLE=0, ZINC_VFIX_ROW=0, ZINC_VFIX_GETS=0 turn one part off.
const std = @import("std");

pub const Part = enum { ple, row, gets };

var cached: ?[3]bool = null;

/// Tests may set this directly (null: read the environment once).
pub var force: ?[3]bool = null;

pub fn on(p: Part) bool {
    if (force) |f| return f[@backingInt(p)];
    if (cached == null) cached = read();
    return cached.?[@backingInt(p)];
}

fn read() [3]bool {
    if (!flag("ZINC_VFIX", false)) return @splat(false);
    return .{ flag("ZINC_VFIX_PLE", true), flag("ZINC_VFIX_ROW", true), flag("ZINC_VFIX_GETS", true) };
}

fn flag(name: [*:0]const u8, default: bool) bool {
    const v = std.c.getenv(name) orelse return default;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}
