//! Which token a host gets, first found first:
//!
//! 1. the one given (`--token`), then the variable a mirror names
//!    (`issue.mirror.<name>.tokenEnv`), then the usual variables:
//!    `GH_TOKEN`, `GITHUB_TOKEN` (github.com); `GH_ENTERPRISE_TOKEN`,
//!    `GITHUB_ENTERPRISE_TOKEN` (other GitHub hosts); `GITEA_TOKEN`,
//!    `FORGEJO_TOKEN` (Gitea and Forgejo; only for the instance that
//!    `GITEA_INSTANCE_URL` or `GITEA_CLI_HOST` names, when one is set);
//!    Gitea and Forgejo also read upstream's token files,
//!    `~/.config/git-native-issue/<forge>-token`;
//! 2. the store (`git issue auth login`, store.zig);
//! 3. `git credential fill` for the host, never prompting;
//! 4. `gh auth token`, `gt auth token`;
//! 5. none: anonymous.
//!
//! `verify` asks the forge who a token is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const contract = @import("../import/contract.zig");
const store_mod = @import("store.zig");

pub const Source = enum {
    flag,
    env,
    upstream_file,
    store,
    git_credential,
    gh,
    gt,

    pub fn text(s: Source) []const u8 {
        return switch (s) {
            .flag => "--token",
            .env => "the environment",
            .upstream_file => "git-native-issue's token file",
            .store => "git issue auth login",
            .git_credential => "git credential",
            .gh => "gh auth token",
            .gt => "gt auth token",
        };
    }
};

pub const Credential = struct {
    token: []const u8,
    source: Source,
    /// Where exactly: the variable's name, the store's path, the tool.
    from: []const u8,
    login: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},
};

pub const Options = struct {
    /// `--token`.
    token: ?[]const u8 = null,
    /// A variable to read first (a mirror's `tokenEnv`).
    token_env: ?[]const u8 = null,
    /// The store's entries, when loaded; null skips it.
    store: ?store_mod.File = null,
    store_path: []const u8 = "credentials.zon",
    /// The store's entry for this account; null: the host's first.
    login: ?[]const u8 = null,
    /// Upstream's `~/.config/git-native-issue/<forge>-token`.
    upstream_files: bool = true,
    git_credential: bool = true,
    tools: bool = true,
    git: []const u8 = "git",
    gh: []const u8 = "gh",
    gt: []const u8 = "gt",
    /// Of each helper run.
    timeout: Io.Duration = .fromSeconds(20),

    /// `gh` and `gt` as git config names them (`issue.gh`, `issue.gt`).
    pub fn toolsFromConfig(o: *Options, arena: Allocator, backend: anytype) void {
        if (backend.configGet(arena, "issue.gh") catch null) |v| o.gh = v;
        if (backend.configGet(arena, "issue.gt") catch null) |v| o.gt = v;
    }
};

/// The usual variables for a host, in order.
pub fn envVars(forge: contract.Forge, host: []const u8) []const []const u8 {
    return switch (forge) {
        .github => if (std.ascii.eqlIgnoreCase(host, "github.com"))
            &.{ "GH_TOKEN", "GITHUB_TOKEN" }
        else
            &.{ "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN" },
        .gitea => &.{"GITEA_TOKEN"},
        .forgejo => &.{"FORGEJO_TOKEN"},
    };
}

pub fn resolve(
    io: Io,
    arena: Allocator,
    environ: *const Environ.Map,
    forge: contract.Forge,
    host: []const u8,
    o: Options,
) Allocator.Error!?Credential {
    if (nonBlank(o.token)) |t| return .{ .token = t, .source = .flag, .from = "--token" };
    if (o.token_env) |name| if (nonBlank(environ.get(name))) |t|
        return .{ .token = t, .source = .env, .from = name };
    if (forge == .github or giteaVarsFor(environ, forge, host)) for (envVars(forge, host)) |name| {
        if (nonBlank(environ.get(name))) |t| return .{ .token = t, .source = .env, .from = name };
    };
    if (o.store) |f| if (store_mod.find(f, host, o.login)) |e| if (nonBlank(e.token)) |t|
        return .{
            .token = t,
            .source = .store,
            .from = o.store_path,
            .login = if (e.login.len > 0) e.login else null,
            .scopes = e.scopes,
        };
    if (o.git_credential) if (try gitCredential(io, arena, environ, host, o)) |c| return c;
    if (o.upstream_files and forge != .github and giteaVarsFor(environ, forge, host)) {
        if (try upstreamFile(io, arena, environ, forge)) |c| return c;
    }
    if (o.tools) {
        const out = switch (forge) {
            .github => try runTool(io, arena, environ, &.{
                o.gh, "auth", "token", "--hostname", hostOnly(host),
            }, null, o.timeout),
            .gitea, .forgejo => try runTool(io, arena, environ, &.{
                o.gt,
                "auth",
                "token",
                "--host",
                try std.fmt.allocPrint(arena, "https://{s}", .{host}),
                "--no-input",
            }, null, o.timeout),
        };
        if (out) |text| if (nonBlank(firstLine(text))) |t| return .{
            .token = t,
            .source = if (forge == .github) .gh else .gt,
            .from = if (forge == .github) o.gh else o.gt,
        };
    }
    return null;
}

fn upstreamFile(
    io: Io,
    arena: Allocator,
    environ: *const Environ.Map,
    forge: contract.Forge,
) Allocator.Error!?Credential {
    const home = environ.get("HOME") orelse return null;
    const path = try std.fmt.allocPrint(arena, "{s}/.config/git-native-issue/{s}-token", .{
        home, @tagName(forge),
    });
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    const t = nonBlank(data) orelse return null;
    return .{ .token = t, .source = .upstream_file, .from = path };
}

/// Unscoped credentials belong only to the configured instance or the
/// forge's default host. Compare the instance path as well as the host.
fn giteaVarsFor(environ: *const Environ.Map, forge: contract.Forge, host: []const u8) bool {
    const vars: []const []const u8 = switch (forge) {
        .gitea => &.{ "GITEA_INSTANCE_URL", "GITEA_CLI_HOST" },
        .forgejo => &.{ "FORGEJO_INSTANCE_URL", "FORGEJO_CLI_HOST" },
        .github => unreachable,
    };
    for (vars) |name| {
        const v = nonBlank(environ.get(name)) orelse continue;
        var h = v;
        if (std.mem.find(u8, h, "://")) |p| h = h[p + 3 ..];
        h = std.mem.trimEnd(u8, h, "/");
        return std.ascii.eqlIgnoreCase(h, host);
    }
    return std.ascii.eqlIgnoreCase(forge.defaultHost(), host);
}

fn gitCredential(
    io: Io,
    arena: Allocator,
    environ: *const Environ.Map,
    host: []const u8,
    o: Options,
) Allocator.Error!?Credential {
    var input: std.ArrayList(u8) = .empty;
    try input.print(arena, "protocol=https\nhost={s}\n", .{hostOnly(host)});
    if (std.mem.findScalar(u8, host, '/')) |s|
        try input.print(arena, "path={s}\n", .{host[s + 1 ..]});
    try input.appendSlice(arena, "\n");
    const out = try runTool(io, arena, environ, &.{
        o.git, "-c", "credential.interactive=false", "credential", "fill",
    }, input.items, o.timeout) orelse return null;
    var password: ?[]const u8 = null;
    var username: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "password=")) password = line["password=".len..];
        if (std.mem.startsWith(u8, line, "username=")) username = line["username=".len..];
    }
    const t = nonBlank(password) orelse return null;
    return .{ .token = t, .source = .git_credential, .from = "git credential", .login = username };
}

/// A helper's stdout, when it exits 0; null when it can't run, fails or
/// takes too long. Nothing prompts: no terminal, no askpass.
fn runTool(
    io: Io,
    arena: Allocator,
    environ: *const Environ.Map,
    argv: []const []const u8,
    stdin: ?[]const u8,
    timeout: Io.Duration,
) Allocator.Error!?[]const u8 {
    var env = try environ.clone(arena);
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GCM_INTERACTIVE", "never");
    try env.put("GH_PROMPT_DISABLED", "1");
    try env.put("NO_COLOR", "1");
    _ = env.swapRemove("GIT_ASKPASS");
    _ = env.swapRemove("SSH_ASKPASS");
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = if (stdin != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer child.kill(io);
    if (stdin) |data| {
        var buf: [1024]u8 = undefined;
        var w = child.stdin.?.writerStreaming(io, &buf);
        w.interface.writeAll(data) catch return null;
        w.interface.flush() catch return null;
        child.stdin.?.close(io);
        child.stdin = null;
    }
    const by = (Io.Timeout{ .duration = .{ .raw = timeout, .clock = .awake } }).toDeadline(io);
    var mr_buffer: Io.File.MultiReader.Buffer(1) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(arena, io, mr_buffer.toStreams(), &.{child.stdout.?});
    defer mr.deinit();
    while (true) {
        mr.fill(64, by) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return null,
        };
        if (mr.reader(0).buffered().len > 64 * 1024) return null;
    }
    const out = mr.toOwnedSlice(0) catch return null;
    const term = child.wait(io) catch return null;
    return switch (term) {
        .exited => |code| if (code == 0) out else null,
        else => null,
    };
}

fn nonBlank(s: ?[]const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s orelse return null, " \t\r\n");
    return if (t.len == 0) null else t;
}

fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
}

/// `host[:port]` without a base path.
fn hostOnly(host: []const u8) []const u8 {
    return host[0 .. std.mem.findScalar(u8, host, '/') orelse host.len];
}

/// Where to make a token, with the scopes ticked where the page takes
/// them.
pub fn tokenPage(
    arena: Allocator,
    forge: contract.Forge,
    host: []const u8,
) Allocator.Error![]const u8 {
    return switch (forge) {
        .github => std.fmt.allocPrint(
            arena,
            "https://{s}/settings/tokens/new?scopes=repo&description=git-issue",
            .{host},
        ),
        .gitea, .forgejo => std.fmt.allocPrint(arena, "https://{s}/user/settings/applications", .{
            host,
        }),
    };
}

/// The scopes to tick, as the forge's token page names them.
pub fn neededScopes(forge: contract.Forge) []const u8 {
    return switch (forge) {
        .github => "repo (public_repo is enough for public repositories)",
        .gitea, .forgejo => "write:issue, write:repository and read:user",
    };
}

/// Who a token is, as the forge says.
pub const Who = struct {
    login: []const u8,
    /// GitHub classic tokens' `X-OAuth-Scopes`; empty when not said.
    scopes: []const []const u8,
    /// Set when the scopes are known and too few: what is missing.
    missing: ?[]const u8 = null,
};

/// `GET /user` over `transport` (with the token to check in it).
/// NotSignedIn when the forge refuses it; its `problem` says why.
pub fn verify(
    transport: anytype,
    arena: Allocator,
    forge: contract.Forge,
) contract.SourceError!Who {
    const r = try transport.get(arena, "user");
    switch (r.status) {
        200 => {},
        401 => return error.NotSignedIn,
        403 => return error.Forbidden,
        else => return error.BadResponse,
    }
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, r.body, .{}) catch
        return error.BadResponse;
    if (v != .object) return error.BadResponse;
    const login = v.object.get("login") orelse return error.BadResponse;
    if (login != .string) return error.BadResponse;
    var scopes: std.ArrayList([]const u8) = .empty;
    if (r.scopes) |text| {
        var it = std.mem.tokenizeAny(u8, text, ", ");
        while (it.next()) |s| try scopes.append(arena, s);
    }
    var who: Who = .{ .login = login.string, .scopes = scopes.items };
    if (forge == .github and r.scopes != null) {
        const enough = for (scopes.items) |s| {
            if (std.mem.eql(u8, s, "repo") or std.mem.eql(u8, s, "public_repo")) break true;
        } else false;
        if (!enough) who.missing = "repo";
    }
    return who;
}

const testing = std.testing;

fn got(
    a: Allocator,
    env: *const Environ.Map,
    forge: contract.Forge,
    host: []const u8,
    o: Options,
) !Credential {
    return (try resolve(testing.io, a, env, forge, host, o)) orelse error.TestExpectedToken;
}

test "resolve: the order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const none: Options = .{
        .upstream_files = false,
        .git_credential = false,
        .tools = false,
    };
    try testing.expect(try resolve(testing.io, a, &env, .github, "github.com", none) == null);

    const f = try store_mod.put(a, .{}, .{ .host = "github.com", .login = "octo", .token = "s" });
    var o = none;
    o.store = f;
    const s = (try resolve(testing.io, a, &env, .github, "github.com", o)).?;
    try testing.expectEqual(Source.store, s.source);
    try testing.expectEqualStrings("octo", s.login.?);

    try env.put("GITHUB_TOKEN", "e2");
    try testing.expectEqualStrings("e2", (try got(a, &env, .github, "github.com", o)).token);
    try env.put("GH_TOKEN", " e1\n");
    try testing.expectEqualStrings("e1", (try got(a, &env, .github, "github.com", o)).token);
    // Not for another GitHub host.
    try testing.expect(try resolve(testing.io, a, &env, .github, "ghe.example.com", none) == null);
    try env.put("MIRROR_TOKEN", "m");
    o.token_env = "MIRROR_TOKEN";
    try testing.expectEqualStrings("m", (try got(a, &env, .github, "github.com", o)).token);
    o.token = "flag";
    try testing.expectEqual(Source.flag, (try got(a, &env, .github, "github.com", o)).source);

    try env.put("GITEA_TOKEN", "g");
    try testing.expect(try resolve(testing.io, a, &env, .forgejo, "codeberg.org", none) == null);
    try testing.expect(try resolve(testing.io, a, &env, .gitea, "git.example.com", none) == null);
    try env.put("GITEA_INSTANCE_URL", "https://git.example.com/gitea/");
    try testing.expect(try resolve(testing.io, a, &env, .gitea, "git.example.com", none) == null);
    const gitea = try got(a, &env, .gitea, "git.example.com/gitea", none);
    try testing.expectEqualStrings("g", gitea.token);
    try env.put("FORGEJO_TOKEN", "f");
    try testing.expectEqualStrings("f", (try got(a, &env, .forgejo, "codeberg.org", none)).token);
}

test "resolve: git credential and the CLIs, faked" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const script = struct {
        fn make(dir: Io.Dir, name: []const u8, body: []const u8) !void {
            const f = try dir.createFile(testing.io, name, .{ .permissions = .fromMode(0o755) });
            defer f.close(testing.io);
            try f.writeStreamingAll(testing.io, body);
        }
    }.make;
    // A helper that knows codeberg.org only, and checks it isn't asked to prompt.
    try script(tmp.dir, "git",
        \\#!/bin/sh
        \\input=$(cat)
        \\[ "$GIT_TERMINAL_PROMPT" = 0 ] || exit 3
        \\case "$input" in *host=codeberg.org*) ;; *) exit 128 ;; esac
        \\printf 'protocol=https\nhost=codeberg.org\nusername=fj\npassword=from-git\n'
        \\
    );
    try script(tmp.dir, "gh", "#!/bin/sh\n[ \"$4\" = github.com ] && echo from-gh\n");
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const o: Options = .{
        .git = try std.fs.path.join(a, &.{ root, "git" }),
        .gh = try std.fs.path.join(a, &.{ root, "gh" }),
        .gt = try std.fs.path.join(a, &.{ root, "nonexistent-gt" }),
    };
    const c = (try resolve(testing.io, a, &env, .forgejo, "codeberg.org", o)).?;
    try testing.expectEqual(Source.git_credential, c.source);
    try testing.expectEqualStrings("from-git", c.token);
    try testing.expectEqualStrings("fj", c.login.?);
    const g = (try resolve(testing.io, a, &env, .github, "github.com", o)).?;
    try testing.expectEqual(Source.gh, g.source);
    try testing.expectEqualStrings("from-gh", g.token);
    try testing.expect(try resolve(testing.io, a, &env, .gitea, "gitea.com", o) == null);
}

test verify {
    const http_mod = @import("../import/http.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var server: http_mod.TestServer = undefined;
    var routes = [_]http_mod.TestServer.Route{
        .{ .target = "/user", .body = "{\"login\":\"octo\"}", .headers = &.{
            .{ .name = "X-OAuth-Scopes", .value = "gist, read:user" },
        } },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try http_mod.Http.init(testing.io, testing.allocator, &env, .{
        .forge = .github,
        .host = "github.com",
        .token = "tok",
        .api = try server.origin(a),
    });
    defer t.deinit();
    const who = try verify(&t, a, .github);
    try testing.expectEqualStrings("octo", who.login);
    try testing.expectEqual(@as(usize, 2), who.scopes.len);
    try testing.expectEqualStrings("repo", who.missing.?);
    routes[0].status = 401;
    try testing.expectError(error.NotSignedIn, verify(&t, a, .github));
}
