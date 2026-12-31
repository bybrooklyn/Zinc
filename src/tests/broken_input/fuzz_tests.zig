//! Fuzz targets (fuzz.zig). `zig build test -Dtest-filter=fuzz` runs only these, with safety on;
//! `ZN_FUZZ_SECS=600 zig build test --release=safe -Dtest-filter=fuzz` runs each for ten minutes.
test {
    _ = @import("fuzz.zig");
    _ = @import("../../engine/tokenizer/bpe_fuzz.zig");
    _ = @import("../../engine/tokenizer/chat_fuzz.zig");
    _ = @import("../../engine/models/qwen4/model_fuzz.zig");
    _ = @import("../../server/api/http_fuzz.zig");
    _ = @import("../../server/access/http_limits_test.zig");
    _ = @import("../../server/api/serve_fuzz_test.zig");
    _ = @import("../../server/live_call_fuzz.zig");
    _ = @import("../../model_files/packages/manifest_fuzz.zig");
    _ = @import("../../agent_tools/document_search/tools_fuzz.zig");
    _ = @import("../../agent_tools/web/web_fuzz.zig");
    _ = @import("../../agent_tools/code_lookup/output_fuzz.zig");
    _ = @import("../../agent_tools/mcp/mcp_fuzz.zig");
    _ = @import("../../server/api/formats/json_fuzz.zig");
    _ = @import("../../agent_tools/web/http_head.zig");
    _ = @import("../../model_files/packages/qpk_fuzz.zig");
    _ = @import("../../engine/vision/image_fuzz.zig");
    _ = @import("../../app/other_ai_providers/formats/reply_fuzz.zig");
    _ = @import("../../app/terminal_chat/screen/screen_fuzz.zig");
    _ = @import("../../app/terminal_chat/extensions/project_fuzz.zig");
    _ = @import("../../engine/chats/disk_cache.zig"); // its tests were not reached from root
}
