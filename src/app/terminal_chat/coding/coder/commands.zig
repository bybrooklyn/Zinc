//! Commands in the project: run, waited for, put into the background.
const std = @import("std");
pub const Result = @import("../../../../agent_tools/tool.zig").Result;
const tool = @import("../../../../agent_tools/tool.zig");
const shell_zig = @import("../../../../agent_tools/shell/shell.zig");
const screen_zig = @import("../../../../agent_tools/web/screen.zig");
const untail = @import("../../../../agent_tools/shell/untail.zig");
pub const Job = @import("../../../../agent_tools/shell/jobs.zig").Job;
pub const Sink = @import("../../turn.zig").Sink;
const ground_zig = @import("../../permissions/ground.zig");
const dots_zig = @import("../../permissions/dots.zig");
const new_dirs = @import("../../permissions/new_dirs.zig");
const sudo_zig = @import("../../permissions/sudo.zig");
pub const quiet = @import("../../permissions/quiet.zig");
const scratch = @import("../../permissions/scratch.zig");
const rules = @import("../../permissions/rules.zig");
const npm = @import("../../permissions/rules_npm.zig");
pub const hot = @import("../../permissions/hot.zig");
const NpmBox = @import("../../permissions/npm_box.zig").Box;
const places = @import("../../permissions/places.zig");
const exit_line = @import("../../screen/exit_line.zig");
const settings = @import("../../../../agent_tools/permissions/settings.zig");
const plainly = @import("../../permissions/plainly.zig");
const github = @import("../../permissions/github.zig");
const pr_wish = @import("../../permissions/pr_wish.zig");
const allowed = @import("../../permissions/allowed.zig");
const undo_watch = @import("../../../../agent_tools/undo/undo_watch.zig");
const apart = @import("../../subagents/apart.zig");
const does = @import("../../subagents/does.zig");
pub const Stay = @import("../../../../agent_tools/undo/undo.zig").Stay;
const takeback = @import("../../saved_chats/takeback.zig");
const coder = @import("../coder.zig");
pub const Allocator = coder.Allocator;
const win = coder.win;
const broken_in = coder.broken_in;
const nobody = coder.nobody;
const Coder = coder.Coder;
const ended = coder.ended;
const headline = coder.headline;
const went = coder.went;
const ending = coder.ending;
pub const bad = coder.bad;
pub const count = coder.count;
const Looks = Coder.Looks;
const Gate = Coder.Gate;

/// A command, and after it what it brought (new_dirs.zig).
pub fn shell(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) anyerror!Result {
    if (c.bare() or c.planning) return c.shellAgain(a, o, sink);
    const earlier = try new_dirs.before(c, a, sink);
    var r = try c.shellAgain(a, o, sink);
    const new = try new_dirs.after(c, a, tool.str(o, "command") orelse "", sink);
    if (earlier.len + new.len > 0) r.text = try std.mem.concat(a, u8, &.{ r.text, earlier, new });
    return r;
}

pub fn shellAgain(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) anyerror!Result {
    c.quiet.failed = false;
    const r = try c.shellOnce(a, o, sink);
    if (!c.quiet.failed) return r;
    c.quiet.failed = false; // (one that waited for its turn is in here twice, and the outer one asks again)
    // it failed for want of what it only has as the user, and changed nothing: once more, as the user
    var q = try o.clone(a);
    try q.put(a, "outside", .{ .bool = true });
    c.quiet.second = true;
    defer c.quiet.second = false;
    const n = try c.shellOnce(a, q, sink);
    return if (std.mem.eql(u8, n.summary, "Not run")) .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ r.text, "\n[", n.text, "]" }), .summary = r.summary, .preview = r.preview } else n;
}

pub fn shellOnce(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
    const cache = c.cache orelse return bad(a, "run_command", "there are no commands on this system");
    _ = c.behind.settle(c.jobs);
    const typed = std.mem.trim(u8, tool.str(o, "command") orelse "", " \t\r\n");
    if (typed.len == 0) return bad(a, "run_command", "command is missing");
    const cmd = if (win) typed else try ground_zig.straight(a, typed, c.home);
    const bare_ = c.bare();
    const asked_out = tool.yes(o, "outside");
    const screen = c.screenOf(a, o) catch return bad(a, "run_command", "keys has too many words");
    if (screen != null and (asked_out or tool.yes(o, "background"))) return bad(a, "run_command", "screen works in a command that you wait for, inside the sandbox: leave out outside and background");
    // `sudo`: whether this kind of call can have it, and what stands in the command
    if (c.sudo.broken()) c.sudo.end();
    var root: sudo_zig.Seen = .{ .a = a, .on = c.sudo.on != null, .web = c.web };
    const rooted = (root.on or c.sudo.lend != null) and !c.planning and !c.helper and !c.by_plugin and !tool.yes(o, "background") and sink.approve != null and !c.forProgram();
    c.root = if (rooted) &root else null;
    defer c.root = null;
    const all: []const []const rules.Word = if (win) &.{} else try rules.commands(a, &c.where(false), cmd);
    // (a page fetched by this very command counts already)
    for (all) |w| if (rules.in("curl wget aria2c gh http https", rules.name(w[0])) or (std.mem.eql(u8, rules.name(w[0]), "git") and w.len > 1 and rules.in("clone pull fetch submodule", w[1].text))) {
        root.web = true;
    };
    for (all) |w| if (std.mem.eql(u8, rules.name(w[0]), "sudo")) {
        root.any = true;
        if (rooted) break;
        if (sink.approve == null) if (sink.denied) |f| try f(sink.ctx, try plainly.of(a, headline(cmd, c.project.root)), "It would run as root, and nobody is here to allow that.");
        const why: []const u8 = if (sink.approve == null) nobody else if (c.planning) "Plan mode is on: nothing runs as root now. Put this into the plan." else if (c.helper) "A subagent has no sudo. Say in your answer what has to run as root." else if (c.by_plugin) "A plugin's tool has no sudo." else if (tool.yes(o, "background")) "sudo works only in a command that you wait for: leave out background." else sudo_zig.nowhere ++ " Say what the user has to run.";
        return .{ .ok = false, .text = why, .summary = try std.mem.concat(a, u8, &.{ "Not run, it has no sudo: ", headline(cmd, c.project.root) }) };
    };
    // with /sudo off it is asked about, and gets sudo for itself alone
    const once_root = rooted and root.any and !root.on;
    const into = if (c.ground != null) (try rules.outside(a, &c.where(false), cmd)).into else "";
    // on a ground the sandbox shows only what a command names: one that just reads runs outside, where that needs no question
    // (and one that writes only dot files which the user said yes to: in there it would write into a home of its own)
    var dots: dots_zig.Seen = .{ .a = a, .dots = if (c.ground) |g| &g.dots else &.{}, .home = c.home, .web = c.web };
    var out_at = c.where(false);
    if (c.ground) |g| if (!c.planning and places.within(c.home, g.root)) { // (else there is no account for them)
        out_at.dots = &dots;
    };
    var free = false;
    var known = false; // all that it does is writing those
    if (c.ground) |g| if (!c.planning and sink.approve != null) {
        var x = try rules.outside(a, &out_at, cmd);
        if (dots.wants.items.len > 0 and c.mode != .manual) {
            if (try g.askDots(c, a, dots.wants.items, sink)) |no| return no;
            dots.writes = .empty;
            dots.wants = .empty;
            x = try rules.outside(a, &out_at, cmd);
        }
        known = x.v == .run and dots.writes.items.len > 0;
        // (in a project below the home too, when it looks at the home: in there the dot files that it
        // just wrote are not to be seen, and it wrote them again)
        free = !asked_out and x.v == .run and (bare_ or known or x.home);
    };
    // one that writes into the home goes the way of `outside`: in the sandbox ~ is another folder, and
    // it would say "done" with nothing done
    const lifted = into.len > 0 and !asked_out and !free;
    var outside = asked_out or free or lifted or (rooted and root.any);
    if (!free and !(rooted and root.any)) outside = try quiet.goes(c, a, cmd, asked_out, outside, sink);
    // No other subagent's command may change the project from here on, also while the user is asked about this
    // one: /undo could not tell else whose is what, and one in the sandbox could lay a link in the way of what
    // runs outside. Had it to wait, it is looked at anew.
    const p = c.project;
    const takes = sink.apart != null and (outside or !(c.planning or bare_ or (try rules.outside(a, &c.where(true), cmd)).v == .run));
    if (takes) switch (apart.turn(c, sink)) {
        .at_once => p.writing = true,
        .waited => return c.shell(a, o, sink),
        .no => return broken_in,
    };
    defer if (takes) {
        p.writing = false;
    };
    // what still runs in the sandbox can put a link or a repository in the place of what is looked
    // at here before it is read: in there it leads nowhere, and what only reads finds the same
    if (outside and !win and (if (c.jobs) |s| s.running() > 0 else false)) {
        const x = try rules.outside(a, &c.where(false), cmd);
        if (x.v == .run and x.mine) {
            if (x.far or root.any) return .{ .ok = false, .text = "A job is still running in the project, so nothing that reads its files runs with outside now together with something else. Give the part that reads files as a command of its own.", .summary = "Not run: a job still works in the project" };
            outside = false;
        }
    }
    if (win and bare_ and !outside) return bad(a, "run_command", "in no project a command runs with outside only: set it, or begin with a cd to the project");
    const line = try plainly.of(a, headline(cmd, c.project.root));
    const first = if (c.ground != null) try std.mem.replaceOwned(u8, a, line, c.home, "~") else line;
    if (outside and sink.approve == null) {
        if (sink.denied) |f| {
            const v = (try rules.outside(a, &c.where(false), cmd)).v;
            try f(sink.ctx, first, if (v == .ask) v.ask else "It would run as you, and nobody is here to allow that.");
        }
        return .{ .ok = false, .text = nobody, .summary = "Not run" };
    }
    const program = c.forProgram();
    if (program and sink.approve == null) if (npm.gives(try rules.commands(a, &c.where(true), cmd))) |why| {
        if (sink.denied) |f| try f(sink.ctx, first, why);
        return .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ why, " ", nobody }), .summary = "Not run" };
    };
    const alone = if (c.jobs) |s| s.running() == 0 else true; // what runs beside it could change the project under it
    const installs = program and !outside and alone and try npm.installs(a, cmd);
    const look = c.planning;
    if (look and outside) {
        const out = c.where(false);
        const v = (try rules.outside(a, &out, cmd)).v;
        if (v != .run) return .{ .ok = false, .text = "Plan mode is on: with outside only commands that just read run now. Put this one into the plan.", .summary = try std.mem.concat(a, u8, &.{ "Did not run while planning: ", first }) };
    }
    // (in the sandbox the project is read-only then: nothing to ask about)
    const wished = if (look or !outside or screen != null or tool.yes(o, "background") or c.yolo) null else try c.coveredByWish(a, cmd, first, sink); // (/yolo needs no wish read, and no judge for it)
    const q = if (look or wished != null) null else try c.weigh(a, cmd, outside, first, sink, if (outside) &out_at else null);
    if (root.never.len > 0 or (once_root and q == null)) return .{ .ok = false, .text = if (root.never.len > 0) root.never else nobody, .summary = try std.mem.concat(a, u8, &.{ "Not run: ", first }) };
    if (q) |x| {
        if (sink.approve == null) {
            if (sink.denied) |f| try f(sink.ctx, first, if (x.why.len > 0) x.why else "Zinc is set to Manual: it asks before each command.");
            return .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ x.why, if (x.why.len > 0) " " else "", nobody }), .summary = "Not run" };
        }
        // all of it, however long, with the question; letters that do not show are written out, and then no word is bold
        const shown = try plainly.of(a, cmd);
        if (sink.diff) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (root.any) "As root:\n" else if (outside) "With your logins:\n" else "Run ", shown }), "");
        // ("it is for this command alone" says less than what a later sudo in it does)
        const plain = std.mem.startsWith(u8, x.why, sudo_zig.alone) or std.mem.startsWith(u8, x.why, sudo_zig.later);
        const reason = if (root.any and plain and root.why.len > 0) root.why else x.why;
        const auto = quiet.on(c, sink) and !root.any;
        var hot_at = if (auto and outside) quiet.look(c, c.where(false)) else c.where(!outside);
        hot_at.auto = auto;
        var other = root; // (it asks about other commands: what those have in them is not this one's)
        if (hot_at.sudo != null) hot_at.sudo = &other;
        const h: hot.Hot = if (x.why.len > 0 and shown.ptr == cmd.ptr) try hot.find(a, &hot_at, cmd, outside) else .{};
        const kind = if (x.each) "" else if (quiet.whole(h.title)) h.title else if (x.keys.len == 1) x.keys[0] else ""; // what a yes is for
        const agreed = auto and kind.len > 0 and kind.ptr == h.title.ptr and c.quiet.holds(kind, c.web);
        const no_again = "The user said no to this command. Ask what they want instead, or do it another way.";
        if (auto and kind.len > 0 and c.quiet.refused(kind)) return .{ .ok = false, .text = no_again, .summary = "Not run" };
        const more = if (auto and outside and !agreed and kind.len > 0) try quiet.alike(c, a, h.title, if (h.title.len == 0) kind else "") else &.{};
        const title = if (auto and (more.len > 0 or h.title.len == 0)) try quiet.many(a, h.title, if (h.title.len == 0) kind else "", more.len + 1) else h.title;
        const gh: github.Note = if (!agreed) try github.note(a, &hot_at, try std.mem.concat(a, []const u8, &.{ &.{cmd}, more })) else .{};
        const every = if (more.len > 0) try plainly.of(a, try std.mem.join(a, "\n", try std.mem.concat(a, []const u8, &.{ &.{cmd}, more }))) else shown;
        // what a yes also covers in this chat, said plainly (quiet.coversNote): nothing where the next file asks again
        const also = if (auto and !root.any) blk: {
            var vat = quiet.look(c, c.where(false));
            break :blk try quiet.coversNote(a, &vat, cmd);
        } else "";
        const then = if (once_root and also.len > 0) try std.mem.concat(a, u8, &.{ "sudo asks for your password then. ", also }) else if (once_root) "sudo asks for your password then" else also;
        switch (if (agreed) .yes else try c.question(a, "run_command", .{
            .ask = if (root.any) "Run this as root?" else title,
            .why = try gh.after(a, if (h.why.len > 0) try std.mem.concat(a, u8, &.{ h.why, " ", x.why }) else reason),
            .yes = if (root.any) "Yes" else "",
            .no = if (root.any) "No" else "",
            .then = then,
            .always = try std.mem.join(a, ", ", x.keys),
            .logins = outside and !root.any,
            .cmd = if (gh.files.len > 0) try std.mem.concat(a, u8, &.{ every, try plainly.of(a, gh.files) }) else every,
            .hot = h.words,
        }, sink)) {
            .yes => if (auto) {
                try c.quiet.agree(c.project.gpa, kind, c.web);
                var vat = quiet.look(c, c.where(false));
                try c.quiet.remember(c.project.gpa, a, &vat, cmd, c.web);
            },
            .always => {
                if (auto) {
                    var vat = quiet.look(c, c.where(false));
                    try c.quiet.remember(c.project.gpa, a, &vat, cmd, c.web);
                }
                for (x.keys) |k| {
                    if (auto) try c.quiet.agree(c.project.gpa, k, c.web);
                    if (c.allow_file.len > 0) allowed.add(a, c.project.io, c.allow_file, c.project.root, .{ .text = k, .outside = outside }) catch |e| if (e == error.Damaged) try c.folders.tell(c.project.gpa, "{s}", .{allowed.damaged_text});
                }
            },
            .no => |w| {
                c.wish = .{};
                if (more.len > 0) c.quiet.refuse(kind, more.len);
                return .{ .ok = false, .text = w orelse no_again, .summary = "Not run" };
            },
        }
    }
    if (once_root) {
        const no = try c.sudo.begin(c.project.gpa, c.project.io, .command);
        if (no.len > 0) return .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ "The user said yes, but it did not run. ", no, " Ask what they want instead." }), .summary = try std.mem.concat(a, u8, &.{ "Not run. ", no }) };
    }
    defer if (once_root) c.sudo.end();
    const doing = if (root.any) "Run as root: " else "Run ";
    if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ doing, first }));
    var gate: Gate = .{ .c = c, .a = a, .cmd = cmd, .doing = try std.mem.concat(a, u8, &.{ doing, first }), .sink = sink, .installs = installs };
    const at = c.where(!outside);
    const writes_dots = outside and c.ground != null and dots.writes.items.len + dots.wants.items.len + dots.others.items.len > 0;
    if (dots.others.items.len > 0 and quiet.on(c, sink)) known = known or (try rules.outside(a, &quiet.look(c, out_at), cmd)).v == .run;
    const reads = look or (bare_ and !outside) or (!writes_dots and !root.any and (try rules.outside(a, &at, cmd)).v == .run); // then nothing can come of it
    if (!reads and !bare_ and !outside) if (c.ground) |g| if (try g.may(c, a, sink)) |no| return no;
    // what it names of the user's elsewhere it can read in there (in auto mode, what it may read there)
    var shown_at = c.where(false);
    if (quiet.on(c, sink)) shown_at = quiet.look(c, shown_at);
    const shown: []const []const u8 = if (outside or c.fenced) &.{} else if (bare_) try c.ground.?.shows(c, a, cmd) else try rules.elsewhere(a, &shown_at, cmd);
    for (shown) |x| c.private = c.private or places.within(x, c.home);
    if (c.ground) |g| try g.names_(c, a, cmd);
    var stays: std.ArrayList(Stay) = .empty;
    // (in Manual the user has just said yes to the command itself)
    const dotted: ?dots_zig.Watch = if (writes_dots) try .begin(&c.ground.?.house(c).undo, a, try std.mem.concat(a, []const u8, &.{ dots.writes.items, dots.wants.items, dots.others.items })) else null;
    var looks: Looks = .{ .sink = sink, .t0 = @import("../../screen/term.zig").nowMs() };
    const watch = if (reads or bare_) null else undo_watch.beginUntil(&c.project.undo, .{ .ctx = &looks, .f = Looks.stop }) catch |e| blk: {
        if (e == error.OutOfMemory) return e;
        try stays.append(a, .{ .not_kept = .disk });
        break :blk null;
    };
    if (watch != null and sink.stop(sink.ctx)) {
        undo_watch.drop(watch.?);
        return broken_in;
    }
    // (what others edit meanwhile stands in the account already)
    if (sink.apart != null) if (watch) |w| {
        w.since = p.undo.steps.items.len;
    };
    if (looks.told) if (sink.tool_start) |f| try f(sink.ctx, gate.doing);
    // its own `| tail -20` hides what failed: all of it is kept beside the pipe
    const cut = if (win or outside or c.tmp == null) null else try untail.of(a, cmd, try std.fmt.allocPrint(a, "all-{d}.txt", .{shell_zig.spills.fetchAdd(1, .monotonic) + 1}));
    // (approved to run outside by what it is: a screen is made only inside)
    if (screen != null and outside) return bad(a, "run_command", "this command runs outside the sandbox, where there is no screen");
    const asked = tool.yes(o, "background");
    // (whoever sits there waits no longer: after this it goes on in the background)
    const limit_s = c.limit(@min(count(o, "timeout", c.waits_s), if (c.jobs != null and c.tmp != null) c.waits_s else 1800));
    const peek = sink.peek orelse &c.peek;
    var opts: shell_zig.Options = .{
        .root = c.stands(),
        .ground = bare_,
        .command = try pinned(a, wished, try c.withTmp(a, if (cut) |x| x.command else cmd, outside)),
        .cut = cut,
        .outside = outside,
        .path = if (outside) try @import("../../permissions/own_path.zig").of(a, &c.where(false), cmd, reads or known or (root.any and q == null)) else null,
        .look = look,
        .cache = cache,
        .tmp = c.tmp,
        .ro = try c.skills.dirs(a),
        .named = shown,
        .fixed = if (c.hooks) |h| try h.scripts(a) else &.{},
        .net = if (try c.opens(a, cmd, sink)) .open else if ((c.web or c.private) and !(q != null and c.mode == .manual)) .ask else .open,
        .may = Gate.may,
        .may_ctx = &gate,
        .out = if (settings.errors()) .errors else .usual,
        .terse = settings.terse() or github.isLog(cmd),
        .timeout_s = limit_s,
        .stop = sink.stop,
        .stop_ctx = sink.ctx,
        .held = c.held,
        .peek = peek,
        .peek_n = peek.begin(),
        .screen = screen,
        // (one meant to stay is left alone)
        .stall = if (settings.stall() and !asked and !outside and screen == null) .{ .hint = if (settings.screen()) ": run it with screen and keys" else "" } else null,
    };
    // the way to sudo, for this command and what it starts. It is waited for: its questions come
    // here, and a package manager is not cut off after two minutes
    const rooting = rooted and outside and c.sudo.on != null;
    const run_: ?*sudo_zig.Run = if (rooting) blk: {
        var decided: std.ArrayList([]const []const u8) = .empty; // what has been, by now
        root.known = &decided;
        _ = try rules.outside(a, &c.where(false), cmd);
        c.root = null;
        const x = sudo_zig.Run.open(&c.sudo, c, a, sink, &root, decided.items) catch |e| return bad(a, "run_command", @errorName(e));
        opts.aid = x.aid() catch |e| {
            _ = x.close() catch "";
            return e;
        };
        opts.timeout_s = @max(limit_s, c.limit(if (root.any) 1800 else 600));
        break :blk x;
    } else null;
    var after_root: []const u8 = "";
    defer if (run_) |x| if (opts.aid != null) {
        _ = x.close() catch "";
    };
    const box: ?NpmBox = if (installs) NpmBox.into(a, c.project.io, &opts, c.tmp orelse cache) catch |e| return bad(a, "run_command", @errorName(e)) else null;
    defer if (box) |*b| b.drop();
    if (installs) opts.timeout_s = @max(limit_s, c.limit(600)); // it does not go on in the background
    const began = std.Io.Clock.real.now(c.project.io).nanoseconds;
    var late = false;
    const job_name = try does.name(a, cmd); // short, everywhere the job is named; the command itself is in `opts`
    const ran = if (if (installs or rooting or screen != null) null else c.jobs) |s| blk: {
        const j = s.start(job_name, opts) catch |e| break :blk @as(anyerror!shell_zig.Out, e);
        // (one meant for the background still gets a moment: most mistakes show at once)
        apart.wait(sink, true);
        const over = s.wait(j, .{ .limit_s = if (asked) 2 else limit_s, .stop = sink.stop, .ctx = sink.ctx, .leave = &s.key }) catch true;
        apart.wait(sink, false);
        if (!over) {
            if (!reads) {
                const at_end = stays.items.len;
                if (watch == null or c.forProgram()) try stays.append(a, .{ .not_kept = .later });
                if (watch) |w| undo_watch.end(&c.project.undo, w, stays.items) catch |e| if (e == error.OutOfMemory) return e;
                if (watch != null and stays.items.len == at_end and !try c.behind.add(c.project.gpa, &c.project.undo, j.id)) try c.project.undo.add(.{ .stays = &.{.{ .not_kept = .later }} });
            }
            c.web = c.web or try rules.foreign(a, cmd, outside);
            return c.goesOn(a, j, asked);
        }
        defer j.drop();
        late = j.late;
        var r = j.got catch |e| break :blk @as(anyerror!shell_zig.Out, e);
        r.text = try a.dupe(u8, r.text);
        break :blk @as(anyerror!shell_zig.Out, r);
    } else blk: {
        apart.wait(sink, true);
        defer apart.wait(sink, false);
        break :blk shell_zig.run(a, p.io, opts);
    };
    if (run_) |x| {
        opts.aid = null;
        after_root = try x.close();
    }
    const own = c.project.undo.steps.items.len; // (what came while it ran is another subagent's)
    if (!reads) {
        if (ran) |r| (if (!known) try takeback.elsewhere(a, cmd, outside, r, &stays)) else |_| {}
        if (dotted) |d| try d.end(&c.ground.?.house(c).undo, a);
        // (Esc does not end this one: what was stopped may be what /undo is wanted for)
        looks = .{ .sink = sink, .t0 = @import("../../screen/term.zig").nowMs(), .after = true };
        if (watch) |w| undo_watch.endUntil(&c.project.undo, w, stays.items, .{ .ctx = &looks, .f = Looks.stop }) catch |e| {
            if (e == error.OutOfMemory) return e;
            try c.project.undo.add(.{ .stays = &.{.{ .not_kept = .disk }} });
        } else try c.project.undo.add(.{ .stays = stays.items });
    }
    var r = ran catch |e| return bad(a, "run_command", shell_zig.inWords(e));
    if (c.tmp) |t| r.text = try scratch.here(a, r.text, t);
    const no_hit = r.end == .exited and try exit_line.noHit(a, cmd, r.code);
    const good = r.end == .exited and (r.code == 0 or no_hit);
    // one pull request: made, or there already
    if (wished) |x| if (x.creates and (good or std.mem.indexOf(u8, r.text, "/pull/") != null)) {
        c.wish = .{};
    };
    const end = switch (r.end) {
        .exited => try std.fmt.allocPrint(a, "exit {d}", .{r.code}),
        .timeout => try std.fmt.allocPrint(a, "stopped after {d} s: time ran out", .{r.ms / 1000}),
        .stopped => if (late) try std.fmt.allocPrint(a, "stopped after {d} s: time ran out", .{r.ms / 1000}) else if (r.code == 126) "stopped" else "stopped by the user",
    };
    const astray = if (outside or look or (bare_ and r.code != 0)) "" else try @import("../../permissions/own_home.zig").tell(a, c.project.io, cmd, cache, c.home, shown, began);
    // (a note only where it failed for that: beside a result that is right it is taken for a fault in it)
    const veil = if (outside or win or c.fenced or good or !quiet.missed(r.text)) "" else try ground_zig.veil(a, &c.where(false), cmd);
    if (!outside and screen == null and quiet.on(c, sink)) {
        c.quiet.note(cmd);
        const changed = for (c.project.undo.steps.items[own..]) |s| {
            if (s.changes.len + s.stays.len > 0) break true;
        } else false; // (then a second go could do something twice: a commit, a file)
        c.quiet.failed = !changed and !gate.shut and r.end == .exited and r.ms < 120_000 and (astray.len > 0 or (!good and try quiet.wants(a, r.text, cmd, veil.len > 0)));
    }
    if (sink.ran) |f| if (!c.quiet.failed) try f(sink.ctx, first, end, if (r.end == .exited) r.code else null);
    const lost = try @import("../missing.zig").tell(a, &c.project.undo, c.tmp, own);
    try c.project.printed(r.text);
    if (!outside and r.end == .exited) c.checks.saw(cmd, r.ms);
    if (outside or r.connected) c.web = c.web or try rules.foreign(a, cmd, outside);
    const hub = github.told(all, r.text, !good, outside);
    return .{
        .ok = good,
        .text = try std.fmt.allocPrint(a, "{s}{s}{s}[{s}]{s}{s}{s}{s}{s}{s}{s}", .{ hub.head, r.text, if (r.text.len == 0 or r.text[r.text.len - 1] == '\n') "" else "\n", if (r.end == .exited) try exit_line.silent(a, end, r.text, no_hit) else end, if (look and r.code != 0 and std.ascii.findIgnoreCase(r.text, "read-only file system") != null) "\n[Plan mode is on: the project is read-only.]" else "", if (gate.shut) npm.hint else if (installs and r.code == 0) npm.left_out else if (bare_ and !outside and r.code != 0 and veil.len == 0) ground_zig.hint else "", astray, veil, lost.model, after_root, hub.tail }),
        .summary = try std.mem.concat(a, u8, &.{ "Ran ", first }),
        .preview = try std.mem.concat(a, u8, &.{ try ending(a, try went(a, r.text, end, good), r.text, 4), if (lost.user.len > 0) "\n" else "", lost.user }),
    };
}

/// A command under --whole-machine: as the user, in any folder, and with no way back by /undo.
pub fn anywhere(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
    const cache = c.cache orelse return bad(a, "run_command", "there are no commands on this system");
    const cmd = std.mem.trim(u8, tool.str(o, "command") orelse "", " \t\r\n");
    if (cmd.len == 0) return bad(a, "run_command", "command is missing");
    const first = try plainly.of(a, std.mem.sliceTo(cmd, '\n'));
    if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Run ", first }));
    const asked = tool.yes(o, "background");
    const limit_s = c.limit(@min(count(o, "timeout", c.waits_s), if (c.jobs != null and c.tmp != null) c.waits_s else 1800)); // past that it goes on in the background, as in a project
    const peek = sink.peek orelse &c.peek;
    const opts: shell_zig.Options = .{ .root = c.project.root, .command = cmd, .outside = true, .leave = true, .cache = cache, .tmp = c.tmp, .net = .open, .timeout_s = limit_s, .stop = sink.stop, .stop_ctx = sink.ctx, .peek = peek, .peek_n = peek.begin() };
    apart.wait(sink, true);
    defer apart.wait(sink, false);
    const r = if (c.jobs) |s| blk: {
        const j = s.start(try does.name(a, cmd), opts) catch |e| return bad(a, "run_command", shell_zig.inWords(e));
        if (!(s.wait(j, .{ .limit_s = if (asked) 2 else limit_s, .stop = sink.stop, .ctx = sink.ctx, .leave = &s.key }) catch true)) {
            // (still running on this machine: /undo is told what it may have done)
            var stays: std.ArrayList(Stay) = .empty;
            try takeback.elsewhere(a, cmd, true, .{ .text = "", .code = 0, .end = .exited, .ms = 0 }, &stays);
            if (stays.items.len == 0) try stays.append(a, .{ .outside = first });
            try c.project.undo.add(.{ .stays = stays.items });
            return c.goesOn(a, j, asked);
        }
        defer j.drop();
        var r = j.got catch |e| return bad(a, "run_command", shell_zig.inWords(e));
        r.text = try a.dupe(u8, r.text);
        break :blk r;
    } else shell_zig.run(a, c.project.io, opts) catch |e| return bad(a, "run_command", shell_zig.inWords(e));
    { // (no watch here: what it did beyond the project, /undo is told plainly)
        var stays: std.ArrayList(Stay) = .empty;
        try takeback.elsewhere(a, cmd, true, r, &stays);
        if (stays.items.len > 0) try c.project.undo.add(.{ .stays = stays.items });
    }
    const good = r.end == .exited and (r.code == 0 or try exit_line.noHit(a, cmd, r.code));
    const end = switch (r.end) {
        .exited => try std.fmt.allocPrint(a, "exit {d}", .{r.code}),
        .timeout => try std.fmt.allocPrint(a, "stopped after {d} s: time ran out", .{r.ms / 1000}),
        .stopped => "stopped by the user",
    };
    if (sink.ran) |f| try f(sink.ctx, first, end, if (r.end == .exited) r.code else null);
    try c.project.printed(r.text);
    c.web = true; // (nobody looked at where it goes)
    return .{
        .ok = good,
        .text = try std.fmt.allocPrint(a, "{s}{s}[{s}]", .{ r.text, if (r.text.len == 0 or r.text[r.text.len - 1] == '\n') "" else "\n", if (r.end == .exited) try exit_line.silent(a, end, r.text, good and r.code != 0) else end }),
        .summary = try std.mem.concat(a, u8, &.{ "Ran ", first }),
        .preview = try ending(a, try went(a, r.text, end, good), r.text, 4),
    };
}

/// What `screen` and `keys` ask for; null: an ordinary command.
pub fn screenOf(_: *const Coder, a: Allocator, o: std.json.ObjectMap) !?screen_zig.Run {
    if (!settings.screen()) return null;
    const size: ?[]const u8 = tool.str(o, "screen") orelse if (tool.yes(o, "screen")) "" else null;
    const keys = tool.str(o, "keys") orelse "";
    if (keys.len == 0 and (size == null or std.mem.eql(u8, size.?, "false"))) return null;
    return try screen_zig.parse(a, size orelse "", keys);
}

/// Null: the user's wish for a pull request does not cover `cmd`, and it is weighed as usual.
pub fn coveredByWish(c: *Coder, a: Allocator, cmd: []const u8, first: []const u8, sink: Sink) !?pr_wish.Cover {
    const x = c.chat orelse return null;
    if (!c.user or c.helper or c.by_plugin or c.bare() or !quiet.on(c, sink) or (c.web and c.private)) return null;
    if (!try c.wish.stands(a, x.convo.msgs.items, x.pasted)) return null;
    const got = try pr_wish.covers(a, &c.where(false), cmd) orelse return null;
    if (c.web and (try @import("../../../../agent_tools/git/gitbox.zig").plan(a, c.project.io, c.project.root, &.{})).hooks_inside) return null;
    // (words that pr_words cannot read: the judge may, and can only say no)
    if (c.wish.later and (try c.judged(a, cmd, null, first, sink)).told) return null;
    return got;
}

/// gh is told the repository: it would else take a fork's parent.
fn pinned(a: Allocator, wished: ?pr_wish.Cover, cmd: []const u8) ![]const u8 {
    return if (wished) |x| std.fmt.allocPrint(a, "export GH_REPO={s}\n{s}", .{ x.repo, cmd }) else cmd;
}

/// What the model hears of a command that goes on without it.
pub fn goesOn(c: *const Coder, a: Allocator, j: *const Job, asked: bool) !Result {
    return .{
        .ok = true,
        .text = try std.fmt.allocPrint(a, "{s}{s}{s} as job {d}. What it prints: read_file /tmp/{s}. {s}{s}", .{
            if (j.quiet.text().len > 0) "It does nothing: " else "",
            j.quiet.text(),
            if (j.quiet.text().len > 0) ". It goes on in the background" else if (asked) "It runs in the background" else "It is still running and goes on in the background",
            j.id,
            if (j.o.cut) |x| x.name else try std.fmt.allocPrint(a, "job-{d}.txt", .{j.id}),
            if (c.helper) "If you need its result, wait for it with the tool background: nobody tells you when it ends." else if (c.user) "You will be told when it ends, so do something else meanwhile, or end your turn." else "If you need its result, wait for it with the tool background: what still runs when you finish is ended.",
            try c.time.say(a, c.project.io),
        }),
        .summary = try std.fmt.allocPrint(a, "In the background, job {d}: {s}", .{ j.id, j.name }),
    };
}

/// A job's name as the command it runs ("Waiting 30 s" is "sleep 30 s").
fn jobCmd(a: Allocator, name: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, name, "Waiting ")) return try std.fmt.allocPrint(a, "sleep {s}", .{name["Waiting ".len..]});
    if (std.mem.eql(u8, name, "Waiting")) return "sleep";
    return name;
}

/// The tool `background`: wait for a job, or stop it.
pub fn background(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
    const s = c.jobs orelse return bad(a, "background", "nothing can run in the background here");
    const id = count(o, "job", 0);
    const j = s.get(@intCast(@min(id, std.math.maxInt(u32)))) orelse return bad(a, "background", try std.fmt.allocPrint(a, "there is no job {d}", .{id}));
    const stop = std.mem.eql(u8, tool.str(o, "do") orelse "wait", "stop");
    if (stop) j.halt.store(true, .release);
    // while waiting, the live line shows the job's word and the line over it its command
    if (!stop) if (sink.tool_start) |f| try f(sink.ctx, try std.fmt.allocPrint(a, "Run {s}", .{try jobCmd(a, j.name)}));
    const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
    // one wait is bounded as a command's is: after that the turn goes on, and the job's end is told
    const most = @as(i96, c.limit(@min(count(o, "timeout", 600), c.waits_s))) * std.time.ns_per_s;
    while (!j.done.load(.acquire)) {
        apart.nap(c, sink, 30);
        if (sink.stop(sink.ctx)) return .{ .ok = false, .text = "The user stopped the waiting. The job goes on.", .summary = try std.fmt.allocPrint(a, "Left running in the background: {s}", .{j.name}) };
        if (std.Io.Clock.awake.now(c.project.io).nanoseconds - t0 > most) return .{ .ok = true, .text = try c.stillRuns(a, j), .summary = try std.fmt.allocPrint(a, "In the background, job {d}: {s}", .{ j.id, j.name }) };
    }
    j.told = true;
    _ = c.behind.settle(c.jobs);
    const how, const text = try ended(a, j);
    const good = if (j.got) |r| r.end == .exited and r.code == 0 else |_| false;
    return .{ .ok = good, .text = try std.fmt.allocPrint(a, "{s}{s}[{s}]", .{ text, if (text.len == 0 or text[text.len - 1] == '\n') "" else "\n", how }), .summary = try std.fmt.allocPrint(a, "Job {d} ended: {s}", .{ j.id, j.name }), .preview = try ending(a, try went(a, text, how, good), text, 4) };
}

/// What a wait has to say of a job that goes on: a small model waits again, unless it hears that
/// nothing comes and what else it can do.
pub fn stillRuns(c: *const Coder, a: Allocator, j: *Job) ![]const u8 {
    const name = if (j.o.cut) |x| x.name else j.log.name;
    const size = j.printed();
    defer j.heard = size;
    return std.fmt.allocPrint(a, "Job {d} has been running, {d} s by now. {s}{s}{s}{s}", .{
        j.id,
        @divTrunc(j.ms(), 1000),
        if (size > j.heard) "What it printed by now: read_file /tmp/" else if (size > 0) "It has printed nothing new since your last wait. You can read what it printed (read_file /tmp/" else "It has printed nothing so far. You can wait on, stop it, or answer without it and say so.",
        if (size > 0) name else "",
        if (size > j.heard) "." else if (size > 0) "), stop it, or answer without it and say so." else "",
        try c.time.say(a, c.project.io),
    });
}

/// The jobs that ended since the model last heard of them; "": none.
pub fn news(c: *Coder, a: Allocator) ![]const u8 {
    const s = c.jobs orelse return "";
    var out: std.ArrayList(u8) = .empty;
    _ = c.behind.settle(c.jobs);
    while (s.news()) |j| {
        j.told = true;
        const how, const text = try ended(a, j);
        const failed = std.mem.startsWith(u8, text, @import("../../../../agent_tools/shell/errors.zig").lead); // only what failed: all of it
        const cut = if (failed) text else text[text.len - @min(text.len, 1500) ..];
        const from = if (cut.len == text.len) 0 else if (std.mem.indexOfScalar(u8, cut, '\n')) |i| i + 1 else 0;
        try out.print(a, "[Job {d} ended, {s}: {s}. All it printed: read_file /tmp/{s}. {s}:\n{s}]\n", .{ j.id, how, j.name, if (j.o.cut) |x| x.name else j.log.name, if (failed) "What failed" else "The end of it", std.mem.trimEnd(u8, cut[from..], "\n") });
    }
    return out.items;
}
