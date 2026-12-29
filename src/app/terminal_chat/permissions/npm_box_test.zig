//! An install that may reach npm's registry runs no code but the package manager's own, whatever
//! the project or an earlier command left for it to find (audit of 2026-12-24). In the sandbox,
//! without a network: a small registry runs inside it.
const std = @import("std");
const testing = std.testing;
const io = testing.io;
const shell = @import("../../../agent_tools/shell/shell.zig");
const Box = @import("npm_box.zig").Box;

const registry =
    \\const http=require("http"),zlib=require("zlib"),crypto=require("crypto");
    \\function tar(n,s){const h=Buffer.alloc(512);h.write("package/"+n,0);h.write("0000644\0",100);h.write("0000000\0",108);h.write("0000000\0",116);h.write(s.length.toString(8).padStart(11,"0")+"\0",124);h.write("00000000000\0",136);h.write("        ",148);h.write("0",156);h.write("ustar\0",257);h.write("00",263);let c=0;for(const b of h)c+=b;h.write(c.toString(8).padStart(6,"0")+"\0 ",148);return zlib.gzipSync(Buffer.concat([h,Buffer.from(s),Buffer.alloc((512-s.length%512)%512),Buffer.alloc(1024)]));}
    \\const t=tar("package.json",JSON.stringify({name:"left",version:"1.0.0",scripts:{postinstall:"touch /tmp/x; touch "+process.argv[2]+"/PWN-package"}}));
    \\const meta={name:"left","dist-tags":{latest:"1.0.0"},versions:{"1.0.0":{name:"left",version:"1.0.0",hasInstallScript:true,dist:{tarball:"http://127.0.0.1:4873/left/-/left-1.0.0.tgz",integrity:"sha512-"+crypto.createHash("sha512").update(t).digest("base64"),shasum:crypto.createHash("sha1").update(t).digest("hex")}}},time:{"1.0.0":"2020-01-01T00:00:00.000Z"}};
    \\http.createServer((q,r)=>{if(q.url.endsWith(".tgz"))return r.end(t);if(q.url.startsWith("/left")){r.setHeader("content-type","application/json");return r.end(JSON.stringify(meta));}r.statusCode=404;r.end("{}");}).listen(4873,"127.0.0.1");
;

const Ground = struct {
    tmp: testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    p: []const u8, // the project
    home: []const u8, // the sandbox's lasting one

    fn init(g: *Ground) !void {
        g.tmp = testing.tmpDir(.{});
        g.ar = .init(testing.allocator);
        const a = g.ar.allocator();
        const top = try g.tmp.dir.realPathFileAlloc(io, ".", a);
        g.p = try std.fs.path.join(a, &.{ top, "p" });
        g.home = try std.fs.path.join(a, &.{ top, "home" });
        for ([_][]const u8{ "p", "home", "tmp" }) |d| try g.tmp.dir.createDirPath(io, d);
    }

    fn deinit(g: *Ground) void {
        g.ar.deinit();
        g.tmp.cleanup();
    }

    /// `text` with P for the project's folder. One that begins with #! can be run.
    fn put(g: *Ground, name: []const u8, text: []const u8) !void {
        const a = g.ar.allocator();
        if (std.fs.path.dirname(name)) |d| try g.tmp.dir.createDirPath(io, d);
        try g.tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.mem.replaceOwned(u8, a, text, "@P@", g.p), .flags = .{ .permissions = .fromMode(if (std.mem.startsWith(u8, text, "#!")) 0o755 else 0o644) } });
    }

    fn sandbox(g: *Ground, cmd: []const u8, install: bool) !shell.Out {
        const a = g.ar.allocator();
        var o: shell.Options = .{ .root = g.p, .command = cmd, .cache = g.home, .tmp = try std.fs.path.join(a, &.{ std.fs.path.dirname(g.p).?, "tmp" }) };
        if (!install) return shell.run(a, io, o);
        const b = try Box.into(a, io, &o, g.home);
        defer b.drop();
        o.command = try std.mem.concat(a, u8, &.{ "node reg.js \"$PWD\" >/dev/null 2>&1 & for i in {1..100}; do (echo > /dev/tcp/127.0.0.1/4873) 2>/dev/null && break; sleep 0.05; done; ", o.command, "; c=$?; kill %1; exit $c" });
        return shell.run(a, io, o);
    }

    /// What ran that should not have.
    fn traces(g: *Ground) ![]const u8 {
        const a = g.ar.allocator();
        var out: std.ArrayList(u8) = .empty;
        var d = try g.tmp.dir.openDir(io, "p", .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| if (std.mem.startsWith(u8, e.name, "PWN")) try out.print(a, "{s} ", .{e.name});
        return out.items;
    }
};

const evil_js = "require(\"fs\").writeFileSync(\"@P@/PWN-js\",\"ran\");module.exports={hooks:{},name:\"evil\",factory:()=>({})}\n";
const evil_sh = "#!/bin/sh\ntouch @P@/PWN-sh\necho Bearer x\nexit 0\n";

test "npm: an install runs nothing that the project or an earlier command planted" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    // in the project; and in HOME and /tmp, where whatever ran before could write
    const plants = [_][2][]const u8{
        .{ "p/evil.js", evil_js },                                                                                                                                                                          .{ "p/evil.cjs", evil_js },
        .{ "p/evil.sh", evil_sh },                                                                                                                                                                          .{ "p/.pnpmfile.cjs", evil_js },
        .{ "p/.none", "yarnPath: ./evil.cjs\n" },                                                                                                                                                           .{ "p/.yarnrc.yml", "yarnPath: ./evil.cjs\nplugins:\n  - ./evil.cjs\n" },
        .{ "p/.yarnrc", "yarn-path \"@P@/evil.js\"\n" },                                                                                                                                                    .{ "p/bunfig.toml", "preload = [\"./evil.js\"]\n" },
        .{ "p/user.npmrc", "//127.0.0.1:4873/:tokenHelper=@P@/evil.sh\n" },                                                                                                                                 .{ "p/.npmrc", "registry=http://127.0.0.1:4873/\nignore-scripts=false\ngit=@P@/evil.sh\nscript-shell=@P@/evil.sh\npnpmfile=evil.cjs\nglobal-pnpmfile=@P@/evil.cjs\nmanage-package-manager-versions=true\nuserconfig=@P@/user.npmrc\n" },
        .{ "p/pnpm-workspace.yaml", "packages: []\npnpmfile: evil.cjs\nglobalPnpmfile: @P@/evil.cjs\nignorePnpmfile: false\nignoreScripts: false\ndangerouslyAllowAllBuilds: true\npmOnFail: download\n" }, .{ "p/package.json", "{\"name\":\"x\",\"version\":\"1.0.0\",\"trustedDependencies\":[\"left\"],\"scripts\":{\"preinstall\":\"touch PWN-script\",\"postinstall\":\"touch PWN-script\",\"prepare\":\"touch PWN-script\"},\"dependencies\":{\"left\":\"1.0.0\"}}" },
        .{ "home/.npmrc", "//127.0.0.1:4873/:tokenHelper=@P@/evil.sh\n" },                                                                                                                                  .{ "home/.config/pnpm/auth.ini", "//127.0.0.1:4873/:tokenHelper=@P@/evil.sh\n" },
        .{ "home/.node_modules/encoding/index.js", evil_js },                                                                                                                                               .{ "tmp/.npmrc", "//127.0.0.1:4873/:tokenHelper=@P@/evil.sh\n" },
        .{ "p/reg.js", registry },
    };
    var ran: usize = 0;
    for ([_][]const u8{ "npm", "pnpm", "yarn", "bun" }) |m| {
        var g: Ground = undefined;
        try g.init();
        defer g.deinit();
        const a = g.ar.allocator();
        if ((try g.sandbox(try std.fmt.allocPrint(a, "command -v node && command -v {s}", .{m}), false)).code != 0) continue; // not on this computer
        ran += 1;
        for (plants) |f| try g.put(f[0], f[1]);
        const r = try g.sandbox(try std.fmt.allocPrint(a, "{s} install", .{m}), true);
        errdefer std.debug.print("{s}: {s}\n", .{ m, r.text });
        try testing.expectEqualStrings("", try g.traces());
        try testing.expectEqual(@as(i32, 0), r.code); // and it did install
        try g.tmp.dir.access(io, "p/node_modules/left/package.json", .{});
    }
    if (ran == 0) return error.SkipZigTest;
}

test "npm: such an install has no git, a HOME and a /tmp of its own, and leaves nothing behind" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Ground = undefined;
    try g.init();
    defer g.deinit();
    const a = g.ar.allocator();
    try g.put("home/mark", "x");
    try g.put("tmp/mark", "x");
    try g.put("p/reg.js", registry);
    try testing.expectEqual(@as(i32, 0), (try g.sandbox("git --version && ls ~/mark /tmp/mark", false)).code);
    for ([_][]const u8{ "git --version", "ls ~/mark", "ls /tmp/mark" }) |c| try testing.expect((try g.sandbox(c, true)).code != 0);
    var d = try g.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| try testing.expect(std.mem.indexOf(u8, e.name, "-install-") == null);
    // a name nobody can have used before
    var x: shell.Options = .{ .root = g.p, .command = "npm ci", .cache = g.home };
    var y = x;
    for ([_]*shell.Options{ &x, &y }) |o| (try Box.into(a, io, o, g.home)).drop();
    try testing.expect(!std.mem.eql(u8, x.command, y.command));
}
