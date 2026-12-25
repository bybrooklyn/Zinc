//! What may run as root without a question while /sudo is on (sudo.zig): installing and updating
//! from the package sources of this computer, and looking. All else asks, also what stands here
//! nowhere: root is not the place for a guess. It is asked twice: for a command's text before it
//! runs (rules.zig), and for the words that really arrive at `sudo` (sudo.zig).
const std = @import("std");
const rules = @import("rules.zig");
const words_zig = @import("words.zig");
const Word = words_zig.Word;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
pub const in = rules.in;

pub const Kind = union(enum) {
    nothing, // sudo -v, sudo -k: Zinc keeps the ticket itself
    free,
    ask: []const u8, // why, as a sentence
    never: []const u8, // it is not passed on at all
};

/// What stands behind `sudo`, taken apart.
pub const Parsed = struct {
    kind: Kind,
    opts: []const []const u8 = &.{}, // of sudo's own, to pass on
    vars: []const []const u8 = &.{}, // NAME=value for the program
    prog: []const []const u8 = &.{}, // the program and its words
};

/// How a check of a command's text sees the mode, and what it finds (Places.sudo).
pub const Seen = struct {
    a: Allocator,
    on: bool = true, // /sudo is on; else each one asks, and runs for that yes alone
    web: bool = false, // text from the web or from other people is in the chat
    any: bool = false, // there is a sudo in it
    never: []const u8 = "", // why one of them cannot run
    why: []const u8 = "", // the first reason to ask that it would have with /sudo on, too
    known: ?*std.ArrayList([]const []const u8) = null, // the ones whose words stand there as they are (in the arena of the check)
};

pub const off = "It runs with the rights of root.";
pub const alone = "It is for this one command. /sudo turns it on for the chat.";
pub const later = "Some of its words show only when it runs. Zinc may ask again then.";
const shell = "A shell as root can do anything.";
const files = "It changes files of the system.";
const removes = "It removes packages.";
const foreign = "It installs something that is not from the package sources of this computer.";
const starts = "It changes what starts by itself on this computer.";
const boot = "It changes how this computer starts.";
const people = "It changes users, passwords or rights.";
const disk = "It can wipe a disk.";
const dark = "Zinc cannot tell what this does as root.";
const option = "It has an option that Zinc cannot judge as root.";

/// The other programs, by why they ask. A program in none of these is `dark`.
const why = [_]struct { []const u8, []const u8 }{
    .{ shell, "bash sh zsh dash ksh fish ash csh tcsh python python2 python3 perl ruby node deno bun php lua tclsh awk gawk vi vim nvim nano emacs ed less more man env xargs find su sudo doas runuser chroot nsenter unshare setpriv script expect gdb strace ssh git make just cmake ninja cargo go npm pnpm yarn npx pip pip3 uv gem docker podman nerdctl systemd-run machinectl" },
    .{ "It deletes as root, and /undo cannot bring that back.", "rm rmdir unlink shred trash" },
    .{ files, "tee cp mv ln install touch mkdir chmod chown chgrp chattr setfacl setcap sed truncate rsync tar unzip patch dd sysctl hostnamectl timedatectl localectl update-alternatives ldconfig" },
    .{ people, "useradd usermod userdel groupadd groupmod groupdel gpasswd passwd chpasswd chsh chfn visudo vipw vigr dscl sysadminctl security" },
    .{ disk, "fdisk sfdisk gdisk sgdisk parted wipefs cryptsetup zpool zfs btrfs lvremove lvresize vgremove pvremove mkswap diskutil asr mount umount swapon swapoff losetup fstrim hdparm nvme" },
    .{ boot, "grub-install grub-mkconfig update-grub efibootmgr bootctl mkinitcpio dracut update-initramfs limine limine-install sbctl kernel-install rpm-ostree bless nvram csrutil kmutil modprobe insmod rmmod reboot shutdown poweroff halt init telinit" },
    .{ starts, "crontab at launchctl update-rc.d chkconfig rc-update sv" },
    .{ "It ends running programs.", "kill pkill killall fuser" },
};

/// `argv`: the words behind `sudo`. (What is taken apart here is put together anew by sudo.zig, so
/// nothing can hide between two ways of reading it.)
pub fn of(a: Allocator, argv: []const []const u8) !Parsed {
    var opts: std.ArrayList([]const u8) = .empty;
    var vars: std.ArrayList([]const u8) = .empty;
    var worst: ?[]const u8 = null;
    var i: usize = 0;
    var is_shell = false;
    while (i < argv.len) : (i += 1) {
        const x = argv[i];
        if (eql(u8, x, "--")) {
            i += 1;
            break;
        }
        if (x.len == 0) return .{ .kind = .{ .never = "It has an empty word in front of the program." } };
        if (x[0] != '-') {
            const e = std.mem.indexOfScalar(u8, x, '=') orelse break;
            if (std.mem.indexOfScalar(u8, x[0..e], '/') != null) break;
            try vars.append(a, x);
            // (a language with a path in it would load that file as root)
            const quiet = for (x[e + 1 ..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-@", ch) == null) break false;
            } else true;
            if (!quiet or !in("DEBIAN_FRONTEND NEEDRESTART_MODE LANG LC_ALL", x[0..e])) worst = "It sets a variable for a program that runs as root.";
            continue;
        }
        if (in("--non-interactive --set-home", x)) continue;
        if (in("--shell --login", x)) {
            is_shell = true;
            try opts.append(a, x);
            continue;
        }
        if (in("--validate --reset-timestamp --remove-timestamp", x) and argv.len == 1) return .{ .kind = .nothing };
        if (std.mem.startsWith(u8, x, "--user=")) {
            if (eql(u8, x[7..], "root")) continue;
            worst = "It runs as another user of this computer.";
            try opts.append(a, x);
            continue;
        }
        if (std.mem.startsWith(u8, x, "--") or x.len == 1) return .{ .kind = .{ .never = try std.fmt.allocPrint(a, "Zinc does not pass this option of sudo on: {s}", .{x}) } };
        for (x[1..], 1..) |ch, k| switch (ch) {
            'n', 'H' => {},
            's', 'i' => {
                is_shell = true;
                try opts.append(a, if (ch == 's') "-s" else "-i");
            },
            'E' => {
                worst = "It takes your own settings along as root.";
                try opts.append(a, "-E");
            },
            'v', 'k', 'K' => return .{ .kind = if (argv.len == 1 and x.len == 2) .nothing else .{ .never = "Zinc keeps sudo's ticket itself: leave out -v and -k." } },
            'u' => {
                const who = if (k + 1 < x.len) x[k + 1 ..] else blk: {
                    i += 1;
                    if (i >= argv.len) return .{ .kind = .{ .never = "-u names nobody." } };
                    break :blk argv[i];
                };
                if (!eql(u8, who, "root")) {
                    worst = "It runs as another user of this computer.";
                    try opts.appendSlice(a, &.{ "-u", who });
                }
                break;
            },
            'S', 'A' => return .{ .kind = .{ .never = "Zinc never passes a password on. sudo asks for it on the terminal, with /sudo." } },
            else => return .{ .kind = .{ .never = try std.fmt.allocPrint(a, "Zinc does not pass this option of sudo on: -{c}", .{ch}) } },
        };
    }
    const prog = argv[@min(i, argv.len)..];
    const kind: Kind = if (is_shell) .{ .ask = shell } else if (prog.len == 0) .{ .never = "There is no program behind sudo." } else if (worst) |w| .{ .ask = w } else program(prog);
    return .{ .kind = kind, .opts = opts.items, .vars = vars.items, .prog = prog };
}

fn program(w: []const []const u8) Kind {
    if (std.mem.indexOfScalar(u8, w[0], '/') != null and !in("/usr/bin /usr/sbin /bin /sbin", std.fs.path.dirnamePosix(w[0]) orelse "")) return .{ .ask = "It is a program from outside the system's own folders." };
    const n = std.fs.path.basenamePosix(w[0]);
    const x = w[1..];
    for (&managers) |*m| if (in(m.names, n)) return m.look(x);
    if (eql(u8, n, "pacman")) return pacman(x);
    if (eql(u8, n, "xbps-install")) return letters(x, "Syuvn", "Suy", "");
    if (in("true id whoami lsblk", n)) return if (plain(x, "-a -f -o -u -g -n -r -J -p", "-o")) .free else .{ .ask = option };
    if (eql(u8, n, "dmesg")) return if (plain(x, "-T -H -w -x -k -u -L -e --ctime --kernel --userspace --nopager", "")) .free else .{ .ask = option };
    if (eql(u8, n, "journalctl")) return if (plain(x, "-n -u -b -k -p -e -x -r -o -q -g -t --since --until --no-pager --unit --lines --boot --priority --output --grep", "-n -u -p -o -g -t --since --until --unit --lines --priority --output --grep")) .free else .{ .ask = option };
    if (eql(u8, n, "systemctl")) return systemctl(x);
    if (std.mem.startsWith(u8, n, "mkfs") or std.mem.startsWith(u8, n, "fsck")) return .{ .ask = disk };
    for (why) |k| if (in(k[1], n)) return .{ .ask = k[0] };
    return .{ .ask = dark };
}

/// Only options of `flags` (one of `with` takes the next word), and words that are none. (A value that
/// begins like an option can be one: `journalctl -n --vacuum-size=1K`, whose -n needs none.)
fn plain(w: []const []const u8, flags: []const u8, with: []const u8) bool {
    var skip = false;
    for (w) |x| {
        if (skip) {
            if (x.len == 0 or x[0] == '-') return false;
            skip = false;
            continue;
        }
        if (x.len == 0 or x[0] != '-') continue;
        const e = std.mem.indexOfScalar(u8, x, '=') orelse x.len;
        // (-n50 is -n 50)
        if (!in(flags, x[0..e]) and !(x.len > 2 and x[1] != '-' and in(with, x[0..2]))) return false;
        skip = e == x.len and in(with, x);
    }
    return true;
}

/// A package by its name: not a file, an address, or an option. `more`: letters beside the usual that
/// this manager has in names and that mean nothing else to it (`port install file:x` is a folder of
/// somebody's, `port install x configure.cmd=y` a program).
fn package(s: []const u8, more: []const u8) bool {
    if (s.len == 0 or s.len > 200 or !(std.ascii.isAlphanumeric(s[0]) or (s[0] == '@' and in("@", more)))) return false;
    for (s[1..]) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._+-", ch) == null and std.mem.indexOfScalar(u8, more, ch) == null) return false;
    if (std.mem.count(u8, s, "/") > 1 or std.mem.indexOf(u8, s, "..") != null) return false;
    for ([_][]const u8{ ".deb", ".rpm", ".apk", ".xbps", ".zst", ".xz", ".gz", ".pkg", ".tar", ".flatpakref" }) |e| if (std.ascii.endsWithIgnoreCase(s, e)) return false;
    return s[s.len - 1] != '-' and s[s.len - 1] != '/'; // (`apt install x-` removes x)
}

/// Package managers with a word for what they do.
const Manager = struct {
    names: []const u8,
    does: []const u8, // these install or update, with names or without
    looks: []const u8, // these only tell something
    gone: []const u8, // and these take something away
    flags: []const u8, // what may stand beside it without a question
    with: []const u8 = "", // of those the ones that take the next word
    more: []const u8 = "", // letters of its names (package)

    fn look(m: *const Manager, w: []const []const u8) Kind {
        var verb: []const u8 = "";
        var skip = false;
        var bad: ?[]const u8 = null;
        for (w) |x| {
            if (skip) {
                skip = false;
                continue;
            }
            if (x.len == 0) return .{ .ask = dark };
            if (x[0] == '-') {
                if (!in(m.flags, x)) bad = option;
                skip = in(m.with, x);
            } else if (verb.len == 0) verb = x else if (!package(x, m.more)) bad = bad orelse foreign;
        }
        if (in(m.gone, verb)) return .{ .ask = removes };
        if (!in(m.does, verb) and !in(m.looks, verb)) return .{ .ask = dark };
        return if (bad) |b| .{ .ask = b } else .free;
    }
};

const managers = [_]Manager{
    .{
        .names = "apt apt-get apt-cache",
        .does = "install update upgrade",
        .looks = "list show search policy depends rdepends showpkg",
        .gone = "remove purge autoremove autopurge clean autoclean dist-upgrade full-upgrade",
        .flags = "-y --yes --assume-yes -q -qq --quiet --no-install-recommends --install-recommends --only-upgrade --reinstall --fix-missing --no-remove -s --simulate --dry-run --upgradable --installed -a",
        .more = ":=",
    },
    .{
        .names = "dnf dnf5 yum microdnf",
        .does = "install upgrade update makecache",
        .looks = "check-update list info search provides repoquery repolist",
        .gone = "remove erase autoremove clean",
        .flags = "-y --assumeyes -q --quiet --refresh -v --verbose --best --nobest --skip-broken --skip-unavailable --security",
        .more = "@",
    },
    .{
        .names = "zypper",
        .does = "install in update up refresh ref patch",
        .looks = "search se info if list-updates lu list-patches lp repos lr",
        .gone = "remove rm dup dist-upgrade clean cc",
        .flags = "-n --non-interactive -q --quiet -y --no-confirm --no-recommends",
    },
    .{
        .names = "apk",
        .does = "add update upgrade",
        .looks = "info search list policy",
        .gone = "del purge",
        .flags = "-q -U --update-cache --no-cache -u --upgrade -l --latest",
        .more = "=",
    },
    .{
        .names = "port",
        .does = "install upgrade selfupdate sync",
        .looks = "search info list installed outdated variants deps",
        .gone = "uninstall reclaim clean",
        .flags = "-N -q -v",
    },
};

/// pacman's letters: -S with what installs and updates, -Q and -F to look.
fn pacman(w: []const []const u8) Kind {
    var op: u8 = 0;
    var bad: ?[]const u8 = null;
    for (w) |x| {
        if (std.mem.startsWith(u8, x, "--")) {
            if (eql(u8, x, "--sync")) op = 'S' else if (eql(u8, x, "--query")) op = 'Q' else if (eql(u8, x, "--remove")) return .{ .ask = removes } else if (eql(u8, x, "--upgrade")) return .{ .ask = foreign } else if (!in("--refresh --sysupgrade --needed --noconfirm --asdeps --asexplicit --noprogressbar --downloadonly --quiet --info --search --list --verbose --color=never", x)) bad = option;
        } else if (x.len > 1 and x[0] == '-') {
            for (x[1..]) |ch| switch (ch) {
                'S', 'Q', 'F' => op = ch,
                'R' => return .{ .ask = removes },
                'U' => return .{ .ask = foreign },
                'y', 'u', 'w', 'q', 'v', 's', 'i', 'l' => {},
                'c' => if (op != 'Q') {
                    bad = removes;
                },
                'e', 'm', 'n', 'o', 'k', 't', 'd', 'p', 'x' => if (op != 'Q' and op != 'F') {
                    bad = option;
                },
                else => bad = option,
            };
        } else if (op == 'S' and !package(x, "/")) bad = bad orelse foreign;
    }
    if (op == 0) return .{ .ask = dark };
    return if (bad) |b| .{ .ask = b } else .free;
}

/// One that does its work by letters: all of `may`, and names.
fn letters(w: []const []const u8, may: []const u8, needs: []const u8, long: []const u8) Kind {
    var did = false;
    for (w) |x| {
        if (x.len > 1 and x[0] == '-') {
            if (x[1] == '-') {
                if (!in(long, x)) return .{ .ask = option };
            } else for (x[1..]) |ch| {
                if (std.mem.indexOfScalar(u8, may, ch) == null) return .{ .ask = option };
                did = did or std.mem.indexOfScalar(u8, needs, ch) != null;
            }
        } else if (!package(x, "")) return .{ .ask = foreign } else did = true;
    }
    return if (did) .free else .{ .ask = dark };
}

fn systemctl(w: []const []const u8) Kind {
    const with = "-n --type --state -p --property";
    var verb: []const u8 = "";
    var skip = false; // (-p cat enable x: cat is what -p names)
    for (w) |x| if (skip) {
        skip = false;
    } else if (x.len > 0 and x[0] == '-') {
        skip = in(with, x);
    } else {
        verb = x;
        break;
    };
    if (in("status show cat is-active is-enabled is-failed list-units list-unit-files list-timers list-sockets list-dependencies", verb))
        return if (plain(w, "--no-pager -l --full -a --all --failed --value " ++ with, with)) .free else .{ .ask = option };
    if (in("enable disable mask unmask preset link edit set-default daemon-reload reenable revert set-property", verb)) return .{ .ask = starts };
    if (in("reboot poweroff halt suspend hibernate kexec rescue emergency isolate default soft-reboot switch-root", verb)) return .{ .ask = boot };
    return .{ .ask = "It starts or stops a service of this computer." };
}

/// The rule for `sudo ...` in a command's text (rules.zig).
pub fn verdict(c: *rules.Ctx, w: []const Word) Allocator.Error!rules.Verdict {
    const s = c.at.sudo orelse return .{ .ask = off };
    s.any = true;
    var argv: std.ArrayList([]const u8) = .empty;
    // what only the shell will know is looked at when it is there: sudo.zig gets the real words
    for (w[1..]) |x| if (x.unknown or x.glob) return if (s.on) .run else .{ .ask = later } else try argv.append(c.a, x.text);
    const p = of(c.a, argv.items) catch return error.OutOfMemory;
    switch (p.kind) {
        .never => |x| {
            s.never = x;
            return .{ .ask = x };
        },
        .nothing => return if (s.on) .run else .{ .ask = alone },
        .free, .ask => if (s.known) |k| try k.append(c.a, argv.items),
    }
    if (try asks(c.a, p.kind, s.web)) |x| {
        if (s.why.len == 0) s.why = x;
        return .{ .ask = x };
    }
    return if (s.on) .run else .{ .ask = alone };
}

/// Why this one asks also while /sudo is on; null: it runs then.
pub fn asks(a: Allocator, k: Kind, web: bool) !?[]const u8 {
    return switch (k) {
        .nothing => null,
        .never => |x| x,
        .free => if (web) "Text from the web is in this chat, so each sudo command asks." else null,
        .ask => |x| if (web) try std.fmt.allocPrint(a, "{s} Text from the web is in this chat.", .{x}) else x,
    };
}

test "sudo rules: installing and updating is free, all else asks" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { std.meta.Tag(Kind), []const []const u8 };
    var bad: usize = 0;
    for ([_]T{
        .{ .free, &.{
            "pacman -S --needed --noconfirm zsh starship",           "pacman -Syu --noconfirm",                  "-n pacman -Syu",                                            "/usr/bin/pacman -S extra/zsh",      "pacman -Qdt",
            "apt-get update",                                        "apt install -y ripgrep=14.1 libfoo:amd64", "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq zsh", "dnf install -y @development-tools", "dnf check-update",
            "zypper -n in zsh",                                      "apk add --no-cache zsh",                   "port install eza",                                          "xbps-install -Sy zsh",              "id",
            "journalctl -u nginx -n50 --no-pager --since yesterday", "dmesg -T",                                 "systemctl status nginx --no-pager",                         "-u root pacman -Sy",                "-- pacman -Syu",
            "systemctl -p MainPID --value show nginx",               "systemctl show -pMainPID nginx",           "systemctl --property=Id cat nginx",                         "journalctl -n 50 -u nginx",
        } },
        .{
            .ask,
            &.{
                // takes away
                "pacman -Rns zsh",                              "pacman -Scc",                         "apt-get autoremove -y",            "apt-get dist-upgrade -y",          "dnf remove x",                    "rm -rf /var/log/x",                              "apt-get install -y zsh-",
                // from elsewhere, or with a way to run something
                "pacman -U ./x.pkg.tar.zst",                    "pacman -S https://e/x",               "apt install ./x.deb",              "dnf install https://e/x.rpm",      "dnf install -y x --nogpgcheck",   "apt-get -o APT::Update::Pre-Invoke::=sh update", "pacman --config ./c -Syu",
                "pacman -S x --overwrite *",                    "pacman -Sdd x",                       "zypper --no-gpg-checks in x",      "apk add --allow-untrusted x",      "dnf config-manager --add-repo x", "port install file:tmp/evil",                     "port install x configure.cmd=evil",
                "dnf install file:tmp/x",                       "apt-get install tmp/x",               "snap install x",                   "./pacman -S x",
                // a shell, by whatever name
                                   "-s",                              "-i",                                             "-si",
                "bash -c id",                                   "su",                                  "su - x",                           "env X=1 pacman -Syu",              "python3 x.py",                    "make install",                                   "npm i -g x",
                "docker run x",                                 "find / -delete",                      "vim /etc/hosts",                   "systemd-run x",
                // files, disks, people, boot, services
                                   "tee /etc/hosts",                  "cp x /etc/y",                                    "sed -i s/a/b/ /etc/x",
                "dd if=x of=/dev/sda",                          "mkfs.ext4 /dev/sda1",                 "usermod -aG docker x",             "passwd x",                         "mkinitcpio -P",                   "reboot",                                         "systemctl enable nginx",
                "systemctl restart nginx",                      "systemctl reboot",                    "crontab -e",                       "kill 1",
                // as somebody else, with more, or not known at all
                                          "-u postgres psql",                "-E pacman -Syu",                                 "LD_PRELOAD=./x pacman -Syu",
                "LC_ALL=../../home/x pacman -Syu",              "/home/x/pacman -S x",                 "whatever",                         "journalctl --vacuum-size=1",       "journalctl --cursor-file=/etc/x", "id --version; x",                                "dmesg -C",
                // an option's value that looks like the word that counts, and an option that looks like a value
                "systemctl -p cat enable /home/x/evil.service", "systemctl -p cat start evil.service", "systemctl --property show reboot", "systemctl --state show restart x", "journalctl -n --vacuum-size=1K",  "journalctl --lines --cursor-file=/etc/nologin",  "journalctl -u nginx -n --rotate",
                "systemctl status -n --root=/x nginx",
            },
        },
        .{ .never, &.{ "-S pacman -Syu", "-nS id", "-A id", "-b sleep 9", "-e /etc/hosts", "-l", "-v id", "-k id", "-p x id", "--askpass id", "", "-n", "X=1", "-u", "-D /x id", "-" } },
        .{ .nothing, &.{ "-v", "-k", "-K", "--validate" } },
    }) |t| for (t[1]) |line| {
        var argv: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |x| try argv.append(a, x);
        const k = (try of(a, argv.items)).kind;
        if (std.meta.activeTag(k) == t[0]) continue;
        bad += 1;
        std.debug.print("{s}, wanted {s}: sudo {s}\n", .{ @tagName(k), @tagName(t[0]), line });
    };
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "sudo rules: what is passed on to the real sudo" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try of(a, &.{ "-nH", "-u", "root", "DEBIAN_FRONTEND=x", "apt-get", "install", "-y", "zsh" });
    try std.testing.expect(p.kind == .free and p.opts.len == 0 and p.vars.len == 1 and p.prog.len == 4);
    const q = try of(a, &.{ "-uweb", "-E", "id" });
    try std.testing.expectEqualStrings("-u web -E", try std.mem.join(a, " ", q.opts));
    try std.testing.expectEqualStrings("id", q.prog[0]);
    // a word like NAME=x behind the program is the program's
    try std.testing.expectEqual(@as(usize, 2), (try of(a, &.{ "make", "PREFIX=/usr" })).prog.len);
}
