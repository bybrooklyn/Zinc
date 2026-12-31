//! Which programs read, write, wrap others, or are never run.

pub const shells = "bash sh zsh dash ksh fish mksh ash csh tcsh";

pub const interpreters = " python python2 python3 pypy pypy3 node nodejs deno bun perl ruby php lua luajit tclsh Rscript julia";

const Kind = struct { list: []const u8, why: []const u8 };

/// Programs that always ask. (What changes the computer, or reaches another one, is for the
/// judge: `soft`.)
pub const never = [_]Kind{
    .{ .list = "sudo su doas pkexec run0 runuser sudoedit gosu su-exec machinectl systemd-run systemd-nspawn chroot unshare nsenter setpriv capsh visudo flatpak-spawn toolbox distrobox", .why = "It asks for more rights than you have here." },
    .{ .list = "dd fdisk sfdisk gdisk sgdisk parted wipefs cryptsetup zpool zfs btrfs lvremove vgremove pvremove mkswap diskutil asr newfs_apfs newfs_hfs", .why = "It can wipe a disk." },
    .{ .list = "kill pkill killall killall5 skill snice xkill fuser", .why = "It ends running programs." },
    .{ .list = "mail mailx sendmail mutt neomutt msmtp swaks telegram-send slack slackcat signal-cli wall write matrix-commander aerc himalaya", .why = "It sends a message to somebody." },
    .{ .list = "secret-tool pass gopass gpg gpg2 gpgconf security keyctl kwallet-query kwalletcli bw op lpass rbw age sops vault ssh-keygen ssh-add ssh-agent ssh-copy-id printenv xclip xsel wl-paste wl-copy pbpaste pbcopy cliphist", .why = "It reads or changes passwords, keys or the clipboard." },
    .{ .list = "reboot shutdown poweroff halt init telinit chsh chfn passwd useradd usermod userdel groupadd groupmod dscl sysadminctl csrutil nvram bless fdesetup spctl tccutil systemsetup kmutil", .why = "It changes how this computer is set up." },
    .{ .list = "claude codex gemini aider opencode cursor-agent amp goose", .why = "It starts another agent with your logins." },
};

/// Programs for the judge that no "always" covers.
pub const soft =
    \\systemctl loginctl crontab at batch anacron update-alternatives sysctl mount umount modprobe insmod rmmod iptables ip6tables nft ufw firewall-cmd ip ifconfig route hostnamectl timedatectl localectl nmcli gsettings dconf kwriteconfig5 kwriteconfig6 defaults launchctl pmset networksetup scutil tmutil softwareupdate profiles installer pkgutil xcode-select brew port mas shortcuts automator screencapture pacman yay paru apt apt-get aptitude dpkg dnf yum rpm rpm-ostree zypper apk emerge xbps-install nix-env snap flatpak tailscale wg wg-quick xdg-mime xdg-settings ldconfig setcap setfacl chattr direnv
    \\ssh scp sftp mosh telnet nc ncat netcat socat ftp lftp tftp rclone rsh rlogin
    \\aws gcloud gsutil bq az kubectl oc helm terraform tofu terragrunt pulumi ansible ansible-playbook flyctl fly heroku vercel netlify wrangler firebase supabase doctl hcloud linode-cli stripe psql mysql mariadb mongosh mongo redis-cli railway eas twine hub glab tea ibmcloud oci scw
    \\eval source . trap alias bind enable hash read mapfile readarray compgen complete fc history let coproc shopt pushd popd parallel xargs watch expect script gdb lldb strace ltrace busybox toybox osascript powershell pwsh entr
    \\vi vim nvim view ex ed emacs emacsclient nano micro hx less more most man info top htop btop
    \\http https xh
;

/// Those of them that are the shell's own words or only show a text: they work without the user's computer.
pub const own_words = "eval source . trap alias bind enable hash read mapfile readarray compgen complete fc history let coproc shopt pushd popd parallel xargs watch expect script less more most man info view ex ed busybox toybox entr gdb lldb strace ltrace";

/// Programs that only read what they are given; the paths are looked at too.
pub const reads = " cat head tail wc nl tac cut tr rev fold fmt grep egrep fgrep zgrep diff cmp comm cksum md5sum sha1sum sha256sum sha512sum b2sum strings od hexdump column paste join expand rg find fd fdfind sort uniq jq sed awk gawk mawk date ";

pub const lists = " ls dir du df stat file tree realpath readlink basename dirname which whereis type test [ echo printf true false : pwd whoami id uname nproc free uptime lscpu lsblk groups sleep wait exit unset shift return seq ";

/// ... and these change it.
pub const writes = " mv ln install truncate touch mkdir rmdir chmod chown chgrp rsync tar unzip zip gzip gunzip xz unxz zstd bzip2 7z patch tee split csplit mktemp mkfifo rm unlink trash trash-put gio ";

/// Programs that start the command after them, with their options: without a value, with one.
pub const wrappers = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "env", "-i -0 -v - --ignore-environment", "-u" },
    .{ "nohup", "", "" },
    .{ "time", "-p -v", "" },
    .{ "!", "", "" },
    .{ "timeout", "-v -f -p --foreground --preserve-status --verbose", "-s -k" },
    .{ "nice", "", "-n" },
    .{ "ionice", "-t", "-c -n" },
    .{ "setsid", "-w -f --wait --fork", "" },
    .{ "stdbuf", "", "-i -o -e" },
    .{ "command", "-p", "" },
    .{ "builtin", "", "" },
    .{ "exec", "-c -l", "-a" },
    .{ "arch", "-x86_64 -x86_64h -arm64 -arm64e -i386 -32 -64 -c", "-arch -d -e" }, // (macOS; alone it tells the processor)
};
