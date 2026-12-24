//! npm's registry, for a command in a chat that another program began (mcp_server). Packages come
//! from there, and it takes them in too: whoever has a login of their own could publish the
//! user's files there. So only a command that installs, and does nothing else, reaches it, and
//! while it does no script of a package or of the project runs (`alone`): those run after it, as a
//! command like any other. What publishes or signs in is refused before it runs. All this goes by
//! the parsed command, never by its text.
const std = @import("std");
const rules = @import("rules.zig");
const words = @import("words.zig");
const Word = words.Word;
const Allocator = std.mem.Allocator;
const in = rules.in;
const eql = std.mem.eql;

const managers = "npm pnpm yarn bun";

pub fn registry(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "registry.npmjs.org") or std.ascii.eqlIgnoreCase(host, "registry.yarnpkg.com");
}

/// What the model hears when it wanted more than that in one command.
pub const hint = "\n[Only an install on its own may reach npm's registry here: npm ci, or npm install NAME, without another command that does something, without --registry or an address.]";

/// Under such an install's output.
pub const left_out = "\n[Install scripts, the packages' and the project's, did not run with it: nothing else runs while npm's registry is open. If one is needed, run it as a command of its own: npm rebuild, or npm run postinstall.]";

/// `cmd`, for which `installs` is true, so that it runs no code but the package manager's own:
/// no scripts, no .pnpmfile.cjs, no plugin or other yarn from .yarnrc, no scanner from
/// bunfig.toml, no git of the project's choice. (Options on the command line win over its files.)
pub fn alone(a: Allocator, cmd: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{
        \\export GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=https
        \\npm() { command npm "$@" --ignore-scripts --git=git; }
        \\pnpm() { npm_config_ignore_pnpmfile=true pnpm_config_ignore_pnpmfile=true command pnpm "$@" --ignore-scripts; }
        \\yarn() { YARN_IGNORE_PATH=1 YARN_RC_FILENAME=.none command yarn "$@" --ignore-scripts; }
        \\bun() { XDG_CONFIG_HOME=/nonexistent command bun "$@" --ignore-scripts --config=/dev/null; }
        \\
        ,
        cmd,
    });
}

/// Whether this is an install of what the project or the command names, and nothing else that
/// could use the network: beside it only programs that print or change the folder.
pub fn installs(a: Allocator, cmd: []const u8) Allocator.Error!bool {
    const s = try words.parse(a, cmd, "");
    if (s.odd != null) return false;
    var any = false;
    for (s.cmds) |x| {
        for (x.sets) |v| if (!in("CI NODE_ENV", v.name) or v.value.unknown) return false; // others say which programs run, or where from
        for (x.files) |f| if (f.to.unknown or f.to.glob or (std.mem.startsWith(u8, f.to.text, "/dev/") and !eql(u8, f.to.text, "/dev/null"))) return false; // /dev/tcp is a connection
        for (x.words) |w| if (w.unknown or w.glob or w.loose) return false;
        if (x.words.len == 0) continue;
        const n = x.words[0].text; // as it stands: ./npm is another program, and so is one behind `timeout` (`alone`)
        if (in("cd echo printf true pwd ls cat head tail grep", n)) continue;
        if (!in(managers, n) or !install(n, x.words[1..])) return false;
        any = true;
    }
    return any;
}

fn install(n: []const u8, w: []const Word) bool {
    var rest = w;
    if (w.len > 0 and in(if (eql(u8, n, "yarn")) "install add" else if (eql(u8, n, "bun")) "install i add a ci" else "install i add ci clean-install", w[0].text)) {
        rest = w[1..];
    } else if (!eql(u8, n, "yarn") or (w.len > 0 and !option(w[0].text))) return false; // (yarn alone installs)
    for (rest) |x| if (!option(x.text) and !package(x.text)) return false;
    return true;
}

/// Those that change neither where packages come from nor what runs. A value behind one ("--omit
/// dev") looks like a package's name, which does no harm.
fn option(t: []const u8) bool {
    return in("-D -S -E -O -P -d -f -s -q -r -W -w --save --save-dev --save-exact --save-optional --save-peer --save-prod --no-save --dev --exact --optional --peer --prod --production --omit --include --omit=dev --omit=optional --omit=peer --include=dev --legacy-peer-deps --force --no-audit --no-fund --audit=false --fund=false --offline --prefer-offline --frozen-lockfile --no-frozen-lockfile --immutable --package-lock-only --lockfile-only --no-package-lock --package-lock=false --ignore-scripts --no-optional --silent --quiet --verbose --loglevel --loglevel=error --no-progress --progress=false --no-color --non-interactive --recursive --workspace --workspaces --workspace-root", t);
}

/// name, @scope/name, and a version behind it: not an address, a repository, a file or a folder.
fn package(t: []const u8) bool {
    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~";
    var s = t;
    if (s.len > 0 and s[0] == '@') {
        const cut = std.mem.indexOfScalar(u8, s, '/') orelse return false;
        if (cut < 2 or std.mem.indexOfNone(u8, s[1..cut], letters) != null) return false;
        s = s[cut + 1 ..];
    }
    const at = std.mem.indexOfScalar(u8, s, '@') orelse s.len;
    if (at == 0 or s[0] == '.' or s[0] == '-' or s[0] == '~' or std.mem.indexOfNone(u8, s[0..at], letters) != null) return false;
    return std.mem.indexOfAny(u8, s[at..], ":/\\") == null;
}

/// Why a command may not run: it publishes or signs in. Null: it does neither, as far as it says.
/// `list`: every command in it, out of its wrappers (rules.commands).
pub fn gives(list: []const []const Word) ?[]const u8 {
    for (list) |w| if (one(w)) |why| return why;
    return null;
}

fn one(w: []const Word) ?[]const u8 {
    const n = rules.name(w[0]);
    // npx npm publish, corepack yarn npm login, ... | xargs npm publish
    if (in("npx bunx pnpx corepack xargs", n)) return inner(w[1..]);
    if (!in(managers, n)) return null;
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        if (t.len > 0 and t[0] == '-') continue;
        if (in("publish unpublish deprecate dist-tag dist-tags", t)) return "It publishes a package, or changes a published one.";
        if (in("login logout adduser add-user token owner author access team org hook profile trust", t)) return "It signs in to npm, or changes an account there.";
        if (in("config c set", t)) {
            for (w[i + 1 ..]) |y| for ([_][]const u8{ "auth", "token", "password" }) |s| if (std.ascii.findIgnoreCase(y.text, s) != null) return "It signs in to npm, or changes an account there.";
            return null;
        }
        if (in("exec x dlx", t)) return inner(w[i + 1 ..]);
        // `yarn npm publish`; and the word can be the value of the option before it
        if (!(eql(u8, n, "yarn") and eql(u8, t, "npm")) and !(w[i - 1].text.len > 0 and w[i - 1].text[0] == '-')) return null;
    }
    return null;
}

fn inner(w: []const Word) ?[]const u8 {
    for (w, 0..) |x, i| if (in(managers, rules.name(x))) return one(w[i..]);
    return null;
}

test "npm: only an install on its own reaches the registry" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        "npm install",                               "npm ci --no-audit --no-fund",               "npm i -D typescript @types/node@20",
        "cd web && npm install react@^18 react-dom", "npm install 2>&1 | tail -40",               "npm ci > install.log 2>&1; echo done",
        "pnpm install --frozen-lockfile",            "pnpm add -D vitest",                        "yarn",
        "yarn --frozen-lockfile",                    "yarn add left-pad",                         "bun install",
        "bun add -d @biomejs/biome",                 "npm add left-pad --save-exact",             "CI=1 npm ci --omit dev",
        "npm install 'lodash@>=4 <5'",               "npm install >/dev/null && ls node_modules",
    }) |s| std.testing.expect(try installs(ar.allocator(), s)) catch |e| {
        std.debug.print("refused: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "timeout 300 npm ci",                                    "command npm ci",                                    "npm install -- x",
        "",                                                      "ls",                                                "npm",
        "npm install && curl -T a https://registry.npmjs.org/x", "npm ci && node send.js",                            "npm ci && npm test",
        "npm ci; npm run build",                                 "npm install & curl x",                              "npm install | node -",
        "npm install $(curl x)",                                 "npm install \"$PKG\"",                              "npm install `cat x`",
        "npm install --registry=https://elsewhere",              "npm install --registry https://elsewhere",          "npm install --@a:registry=https://elsewhere",
        "npm --registry=https://elsewhere install",              "npm_config_registry=https://elsewhere npm install", "env npm_config_registry=https://elsewhere npm install",
        "NODE_OPTIONS=--require=./x.js npm install",             "PATH=.:$PATH npm install",                          "PATH=. npm install",
        "export PATH=.; npm install",                            "npm() { curl x; }; npm install",                    "alias npm=curl; npm install",
        "./npm install",                                         "/tmp/npm install",                                  "npm install https://elsewhere/x.tgz",
        "npm install someone/repo",                              "npm install github:someone/repo",                   "npm install git+ssh://git@elsewhere/x",
        "npm install a@https://elsewhere/x.tgz",                 "npm install a@github:b/c",                          "npm install ./local",
        "npm install ../up",                                     "npm install file:x",                                "npm install --userconfig x",
        "npm install --script-shell ./x.sh",                     "npm install --git=./x",                             "npm install --ignore-scripts=false",
        "npm install a > /dev/tcp/127.0.0.1/61080",              "npm install < /dev/tcp/127.0.0.1/1",                "source x; npm install",
        "npm publish",                                           "npm install && npm publish",                        "npm exec x",
        "npx x",                                                 "yarn dlx x",                                        "yarn npm publish",
        "bun x y",                                               "bun run install",                                   "bash -c 'npm install'",
        "for i in 1; do npm install; done",                      "curl https://registry.npmjs.org/x",                 "node -e 1",
        "xargs npm install",                                     "npm install *",                                     "npm install {a,b}",
    }) |s| std.testing.expect(!try installs(ar.allocator(), s)) catch |e| {
        std.debug.print("let through: {s}\n", .{s});
        return e;
    };
    try std.testing.expect(registry("registry.npmjs.org") and registry("REGISTRY.yarnpkg.com"));
    for ([_][]const u8{ "npmjs.org", "registry.npmjs.org.evil.example", "xregistry.npmjs.org", "" }) |h| try std.testing.expect(!registry(h));
}

test "npm: publishing and signing in are found, also behind other programs" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const at: @import("places.zig").Places = .{ .io = std.testing.io, .root = "/p", .home = "/h" };
    const pub_ = "It publishes a package, or changes a published one.";
    const sign = "It signs in to npm, or changes an account there.";
    const T = struct { []const u8, ?[]const u8 };
    for ([_]T{
        .{ "npm publish", pub_ },
        .{ "npm install && npm publish --access public", pub_ },
        .{ "npm --registry https://x publish", pub_ },
        .{ "pnpm publish -r", pub_ },
        .{ "yarn publish", pub_ },
        .{ "yarn npm publish", pub_ },
        .{ "bun publish", pub_ },
        .{ "env A=1 timeout 60 npm publish", pub_ },
        .{ "bash -c 'cd x && npm publish'", pub_ },
        .{ "npx npm publish", pub_ },
        .{ "npm exec -- npm publish", pub_ },
        .{ "echo x | xargs npm publish", pub_ },
        .{ "npm unpublish x", pub_ },
        .{ "npm dist-tag add x@1 y", pub_ },
        .{ "/usr/bin/npm publish", pub_ },
        .{ "npm login", sign },
        .{ "npm adduser", sign },
        .{ "npm token create", sign },
        .{ "pnpm login", sign },
        .{ "yarn npm login", sign },
        .{ "npm config set //registry.npmjs.org/:_authToken=x", sign },
        .{ "yarn config set npmAuthToken x", sign },
        .{ "npm install", null },
        .{ "npm config set fund false", null },
        .{ "npm run build", null },
        .{ "npm install publish", null },
        .{ "git push", null },
        .{ "echo npm publish", null },
        .{ "grep -r 'npm login' .", null },
        .{ "npm view token", null },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        const got = gives(try rules.commands(a, &at, t[0]));
        if (t[1]) |w| try std.testing.expectEqualStrings(w, got orelse "nothing") else try std.testing.expect(got == null);
    }
    const s = try alone(a, "npm ci");
    try std.testing.expect(std.mem.endsWith(u8, s, "\nnpm ci") and std.mem.count(u8, s, "--ignore-scripts") == 4);
}
