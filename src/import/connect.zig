//! The transport and the forge for a repository on GitHub, Gitea or
//! Forgejo, one way for every client (import, export, mirror, sync, the
//! TUI). `issue.transport`:
//!
//! - `auto` (the default): HTTP when a token is found (given, in the
//!   environment, saved by `git issue auth login`, or git's credential
//!   helper's); else the forge's CLI (`gh`, `gt`) when installed, which
//!   signs in itself; else HTTP without a token (public reads only).
//! - `http`: HTTP, with any token found, `gh auth token` and `gt auth
//!   token` too.
//! - `cli`: the forge's CLI, as before HTTP was there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const contract = @import("contract.zig");
const rest = @import("rest.zig");
const cli_mod = @import("cli.zig");
const http_mod = @import("http.zig");
const token_mod = @import("../auth/token.zig");

const Cli = cli_mod.Cli;
const Http = http_mod.Http;

/// Either transport, chosen at run time.
pub const Transport = union(enum) {
    http: *Http,
    cli: *Cli,

    pub const Error = contract.SourceError;

    pub fn get(self: Transport, arena: Allocator, target: []const u8) Error!contract.Response {
        return switch (self) {
            inline else => |t| t.get(arena, target),
        };
    }

    /// Over HTTP, reads at once (`Http.getMany`); `gh` and `gt` read
    /// one by one, when asked.
    pub fn getMany(
        self: Transport,
        arena: Allocator,
        targets: []const []const u8,
        out: []?contract.Response,
    ) void {
        switch (self) {
            .http => |t| t.getMany(arena, targets, out),
            .cli => @memset(out, null),
        }
    }

    pub fn concurrent(self: Transport) bool {
        return self == .http;
    }

    pub fn send(
        self: Transport,
        arena: Allocator,
        method: contract.Method,
        target: []const u8,
        body: ?[]const u8,
    ) Error!contract.Response {
        return switch (self) {
            inline else => |t| t.send(arena, method, target, body),
        };
    }

    pub fn upload(
        self: Transport,
        arena: Allocator,
        target: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) Error!contract.Response {
        return switch (self) {
            inline else => |t| t.upload(arena, target, content_type, body),
        };
    }

    pub fn download(self: Transport, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
        return switch (self) {
            inline else => |t| t.download(arena, url, max),
        };
    }

    pub fn problem(self: *const Transport) []const u8 {
        return switch (self.*) {
            inline else => |t| t.problem(),
        };
    }
};

/// Any forge over any transport: a source and a forge (contract.zig).
pub const AnyForge = rest.Rest(Transport);

pub const Preference = enum {
    auto,
    http,
    cli,

    pub fn parse(text: []const u8) ?Preference {
        return std.meta.stringToEnum(Preference, std.mem.trim(u8, text, " \t"));
    }
};

pub const Options = struct {
    preference: Preference = .auto,
    /// Where tokens come from (`--token`, `tokenEnv`, the store, the
    /// helpers), and `gh` / `gt` as programs.
    tokens: token_mod.Options = .{},
    /// The API's root instead of the forge's (http.Options.api); null:
    /// `apiOverride`'s.
    api: ?[]const u8 = null,
    /// Of one request.
    timeout: Io.Duration = .fromSeconds(120),
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Kind = enum { http, cli };

pub const Connection = struct {
    kind: Kind,
    /// The token HTTP sends, or gt is given; null: anonymous, or the
    /// CLI's own login.
    credential: ?token_mod.Credential,
    /// In the arena: the forge points at it.
    transport: *Transport,
    forge: AnyForge,

    /// HTTP without a token: public reads only.
    pub fn anonymous(c: *const Connection) bool {
        return c.credential == null and c.kind == .http;
    }

    /// Which way, and with which token: `HTTP, token from GH_TOKEN`.
    pub fn describe(c: *const Connection, arena: Allocator) Allocator.Error![]const u8 {
        return switch (c.kind) {
            .cli => if (c.credential) |cred|
                std.fmt.allocPrint(arena, "{s}, token from {s}", .{
                    @tagName(c.transport.cli.options.tool), cred.from,
                })
            else
                std.fmt.allocPrint(arena, "{s}, its own login", .{
                    @tagName(c.transport.cli.options.tool),
                }),
            .http => if (c.credential) |cred|
                std.fmt.allocPrint(arena, "HTTP, token from {s}", .{cred.from})
            else
                arena.dupe(u8, "HTTP, no token (public repositories only)"),
        };
    }

    pub fn deinit(c: *Connection) void {
        switch (c.transport.*) {
            inline else => |t| t.deinit(),
        }
        c.* = undefined;
    }
};

/// The connection for `r`. Its parts live in `arena`; the transport's
/// own buffers in `gpa` (thread-safe), until `deinit`.
pub fn open(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ: *const Environ.Map,
    r: contract.Repository,
    o: Options,
) Allocator.Error!Connection {
    const tool = cli_mod.Tool.of(r.forge);
    const tool_exe = switch (tool) {
        .gh => o.tokens.gh,
        .gt => o.tokens.gt,
    };
    // Without the CLIs' tokens: a token of our own decides `auto`.
    var early_o = o.tokens;
    early_o.tools = false;
    const early = try token_mod.resolve(io, arena, environ, r.forge, r.host, early_o);
    const kind: Kind = switch (o.preference) {
        .http => .http,
        .cli => .cli,
        .auto => if (early != null) .http else if (installed(io, arena, environ, tool_exe))
            .cli
        else
            .http,
    };
    var c: Connection = .{
        .kind = kind,
        .credential = early,
        .transport = try arena.create(Transport),
        .forge = undefined,
    };
    switch (kind) {
        .http => {
            if (c.credential == null and o.preference == .http) {
                var late = o.tokens;
                late.token = null;
                late.token_env = null;
                late.store = null;
                late.upstream_files = false;
                late.git_credential = false;
                c.credential = try token_mod.resolve(io, arena, environ, r.forge, r.host, late);
            }
            const t = try arena.create(Http);
            t.* = try Http.init(io, gpa, environ, .{
                .forge = r.forge,
                .host = r.host,
                .token = if (c.credential) |cred| cred.token else null,
                .api = o.api orelse apiOverride(environ),
                .timeout = o.timeout,
                .cancel = o.cancel,
            });
            c.transport.* = .{ .http = t };
        },
        .cli => {
            // gh signs in itself; gt takes a token of ours.
            if (tool == .gh) c.credential = null;
            const t = try arena.create(Cli);
            t.* = try Cli.init(io, gpa, environ, .{
                .tool = tool,
                .exe = if (std.mem.eql(u8, tool_exe, @tagName(tool))) null else tool_exe,
                .host = r.host,
                .token = if (c.credential) |cred| cred.token else null,
                .timeout = o.timeout,
                .cancel = o.cancel,
            });
            c.transport.* = .{ .cli = t };
        },
    }
    c.forge = .init(c.transport, r);
    return c;
}

/// `GIT_ISSUE_API_URL`: every API's root, for tests and plain HTTP.
pub fn apiOverride(environ: *const Environ.Map) ?[]const u8 {
    const v = environ.get("GIT_ISSUE_API_URL") orelse return null;
    return if (v.len > 0) v else null;
}

/// A program by path, or found on `PATH`.
pub fn installed(io: Io, arena: Allocator, environ: *const Environ.Map, exe: []const u8) bool {
    const cwd = Io.Dir.cwd();
    if (std.mem.findAny(u8, exe, "/\\") != null) {
        cwd.access(io, exe, .{}) catch return false;
        return true;
    }
    const path = environ.get("PATH") orelse return false;
    const sep: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
    const exts: []const []const u8 = if (@import("builtin").os.tag == .windows)
        &.{ ".exe", ".cmd", ".bat" }
    else
        &.{""};
    var dirs = std.mem.tokenizeScalar(u8, path, sep);
    while (dirs.next()) |dir| for (exts) |ext| {
        const full = std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ dir, exe, ext }) catch return false;
        cwd.access(io, full, .{}) catch continue;
        return true;
    };
    return false;
}

const testing = std.testing;

test "open: auto, http, cli" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const quiet: token_mod.Options = .{
        .upstream_files = false,
        .git_credential = false,
        .gh = "/nonexistent/gh",
        .gt = "/nonexistent/gt",
    };
    const gh = try contract.Repository.parse("github:o/r");
    var c = try open(testing.io, testing.allocator, a, &env, gh, .{ .tokens = quiet });
    try testing.expectEqual(Kind.http, c.kind);
    try testing.expect(c.credential == null);
    try testing.expect(std.mem.find(u8, try c.describe(a), "no token") != null);
    c.deinit();

    try env.put("GH_TOKEN", "t");
    c = try open(testing.io, testing.allocator, a, &env, gh, .{ .tokens = quiet });
    try testing.expectEqual(Kind.http, c.kind);
    try testing.expectEqualStrings("t", c.transport.http.options.token.?);
    try testing.expectEqualStrings("HTTP, token from GH_TOKEN", try c.describe(a));
    c.deinit();

    c = try open(testing.io, testing.allocator, a, &env, gh, .{
        .tokens = quiet,
        .preference = .cli,
    });
    try testing.expectEqual(Kind.cli, c.kind);
    try testing.expect(c.credential == null);
    c.deinit();

    // A CLI on PATH, and no token of ours: the CLI.
    _ = env.swapRemove("GH_TOKEN");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(testing.io, "gt", .{});
    f.close(testing.io);
    try env.put("PATH", try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    var o = quiet;
    o.gt = "gt";
    const cb = try contract.Repository.parse("forgejo:o/r");
    c = try open(testing.io, testing.allocator, a, &env, cb, .{ .tokens = o });
    try testing.expectEqual(Kind.cli, c.kind);
    try testing.expectEqualStrings("gt, its own login", try c.describe(a));
    contract.assertForge(@TypeOf(c.forge));
    try testing.expectEqual(contract.Forge.forgejo, c.forge.repository().forge);
    c.deinit();
}

test "the forges over any transport type-check" {
    inline for (.{ AnyForge, rest.Rest(Cli), rest.Rest(Http) }) |F| {
        contract.assertForge(F);
        testing.refAllDecls(F);
    }
}
