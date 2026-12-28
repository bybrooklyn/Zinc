//! Fuzz targets (fuzz.zig). `zig build test -Dtest-filter=fuzz` runs only these, with safety on;
//! `ZN_FUZZ_SECS=600 zig build test --release=safe -Dtest-filter=fuzz` runs each for ten minutes.
test {
    _ = @import("fuzz.zig");
    _ = @import("tok/bpe_fuzz.zig");
    _ = @import("tok/chat_fuzz.zig");
    _ = @import("engine/model_fuzz.zig");
    _ = @import("server/http_fuzz.zig");
    _ = @import("server/http_limits_test.zig");
    _ = @import("server/serve_fuzz_test.zig");
    _ = @import("server/live_call_fuzz.zig");
    _ = @import("zir/manifest_fuzz.zig");
    _ = @import("tools/tools_fuzz.zig");
    _ = @import("tools/web_fuzz.zig");
    _ = @import("tools/output_fuzz.zig");
    _ = @import("tools/mcp_fuzz.zig");
    _ = @import("sys/json_fuzz.zig");
    _ = @import("sys/http_head.zig");
    _ = @import("pack/qpk_fuzz.zig");
    _ = @import("engine/image_fuzz.zig");
    _ = @import("cli/providers/reply_fuzz.zig");
    _ = @import("cli/chat/screen_fuzz.zig");
    _ = @import("cli/chat/project_fuzz.zig");
    _ = @import("engine/disk_cache.zig"); // its tests were not reached from root
}
