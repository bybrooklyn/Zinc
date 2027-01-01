//! show: pictures for the person (gallery, compare, choose, draw), in the web chat here and
//! in the terminal chat (app/terminal_chat/coding/coder/showing.zig runs the same parse).
//! Pictures are files in the chat's workspace (here) or project (there), or image URLs that a
//! page this conversation fetched or searched actually showed: hosts.zig remembers those, and
//! no other web address is downloaded. Downloads go through web.zig (the fetch_url rules:
//! private addresses refused, every redirect checked, a size cap), are checked by content
//! (PNG/JPEG/GIF/WebP only, never SVG), saved in the workspace and served by Zinc itself.
const std = @import("std");
const tool = @import("../tool.zig");
const files = @import("../files/files.zig");
const picture = @import("../files/picture.zig");
const web = @import("../web/web.zig");
const hosts = @import("../permissions/hosts.zig");
const Domains = @import("../web/domains.zig").Domains;
const Allocator = std.mem.Allocator;
const Obj = std.json.ObjectMap;

pub const name = "show";

pub const description = "Show pictures to the person: gallery, compare side by side, choose which picture by its label, or draw a chart or diagram. Pictures are workspace or project files, or image URLs a fetched page showed.";

pub const schema =
    \\{"type":"object","properties":{"mode":{"type":"string","enum":["gallery","compare","choose","draw"]},"items":{"type":"array","description":"pictures for gallery, compare or choose: each with path (workspace or project file) or url (an image URL a fetched page showed), plus caption, and label for choose","items":{"type":"object","properties":{"path":{"type":"string"},"url":{"type":"string"},"caption":{"type":"string"},"label":{"type":"string"}}}},"question":{"type":"string","description":"choose only: the question to ask"},"title":{"type":"string"},"chart":{"type":"object","description":"draw only, or give mermaid instead","properties":{"kind":{"type":"string","enum":["bar","line"]},"labels":{"type":"array","items":{"type":"string"}},"series":{"type":"array","items":{"type":"object","properties":{"name":{"type":"string"},"values":{"type":"array","items":{"type":"number"}}},"required":["values"]}},"unit":{"type":"string"}},"required":["kind","labels","series"]},"mermaid":{"type":"string","description":"draw only: mermaid source, or give chart instead"},"description":{"type":"string","description":"what this call does, 3-8 words, past tense"}},"required":["mode"]}
;

/// The terminal's toolsJson form of the same tool (description and schema byte-identical).
pub const json = "{\"type\":\"function\",\"function\":{\"name\":\"show\",\"description\":\"" ++ description ++ "\",\"parameters\":" ++ schema ++ "}}";

pub const max_items = 12;
pub const max_web = 6; // downloads in one call
pub const max_web_bytes = 4 << 20; // one downloaded picture
pub const max_web_total = 12 << 20; // all of them in one call
pub const max_local = 16 << 20; // one workspace file read to check it
pub const max_mermaid = 32 << 10;

pub const Mode = enum { gallery, compare, choose, draw };

pub const Item = struct {
    path: ?[]const u8 = null,
    url: ?[]const u8 = null,
    caption: []const u8 = "",
    label: []const u8 = "",

    pub fn source(i: Item) []const u8 {
        return i.url orelse i.path orelse "";
    }
    pub fn isUrl(i: Item) bool {
        return i.url != null;
    }
    /// What stands beside its number: the label if there is one, else the caption, else the name.
    pub fn shownName(i: Item, a: Allocator) ![]const u8 {
        if (i.label.len > 0) return i.label;
        if (i.caption.len > 0) return i.caption;
        const base = try baseName(a, i.source());
        return flat(a, base, 300) orelse base;
    }
};

pub const Series = struct { name: []const u8 = "", values: []const f64 };
pub const ChartKind = enum { bar, line };
pub const Chart = struct { kind: ChartKind, labels: []const []const u8, series: []const Series, unit: []const u8 = "" };

pub const Request = struct {
    mode: Mode,
    items: []const Item = &.{},
    question: []const u8 = "",
    title: []const u8 = "",
    chart: ?Chart = null,
    mermaid: []const u8 = "",
};

pub const Parsed = union(enum) { ok: Request, no: []const u8 };

/// One line of plain text, at most `max` bytes: controls become spaces (a label cannot forge
/// a second line of the person's list or question). Null: too long.
pub fn flat(a: Allocator, s: []const u8, max: usize) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = true; // trims the front, and runs collapse to one space
    for (s) |b| {
        const c: u8 = if (b < 0x20 or b == 0x7f) ' ' else b;
        if (c == ' ') {
            if (space) continue;
            space = true;
        } else space = false;
        out.append(a, c) catch return null;
        if (out.items.len > max) return null;
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn str(args: Obj, key: []const u8) ?[]const u8 {
    const v = args.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn badUrl(u: []const u8) bool {
    const t = std.mem.trim(u8, u, " \t\r\n");
    if (t.len == 0 or t.len > 1024) return true;
    for ([_][]const u8{ "http://", "https://" }) |s| if (std.ascii.startsWithIgnoreCase(t, s)) {
        const rest = t[s.len..];
        const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
        if (host.len == 0 or std.mem.indexOfAny(u8, host, "@\\ ") != null) return true;
        for (t) |c| if (c <= ' ' or c == 0x7f) return true;
        return false;
    };
    return true;
}

fn number(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

pub fn parse(a: Allocator, args: Obj) !Parsed {
    const no = struct {
        fn f(aa: Allocator, comptime fmt: []const u8, vv: anytype) !Parsed {
            return .{ .no = try std.fmt.allocPrint(aa, fmt, vv) };
        }
    }.f;
    const mode_s = str(args, "mode") orelse return try no(a, "show needs mode: gallery, compare, choose or draw.", .{});
    const mode = std.meta.stringToEnum(Mode, mode_s) orelse return try no(a, "show mode \"{s}\" is not gallery, compare, choose or draw.", .{mode_s});
    var r: Request = .{ .mode = mode };
    r.title = if (str(args, "title")) |t| flat(a, t, 120) orelse return try no(a, "show's title is too long (at most 120 characters).", .{}) else "";
    if (mode == .draw) {
        const chart_v = args.get("chart");
        const mermaid_v = str(args, "mermaid");
        if (chart_v != null and mermaid_v != null) return try no(a, "show draw takes chart data or mermaid, not both.", .{});
        if (mermaid_v) |m| {
            const t = std.mem.trim(u8, m, " \t\r\n");
            if (t.len == 0) return try no(a, "show draw's mermaid is empty.", .{});
            if (t.len > max_mermaid) return try no(a, "show draw's mermaid is too long (at most {d} KB).", .{max_mermaid >> 10});
            if (std.mem.indexOfScalar(u8, t, 0) != null) return try no(a, "show draw's mermaid holds a NUL byte.", .{});
            r.mermaid = try a.dupe(u8, t);
            return .{ .ok = r };
        }
        const cv = chart_v orelse return try no(a, "show draw needs chart (kind, labels, series) or mermaid (source text).", .{});
        if (cv != .object) return try no(a, "show draw's chart is not an object with kind, labels and series.", .{});
        r.chart = parseChart(a, cv.object) catch |e| switch (e) {
            error.BadChart => return try no(a, "show draw's chart needs kind bar or line, 1 to 60 labels, and 1 to 6 series with one number per label.", .{}),
            else => return e,
        };
        return .{ .ok = r };
    }
    // gallery, compare, choose: items
    var items: std.ArrayList(Item) = .empty;
    if (args.get("items")) |v| {
        var list = v;
        if (list == .string) list = std.json.parseFromSliceLeaky(std.json.Value, a, list.string, .{}) catch return try no(a, "show's items are not a list.", .{});
        if (list == .array) for (list.array.items) |x| {
            if (x != .object) return try no(a, "show's items are pictures: each has path or url, with caption and label where they belong.", .{});
            const p = str(x.object, "path");
            const u = str(x.object, "url");
            if (p != null and u != null) return try no(a, "show's item names one picture twice (path and url): give one.", .{});
            const src = u orelse p orelse return try no(a, "show's item has no picture: give path or url.", .{});
            const t = std.mem.trim(u8, src, " \t\r\n");
            if (t.len == 0 or std.mem.indexOfScalar(u8, t, 0) != null) return try no(a, "show's item has no picture: give path or url.", .{});
            if (u != null and badUrl(t)) return try no(a, "show's item url \"{s}\" is not a plain http(s) address.", .{t[0..@min(t.len, 80)]});
            try items.append(a, .{
                .path = if (u == null) try a.dupe(u8, t) else null,
                .url = if (u != null) try a.dupe(u8, t) else null,
                .caption = if (str(x.object, "caption")) |c| flat(a, c, 300) orelse return try no(a, "show's caption is too long (at most 300 characters).", .{}) else "",
                .label = if (str(x.object, "label")) |l| flat(a, l, 120) orelse return try no(a, "show's label is too long (at most 120 characters).", .{}) else "",
            });
        };
    }
    const few = "show gallery needs 1 to 12 items, each with path or url.";
    const some = "show compare needs 2 to 12 items, each with path or url.";
    const pick = "show choose needs a question and 2 to 12 items, each with path or url and a label.";
    switch (mode) {
        .gallery => if (items.items.len == 0 or items.items.len > max_items) return try no(a, "{s}", .{few}),
        .compare => if (items.items.len < 2 or items.items.len > max_items) return try no(a, "{s}", .{some}),
        .choose => {
            if (items.items.len < 2 or items.items.len > max_items) return try no(a, "{s}", .{pick});
            for (items.items) |i| if (i.label.len == 0) return try no(a, "{s}", .{pick});
            const q = if (str(args, "question")) |x| flat(a, x, 400) else null;
            r.question = q orelse return try no(a, "show choose needs its question (at most 400 characters).", .{});
            if (r.question.len == 0) return try no(a, "show choose needs its question (at most 400 characters).", .{});
        },
        .draw => unreachable,
    }
    r.items = items.items;
    return .{ .ok = r };
}

fn parseChart(a: Allocator, o: Obj) !Chart {
    const kind_s = str(o, "kind") orelse return error.BadChart;
    const kind = std.meta.stringToEnum(ChartKind, kind_s) orelse return error.BadChart;
    const lv = o.get("labels") orelse return error.BadChart;
    if (lv != .array or lv.array.items.len == 0 or lv.array.items.len > 60) return error.BadChart;
    var labels: std.ArrayList([]const u8) = .empty;
    for (lv.array.items) |x| {
        if (x != .string) return error.BadChart;
        try labels.append(a, flat(a, x.string, 80) orelse return error.BadChart);
    }
    const sv = o.get("series") orelse return error.BadChart;
    if (sv != .array or sv.array.items.len == 0 or sv.array.items.len > 6) return error.BadChart;
    var series: std.ArrayList(Series) = .empty;
    for (sv.array.items) |x| {
        if (x != .object) return error.BadChart;
        const vv = x.object.get("values") orelse return error.BadChart;
        if (vv != .array or vv.array.items.len != labels.items.len) return error.BadChart;
        const vals = try a.alloc(f64, vv.array.items.len);
        for (vv.array.items, vals) |n, *out| {
            const f = number(n) orelse return error.BadChart;
            if (!std.math.isFinite(f) or @abs(f) > 1e15) return error.BadChart;
            out.* = f;
        }
        try series.append(a, .{ .name = if (str(x.object, "name")) |nm| flat(a, nm, 80) orelse return error.BadChart else "", .values = vals });
    }
    return .{ .kind = kind, .labels = labels.items, .series = series.items, .unit = if (str(o, "unit")) |u| flat(a, u, 20) orelse return error.BadChart else "" };
}

/// A name the mermaid reader (charts/xy.zig) takes whole: brackets, quotes and commas are the
/// list's own marks there, so they (and controls) become spaces.
fn cleanName(a: Allocator, s_in: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = true;
    for (s_in) |b| {
        const c: u8 = if (std.mem.indexOfScalar(u8, "\"[],\n\r\t", b) != null) ' ' else b;
        if (c == ' ') {
            if (space) continue;
            space = true;
        } else space = false;
        try out.append(a, c);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn fmtNum(a: Allocator, f: f64) ![]const u8 {
    if (f == @trunc(f) and @abs(f) < 1e15) return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(f))});
    var s: []const u8 = try std.fmt.allocPrint(a, "{d:.6}", .{f});
    var end = s.len;
    while (end > 0 and s[end - 1] == '0') end -= 1;
    if (end > 0 and s[end - 1] == '.') end -= 1;
    s = s[0..end];
    if (std.mem.eql(u8, s, "-0")) s = "0";
    return s;
}

/// Chart data as the mermaid the terminal draws (charts/xy.zig reads this shape).
pub fn chartMermaid(a: Allocator, c: Chart, title: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "xychart-beta\n");
    if (title.len > 0) try out.print(a, " title {s}\n", .{try cleanName(a, title)});
    try out.appendSlice(a, " x-axis [");
    for (c.labels, 0..) |l, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", try cleanName(a, l) });
    try out.appendSlice(a, "]\n");
    if (c.unit.len > 0) try out.print(a, " y-axis \"{s}\"\n", .{try cleanName(a, c.unit)});
    const word = switch (c.kind) {
        .bar => "bar",
        .line => "line",
    };
    for (c.series) |s| {
        try out.print(a, " {s} ", .{word});
        if (s.name.len > 0) try out.print(a, "\"{s}\" ", .{try cleanName(a, s.name)});
        try out.appendSlice(a, "[");
        for (s.values, 0..) |v, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", try fmtNum(a, v) });
        try out.appendSlice(a, "]\n");
    }
    return out.items;
}

/// Chart data as one zinc-ui block's JSON (web_ui rich-blocks.ts validates exactly this shape).
pub fn chartBlock(a: Allocator, c: Chart, title: []const u8) ![]const u8 {
    const Row = struct { name: []const u8 = "", values: []const f64 };
    const rows = try a.alloc(Row, c.series.len);
    for (c.series, rows) |s, *r| r.* = .{ .name = s.name, .values = s.values };
    return std.json.Stringify.valueAlloc(a, .{
        .type = "chart",
        .title = if (title.len > 0) title else null,
        .kind = @tagName(c.kind),
        .unit = if (c.unit.len > 0) c.unit else null,
        .labels = c.labels,
        .series = rows,
    }, .{ .emit_null_optional_fields = false });
}

pub const Raster = enum { png, jpeg, gif, webp };
pub const Sniffed = struct { kind: Raster, w: usize, h: usize };

pub fn ext(k: Raster) []const u8 {
    return switch (k) {
        .png => ".png",
        .jpeg => ".jpg",
        .gif => ".gif",
        .webp => ".webp",
    };
}

pub fn mime(k: Raster) []const u8 {
    return switch (k) {
        .png => "image/png",
        .jpeg => "image/jpeg",
        .gif => "image/gif",
        .webp => "image/webp",
    };
}

/// SVG by its opening marks (after a BOM and blanks): from the web it is never shown.
pub fn isSvg(bytes: []const u8) bool {
    var s = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = std.mem.trimStart(u8, s[3..], " \t\r\n");
    return std.ascii.startsWithIgnoreCase(s, "<svg") or std.ascii.startsWithIgnoreCase(s, "<?xml");
}

/// By content only: PNG, JPEG and WebP are decoded once (picture.open, which refuses damaged
/// ones); a GIF is its header and screen size (the browser and the file list need no more,
/// and no GIF decoder lives here).
pub fn sniff(bytes: []const u8) ?Sniffed {
    if (bytes.len >= 13 and (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a"))) {
        const w = std.mem.readInt(u16, bytes[6..8], .little);
        const h = std.mem.readInt(u16, bytes[8..10], .little);
        if (w == 0 or h == 0 or w > 16384 or h > 16384) return null;
        return .{ .kind = .gif, .w = w, .h = h };
    }
    return switch (picture.open("", bytes)) {
        .ok => |p| .{ .kind = switch (p.kind) {
            .png => .png,
            .jpeg => .jpeg,
            .webp => .webp,
        }, .w = p.w, .h = p.h },
        .no => null,
    };
}

pub fn baseName(a: Allocator, path: []const u8) ![]const u8 {
    var p = path;
    if (std.mem.indexOf(u8, p, "://")) |i| {
        const rest = p[i + 3 ..];
        const at = std.mem.indexOfAny(u8, rest, "/?#") orelse return a.dupe(u8, rest);
        p = rest[at..];
    }
    if (std.mem.indexOfAny(u8, p, "?#")) |e| p = p[0..e];
    const base = std.fs.path.basename(p);
    if (base.len == 0 or std.mem.eql(u8, base, "/") or std.mem.eql(u8, base, "\\")) return a.dupe(u8, p);
    return base;
}

/// Percent-encode each segment (the file server takes the path as written).
pub fn esc(a: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/", c) != null) {
            try out.append(a, c);
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

pub const Entry = struct { source: []const u8, name: []const u8 };

/// What the model (and a list without pictures drawn) reads: the numbered pictures.
pub fn shownText(a: Allocator, mode: Mode, entries: []const Entry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, switch (mode) {
        .gallery => "Shown to the person:\n",
        .compare => "Shown side by side to the person:\n",
        .choose => "Shown to the person to choose from:\n",
        .draw => "",
    });
    for (entries, 0..) |e, i| {
        if (e.name.len > 0 and !std.mem.eql(u8, e.name, e.source)) {
            try out.print(a, "{d}. {s} ({s})\n", .{ i + 1, e.name, e.source });
        } else {
            try out.print(a, "{d}. {s}\n", .{ i + 1, e.source });
        }
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// One downloaded picture, or why not: web.get carries fetch_url's rules (private and
/// redirected-out addresses refused, size cap, deadline); the bytes are checked by sniff.
pub const Fetched = union(enum) { ok: struct { bytes: []const u8, url: []const u8, got: Sniffed }, no: []const u8 };

pub fn fetchImage(a: Allocator, io: std.Io, url: []const u8, base: web.Options, domains: ?*const Domains) !Fetched {
    if (domains) |d| if (!d.allows(url, true)) return .{ .no = try std.fmt.allocPrint(a, "{s}: the address is outside the allowed domains.", .{url}) };
    var o = base;
    o.accept = "image/png,image/jpeg,image/gif,image/webp;q=0.9,*/*;q=0.5";
    o.max_bytes = max_web_bytes;
    const page = web.get(a, io, url, o) catch |e| return .{ .no = try std.fmt.allocPrint(a, "{s}: {s} (as fetch_url would say it).", .{ url, @errorName(e) }) };
    if (domains) |d| if (!d.allows(page.url, true)) return .{ .no = try std.fmt.allocPrint(a, "{s}: it led outside the allowed domains.", .{url}) };
    if (page.status != 200) return .{ .no = try std.fmt.allocPrint(a, "{s}: HTTP {d}.", .{ url, page.status }) };
    if (page.cut) return .{ .no = try std.fmt.allocPrint(a, "{s}: larger than {d} MB, too large to show.", .{ url, max_web_bytes >> 20 }) };
    if (isSvg(page.body)) return .{ .no = try std.fmt.allocPrint(a, "{s}: an SVG from the web is not shown (a script can ride in one).", .{url}) };
    const got = sniff(page.body) orelse return .{ .no = try std.fmt.allocPrint(a, "{s}: not a PNG, JPEG, GIF or WebP by its content.", .{url}) };
    return .{ .ok = .{ .bytes = page.body, .url = page.url, .got = got } };
}

fn shaName(a: Allocator, bytes: []const u8, k: Raster) ![]const u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    h.update(bytes);
    const digest = h.finalResult();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ".show/");
    for (digest[0..12]) |b| try out.print(a, "{x:0>2}", .{b});
    try out.appendSlice(a, ext(k));
    return out.items;
}

/// The path inside the workspace; `/work/…` is the workspace as run_code sees it.
fn inside(a: Allocator, in: []const u8) ![]const u8 {
    var p = std.mem.trim(u8, in, " \t\r\n");
    if (std.mem.startsWith(u8, p, "/work/")) p = p["/work/".len..];
    if (p.len == 0 or p[0] == '/' or p[0] == '\\' or p[0] == '~' or (p.len > 1 and p[1] == ':')) return error.BadPath;
    if (p[p.len - 1] == '/' or p[p.len - 1] == '\\') return error.BadPath;
    return files.cleanPath(a, p);
}

fn failed(a: Allocator, why: []const u8) !tool.Result {
    return .{ .ok = false, .text = try std.fmt.allocPrint(a, "show: {s} Nothing was shown.", .{why}), .summary = "Showed nothing" };
}

const Resolved = struct { item: Item, shown: tool.Shown, source: []const u8 };

/// The server's show: workspace files and remembered web pictures, served from the workspace.
/// `choose` waits on Ctx.ask (the loop's approvals channel); without it, nobody can answer.
pub fn call(_: *const tool.Tool, c: *tool.Ctx, args: Obj) anyerror!tool.Result {
    const a = c.arena;
    const req = switch (try parse(a, args)) {
        .ok => |r| r,
        .no => |why| return .{ .ok = false, .text = why, .summary = "Showed nothing" },
    };
    if (req.mode == .draw) {
        var one: tool.Shown = .{ .title = req.title, .name = if (req.title.len > 0) req.title else "drawing" };
        var what: []const u8 = "a diagram";
        if (req.chart) |ch| {
            one.chart = try chartBlock(a, ch, req.title);
            one.name = if (req.title.len > 0) req.title else "chart";
            what = "a chart";
        } else {
            one.mermaid = req.mermaid;
            one.name = if (nowTitle(req.mermaid)) |t| t else "diagram";
            if (req.title.len > 0) one.name = req.title;
        }
        const shown = try a.alloc(tool.Shown, 1);
        shown[0] = one;
        const text = try std.fmt.allocPrint(a, "Drew {s} for the person{s}.", .{ what, if (req.title.len > 0) try std.fmt.allocPrint(a, " ({s})", .{req.title}) else "" });
        return .{ .text = text, .summary = try std.fmt.allocPrint(a, "Drew {s}", .{what}), .preview = text, .shown = shown };
    }
    const store = c.env.store orelse return .{ .ok = false, .text = "show: there is no workspace here, so no file can be shown.", .summary = "Showed nothing" };
    if (c.conversation.len == 0) return .{ .ok = false, .text = "show: this call has no conversation, so no workspace or remembered page is in reach.", .summary = "Showed nothing" };
    var done: std.ArrayList(Resolved) = .empty;
    var sent_files: std.ArrayList(tool.FileOut) = .empty;
    var web_n: usize = 0;
    var web_total: usize = 0;
    for (req.items) |it| {
        const nm = try it.shownName(a);
        if (it.isUrl()) {
            const url = it.url.?;
            web_n += 1;
            if (web_n > max_web) return failed(a, try std.fmt.allocPrint(a, "{s}: at most {d} web pictures in one call.", .{ url, max_web }));
            const given = hosts.imageUrl(a, c.conversation, url) orelse return failed(a, try std.fmt.allocPrint(a, "{s}: that address was not on a page this chat fetched or searched. Fetch its page first, then show it.", .{url}));
            const io = c.env.io orelse return failed(a, try std.fmt.allocPrint(a, "{s}: no network here, so it cannot be downloaded.", .{url}));
            switch (try fetchImage(a, io, given, c.env.web, c.domains)) {
                .no => |why| return failed(a, why),
                .ok => |got| {
                    web_total += got.bytes.len;
                    if (web_total > max_web_total) return failed(a, try std.fmt.allocPrint(a, "{s}: the web pictures together are over {d} MB.", .{ url, max_web_total >> 20 }));
                    const rel = try shaName(a, got.bytes, got.got.kind);
                    try store.writeWorkspace(a, c.conversation, rel, got.bytes);
                    const served = try std.fmt.allocPrint(a, "/zinc/files/w/{s}/{s}", .{ c.conversation, try esc(a, rel) });
                    try sent_files.append(a, .{ .name = rel, .url = served });
                    try done.append(a, .{ .item = it, .source = given, .shown = .{ .url = served, .name = nm, .caption = it.caption, .label = it.label, .source = given, .mime = mime(got.got.kind) } });
                },
            }
        } else {
            const rel = inside(a, it.path.?) catch return failed(a, try std.fmt.allocPrint(a, "{s}: give a file's path inside the workspace, without \"..\".", .{it.path.?}));
            const bytes = store.readWorkspace(a, c.conversation, rel, max_local + 1) catch |e| {
                if (e == error.TooLarge) return failed(a, try std.fmt.allocPrint(a, "{s}: larger than {d} MB, too large to show.", .{ rel, max_local >> 20 }));
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return failed(a, try std.fmt.allocPrint(a, "{s}: {s}.", .{ rel, if (e == error.FileNotFound) "no such file in the workspace" else @errorName(e) }));
            };
            if (isSvg(bytes)) return failed(a, try std.fmt.allocPrint(a, "{s}: an SVG is not shown here (only PNG, JPEG, GIF and WebP).", .{rel}));
            const got = sniff(bytes) orelse return failed(a, try std.fmt.allocPrint(a, "{s}: not a PNG, JPEG, GIF or WebP by its content.", .{rel}));
            const served = try std.fmt.allocPrint(a, "/zinc/files/w/{s}/{s}", .{ c.conversation, try esc(a, rel) });
            try sent_files.append(a, .{ .name = rel, .url = served });
            try done.append(a, .{ .item = it, .source = rel, .shown = .{ .url = served, .name = nm, .caption = it.caption, .label = it.label, .source = rel, .mime = mime(got.kind) } });
        }
    }
    const shown = try a.alloc(tool.Shown, done.items.len);
    var entries: std.ArrayList(Entry) = .empty;
    for (done.items, shown) |r, *s| {
        s.* = r.shown;
        try entries.append(a, .{ .source = r.source, .name = r.shown.name });
    }
    const list = try shownText(a, req.mode, entries.items);
    if (req.mode != .choose) {
        const sum = try std.fmt.allocPrint(a, "{s} {d} picture{s}", .{ if (req.mode == .compare) "Compared" else "Showed", done.items.len, if (done.items.len == 1) "" else "s" });
        return .{ .text = list, .summary = sum, .preview = list, .files = sent_files.items, .shown = shown };
    }
    // choose: the loop asks (Ctx.ask is the approvals channel to the page); the answer comes back here.
    const ask = c.ask orelse return .{ .ok = false, .text = "show choose: nobody is here to choose. Decide yourself and say which picture you took.", .summary = "Asked nothing", .shown = shown, .files = sent_files.items };
    if (c.call_id.len == 0) return .{ .ok = false, .text = "show choose: nobody is here to choose. Decide yourself and say which picture you took.", .summary = "Asked nothing", .shown = shown, .files = sent_files.items };
    const Opt = struct { n: usize, label: []const u8, caption: []const u8, url: ?[]const u8, source: []const u8 };
    const opts = try a.alloc(Opt, shown.len);
    for (shown, opts, 0..) |s, *o, i| o.* = .{ .n = i + 1, .label = s.label, .caption = s.caption, .url = s.url, .source = s.source };
    const event = try std.json.Stringify.valueAlloc(a, .{ .type = "show_ask", .id = c.call_id, .name = "show", .question = req.question, .options = opts }, .{});
    const answer = ask.f(ask.ctx, a, c.call_id, event) catch return .{ .ok = false, .text = "show choose: the question could not be asked. Decide yourself and say which picture you took.", .summary = "Asked nothing", .shown = shown, .files = sent_files.items };
    const got = answer orelse {
        const text = try std.fmt.allocPrint(a, "{s}\nThe person did not choose. Go on with the picture you think best and say which it was, or stop if you cannot.", .{list});
        return .{ .text = text, .summary = "Asked, no choice", .preview = req.question, .shown = shown, .files = sent_files.items };
    };
    for (done.items, 0..) |r, i| {
        if (std.mem.eql(u8, got, r.item.label) or std.mem.eql(u8, got, try std.fmt.allocPrint(a, "{d}", .{i + 1}))) {
            const text = try std.fmt.allocPrint(a, "You asked \"{s}\". The person chose: {d}. {s} ({s})", .{ req.question, i + 1, r.item.label, r.source });
            return .{ .text = text, .summary = try std.fmt.allocPrint(a, "Chose {d}. {s}", .{ i + 1, r.item.label }), .preview = try std.fmt.allocPrint(a, "{s}\nChosen: {d}. {s}", .{ req.question, i + 1, r.item.label }), .shown = shown, .files = sent_files.items };
        }
    }
    const text = try std.fmt.allocPrint(a, "You asked \"{s}\". The person answered instead of choosing: {s}", .{ req.question, got });
    return .{ .text = text, .summary = "Answered in words", .preview = req.question, .shown = shown, .files = sent_files.items };
}

fn nowTitle(src: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r;");
        if (l.len == 0 or std.mem.startsWith(u8, l, "%%")) continue;
        if (std.ascii.startsWithIgnoreCase(l, "title ")) return std.mem.trim(u8, l[6..], " \t\"");
        return null;
    }
    return null;
}

test {
    _ = @import("show_test.zig");
}
