//! ZINC_EXACT=1, for tests: the same requests in the same order, one at a time, to a freshly started
//! server give the same text word for word, so that a change of speed can be shown to change nothing
//! else. At temperature 0 nothing in the engine is random: the same tokens fed the same way are the
//! same bits, one at a time or in rounds of any length, whatever the VRAM cache holds (repeat_test.zig),
//! so drafts may be as many as they like. What else differs from run to run is picked by measured
//! times and free memory, and rounds in its own way (`zn bench step repeat`). It is fixed here, for
//! some speed:
//! - no long rounds over copied text (session.zig): their length is picked by measured times
//! - prompts: chunks of `chunk` tokens, their experts on the card (prefill_dev.zig, xpf.zig)
//! - the trunk in int8, whatever VRAM is free (placement.zig)
//! - no thinking cap by time (think_req.zig)
//! - nothing read back that another run left on the disk, no prompt warmed in idle time
//!   (session.zig, warm_prompt.zig)
//! A variable set by hand (ZINC_PREFILL_CHUNK, ZINC_XPF_CPU, ZINC_GPU_WEIGHTS) still wins.
const debug_env = @import("debug_env");

/// Tests.
pub var force: ?bool = null;

pub fn on() bool {
    return force orelse debug_env.exact();
}

/// Tokens of a prompt's chunk: long enough for the kernels long prompts take, short enough that
/// their VRAM is there on any card serve runs on.
pub const chunk = 1024;
