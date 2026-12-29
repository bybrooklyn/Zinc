//! The pictures a chat has in its state already, for a prompt that goes on from it: the size they
//! were read at, and what the encoder made of them (engine/vision/vision_input.zig's Opts.held).
const std = @import("std");
const Session = @import("../../engine/models/qwen4/model.zig").Session;
const vi = @import("../../engine/vision/vision_input.zig");
const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;

/// Only while the scheduler is paused: it reads the slots' states.
pub const Pics = struct {
    slots: *Slots,
    ids: []const u32, // the prompt, one pad a picture
    pad: u32,
    at: ?usize = null, // the slot
    n: usize = 0, // the prompt's first pictures it has

    pub fn held(p: *Pics) vi.Held {
        return .{ .ctx = p, .f = f };
    }

    fn f(ctx: *anyopaque, i: usize, hash: u64) ?vi.Kept {
        const p: *Pics = @ptrCast(@alignCast(ctx));
        if (i == 0) p.find(hash);
        if (i >= p.n) return null;
        const ss = &p.slots.sessions[p.at.?].?;
        if (ss.img_hashes.items[i] != hash) {
            p.n = i; // another picture here: what follows is new
            return null;
        }
        const sp = ss.st.spans.items[i];
        return .{ .h = sp.h, .w = sp.w, .emb = ss.st.img_emb.items[sp.emb..][0 .. sp.h * sp.w * ss.model.cfg.hidden_size] };
    }

    fn find(p: *Pics, hash: u64) void {
        p.n = 0;
        for (p.slots.sessions, 0..) |*x, i| if (x.*) |*ss| {
            const n = shared(ss, p.ids, p.pad);
            if (n > p.n and ss.img_hashes.items[0] == hash) {
                p.n = n;
                p.at = i;
            }
        };
    }
};

/// How many of the prompt's first pictures ss has with the same text before them.
fn shared(ss: *const Session, ids: []const u32, pad: u32) usize {
    const h = ss.history.items;
    const spans = ss.st.spans.items[0..@min(ss.st.spans.items.len, ss.img_hashes.items.len)];
    var at: usize = 0; // in the history
    var n: usize = 0;
    for (ids) |id| {
        if (id != pad) {
            if (at >= h.len or h[at] != id) return n;
            at += 1;
            continue;
        }
        if (n >= spans.len or spans[n].start != at) return n;
        at += spans[n].h * spans[n].w;
        if (at > h.len) return n;
        n += 1;
    }
    return n;
}
