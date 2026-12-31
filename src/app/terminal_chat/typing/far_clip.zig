//! The clipboard of the computer the user sits at, through the terminal (OSC 5522, kitty's clipboard
//! protocol, https://sw.kovidgoyal.net/kitty/clipboard/): over ssh there is no other way to a picture in
//! it. Ctrl+V asks for what it holds, and the terminal may ask the user first. A paste of the terminal's
//! own (Cmd+V, Ctrl+Shift+V, the middle button) comes as the list of what there is, with a word that
//! lets it be read once without a question. What comes is data of somebody else's: only the answer that
//! was asked for counts, it has an end, and it is a picture or text or nothing.
const std = @import("std");
const picture = @import("../../../agent_tools/files/picture.zig");
const attach = @import("attach.zig");
const Allocator = std.mem.Allocator;
const b64 = std.base64.standard;

/// Whether the terminal knows it: "ESC [ ? 5522 ; 2 $ y" (theme.zig).
pub const ask = "\x1b[?5522$p";
pub const events_on = "\x1b[?5522h";
pub const events_off = "\x1b[?5522l";
pub const start = "\x1b]5522;";

const most = 32 << 20; // bytes of one picture or text
const most_packet = 64 << 10; // they are of 4 KB and a third
const most_list = 16 << 10;

/// What a packet leads to. `picture` and `text` are there until `clear`.
pub const Got = union(enum) { nothing, send: []const u8, picture: []const u8, text: []const u8, no: []const u8 };

pub const Clips = struct {
    gpa: Allocator,
    on: bool = false, // the terminal knows it
    events: bool = false, // and says each paste so
    state: enum { idle, list, data } = .idle, // what is awaited
    pasted: bool = false, // by the terminal's own key: text first. Else (Ctrl+V) a picture first
    is_text: bool = false, // what was asked for
    sees: bool = true, // the model can look at a picture: else the user is not asked for one
    begun: bool = false, // the terminal said yes
    primary: bool = false,
    until: i64 = 0,
    n: u32 = 0, // of the question: an answer to an older one is none
    secret: [16]u8 = @splat(0), // so that the terminal can remember the user's yes for this chat
    once: [128]u8 = undefined, // the word that came with a paste
    once_n: usize = 0,
    packet: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    out: [512]u8 = undefined,

    pub fn deinit(b: *Clips) void {
        b.packet.deinit(b.gpa);
        b.data.deinit(b.gpa);
    }

    /// What came was used, or is not wanted: nothing of it stays in memory.
    pub fn clear(b: *Clips) void {
        b.state = .idle;
        b.once_n = 0;
        b.packet.clearAndFree(b.gpa);
        b.data.clearAndFree(b.gpa);
    }

    /// A byte of a packet (keys.zig).
    pub fn byte(b: *Clips, c: u8) void {
        if (b.packet.items.len <= most_packet) b.packet.append(b.gpa, c) catch {}; // (one too long is refused in `take`)
    }

    /// Ctrl+V: first what there is, which no terminal asks the user about.
    pub fn look(b: *Clips, now: i64) []const u8 {
        b.clear();
        b.pasted = false;
        b.primary = false;
        return b.asks(".", .list, now + 5_000);
    }

    fn asks(b: *Clips, mime: []const u8, for_: @FieldType(Clips, "state"), until: i64) []const u8 {
        b.n +%= 1;
        b.state = for_;
        b.begun = false;
        b.until = until;
        b.data.clearRetainingCapacity();
        var w: std.Io.Writer = .fixed(&b.out);
        w.print("{s}type=read:id=z{d}{s}", .{ start, b.n, if (b.primary) ":loc=primary" else "" }) catch unreachable;
        if (b.once_n > 0) w.print(":pw={s}:name={s}", .{ b.once[0..b.once_n], comptime of("Paste event") }) catch unreachable else {
            const hex = std.fmt.bytesToHex(b.secret, .lower);
            w.print(":pw={b64}:name={s}", .{ @as([]const u8, &hex), comptime of("Zinc") }) catch unreachable;
        }
        w.print(";{b64}\x1b\\", .{mime}) catch unreachable;
        return w.buffered();
    }

    fn of(comptime s: []const u8) []const u8 {
        comptime {
            var o: [b64.Encoder.calcSize(s.len)]u8 = undefined;
            _ = b64.Encoder.encode(&o, s);
            const c = o;
            return &c;
        }
    }

    /// The packet is whole.
    pub fn take(b: *Clips, now: i64) Got {
        defer b.packet.clearRetainingCapacity();
        const s = b.packet.items;
        if (s.len > most_packet) return if (b.state == .idle) .nothing else b.broken(unread);
        const cut = std.mem.indexOfScalar(u8, s, ';') orelse s.len;
        var m: struct { type: []const u8 = "", status: []const u8 = "", mime: []const u8 = "", id: []const u8 = "", pw: []const u8 = "", loc: []const u8 = "" } = .{};
        var it = std.mem.splitScalar(u8, s[0..cut], ':');
        while (it.next()) |x| {
            const eq = std.mem.indexOfScalar(u8, x, '=') orelse continue;
            inline for (@typeInfo(@TypeOf(m)).@"struct".field_names) |f| if (std.mem.eql(u8, x[0..eq], f)) {
                @field(m, f) = x[eq + 1 ..];
            };
        }
        if (!std.mem.eql(u8, m.type, "read")) return .nothing;
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (m.id.len == 0) { // nobody asked: a paste
            if (!b.events) return .nothing;
            if (is(m.status, "OK")) {
                const pw = m.pw;
                if (pw.len > b.once.len or std.mem.indexOfNone(u8, pw, &(std.base64.standard_alphabet_chars ++ .{'='})) != null) return .nothing;
                @memcpy(b.once[0..pw.len], pw);
                b.primary = is(m.loc, "primary");
                b.clear(); // (`m` is gone with it)
                b.once_n = pw.len;
                b.pasted = true;
                b.n +%= 1;
                b.state = .list;
                b.begun = true;
                b.until = now + 5_000;
                return .nothing;
            }
            if (b.state != .list or !b.pasted) return .nothing;
        } else {
            var ib: [16]u8 = undefined;
            if (b.state == .idle or !is(m.id, std.fmt.bufPrint(&ib, "z{d}", .{b.n}) catch unreachable)) return .nothing;
        }
        if (is(m.status, "OK")) {
            b.begun = true;
            b.until = now + 15_000;
            return .nothing;
        }
        if (is(m.status, "DATA")) {
            if (!b.begun) return .nothing;
            b.until = now + 15_000;
            const load = s[@min(cut + 1, s.len)..];
            const n = b64.Decoder.calcSizeForSlice(load) catch return b.broken(unread);
            if (b.data.items.len + n > @as(usize, if (b.state == .list) most_list else most)) return b.fail(if (b.is_text) "The text in the clipboard" ++ large else "The picture in the clipboard" ++ large);
            const at = b.data.addManyAsSlice(b.gpa, n) catch return b.fail("There is not enough memory for what is in the clipboard");
            b64.Decoder.decode(at, load) catch return b.broken(unread);
            return .nothing;
        }
        if (is(m.status, "DONE")) {
            if (b.state == .list) return b.choose(now);
            b.state = .idle;
            if (b.data.items.len == 0) return b.fail(empty);
            return if (b.is_text) .{ .text = b.data.items } else .{ .picture = b.data.items };
        }
        return b.broken(if (is(m.status, "EPERM")) "Your terminal does not let Zinc read the clipboard" else if (is(m.status, "EBUSY")) "Your terminal is busy with the clipboard: once more" else "Your terminal cannot read the clipboard");
    }

    const large = std.fmt.comptimePrint(" is too large: at most {d} MB", .{most >> 20});
    const empty = "no picture and no text in the clipboard";
    const unread = "What came from the clipboard cannot be read";

    /// Of the kinds there are the one that is wanted; then it is asked for.
    fn choose(b: *Clips, now: i64) Got {
        var pic: []const u8 = "";
        var txt: []const u8 = "";
        for (std.enums.values(picture.Kind)) |k| {
            var it = std.mem.tokenizeAny(u8, b.data.items, " \r\n\t\x00");
            while (it.next()) |x| if (pic.len == 0 and std.mem.eql(u8, x, k.mime())) {
                pic = k.mime();
            };
        }
        const plain = [_][]const u8{ "text/plain", "text/plain;charset=utf-8", "UTF8_STRING" };
        for (plain) |k| {
            var it = std.mem.tokenizeAny(u8, b.data.items, " \r\n\t\x00");
            while (it.next()) |x| if (txt.len == 0 and std.mem.eql(u8, x, k)) {
                txt = k;
            };
        }
        if (!b.sees and txt.len == 0 and pic.len > 0) return b.fail(attach.blind);
        if (!b.sees) pic = "";
        if (pic.len == 0 and txt.len == 0) return b.fail(empty);
        b.is_text = if (b.pasted) txt.len > 0 else pic.len == 0;
        // (the word of a paste asks nobody; Ctrl+V can have to wait for the user's yes)
        return .{ .send = b.asks(if (b.is_text) txt else pic, .data, now + @as(i64, if (b.pasted) 5_000 else 120_000)) };
    }

    fn fail(b: *Clips, why: []const u8) Got {
        b.clear();
        return .{ .no = why };
    }

    /// The terminal does not do what it said. A paste must work: from now on it comes the old way, as
    /// text (`events`: the caller tells the terminal).
    fn broken(b: *Clips, why: []const u8) Got {
        if (!b.pasted) return b.fail(why);
        b.events = false;
        return b.fail("The paste did not come: once more");
    }

    /// Nothing came for too long.
    pub fn late(b: *Clips, now: i64) ?[]const u8 {
        if (b.state == .idle or now < b.until) return null;
        return b.broken("Your terminal did not send the clipboard").no;
    }
};

test {
    _ = @import("far_clip_test.zig");
}
