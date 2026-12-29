//! The vram-hold / vram-frag tools' pure arithmetic (dev_tools/vram_hold.zig,
//! dev_tools/vram_frag.zig): the tests live in those files; this root imports
//! them so `zig build test` collects them beside the tools' own test steps.
const hold = @import("vram_hold");
const frag = @import("vram_frag");
const zinc = @import("zinc");

comptime {
    _ = hold;
    _ = frag;
    _ = zinc.testkit; // keep the runner's weak zinc_test_global linked (hal.zig reads it)
}
