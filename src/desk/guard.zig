//! What is never done on the user's screen, and what is asked first. Outside the model.
const std = @import("std");
const desk = @import("desk.zig");

/// Programs whose windows are never touched (by app name, part of it).
const never_app = [_][]const u8{ "keepass", "kwalletmanager", "kwalletd", "ksecretd", "bitwarden", "1password", "proton-pass", "proton pass", "seahorse", "polkit", "askpass", "pinentry", "xdg-desktop-portal", "kscreenlocker", "sddm", "gcr-prompter" };
/// And by their title: logins, unlocking, paying.
const never_title = [_][]const u8{ "password", "passphrase", "authentication required", "authorization required", "unlock", "log in", "login", "sign in", "checkout", "payment", "credit card" };
/// What typed text would run in: asked first.
const shells = [_][]const u8{ "konsole", "kitty", "ghostty", "alacritty", "foot", "wezterm", "xterm", "yakuake", "ptyxis", "terminal", "krunner" };
const risky_words = [_][]const u8{ "send", "buy", "delete", "remove", "pay", "post", "publish", "order", "submit", "purchase", "checkout", "erase", "format", "trash", "uninstall", "discard", "confirm" };

fn has(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.findIgnoreCase(s, x) != null) return true;
    return false;
}

/// Why this window is left alone, or null. `own`: Zinc's process and its parents.
pub fn window(w: desk.Window, own: []const i32) ?[]const u8 {
    if (std.mem.indexOfScalar(i32, own, w.pid) != null) return "that is the window Zinc itself runs in";
    if (has(w.app, &never_app)) return "that program holds passwords or asks for permission";
    if (has(w.title, &never_title)) return "that looks like a password, login or payment window";
    return null;
}

/// A window with a password field is a login: nothing is done in it.
pub fn fields(list: []const desk.Element) ?[]const u8 {
    for (list) |e| if (e.password) return "that window has a password field";
    return null;
}

pub fn shell(w: desk.Window) bool {
    return has(w.app, &shells);
}

/// Whether the name on a button says it sends, buys or deletes (whole words).
pub fn risky(name: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, name, " \t\n&.,:;!?()[]/-_…");
    while (words.next()) |w| for (risky_words) |r| {
        if (std.ascii.eqlIgnoreCase(w, r)) return true;
    };
    return false;
}

test "desk guard: what is refused and what is asked" {
    const w: desk.Window = .{ .pid = 10, .app = "org.kde.kwrite", .title = "notes.txt - KWrite" };
    try std.testing.expect(window(w, &.{ 1, 2 }) == null);
    try std.testing.expect(window(w, &.{10}) != null);
    var x = w;
    x.app = "org.keepassxc.KeePassXC";
    try std.testing.expect(window(x, &.{}) != null);
    x = w;
    x.title = "Sign in to your account - Firefox";
    try std.testing.expect(window(x, &.{}) != null);
    x.app = "org.kde.konsole";
    try std.testing.expect(shell(x) and !shell(w));
    try std.testing.expect(risky("&Delete") and risky("Send message") and risky("Buy now"));
    try std.testing.expect(!risky("Sender") and !risky("Open") and !risky("Paypal settings"));
    try std.testing.expect(fields(&.{.{ .role = "entry", .password = true }}) != null);
}
