//! Transports over the forges' own CLIs: `gh api` for GitHub, `gt api`
//! (gitea/cli) for Gitea and Forgejo. One request per run. They sign in
//! with the CLI's own login and never prompt: stdin is closed, prompts
//! are turned off, and a missing login is NotSignedIn with the command to
//! run.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const contract = @import("contract.zig");
const head_mod = @import("head.zig");

pub const parseHead = head_mod.parse;
pub const nextLink = head_mod.nextLink;

pub const Tool = enum {
    gh,
    gt,

    pub fn of(forge: contract.Forge) Tool {
        return switch (forge) {
            .github => .gh,
            .gitea, .forgejo => .gt,
        };
    }

    pub fn installHint(t: Tool) []const u8 {
        return switch (t) {
            .gh => "install GitHub's CLI, gh: https://cli.github.com",
            .gt => "install Gitea's CLI, gt: https://gitea.com/gitea/cli",
        };
    }
};

pub const Options = struct {
    tool: Tool,
    /// The program: a name looked up on PATH, or a path. Default: the
    /// tool's name.
    exe: ?[]const u8 = null,
    /// The instance, without scheme: `github.com`, `codeberg.org`.
    host: []const u8,
    /// gt only: a token for the instance, passed as `GITEA_TOKEN` in the
    /// child's environment, never on its command line.
    token: ?[]const u8 = null,
    /// Of one request, start to exit.
    timeout: Io.Duration = .fromSeconds(600),
    /// Once it reads true, a running request is killed: Canceled.
    cancel: ?*const std.atomic.Value(bool) = null,
};

const max_output_bytes = 64 * 1024 * 1024;
const cancel_poll: Io.Duration = .fromMilliseconds(50);

pub const Cli = struct {
    pub const Error = contract.SourceError;

    io: Io,
    gpa: Allocator,
    options: Options,
    env: std.process.Environ.Map,
    problem_buf: [512]u8 = undefined,
    problem_len: usize = 0,

    /// `environ` is copied, with the variables that keep the CLI quiet.
    pub fn init(
        io: Io,
        gpa: Allocator,
        environ: *const std.process.Environ.Map,
        options: Options,
    ) Allocator.Error!Cli {
        var env = try environ.clone(gpa);
        errdefer env.deinit();
        try env.put("NO_COLOR", "1");
        try env.put("CLICOLOR", "0");
        switch (options.tool) {
            .gh => {
                try env.put("GH_PROMPT_DISABLED", "1");
                try env.put("GH_NO_UPDATE_NOTIFIER", "1");
                try env.put("GH_PAGER", "cat");
                try env.put("GH_SPINNER_DISABLED", "1");
            },
            .gt => if (options.token) |t| try env.put("GITEA_TOKEN", t),
        }
        return .{ .io = io, .gpa = gpa, .options = options, .env = env };
    }

    pub fn deinit(self: *Cli) void {
        self.env.deinit();
        self.* = undefined;
    }

    pub fn problem(self: *const Cli) []const u8 {
        return self.problem_buf[0..self.problem_len];
    }

    fn fail(self: *Cli, err: Error, comptime fmt: []const u8, args: anytype) Error {
        const text = std.fmt.bufPrint(&self.problem_buf, fmt, args) catch self.problem_buf[0..];
        self.problem_len = text.len;
        return err;
    }

    fn exe(self: *const Cli) []const u8 {
        return self.options.exe orelse @tagName(self.options.tool);
    }

    /// The argv of a GET of `target`: a path under the API root
    /// (`repos/o/r/issues?state=open`) or a URL from a `Link` header.
    pub fn argv(
        self: *const Cli,
        arena: Allocator,
        target: []const u8,
    ) Allocator.Error![]const []const u8 {
        const url = std.mem.startsWith(u8, target, "https://") or
            std.mem.startsWith(u8, target, "http://");
        const gh_literal = url or std.mem.eql(u8, target, "graphql");
        return switch (self.options.tool) {
            .gh => try arena.dupe([]const u8, &.{
                self.exe(),
                "api",
                "--hostname",
                self.options.host,
                "--method",
                "GET",
                "--include",
                if (gh_literal) target else try std.fmt.allocPrint(arena, "/{s}", .{target}),
            }),
            .gt => try arena.dupe([]const u8, &.{
                self.exe(),
                "api",
                "--host",
                try std.fmt.allocPrint(arena, "https://{s}", .{self.options.host}),
                "--no-input",
                "--method",
                "GET",
                "--include",
                target,
            }),
        };
    }

    pub fn get(self: *Cli, arena: Allocator, target: []const u8) Error!contract.Response {
        return self.request(arena, try self.argv(arena, target), null);
    }

    /// A write: `method` with the JSON `body` on the CLI's stdin
    /// (`--input -`), never on its command line.
    pub fn send(
        self: *Cli,
        arena: Allocator,
        method: contract.Method,
        target: []const u8,
        body: ?[]const u8,
    ) Error!contract.Response {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, try self.argv(arena, target));
        // In place of GET, before the endpoint (the last word).
        const endpoint = args.pop().?;
        for (args.items, 0..) |a, n| if (std.mem.eql(u8, a, "GET")) {
            args.items[n] = @tagName(method);
        };
        if (body != null) try args.appendSlice(arena, &.{ "--input", "-" });
        try args.append(arena, endpoint);
        return self.request(arena, args.items, body);
    }

    /// A body that isn't JSON (a multipart upload), with its type.
    pub fn upload(
        self: *Cli,
        arena: Allocator,
        target: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) Error!contract.Response {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, try self.argv(arena, target));
        const endpoint = args.pop().?;
        for (args.items, 0..) |a, n| if (std.mem.eql(u8, a, "GET")) {
            args.items[n] = "POST";
        };
        const header = try std.fmt.allocPrint(arena, "Content-Type: {s}", .{content_type});
        try args.appendSlice(arena, &.{ "--header", header, "--input", "-", endpoint });
        return self.request(arena, args.items, body);
    }

    /// The bytes at a URL, with curl (the CLIs only fetch API URLs): at
    /// most `max` of them, else Rejected. Asset URLs are untrusted; never
    /// pass the API credential to curl. Use HTTP transport for private assets.
    pub fn download(self: *Cli, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{
            "curl",                                       "--fail",     "--silent",
            "--show-error",                               "--location", "--max-filesize",
            try std.fmt.allocPrint(arena, "{d}", .{max}), "--proto",    "=https",
        });
        try args.appendSlice(arena, &.{ "--", url });
        const out = self.run(arena, args.items, null) catch |err| switch (err) {
            error.ToolMissing => return self.fail(error.ToolMissing, "curl not found", .{}),
            else => |e| return e,
        };
        return switch (out.exit_code orelse 255) {
            0 => if (out.stdout.len > max)
                self.fail(error.Rejected, "{s}: over {d} bytes", .{ url, max })
            else
                out.stdout,
            63 => self.fail(error.Rejected, "{s}: over {d} bytes", .{ url, max }),
            22 => self.fail(error.NotFound, "{s}: {s}", .{
                url, std.mem.trim(u8, out.stderr, " \t\r\n"),
            }),
            else => self.fail(error.Network, "curl {s}: {s}", .{
                url, std.mem.trim(u8, out.stderr, " \t\r\n"),
            }),
        };
    }

    fn request(
        self: *Cli,
        arena: Allocator,
        args: []const []const u8,
        stdin: ?[]const u8,
    ) Error!contract.Response {
        const out = try self.run(arena, args, stdin);
        // gh prints the head on stdout before the body, gt on stderr.
        const head_text, const body = switch (self.options.tool) {
            .gh => splitHead(out.stdout),
            .gt => .{ out.stderr, out.stdout },
        };
        if (parseHead(head_text)) |head| {
            var r = head;
            r.body = body;
            // The next page's target is the CLI's last argument: it must not
            // read as an option, nor send the CLI's login elsewhere.
            if (r.next) |next| if (!self.onForge(next))
                return self.fail(error.BadResponse, "{s} api: a next page not on {s}: \"{f}\"", .{
                    @tagName(self.options.tool), self.options.host, std.zig.fmtString(next),
                });
            return r;
        }
        return self.classify(out);
    }

    /// `https://` on the host (or GitHub's `api.` host), or `repos/...`.
    fn onForge(self: *const Cli, target: []const u8) bool {
        if (std.mem.startsWith(u8, target, "repos/")) return true;
        const scheme = "https://";
        if (!std.mem.startsWith(u8, target, scheme)) return false;
        var rest = target[scheme.len..];
        if (self.options.tool == .gh and std.ascii.startsWithIgnoreCase(rest, "api."))
            rest = rest["api.".len..];
        const host = self.options.host;
        return std.ascii.startsWithIgnoreCase(rest, host) and
            (rest.len == host.len or rest[host.len] == '/' or rest[host.len] == '?');
    }

    /// No HTTP answer: why.
    fn classify(self: *Cli, out: Output) Error {
        const stderr = std.mem.trim(u8, out.stderr, " \t\r\n");
        const tool = @tagName(self.options.tool);
        // Both CLIs exit with 4 when a login is needed.
        if (out.exit_code == 4 or std.ascii.findIgnoreCase(stderr, "auth login") != null)
            return switch (self.options.tool) {
                .gh => self.fail(
                    error.NotSignedIn,
                    "gh isn't signed in to {s}: run `gh auth login --hostname {s}`, " ++
                        "or `git issue auth login --host {s}`",
                    .{ self.options.host, self.options.host, self.options.host },
                ),
                .gt => self.fail(
                    error.NotSignedIn,
                    "gt isn't signed in to {s}: run `gt auth login --host https://{s}`, " ++
                        "or `git issue auth login --host {s}`",
                    .{ self.options.host, self.options.host, self.options.host },
                ),
            };
        return self.fail(error.Network, "{s} api failed{s}: {s}", .{
            tool, exitText(out.exit_code), if (stderr.len > 0) firstLine(stderr) else "no output",
        });
    }

    const Output = struct { stdout: []const u8, stderr: []const u8, exit_code: ?u8 };

    /// `stdin` is written in full first: the CLIs read their input before
    /// they send the request.
    fn run(
        self: *Cli,
        arena: Allocator,
        args: []const []const u8,
        stdin: ?[]const u8,
    ) Error!Output {
        const io = self.io;
        if (self.options.cancel) |c| if (c.load(.acquire)) return error.Canceled;
        const by = (Io.Timeout{ .duration = .{
            .raw = self.options.timeout,
            .clock = .awake,
        } }).toDeadline(io);
        var child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = &self.env,
            .stdin = if (stdin != null) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.FileNotFound => return self.fail(error.ToolMissing, "{s} not found: {s}", .{
                self.exe(), self.options.tool.installHint(),
            }),
            else => return self.fail(error.ToolMissing, "can't run {s} ({t}): {s}", .{
                self.exe(), err, self.options.tool.installHint(),
            }),
        };
        defer child.kill(io);
        if (stdin) |data| {
            var buf: [4096]u8 = undefined;
            var w = child.stdin.?.writerStreaming(io, &buf);
            w.interface.writeAll(data) catch
                return self.fail(error.Network, "writing to {s} failed", .{self.exe()});
            w.interface.flush() catch
                return self.fail(error.Network, "writing to {s} failed", .{self.exe()});
            child.stdin.?.close(io);
            child.stdin = null;
        }

        var mr_buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(arena, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        while (true) {
            mr.fill(256, waitSlice(io, self.options.cancel, by)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Timeout => if (self.stillWaiting(by)) |why| return why else continue,
                error.Canceled => return error.Canceled,
                else => return self.fail(error.Network, "reading {s}'s output failed", .{
                    self.exe(),
                }),
            };
            if (mr.reader(0).buffered().len + mr.reader(1).buffered().len > max_output_bytes)
                return self.fail(error.BadResponse, "{s}'s answer is over {d} MiB", .{
                    self.exe(), max_output_bytes >> 20,
                });
        }
        mr.checkAnyError() catch
            return self.fail(error.Network, "reading {s}'s output failed", .{self.exe()});
        const term = child.wait(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return self.fail(error.Network, "waiting for {s} failed", .{self.exe()}),
        };
        return .{
            .stdout = try mr.toOwnedSlice(0),
            .stderr = try mr.toOwnedSlice(1),
            .exit_code = switch (term) {
                .exited => |code| code,
                else => null,
            },
        };
    }

    fn stillWaiting(self: *Cli, by: Io.Timeout) ?Error {
        if (self.options.cancel) |c| if (c.load(.acquire)) return error.Canceled;
        return switch (by) {
            .none => null,
            .deadline => |d| if (d.durationFromNow(self.io).raw.nanoseconds <= 0)
                self.fail(error.Network, "{s} took over {d} s and was stopped", .{
                    self.exe(), @divTrunc(self.options.timeout.nanoseconds, std.time.ns_per_s),
                })
            else
                null,
            .duration => error.Network,
        };
    }
};

fn waitSlice(io: Io, cancel: ?*const std.atomic.Value(bool), by: Io.Timeout) Io.Timeout {
    if (cancel == null) return by;
    const soon: Io.Clock.Timestamp = .fromNow(io, .{ .raw = cancel_poll, .clock = .awake });
    return switch (by) {
        .deadline => |d| if (soon.durationTo(d).raw.nanoseconds < 0) by else .{ .deadline = soon },
        else => .{ .deadline = soon },
    };
}

fn exitText(code: ?u8) []const u8 {
    const c = code orelse return " (killed)";
    return switch (c) {
        1 => " (exit 1)",
        2 => " (exit 2)",
        else => "",
    };
}

fn firstLine(s: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, s, '\n') orelse s.len;
    const line = std.mem.trim(u8, s[0..end], " \t\r");
    return line[0..@min(line.len, 300)];
}

/// gh's `--include` output: the status line and headers, a blank line,
/// the body.
fn splitHead(out: []const u8) struct { []const u8, []const u8 } {
    if (!std.mem.startsWith(u8, out, "HTTP/")) return .{ "", out };
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, out, i, '\n')) |nl| {
        const line = std.mem.trimEnd(u8, out[i..nl], "\r");
        i = nl + 1;
        if (line.len == 0) return .{ out[0..nl], out[i..] };
    }
    return .{ out, "" };
}

/// Which forge serves a remote URL, and the repository it names:
/// `git@github.com:o/r.git`, `https://codeberg.org/o/r`,
/// `ssh://git@host:2222/o/r.git`. github.com is GitHub, codeberg.org
/// Forgejo; any other host is reported with a null forge, for the caller
/// to settle (config, or `--provider`).
pub const RemoteRepo = struct {
    forge: ?contract.Forge,
    host: []const u8,
    owner: []const u8,
    name: []const u8,

    pub fn repository(r: RemoteRepo, forge: contract.Forge) contract.Repository {
        return .{ .forge = forge, .host = r.host, .owner = r.owner, .name = r.name };
    }
};

/// Remote `name`'s URL (`remote.<name>.url`); null when it has none.
pub fn remoteUrl(arena: Allocator, backend: anytype, name: []const u8) !?[]const u8 {
    const key = try std.fmt.allocPrint(arena, "remote.{s}.url", .{name});
    return backend.configGet(arena, key);
}

/// The repository remote `name`'s URL names (`parseRemoteUrl`); null
/// when the remote has no URL or it names none.
pub fn remoteRepo(arena: Allocator, backend: anytype, name: []const u8) !?RemoteRepo {
    const url = try remoteUrl(arena, backend, name) orelse return null;
    return parseRemoteUrl(arena, url);
}

pub fn parseRemoteUrl(arena: Allocator, url_in: []const u8) Allocator.Error!?RemoteRepo {
    const url = std.mem.trim(u8, url_in, " \t\r\n");
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;
    if (std.mem.find(u8, url, "://")) |sep| {
        const scheme = url[0..sep];
        if (!std.mem.eql(u8, scheme, "https") and !std.mem.eql(u8, scheme, "http") and
            !std.mem.eql(u8, scheme, "ssh") and !std.mem.eql(u8, scheme, "git")) return null;
        const rest = url[sep + 3 ..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        var authority = rest[0..slash];
        if (std.mem.findScalarLast(u8, authority, '@')) |at| authority = authority[at + 1 ..];
        // ssh's port isn't the web's.
        if (!std.mem.eql(u8, scheme, "https") and !std.mem.eql(u8, scheme, "http"))
            if (std.mem.findScalar(u8, authority, ':')) |c| {
                authority = authority[0..c];
            };
        host = authority;
        path = rest[slash + 1 ..];
    } else {
        // scp-like: [user@]host:path
        const colon = std.mem.findScalar(u8, url, ':') orelse return null;
        var authority = url[0..colon];
        if (std.mem.findScalar(u8, authority, '/') != null) return null;
        if (std.mem.findScalarLast(u8, authority, '@')) |at| authority = authority[at + 1 ..];
        host = authority;
        path = url[colon + 1 ..];
    }
    path = std.mem.trim(u8, path, "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - 4];
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return null;
    const owner_path = path[0..slash];
    const owner_start = if (std.mem.findScalarLast(u8, owner_path, '/')) |s| s + 1 else 0;
    // A base path (`host/gitea/o/r`) belongs to the host.
    if (owner_start > 0) host = try std.mem.concat(arena, u8, &.{
        host, "/", owner_path[0 .. owner_start - 1],
    });
    const r: RemoteRepo = .{
        .forge = contract.Forge.ofHost(host),
        .host = host,
        .owner = owner_path[owner_start..],
        .name = path[slash + 1 ..],
    };
    if (host.len == 0 or !contract.Repository.validPart(r.owner) or
        !contract.Repository.validPart(r.name)) return null;
    return r;
}

/// Forgejo or Gitea, by the instance's `/api/v1/version`: Forgejo's
/// reads `11.0.1+gitea-1.22.0`. Null when it doesn't answer like either.
/// Over any transport (`*Cli`, `*Http`) set up for a Gitea host.
pub fn probeGitea(transport: anytype, arena: Allocator) contract.SourceError!?contract.Forge {
    const r = try transport.get(arena, "version");
    if (r.status != 200) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, r.body, .{}) catch return null;
    if (v != .object) return null;
    const version = v.object.get("version") orelse return null;
    if (version != .string) return null;
    return if (std.mem.find(u8, version.string, "+gitea") != null or
        std.ascii.findIgnoreCase(version.string, "forgejo") != null) .forgejo else .gitea;
}

/// `https://git.example.com/` → `git.example.com`; a base path stays.
pub fn hostOf(text: []const u8) ?[]const u8 {
    var rest = text;
    if (std.mem.find(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    rest = std.mem.trimEnd(u8, rest, "/");
    if (rest.len == 0 or std.mem.findAny(u8, rest, " \t\r\n@?#") != null) return null;
    return rest;
}

test hostOf {
    const t = std.testing;
    try t.expectEqualStrings("codeberg.org", hostOf("https://codeberg.org/").?);
    try t.expectEqualStrings("git.example.com:3000/sub", hostOf("git.example.com:3000/sub").?);
    try t.expect(hostOf("a b") == null);
}

const testing = std.testing;

test parseHead {
    const gh = "HTTP/2.0 200 OK\nContent-Type: application/json\r\n" ++
        "Link: <https://api.github.com/r/1/issues?page=2&after=Y>; rel=\"next\", " ++
        "<https://api.github.com/r/1/issues?page=9>; rel=\"last\"\r\n" ++
        "X-Ratelimit-Remaining: 4995\r\nX-Ratelimit-Reset: 1795966244\r\n\r\n[1]";
    const head, const body = splitHead(gh);
    try testing.expectEqualStrings("[1]", body);
    const r = parseHead(head).?;
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqualStrings("https://api.github.com/r/1/issues?page=2&after=Y", r.next.?);
    try testing.expectEqual(@as(?u64, 4995), r.rate_limit_remaining);
    try testing.expectEqual(@as(?i64, 1795966244), r.rate_limit_reset);

    const gt = "HTTP/2.0 404 Not Found\nX-Total-Count: 12\n\n" ++
        "Error: not found (HTTP 404 GET /api/v1/repos/x/y/issues): gone\n";
    const r2 = parseHead(gt).?;
    try testing.expectEqual(@as(u16, 404), r2.status);
    try testing.expectEqual(@as(?u64, 12), r2.total);
    try testing.expect(r2.next == null);
    try testing.expect(parseHead("Error: no account for https://gitea.com") == null);
    try testing.expectEqualStrings("", splitHead("{}")[0]);
}

test parseRemoteUrl {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, ?contract.Forge, []const u8, []const u8, []const u8 }{
        .{ "git@github.com:octo/demo.git", .github, "github.com", "octo", "demo" },
        .{ "https://github.com/octo/demo", .github, "github.com", "octo", "demo" },
        .{ "https://codeberg.org/fj/fj.git/", .forgejo, "codeberg.org", "fj", "fj" },
        .{ "https://git.example.com/sub/o/r", null, "git.example.com/sub", "o", "r" },
        .{ "ssh://git@codeberg.org:22/a/b.c.git", .forgejo, "codeberg.org", "a", "b.c" },
        .{ "https://git.example.com:3000/o/r", null, "git.example.com:3000", "o", "r" },
        .{ "https://user:pw@gitea.com/o/r.git", .gitea, "gitea.com", "o", "r" },
    };
    for (cases) |c| {
        const r = (try parseRemoteUrl(arena, c[0])) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(c[1], r.forge);
        try testing.expectEqualStrings(c[2], r.host);
        try testing.expectEqualStrings(c[3], r.owner);
        try testing.expectEqualStrings(c[4], r.name);
    }
    for ([_][]const u8{ "/local/path", "file:///x/y", "https://github.com/onlyowner", "" }) |bad|
        try testing.expect(try parseRemoteUrl(arena, bad) == null);
}

test "argv: endpoint and host per tool" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const gh_options: Options = .{ .tool = .gh, .host = "github.com" };
    var gh = try Cli.init(testing.io, testing.allocator, &env, gh_options);
    defer gh.deinit();
    const want = [_][]const u8{
        "gh", "api", "--hostname", "github.com", "--method", "GET", "--include", "/repos/o/r",
    };
    const got = try gh.argv(arena, "repos/o/r");
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expectEqualStrings("1", gh.env.get("GH_PROMPT_DISABLED").?);
    var gt = try Cli.init(testing.io, testing.allocator, &env, .{
        .tool = .gt,
        .host = "codeberg.org",
        .token = "secret",
    });
    defer gt.deinit();
    const a = try gt.argv(arena, "https://codeberg.org/api/v1/repos/o/r/issues?page=2");
    try testing.expectEqualStrings("https://codeberg.org", a[3]);
    try testing.expectEqualStrings("https://codeberg.org/api/v1/repos/o/r/issues?page=2", a[8]);
    for (a) |arg| try testing.expect(std.mem.find(u8, arg, "secret") == null);
    try testing.expectEqualStrings("secret", gt.env.get("GITEA_TOKEN").?);
}

test "a next page off the forge stops paging" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const gh_options: Options = .{ .tool = .gh, .host = "github.com" };
    var gh = try Cli.init(testing.io, testing.allocator, &env, gh_options);
    defer gh.deinit();
    try testing.expect(gh.onForge("https://api.github.com/repositories/1/issues?page=2"));
    try testing.expect(gh.onForge("https://github.com/api/v3/x"));
    try testing.expect(gh.onForge("repos/o/r/issues?page=2"));
    for ([_][]const u8{
        "--hostname=evil.example",
        "-Fx=1",
        "https://github.com.evil.example/x",
        "https://evil.example/repos/o/r",
        "http://api.github.com/x",
        "/repos/o/r",
    }) |bad| try testing.expect(!gh.onForge(bad));
    var gt = try Cli.init(testing.io, testing.allocator, &env, .{
        .tool = .gt,
        .host = "git.example.com/sub",
    });
    defer gt.deinit();
    try testing.expect(gt.onForge("https://git.example.com/sub/api/v1/repos/o/r?page=2"));
    try testing.expect(!gt.onForge("https://api.git.example.com/sub/x"));
    try testing.expect(!gt.onForge("https://git.example.com/other/api/v1/x"));
}

test "a missing tool" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const gh_options: Options = .{
        .tool = .gh,
        .exe = "/nonexistent-dir/gh",
        .host = "github.com",
    };
    var gh = try Cli.init(testing.io, testing.allocator, &env, gh_options);
    defer gh.deinit();
    try testing.expectError(error.ToolMissing, gh.get(arena_state.allocator(), "repos/o/r"));
    try testing.expect(std.mem.find(u8, gh.problem(), "cli.github.com") != null);
}
