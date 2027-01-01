//! Pictures, videos and audio the user puts into a message: a pasted or dropped path,
//! @file.png, /image (also /video and /audio), or the clipboard's picture (Ctrl+V). In the
//! line such a file is a word, [file.png]; it is sent if that word is still there. Whether
//! a kind is taken at all is the model's (Caps); what a video becomes is sending.zig's.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const picture = @import("../../../agent_tools/files/picture.zig");
pub const media = @import("media.zig");
const text = @import("../screen/text.zig");
const Picture = picture.Picture;
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;

const max_items = 32;

const clip_mark = ".clip-";

pub const blind = "this model cannot look at pictures";
pub const no_video = "this model cannot take a video; it was not attached";
pub const no_audio = "this model cannot hear audio; it was not attached";

/// What the model answering now takes: pictures, a video as a video, sound as sound.
/// A video with `eyes` but no `video` goes as frames (sending.zig).
pub const Caps = struct { eyes: bool = false, video: bool = false, audio: bool = false };

/// Why a file of this name is refused now; null: it may be attached.
pub fn refusedFor(path: []const u8, caps: Caps) ?[]const u8 {
    if (picture.named(path)) return if (caps.eyes) null else blind;
    return switch (media.kindByName(path) orelse return null) {
        .video => if (caps.eyes or caps.video) null else no_video,
        .audio => if (caps.audio) null else no_audio,
    };
}

/// Whether a line can name a picture, video or audio file at all.
pub fn maybe(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '.')) |d| : (i = d + 1) {
        for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp" }) |x| if (std.ascii.startsWithIgnoreCase(s[d..], x)) return true;
        for (media.video_exts) |x| if (std.ascii.startsWithIgnoreCase(s[d..], x)) return true;
        for (media.audio_exts) |x| if (std.ascii.startsWithIgnoreCase(s[d..], x)) return true;
    }
    return false;
}

pub const Attached = struct {
    gpa: Allocator,
    io: std.Io,
    /// The box's thread adds, the chat's takes.
    mu: std.Io.Mutex = .init,
    items: std.ArrayList(Item) = .empty,
    off: bool = false, // "@picture" in a message stays a word: it is not the user's (mcp_server)

    const Item = struct {
        word: []u8, // [name.png]
        doc: Doc,
        loose: bool, // /image: sent with the next message, whatever its text

        const Doc = union(enum) { pic: Picture, media: MediaFile }; // pic path "": the clipboard's
        pub const MediaFile = struct { path: []const u8, bytes: []const u8, kind: media.Kind, mime: []const u8 };

        fn path(i: *const Item) []const u8 {
            return switch (i.doc) {
                .pic => |p| p.path,
                .media => |m| m.path,
            };
        }

        fn deinit(x: Item, gpa: Allocator) void {
            gpa.free(x.word);
            switch (x.doc) {
                .pic => |p| {
                    gpa.free(p.path);
                    gpa.free(p.bytes);
                },
                .media => |m| {
                    gpa.free(m.path);
                    gpa.free(m.bytes);
                },
            }
        }
    };

    pub fn deinit(x: *Attached) void {
        for (x.items.items) |i| i.deinit(x.gpa);
        x.items.deinit(x.gpa);
    }

    pub const Added = union(enum) { ok: struct { word: []const u8, facts: []const u8 }, no: []const u8 };

    /// Keep a picture; its word, or why not (a sentence).
    pub fn add(x: *Attached, a: Allocator, path: []const u8, bytes: []const u8, loose: bool) !Added {
        const pic = switch (picture.open(path, bytes)) {
            .ok => |p| p,
            .no => |why| return .{ .no = try std.fmt.allocPrint(a, "{s} {s}", .{ if (path.len > 0) std.fs.path.basename(path) else "the clipboard's picture", why }) },
        };
        return x.store(a, path, bytes, loose, .{ .pic = pic });
    }

    /// Keep a video or audio file; its word, or why not.
    pub fn addMedia(x: *Attached, a: Allocator, path: []const u8, bytes: []const u8, loose: bool) !Added {
        const f = switch (media.open(path, bytes)) {
            .ok => |f| f,
            .no => |why| return .{ .no = try std.fmt.allocPrint(a, "{s} {s}", .{ std.fs.path.basename(path), why }) },
        };
        return x.store(a, path, bytes, loose, .{ .media = .{ .path = path, .bytes = bytes, .kind = f.kind, .mime = f.mime } });
    }

    fn store(x: *Attached, a: Allocator, path: []const u8, bytes: []const u8, loose: bool, doc: Item.Doc) !Added {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        const gpa = x.gpa;
        for (x.items.items, 0..) |i, n| if (path.len > 0 and std.mem.eql(u8, i.path(), path)) {
            x.items.orderedRemove(n).deinit(gpa); // the same file again, as it is now
            break;
        };
        if (x.items.items.len == max_items) x.items.orderedRemove(0).deinit(gpa);
        try x.items.ensureUnusedCapacity(gpa, 1);
        const word = try x.newWord(if (path.len > 0) std.fs.path.basename(path) else "clipboard.png");
        errdefer gpa.free(word);
        var own = doc;
        if (own == .pic) {
            own.pic.path = try gpa.dupe(u8, path);
            errdefer gpa.free(own.pic.path);
            own.pic.bytes = try gpa.dupe(u8, bytes);
        } else {
            own.media.path = try gpa.dupe(u8, path);
            errdefer gpa.free(own.media.path);
            own.media.bytes = try gpa.dupe(u8, bytes);
        }
        x.items.appendAssumeCapacity(.{ .word = word, .doc = own, .loose = loose });
        var b: [64]u8 = undefined;
        const facts = switch (doc) {
            .pic => |p| p.facts(&b),
            .media => |m| media.facts(m.kind, bytes.len, &b),
        };
        return .{ .ok = .{ .word = try a.dupe(u8, word), .facts = try a.dupe(u8, facts) } };
    }

    /// "[name.png]", or "[name-2.png]" where that is taken.
    fn newWord(x: *Attached, name: []const u8) ![]u8 {
        var b: [80]u8 = undefined;
        const ext = std.fs.path.extension(name);
        var stem = name[0 .. name.len - ext.len];
        while (stem.len > 48) stem = stem[text.next(stem, 0)..];
        var n: usize = 1;
        while (true) : (n += 1) {
            const s = (if (n == 1) std.fmt.bufPrint(&b, "[{s}{s}]", .{ stem, ext }) else std.fmt.bufPrint(&b, "[{s}-{d}{s}]", .{ stem, n, ext })) catch return x.gpa.dupe(u8, "[picture]");
            for (s[1 .. s.len - 1]) |*c| if (c.* < 0x20 or c.* == 0x7f or c.* == '[' or c.* == ']') {
                c.* = '_';
            };
            for (x.items.items) |i| {
                if (std.mem.eql(u8, i.word, s)) break;
            } else return x.gpa.dupe(u8, s);
        }
    }

    /// Read the file and keep it, a picture or a video or audio file by its first bytes.
    /// Null: it is no file that can be read.
    pub fn file(x: *Attached, a: Allocator, path: []const u8, loose: bool) !?Added {
        const pic = picture.named(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(x.io, path, a, .limited(@as(usize, if (pic) picture.max_file else media.max_file) + 1)) catch |e| return switch (e) {
            error.OutOfMemory => e,
            error.StreamTooLong => .{ .no = try std.fmt.allocPrint(a, "{s} {s}", .{ std.fs.path.basename(path), if (pic) picture.too_big else media.too_big }) },
            else => null,
        };
        defer a.free(bytes);
        if (pic) return try x.add(a, path, bytes, loose);
        if (media.named(path)) return try x.addMedia(a, path, bytes, loose);
        // no name to go by (/image with a file called anything): its first bytes say
        if (picture.kindOf(bytes) != null) return try x.add(a, path, bytes, loose);
        if (media.kindOf(path, bytes) != null) return try x.addMedia(a, path, bytes, loose);
        return .{ .no = try std.fmt.allocPrint(a, "{s} is not a picture, video or audio file", .{std.fs.path.basename(path)}) };
    }

    /// `text`: the line with its pictures as words, null when it names none.
    pub const Changed = struct { text: ?[]const u8 = null, no: ?[]const u8 = null };

    /// What was pasted: paths of pictures, videos and audio and nothing else become words.
    pub fn pasted(x: *Attached, a: Allocator, s: []const u8, caps: Caps) !Changed {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (t.len == 0 or t.len > 16 << 10) return .{};
        // a path with spaces in it, as it is, or one or more as a shell would have them
        const whole = [1][]const u8{try plain(a, t)};
        const paths = if (x.is(whole[0])) &whole else try split(a, t);
        if (paths.len == 0) return .{};
        for (paths) |p| if (!x.is(p)) return .{};
        for (paths) |p| if (refusedFor(p, caps)) |why| return .{ .no = why };
        var o: std.ArrayList(u8) = .empty;
        for (paths) |p| switch (try x.file(a, p, false) orelse return .{}) {
            .ok => |k| try o.print(a, "{s} ", .{k.word}),
            .no => |why| return .{ .no = why },
        };
        return .{ .text = o.items };
    }

    /// The @paths of pictures, videos and audio in a line become words.
    pub fn mentioned(x: *Attached, a: Allocator, s: []const u8, caps: Caps) !Changed {
        var r: Changed = .{};
        if (x.off) return r;
        var o: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '@' and (i == 0 or std.mem.indexOfScalar(u8, " \t\n(", s[i - 1]) != null)) if (try at(a, s[i + 1 ..])) |m| if (x.is(m.path)) {
                const got: Added = if (refusedFor(m.path, caps)) |why| .{ .no = why } else try x.file(a, m.path, false) orelse .{ .no = "" };
                switch (got) {
                    .ok => |k| {
                        try o.appendSlice(a, k.word);
                        i += 1 + m.len;
                        r.text = "";
                        continue;
                    },
                    .no => |why| if (why.len > 0) {
                        r.no = why;
                    },
                }
            };
            try o.append(a, s[i]);
            i += 1;
        }
        if (r.text != null) r.text = o.items;
        return r;
    }

    /// Named like a picture, a video or a sound, and there.
    fn is(x: *Attached, path: []const u8) bool {
        if (!picture.named(path) and !media.named(path)) return false;
        const st = std.Io.Dir.cwd().statFile(x.io, path, .{}) catch return false;
        return st.kind == .file;
    }

    /// The length of a picture's word that ends `s`: Backspace takes it whole.
    pub fn wordBefore(x: *Attached, s: []const u8) ?usize {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        for (x.items.items) |i| if (std.mem.endsWith(u8, s, i.word)) return i.word.len;
        return null;
    }

    /// `s` with the paths again (@path): what the history keeps works another time.
    pub fn spelled(x: *Attached, a: Allocator, s: []const u8) ![]const u8 {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        var t = s;
        for (x.items.items) |i| if (i.path().len > 0) {
            const quote = if (std.mem.indexOfAny(u8, i.path(), " \t(),;!?") != null) "\"" else "";
            t = try std.mem.replaceOwned(u8, a, t, i.word, try std.mem.concat(a, u8, &.{ "@", quote, i.path(), quote }));
        };
        return t;
    }

    /// `s`, which was not sent, for when the chat goes on: with the paths, and what came from the
    /// clipboard or by /image as well. A picture from the clipboard goes into a file, `stem` and a number.
    pub fn later(x: *Attached, a: Allocator, s: []const u8, stem: []const u8) ![]const u8 {
        var t = try x.spelled(a, s);
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        for (x.items.items, 0..) |i, n| {
            const there = std.mem.indexOf(u8, t, i.word) != null;
            if (i.path().len > 0 and !i.loose or i.path().len == 0 and !there) continue;
            var path = i.path();
            if (path.len == 0 and i.doc == .pic) { // the clipboard's picture of the unsent line
                path = try std.fmt.allocPrint(a, "{s}{s}{d}.png", .{ stem, clip_mark, n });
                @import("../../../operating_systems/private.zig").write(x.io, path, i.doc.pic.bytes) catch continue;
            }
            const m = try std.fmt.allocPrint(a, "@\"{s}\"", .{path});
            if (there) t = try std.mem.replaceOwned(u8, a, t, i.word, m) else if (std.mem.indexOf(u8, t, path) == null) t = try std.mem.concat(a, u8, &.{ t, if (t.len > 0) " " else "", m });
        }
        return t;
    }

    /// What `later` made is a line with its pictures again; their files go.
    pub fn restored(x: *Attached, a: Allocator, s: []const u8, caps: Caps) ![]const u8 {
        var t = (try x.mentioned(a, s, caps)).text orelse return s;
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        for (x.items.items) |*i| if (i.doc == .pic and std.mem.indexOf(u8, i.doc.pic.path, clip_mark) != null) {
            const word = try x.newWord("clipboard.png");
            t = try std.mem.replaceOwned(u8, a, t, i.word, word);
            x.gpa.free(i.word);
            i.word = word;
            std.Io.Dir.cwd().deleteFile(x.io, i.doc.pic.path) catch {};
            x.gpa.free(i.doc.pic.path);
            i.doc.pic.path = "";
        };
        return t;
    }

    /// `path` as the tools name it; `src` as it was attached, for ffmpeg (a relative
    /// `path` may not reach the file from here).
    pub const TakenMedia = struct { path: []const u8, src: []const u8, bytes: []const u8, mime: []const u8, kind: media.Kind, loose: bool };
    pub const Taken = struct { text: []const u8, pics: []const Picture, videos: []const TakenMedia = &.{}, audios: []const TakenMedia = &.{}, noted: usize };

    /// The message for the model, and its files. `root`: the project; the words then say
    /// where each file is, so that the tools can use it. `noted`: how many loose pictures
    /// /image told of (sending.zig skips their facts, its own notes for the rest).
    pub fn take(x: *Attached, a: Allocator, s: []const u8, root: ?[]const u8) !Taken {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        var t = s;
        var pics: std.ArrayList(Picture) = .empty;
        var videos: std.ArrayList(TakenMedia) = .empty;
        var audios: std.ArrayList(TakenMedia) = .empty;
        var noted: usize = 0;
        for ([_]bool{ true, false }) |loose| {
            var n: usize = 0;
            while (n < x.items.items.len) {
                const i = x.items.items[n];
                const there = std.mem.indexOf(u8, s, i.word) != null;
                if (i.loose != loose or !(loose or there)) {
                    n += 1;
                    continue;
                }
                const src = i.path();
                const tpath = try a.dupe(u8, if (src.len > 0) under(src, root orelse "") else i.word[1 .. i.word.len - 1]);
                switch (i.doc) {
                    .pic => |p| {
                        var pic = p;
                        pic.bytes = try a.dupe(u8, p.bytes);
                        pic.path = tpath;
                        try pics.append(a, pic);
                    },
                    .media => |m| {
                        const got: TakenMedia = .{ .path = tpath, .src = try a.dupe(u8, src), .bytes = try a.dupe(u8, m.bytes), .mime = try a.dupe(u8, m.mime), .kind = m.kind, .loose = loose };
                        try (if (m.kind == .video) &videos else &audios).append(a, got);
                    },
                }
                if (root != null) {
                    const w = try std.fmt.allocPrint(a, "[{s}]", .{tpath});
                    for (w) |*c| if (c.* < 0x20) {
                        c.* = ' ';
                    };
                    t = if (there) try std.mem.replaceOwned(u8, a, t, i.word, w) else try std.fmt.allocPrint(a, "{s}\n{s}", .{ t, w });
                }
                noted += @intFromBool(loose and i.doc == .pic);
                x.items.orderedRemove(n).deinit(x.gpa);
            }
        }
        return .{ .text = t, .pics = pics.items, .videos = videos.items, .audios = audios.items, .noted = noted };
    }
};

/// The path as the tools name it: from the project's folder on.
fn under(path: []const u8, root: []const u8) []const u8 {
    if (root.len == 0 or !std.mem.startsWith(u8, path, root) or path.len <= root.len + 1 or !std.fs.path.isSep(path[root.len])) return path;
    return path[root.len + 1 ..];
}

/// The path after an "@", and its length there: to a space, less the punctuation behind it,
/// or in quotes.
fn at(a: Allocator, s: []const u8) !?struct { path: []const u8, len: usize } {
    if (s.len > 0 and s[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, s, 1, '"') orelse return null;
        return .{ .path = try plain(a, s[1..end]), .len = end + 1 };
    }
    const w = std.mem.trimEnd(u8, s[0 .. std.mem.indexOfAny(u8, s, " \t\n") orelse s.len], ".,;:!?)'\"");
    return if (w.len == 0) null else .{ .path = try plain(a, w), .len = w.len };
}

/// A file:// address or ~/path as a path.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, s, "file://")) {
        const rest = s["file://".len..];
        const from = std.mem.indexOfScalar(u8, rest, '/') orelse return s; // past a host's name
        const p = std.Uri.percentDecodeInPlace(try a.dupe(u8, rest[from..]));
        return if (win and p.len > 2 and p[2] == ':') p[1..] else p;
    }
    if (s.len > 1 and s[0] == '~' and std.fs.path.isSep(s[1])) if (libc.getenv("HOME")) |h| return std.mem.concat(a, u8, &.{ @import("../../../config.zig").userHome(std.mem.span(h)), s[1..] });
    return s;
}

/// Words as a shell reads them: '…', "…" and \ keep a space in a path. None: a quote stays open.
pub fn split(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var w: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var any = false;
    var i: usize = 0;
    while (i <= s.len) : (i += 1) {
        const c = if (i < s.len) s[i] else '\n';
        if (i == s.len and quote != 0) return &.{};
        if (quote != 0 and c == quote) {
            quote = 0;
        } else if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
            any = true;
        } else if (!win and c == '\\' and quote != '\'' and i + 1 < s.len) {
            i += 1;
            try w.append(a, s[i]);
        } else if (quote == 0 and std.ascii.isWhitespace(c)) {
            if (w.items.len > 0 or any) try out.append(a, try plain(a, try w.toOwnedSlice(a)));
            any = false;
        } else try w.append(a, c);
    }
    return out.items;
}

pub const Clip = union(enum) { picture: []const u8, text: []const u8, no: []const u8, out_of_reach: []const u8 };

/// What the clipboard holds, a picture first. A terminal cannot say it; wl-paste and xclip can.
pub fn clipboard(a: Allocator, io: std.Io) Clip {
    const wayland = libc.getenv("WAYLAND_DISPLAY") != null;
    const missing: Clip = .{ .out_of_reach = without(@import("../screen/term.zig").far(), wayland) };
    if (win) return if (@import("../screen/term.zig").far()) missing else @import("win_clip.zig").read(a);
    if (@import("builtin").os.tag == .macos) return if (@import("../screen/term.zig").far()) missing else @import("mac_clip.zig").read(a, io);
    if (!wayland and libc.getenv("DISPLAY") == null) return missing;
    const kinds = said(a, io, if (wayland) &.{ "wl-paste", "--list-types" } else &.{ "xclip", "-selection", "clipboard", "-o", "-t", "TARGETS" }) catch |e| return if (e == error.FileNotFound) missing else .{ .no = "the clipboard is empty" };
    for (std.enums.values(picture.Kind)) |k| {
        var it = std.mem.tokenizeAny(u8, kinds, "\r\n");
        while (it.next()) |l| if (std.mem.eql(u8, l, k.mime())) {
            const b = said(a, io, if (wayland) &.{ "wl-paste", "--no-newline", "--type", k.mime() } else &.{ "xclip", "-selection", "clipboard", "-o", "-t", k.mime() }) catch break;
            return .{ .picture = b };
        };
    }
    const t = said(a, io, if (wayland) &.{ "wl-paste", "--no-newline", "--type", "text" } else &.{ "xclip", "-selection", "clipboard", "-o" }) catch "";
    return if (t.len > 0) .{ .text = t } else .{ .no = "no picture and no text in the clipboard" };
}

/// Why there is no clipboard to look into. Over ssh it is the one of another computer.
pub fn without(far: bool, wayland: bool) []const u8 {
    if (wayland) return "Ctrl+V takes a picture from the clipboard when wl-clipboard is installed";
    if (far) return "ssh does not bring the clipboard's picture along: copy the file to this computer and name it with @";
    return "Ctrl+V takes a picture from the clipboard when xclip is installed";
}

fn said(a: Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const desktop = @import("../../../operating_systems/desktop.zig");
    var b: [desktop.most][]const u8 = undefined;
    const r = try std.process.run(a, io, .{ .argv = desktop.may(&b, argv) orelse return error.FileNotFound, .stdout_limit = .limited(picture.max_file), .stderr_limit = .limited(1 << 16), .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } } });
    return if (r.term.success()) r.stdout else error.Failed;
}

test {
    _ = @import("attach_test.zig");
    _ = @import("media.zig");
    _ = @import("mac_clip.zig");
    _ = @import("win_clip.zig");
}
