//! `git issue auth`: the tokens git issue uses for GitHub, Gitea and
//! Forgejo over HTTP (docs/auth.md). Tokens only: a personal access token
//! made on the forge's page, checked, and saved in the user's config.

const std = @import("std");
const builtin = @import("builtin");
const issuez = @import("issuez");
const context = @import("../context.zig");
const common = @import("../common.zig");
const cmd_import = @import("import.zig");
const forge_mod = @import("../forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const Http = imp.Http;
const store = issuez.auth.store;
const token_mod = issuez.auth.token;

pub const help =
    \\usage: git issue auth login [--host <host>] [--forge <forge>] [--with-token]
    \\       git issue auth status [--host <host>]
    \\       git issue auth logout [--host <host>] [--login <login>]
    \\       git issue auth token [--host <host>]
    \\
    \\Tokens for GitHub, Gitea and Forgejo, for import, export, mirror and
    \\sync over HTTP. Which one a host gets, first found first: --token or a
    \\mirror's tokenEnv; GH_TOKEN or GITHUB_TOKEN (github.com),
    \\GH_ENTERPRISE_TOKEN or GITHUB_ENTERPRISE_TOKEN (other GitHub hosts),
    \\GITEA_TOKEN (Gitea), FORGEJO_TOKEN (Forgejo);
    \\the one auth login saved; git's credential helper; gh's or gt's login.
    \\See docs/auth.md.
    \\
    \\login   save a personal access token for a host: it says where to make
    \\        one and which scopes it needs, reads it (hidden, or from stdin
    \\        with --with-token), checks it with the forge and saves it in
    \\        <config>/git-issue/credentials.zon, readable by you only
    \\status  each host with a token: the account, where the token comes
    \\        from and its scopes; every token is checked with its forge
    \\logout  forget the saved token of a host (revoke it on the forge too)
    \\token   print the token a host gets, for scripts
    \\
    \\Options:
    \\   --host <host>     The forge: github.com, codeberg.org,
    \\                     git.example.com:3000 (default: the remote's, else
    \\                     github.com)
    \\   --forge <forge>   github, gitea or forgejo, for a host git issue
    \\                     can't tell by itself
    \\   --with-token      login: read the token from stdin
    \\   --login <login>   logout: only this account's token
    \\   -h, --help        Show this help
    \\
;

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const sub = if (argv.len > 0) argv[0] else {
        ctx.out.writeAll(help) catch {};
        return common.exit_error;
    };
    if (common.isHelp(sub)) {
        ctx.out.writeAll(help) catch {};
        return common.exit_ok;
    }
    const Sub = enum { login, status, logout, token };
    const which = std.meta.stringToEnum(Sub, sub) orelse {
        ctx.err.print("error: unknown auth command '{s}': login, status, logout or token\n", .{
            sub,
        }) catch {};
        return common.exit_error;
    };
    var host: ?[]const u8 = null;
    var forge_text: ?[]const u8 = null;
    var login: ?[]const u8 = null;
    var with_token = false;
    if (common.parseArgs(ctx, argv[1..], .{
        .command = "auth",
        .help = help,
        .positionals = .none,
        .flags = &.{
            .{ "--host", .{ .text = &host } },
            .{ "--forge", .{ .text = &forge_text } },
            .{ "--login", .{ .text = &login } },
            .{ "--with-token", .{ .on = &with_token } },
        },
    })) |exit| return exit;
    const forge: ?contract.Forge = if (forge_text) |f|
        std.meta.stringToEnum(contract.Forge, f) orelse
            return common.fail(ctx.err, "error: --forge must be github, gitea or forgejo\n")
    else
        null;
    const h = if (host) |x| hostOf(x) orelse {
        ctx.err.print("error: --host: not a host: {s}\n", .{x}) catch {};
        return common.exit_error;
    } else null;
    return switch (which) {
        .login => loginCmd(B, ctx, h orelse defaultHost(B, ctx), forge, with_token),
        .status => statusCmd(B, ctx, h, forge),
        .logout => logoutCmd(B, ctx, h orelse defaultHost(B, ctx), forge, login),
        .token => tokenCmd(B, ctx, h orelse defaultHost(B, ctx), forge),
    };
}

/// `https://git.example.com/` → `git.example.com`; a base path stays.
fn hostOf(text: []const u8) ?[]const u8 {
    var rest = text;
    if (std.mem.find(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    rest = std.mem.trimEnd(u8, rest, "/");
    if (rest.len == 0 or std.mem.findAny(u8, rest, " \t\r\n@?#") != null) return null;
    return rest;
}

/// The host of the remote sync uses, when it is a forge's; else
/// github.com.
fn defaultHost(comptime B: type, ctx: *context.Context(B)) []const u8 {
    const fallback = "github.com";
    const backend = ctx.backend catch return fallback;
    const arena = ctx.arena;
    const name = (issuez.sync.defaultRemote(B, arena, backend) catch return fallback) orelse
        return fallback;
    const key = std.fmt.allocPrint(arena, "remote.{s}.url", .{name}) catch return fallback;
    const url = (backend.configGet(arena, key) catch return fallback) orelse return fallback;
    const r = (imp.cli.parseRemoteUrl(arena, url) catch return fallback) orelse return fallback;
    return r.host;
}

fn httpFor(
    ctx: anytype,
    forge: contract.Forge,
    host: []const u8,
    token: ?[]const u8,
) ?*Http {
    const t = ctx.arena.create(Http) catch return null;
    t.* = Http.init(ctx.io, ctx.gpa, ctx.environ_map, .{
        .forge = forge,
        .host = host,
        .token = token,
        .api = forge_mod.apiOverride(ctx.environ_map),
        .timeout = .fromSeconds(30),
    }) catch return null;
    return t;
}

/// Which forge serves `host`: the one given, the one its name says, the
/// one its `/api/v1/version` says; else GitHub (Enterprise).
fn forgeOf(ctx: anytype, host: []const u8, given: ?contract.Forge) contract.Forge {
    if (given) |f| return f;
    if (imp.cli.forgeOfHost(host)) |f| return f;
    const t = httpFor(ctx, .gitea, host, null) orelse return .github;
    defer t.deinit();
    return (imp.cli.probeGitea(t, ctx.arena) catch null) orelse .github;
}

const Loaded = struct { path: []const u8, file: store.File };

/// The store; errors are printed and give null.
fn loadStore(ctx: anytype) ?Loaded {
    const path = (store.path(ctx.arena, ctx.environ_map) catch {
        _ = common.oom(ctx.err);
        return null;
    }) orelse {
        _ = common.fail(ctx.err, "error: no config folder to keep tokens in (HOME isn't set)\n");
        return null;
    };
    const file = store.load(ctx.io, ctx.arena, path) catch |err| {
        switch (err) {
            error.TooOpen => ctx.err.print(
                "error: others may read {s}; make it yours only: chmod 600 '{s}'\n",
                .{ path, path },
            ) catch {},
            error.Malformed => ctx.err.print(
                "error: {s} isn't a credentials file git issue can read\n",
                .{path},
            ) catch {},
            else => ctx.err.print("error: can't read {s} ({t})\n", .{ path, err }) catch {},
        }
        return null;
    };
    return .{ .path = path, .file = file };
}

fn loginCmd(
    comptime B: type,
    ctx: *context.Context(B),
    host: []const u8,
    given: ?contract.Forge,
    with_token: bool,
) u8 {
    const arena = ctx.arena;
    const loaded = loadStore(ctx) orelse return common.exit_error;
    const forge = forgeOf(ctx, host, given);
    const page = token_mod.tokenPage(arena, forge, host) catch return common.oom(ctx.err);
    const token_text = if (with_token)
        ctx.readStdin(64 * 1024) catch
            return common.fail(ctx.err, "error: can't read the token from stdin\n")
    else blk: {
        ctx.err.print(
            "To sign in to {s} ({s}), make a personal access token at\n  {s}\n" ++
                "with the scopes {s}.\n",
            .{ host, forge.displayName(), page, token_mod.neededScopes(forge) },
        ) catch {};
        break :blk readHidden(ctx, "Paste the token: ") orelse return common.fail(
            ctx.err,
            "error: no terminal to read the token from; pipe it in with --with-token\n",
        );
    };
    const tok = std.mem.trim(u8, token_text, " \t\r\n");
    if (tok.len == 0) return common.fail(ctx.err, "error: no token given\n");
    if (std.mem.findAny(u8, tok, " \t\r\n") != null)
        return common.fail(ctx.err, "error: a token is one word; this has spaces or lines\n");

    const t = httpFor(ctx, forge, host, tok) orelse return common.oom(ctx.err);
    defer t.deinit();
    const who = token_mod.verify(t, arena, forge) catch |err| {
        switch (err) {
            error.NotSignedIn => ctx.err.print("error: {s} refused the token\n", .{host}) catch {},
            error.OutOfMemory => return common.oom(ctx.err),
            else => ctx.err.print("error: can't check the token with {s}: {s}\n", .{
                host, if (t.problem().len > 0) t.problem() else @errorName(err),
            }) catch {},
        }
        return common.exit_error;
    };
    if (who.missing) |m| {
        ctx.err.print(
            "error: the token lacks the scope {s}; make one with it at\n  {s}\n",
            .{ m, page },
        ) catch {};
        return common.exit_error;
    }
    const ns = std.Io.Clock.real.now(ctx.io).nanoseconds;
    const file = store.put(arena, loaded.file, .{
        .host = host,
        .login = who.login,
        .token = tok,
        .scopes = who.scopes,
        .saved = @intCast(@divFloor(ns, std.time.ns_per_s)),
    }) catch return common.oom(ctx.err);
    store.save(ctx.io, arena, loaded.path, file) catch |err| {
        ctx.err.print("error: can't save {s} ({t})\n", .{ loaded.path, err }) catch {};
        return common.exit_error;
    };
    ctx.out.print("Signed in to {s} as {s}; the token is in {s}\n", .{
        host, who.login, loaded.path,
    }) catch {};
    noteEnvironment(ctx, forge, host);
    return common.exit_ok;
}

/// A variable that wins over the saved token.
fn noteEnvironment(ctx: anytype, forge: contract.Forge, host: []const u8) void {
    for (token_mod.envVars(forge, host)) |name| if (ctx.environ_map.get(name)) |v| if (v.len > 0) {
        ctx.err.print("note: {s} is set, and is used before the saved token\n", .{name}) catch {};
        return;
    };
}

fn statusCmd(
    comptime B: type,
    ctx: *context.Context(B),
    only: ?[]const u8,
    given: ?contract.Forge,
) u8 {
    const arena = ctx.arena;
    const loaded = loadStore(ctx);
    const Host = struct { name: []const u8, forge: ?contract.Forge = null };
    var hosts: std.ArrayList(Host) = .empty;
    const add = struct {
        fn f(list: *std.ArrayList(Host), a: std.mem.Allocator, h: Host) !void {
            for (list.items) |x| if (std.ascii.eqlIgnoreCase(x.name, h.name)) return;
            try list.append(a, h);
        }
    }.f;
    if (only) |h| {
        add(&hosts, arena, .{ .name = h }) catch return common.oom(ctx.err);
    } else {
        if (loaded) |l| for (l.file.entries) |e|
            add(&hosts, arena, .{ .name = e.host }) catch return common.oom(ctx.err);
        for ([_][]const u8{ "GH_TOKEN", "GITHUB_TOKEN" }) |name| if (ctx.environ_map.get(name)) |_|
            add(&hosts, arena, .{ .name = "github.com" }) catch return common.oom(ctx.err);
        // The forges .gitissuez mirrors to.
        if (ctx.backend) |backend| {
            const rc = issuez.repo_config.load(B, arena, backend) catch null;
            if (rc) |c| for (c.mirrors) |m| {
                const r = m.repository() catch continue;
                add(&hosts, arena, .{ .name = r.host, .forge = r.forge }) catch
                    return common.oom(ctx.err);
            };
        } else |_| {}
        add(&hosts, arena, .{ .name = defaultHost(B, ctx) }) catch return common.oom(ctx.err);
    }
    var failed = false;
    for (hosts.items) |entry| {
        const host = entry.name;
        const forge = forgeOf(ctx, host, given orelse entry.forge);
        const c = token_mod.resolve(ctx.io, arena, ctx.environ_map, forge, host, .{
            .store = if (loaded) |l| l.file else null,
            .store_path = if (loaded) |l| l.path else "",
            .gh = cmd_import.toolPath(B, ctx, .github) orelse "gh",
            .gt = cmd_import.toolPath(B, ctx, .gitea) orelse "gt",
        }) catch return common.oom(ctx.err);
        ctx.out.print("{s} ({s})\n", .{ host, forge.displayName() }) catch {};
        const cred = c orelse {
            ctx.out.writeAll("  no token: anonymous, public repositories only\n") catch {};
            continue;
        };
        ctx.out.print("  token:   {s} ({s})\n", .{ cred.from, cred.source.text() }) catch {};
        const t = httpFor(ctx, forge, host, cred.token) orelse return common.oom(ctx.err);
        defer t.deinit();
        const who = token_mod.verify(t, arena, forge) catch |err| {
            failed = true;
            switch (err) {
                error.NotSignedIn => ctx.out.writeAll("  refused by the forge\n") catch {},
                error.OutOfMemory => return common.oom(ctx.err),
                else => ctx.out.print("  can't check it: {s}\n", .{
                    if (t.problem().len > 0) t.problem() else @errorName(err),
                }) catch {},
            }
            continue;
        };
        ctx.out.print("  account: {s}\n", .{who.login}) catch {};
        const scopes = if (who.scopes.len > 0) who.scopes else cred.scopes;
        if (scopes.len > 0) {
            ctx.out.writeAll("  scopes: ") catch {};
            for (scopes, 0..) |s, n|
                ctx.out.print("{s} {s}", .{ if (n > 0) "," else "", s }) catch {};
            ctx.out.writeAll("\n") catch {};
        }
        if (who.missing) |m| {
            failed = true;
            ctx.out.print("  missing the scope {s}\n", .{m}) catch {};
        }
    }
    return if (failed) common.exit_error else common.exit_ok;
}

fn logoutCmd(
    comptime B: type,
    ctx: *context.Context(B),
    host: []const u8,
    given: ?contract.Forge,
    login: ?[]const u8,
) u8 {
    const arena = ctx.arena;
    const loaded = loadStore(ctx) orelse return common.exit_error;
    var n: usize = 0;
    const file = store.remove(arena, loaded.file, host, login, &n) catch
        return common.oom(ctx.err);
    if (n == 0) {
        ctx.err.print("error: no saved token for {s}{s}{s}\n", .{
            host, if (login != null) " and " else "", login orelse "",
        }) catch {};
        return common.exit_error;
    }
    store.save(ctx.io, arena, loaded.path, file) catch |err| {
        ctx.err.print("error: can't save {s} ({t})\n", .{ loaded.path, err }) catch {};
        return common.exit_error;
    };
    const forge = given orelse imp.cli.forgeOfHost(host) orelse .github;
    ctx.out.print(
        "Forgot the token for {s}; it still works until you revoke it on the forge{s}\n",
        .{ host, if (forge == .github) " (github.com/settings/tokens)" else "" },
    ) catch {};
    noteEnvironment(ctx, forge, host);
    return common.exit_ok;
}

fn tokenCmd(
    comptime B: type,
    ctx: *context.Context(B),
    host: []const u8,
    given: ?contract.Forge,
) u8 {
    const loaded = loadStore(ctx);
    const forge = given orelse imp.cli.forgeOfHost(host) orelse forgeOf(ctx, host, null);
    const c = token_mod.resolve(ctx.io, ctx.arena, ctx.environ_map, forge, host, .{
        .store = if (loaded) |l| l.file else null,
        .store_path = if (loaded) |l| l.path else "",
        .gh = cmd_import.toolPath(B, ctx, .github) orelse "gh",
        .gt = cmd_import.toolPath(B, ctx, .gitea) orelse "gt",
    }) catch return common.oom(ctx.err);
    const cred = c orelse {
        ctx.err.print("error: no token for {s}; run `git issue auth login --host {s}`\n", .{
            host, host,
        }) catch {};
        return common.exit_error;
    };
    ctx.out.print("{s}\n", .{cred.token}) catch {};
    return common.exit_ok;
}

/// A line typed without echo; null without a terminal.
fn readHidden(ctx: anytype, prompt: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const io = ctx.io;
    const stdin = std.Io.File.stdin();
    if (!(stdin.isTty(io) catch false)) return null;
    const old = std.posix.tcgetattr(stdin.handle) catch return null;
    var quiet = old;
    quiet.lflag.ECHO = false;
    std.posix.tcsetattr(stdin.handle, .FLUSH, quiet) catch return null;
    defer std.posix.tcsetattr(stdin.handle, .FLUSH, old) catch {};
    ctx.err.writeAll(prompt) catch {};
    ctx.err.flush() catch {};
    var buf: [4096]u8 = undefined;
    var r = stdin.readerStreaming(io, &buf);
    const line = r.interface.takeDelimiter('\n') catch null;
    ctx.err.writeAll("\n") catch {};
    const l = line orelse return null;
    return ctx.arena.dupe(u8, l) catch null;
}

test hostOf {
    const t = std.testing;
    try t.expectEqualStrings("codeberg.org", hostOf("https://codeberg.org/").?);
    try t.expectEqualStrings("git.example.com:3000/sub", hostOf("git.example.com:3000/sub").?);
    try t.expect(hostOf("a b") == null);
}
