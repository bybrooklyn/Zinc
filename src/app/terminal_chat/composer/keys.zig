//! What each key does.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const start_zig = @import("../saved_chats/start.zig");
pub const keys = @import("../typing/keys.zig");
const at_mouse = @import("../typing/at_mouse.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;

pub fn key(b: *Composer, k: keys.Key) !void {
    if (k == .tone) return b.turned(k.tone);
    if (k == .clip) {
        b.clips.sees = b.c.eng.vision();
        return b.clipped(b.clips.take(term.nowMs()));
    }
    // the terminal went from dark to light, or did so unseen while another window was in front
    if ((k == .scheme or k == .focus_in) and b.theme.bg != null) b.dock.raw("\x1b]11;?\x1b\\");
    if (k == .scheme) return;
    if (k == .focus_in or k == .focus_out) {
        b.looks = k == .focus_in;
        b.came = term.nowMs();
        return;
    }
    // a paste of the terminal's own comes packet by packet: what is typed meanwhile waits for it, Enter above all
    if (b.clips.pasted and b.clips.state != .idle) switch (k) {
        .mouse => {},
        .escape, .interrupt => try b.catchUp(false),
        else => return b.behind.append(b.c.gpa, k),
    };
    if (k != .mouse) b.bar.trouble = false; // (the user is there)
    if (k != .mouse and try at_mouse.key(b, k)) return;
    if (k == .escape and b.big != null) { // a picture stands large: Esc puts it back, before anything else takes it
        b.closeBig();
        return;
    }
    if (b.pasting()) switch (k) { // what is pasted is text, whatever bytes are in it
        .char, .enter, .newline, .newline_ctrl, .tab, .paste_end, .mouse => {},
        else => return,
    };
    const looks_on = b.pane() != null;
    if (k != .mouse) b.slide.stop();
    switch (k) {
        .mouse => |m| return b.mouse(m),
        .page_up => return b.slideTo(-b.dock.page(), false),
        .page_down => return b.slideTo(b.dock.page(), false),
        else => if (looks_on) {
            if (try b.viewKey(k)) return;
        } else if (b.dock.below() > 0 and !b.asking()) { // (a question's keys are its own)
            if (k == .escape or k == .end) return b.slideToEnd();
            b.dock.scroll(std.math.maxInt(i32)); // back to the newest, where the line is
        },
    }
    const now = term.nowMs();
    if (b.under.on != null and !b.asking()) {
        b.said_n = 0;
        if (try b.listKey(k)) {
            b.last_key = now;
            b.handed = true; // (nothing is being typed)
            return;
        }
    }
    if (b.start.at != null and !b.asking()) {
        b.said_n = 0;
        if (try b.startKey(k)) {
            b.last_key = now;
            b.handed = true;
            return;
        }
    } else if (k == .tab and b.ed.line().len == 0 and !b.ed.pasting and !b.ed.searching and !b.asking() and !b.menu.open() and b.start.enter()) {
        b.last_key = now;
        b.handed = true;
        return;
    }
    // the server may have put its memory to other use meanwhile: it is back by the end of the line
    if (!b.busy and b.last_key != 0 and now - b.last_key > 60_000) try b.push(.wake);
    defer b.last_key = now;
    if (!b.busy and (k == .char or k == .paste_begin)) if (b.c.eng == .remote) if (b.c.eng.remote.far()) |x| x.stir();
    b.said_n = 0;
    b.handed = false;
    if (b.panel) |p| if (p.state == .open) { // (answered: what comes now is for the line)
        // in the middle of a word: it is for the line, and the question waits for a pause
        if ((now < b.typing or b.ed.pasting or b.tooEarly(k, now)) and k != .interrupt and k != .escape) {
            // a key alone is an answer that was too quick: it is said, and the question is soon back
            b.slip = b.ed.line().len == 0 and (k == .char or k == .enter) and !b.ed.pasting;
            b.again = b.slip;
            b.typing = now + @as(i64, if (b.slip) 400 else 700);
            b.stood = 0;
            if (k == .enter and !b.ed.pasting) return;
        } else {
            b.handed = true;
            try p.key(k);
            if (k == .interrupt) b.stop.store(true, .release);
            if (p.state != .open) b.cond.signal(b.c.io);
            return;
        }
    };
    if (k == .escape and b.menu.waits()) { // it closes the list, also before that has its files
        b.menu.shut = true;
        return;
    }
    if (b.menu.open() and b.menu.kind != .hint and !b.ed.pasting and !b.ed.searching) switch (k) {
        .up => if (b.ed.recalled() or b.menu.atFirst()) {
            b.menu.shut = true; // off the first row, and off a recalled line: Up goes on below
        } else return b.menu.move(-1),
        .down => if (b.waiting.open != null and b.menu.atLast()) {
            b.menu.shut = true; // off the last row, while a waiting one is being changed: Down goes on below
        } else return b.menu.move(1),
        .escape => {
            if (b.menu.kind == .keys) b.ed.reset() else b.menu.shut = true;
            return b.menu.follow(b.ed.line(), b.ed.cur);
        },
        .tab, .right => if (k == .tab or (b.ed.selected() == null and b.ghost().len > 0)) { // (Right with text marked drops the mark, in the editor below)
            try b.menu.tab(&b.ed);
            try b.pictures(null);
            return b.menu.follow(b.ed.line(), b.ed.cur);
        },
        .enter => if (b.menu.kind == .keys) {
            b.ed.reset(); // ("?" is a question to the box, no message)
            return b.menu.follow(b.ed.line(), b.ed.cur);
        } else if (b.menu.marked()) {
            const run_ = try b.menu.take(&b.ed);
            if (!run_) try b.pictures(null);
            b.menu.follow(b.ed.line(), b.ed.cur);
            if (!run_) return;
        },
        else => {},
    };
    defer if (!b.ed.pasting and !b.ed.searching) {
        // (a command that Up brought back opens no list: the next Up goes on through what was sent)
        if (b.ed.recalled()) b.menu.follow("", 0) else b.menu.follow(b.ed.line(), b.ed.cur);
    };
    switch (k) {
        .interrupt => if (b.busy) b.halt() else if (b.spammed(now)) return else if (!b.ed.searching and b.waiting.undo(&b.ed)) {
            b.cond.signal(b.c.io); // (the change is left as it was, as Esc does; the line is not wiped)
        } else if (!b.ed.searching and b.takeBack()) return else {
            if (b.ed.line().len == 0 and !b.ed.searching) {
                if (now < b.quit_by) {
                    b.eof = true;
                    return b.cond.signal(b.c.io);
                }
                b.quit_by = now + 2000;
            }
            if (b.ed.searching) _ = try b.ed.apply(k) else try b.wipe();
        },
        .up, .down => {
            const free = !b.ed.searching and !b.ed.pasting and b.ed.hist_pos == null and try b.ed.atEdge(k == .up);
            if (free and try if (k == .up) b.waiting.up(&b.ed) else b.waiting.down(&b.ed)) return b.cond.signal(b.c.io);
            if (free and k == .down and try b.enterList()) return;
            _ = try b.ed.apply(k);
        },
        .escape => if (b.ed.searching) {
            _ = try b.ed.apply(k);
        } else if (b.btw != null and b.btw.?.state != .none) b.btw.?.close() else if (b.waiting.undo(&b.ed)) b.cond.signal(b.c.io) else if (b.busy) b.halt() else if (b.spammed(now)) return else if (b.takeBack()) {} else if (b.ed.line().len > 0) try b.wipe() else if (now - b.esc_at < 800) {
            b.esc_at = 0;
            try b.push(.{ .line = .{ .shown = try b.c.gpa.dupe(u8, "/rewind") } });
            b.handed = true;
        } else {
            b.esc_at = now;
            b.say("esc again: back to an earlier message");
        },
        .eof => if (b.ed.line().len == 0) { // Ctrl+D
            if (b.busy) { // it ends now, not after the step: what is done is saved, and -c goes on with it
                b.leave(.closed);
                return b.halt();
            }
            b.eof = true;
            b.cond.signal(b.c.io);
        } else {
            _ = try b.ed.apply(k);
        },
        .clear_screen => b.dock.clear(),
        .edit => if (!b.ed.searching) try b.edit(),
        .stash => if (!b.ed.searching) try b.stash(),
        .find => if (b.ed.searching or b.ed.cur < b.ed.line().len) {
            _ = try b.ed.apply(k);
        } else try b.find(),
        .background => if (b.jobs()) |s| {
            if (s.waits.load(.acquire)) s.key.store(true, .release) else _ = try b.ed.apply(.left);
        } else {
            _ = try b.ed.apply(.left);
        },
        .back_tab => if (b.c.coder) |x| {
            b.say(x.nextMode());
        },
        .expand_last => if (b.dock.scr != null) try b.openNear() else {
            try b.push(.expand);
            b.handed = true;
        },
        .think_view => b.c.disp.show_thinking = !b.c.disp.show_thinking,
        .paste => if (!b.ed.searching) try b.clip(),
        .look => try at_mouse.byKey(b),
        .backspace => {
            const n = if (b.ed.searching or b.ed.selected() != null) null else b.c.attached.wordBefore(b.ed.line()[0..b.ed.cur]); // (marked text goes whole, by the editor)
            if (n) |len| try b.ed.put(b.ed.cur - len, "") else _ = try b.ed.apply(k);
        },
        .paste_end => {
            if (b.ed.pasting and !b.ed.searching) try b.pictures(b.ed.paste_at); // before a long one is folded
            _ = try b.ed.apply(k);
        },
        else => switch (try b.ed.apply(k)) {
            .submit => if (try b.submit()) b.unstash(),
            else => if (k == .char and k.char.b[0] == ' ' and !b.ed.pasting and !b.ed.searching) try b.pictures(null),
        },
    }
}

/// A key while a subagent or a job shows. False: it is for the chat, which shows again.
pub fn viewKey(b: *Composer, k: keys.Key) !bool {
    const d = &b.dock;
    b.last_key = term.nowMs();
    b.said_n = 0;
    b.handed = true; // (nothing is being typed)
    switch (k) {
        .escape => b.closeView(), // back to its row in the list
        .left, .right => {
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            const all = try b.listed(ar.allocator(), true);
            const i = for (all, 0..) |x, n| {
                if (std.meta.eql(x.key, b.view.?.key)) break n;
            } else return true;
            const to = if (k == .right) (i + 1) % all.len else (i + all.len - 1) % all.len;
            if (to == i) return true;
            b.under.go(all, to);
            try b.openView(all[to].key);
        },
        .up => b.slideTo(-3, false),
        .down => b.slideTo(3, false),
        .home => b.slideTo(-@as(isize, @intCast(d.scrTotal())), false),
        .end => b.slideToEnd(),
        .expand_last => try b.openNear(),
        .clear_screen => d.clear(),
        .interrupt => if (b.busy) b.halt() else b.closeView(),
        .paste_begin => { // all of it is for the line
            b.closeView();
            b.under.on = null;
            return false;
        },
        else => {},
    }
    return true;
}

/// Down from the last row of the line. False: there is no list.
pub fn enterList(b: *Composer) !bool {
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    var all = try b.listed(ar.allocator(), b.under.all);
    if (all.len == 0) { // (nothing goes on: those that are over)
        b.under.all = true;
        all = try b.listed(ar.allocator(), true);
    }
    if (all.len == 0) return false;
    b.under.go(all, 0);
    b.handed = true;
    return true;
}

/// /subagents: all of this chat, also while they work.
pub fn allOfThem(b: *Composer) !void {
    b.under.all = true;
    if (!try b.enterList()) b.say("no subagents or jobs in this chat yet");
}

/// A key while the user is in the list. False: it is for the line, and the list is left.
pub fn listKey(b: *Composer, k: keys.Key) !bool {
    switch (k) {
        .up, .down => {
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            var all = try b.listed(ar.allocator(), b.under.all);
            if (k == .down and !b.under.all and b.under.at + 1 >= all.len) { // on from the last one: those that are over
                b.under.all = true;
                all = try b.listed(ar.allocator(), true);
            }
            if (!b.under.move(all, k == .up)) b.under.on = null;
            return true;
        },
        .escape => {
            b.under.on = null;
            return true;
        },
        .enter => {
            try b.openView(b.under.on.?);
            return true;
        },
        .clear_screen => {
            b.dock.clear();
            return true;
        },
        else => {
            b.under.on = null;
            return false;
        },
    }
}

/// A key while the user is in the start's list. False: it is for the line.
pub fn startKey(b: *Composer, k: keys.Key) !bool {
    switch (k) {
        .up, .down => b.start.move(k == .up),
        .tab, .escape => b.start.at = null,
        .enter => try b.goOn(b.start.at.?),
        .mouse, .clear_screen => return false,
        else => {
            b.start.at = null;
            return false;
        },
    }
    return true;
}

/// The chat in that row goes on: here, or where it is from.
pub fn goOn(b: *Composer, i: usize) !void {
    const r = &b.start.rows[i];
    const gpa = b.c.gpa;
    if (r.folder.len > 0 and b.c.eng == .remote) if (start_zig.Then.of(r)) |t| {
        if (b.ed.line().len > 0) return b.say("first send or empty the line");
        start_zig.then = t;
        b.eof = true;
        return b.cond.signal(b.c.io);
    };
    if (r.id.len == 0) return b.say("start zinc in that folder");
    try b.push(.{ .line = .{ .shown = try std.mem.concat(gpa, u8, &.{ "/resume ", if (r.folder.len > 0) r.id else r.put }) } });
}
