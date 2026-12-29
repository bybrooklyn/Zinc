//! The mouse pointer is a hand over what a click takes, as in a browser (OSC 22): files, links, a line of
//! work that opens, buttons, the rows of a list. The terminal has to tell each move of the mouse for it
//! (mode 1003), so only where it is on this computer, and is known to have the shapes (kind.zig).
const Mouse = @import("../typing/keys.zig").Mouse;

pub const on = "\x1b[?1003h";
pub const off = "\x1b]22;\x1b\\\x1b[?1003l\x1b[?1002h"; // (some have one of the two modes at a time)

pub const Hand = struct {
    on: bool = false,
    is: bool = false, // it is one now
    to: ?Mouse = null, // where the mouse went, not looked at yet
    only: bool = false, // nothing else came with it: no reason for a picture

    pub fn news(h: *Hand, takes: bool) ?[]const u8 {
        if (h.is == takes) return null;
        h.is = takes;
        return if (takes) "\x1b]22;pointer\x1b\\" else "\x1b]22;default\x1b\\";
    }
};
