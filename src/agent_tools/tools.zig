//! zn's own tools (docs/29): the loop, the built-ins, the files store.
const std = @import("std");
pub const tool = @import("tool.zig");
pub const loop = @import("loop.zig");
pub const settings = @import("permissions/settings.zig");
pub const approvals = @import("permissions/approvals.zig");
pub const web = @import("web/web.zig");
pub const files = @import("files/files.zig");
pub const workspace_gc = @import("sandbox/workspace_gc.zig");
pub const extract = @import("document_search/extract.zig");
pub const pdf = @import("document_search/pdf.zig");
pub const html = @import("web/html.zig");
pub const zipr = @import("document_search/zipr.zig");
pub const guard = @import("permissions/guard.zig");
pub const builtins = @import("builtins.zig");
pub const mcp_late = @import("mcp/mcp_late.zig");
pub const project = @import("files/project.zig");
pub const search = @import("code_lookup/search.zig");
pub const shell = @import("shell/shell.zig");
pub const ddg = @import("web/ddg.zig");
pub const bm25 = @import("document_search/bm25.zig");
pub const rag = @import("document_search/rag.zig");
pub const domains = @import("web/domains.zig");
pub const cites = @import("web/cites.zig");
pub const reader = @import("web/reader.zig");
pub const passages = @import("web/passages.zig");
pub const tags = @import("web/tags.zig");
pub const dates = @import("web/dates.zig");
pub const rank = @import("web/rank.zig");
pub const engines = @import("web/engines.zig");
pub const webtools = @import("web/webtools.zig");
pub const pacer = @import("web/pacer.zig");
pub const url_out = @import("permissions/url_out.zig");
pub const hosts = @import("permissions/hosts.zig");
pub const links = @import("web/links.zig");
pub const prefetch = @import("web/prefetch.zig");
pub const warm = @import("shell/warm.zig");
pub const chain = @import("web/chain.zig");
pub const favicons = @import("web/favicons.zig");
pub const diagnose = @import("code_lookup/diagnose.zig");
pub const show = @import("show/show.zig");

/// What serve hands the HTTP layer: the built-ins (and MCP tools) and what they reach.
pub const Runtime = struct {
    reg: tool.Registry,
    env: tool.Env = .{},
    max_steps: usize = 8,
    max_rounds: usize = 200, // a chat's turn (the web chat, zn chat): a safety net only, loop.Env.long
    /// The list that took the place of `reg`, once an MCP server's tools came or changed (mcp_late.zig).
    now: std.atomic.Value(?*const tool.Registry) = .init(null),

    /// The tools as they are now. A turn asks once and keeps what it got.
    pub fn tools(rt: *const Runtime) *const tool.Registry {
        return rt.now.load(.acquire) orelse &rt.reg;
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("code_lookup/toml.zig");
}
