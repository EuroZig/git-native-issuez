//! The transport over HTTP itself (`std.http`), for hosts without `gh` or
//! `gt`: cron, Windows, a GUI. Same contract as `Cli` (`get`, `send`,
//! `upload`, `download`, `problem`), so `Rest(Http, ...)` decodes what
//! `Rest(Cli, ...)` does.
//!
//! - The API's root per forge and host: `https://api.github.com`,
//!   `https://<host>/api/v3` (GitHub Enterprise), `https://<host>/api/v1`
//!   (Gitea, Forgejo). A full URL (a `Link` header's, an image's) is used
//!   as is; the token goes only to the API's host and the instance's, and
//!   never over plain HTTP unless `api` names an `http://` root.
//! - Redirects: followed for reads, five at most; the token is dropped on
//!   a hop to another host (GitHub's image storage).
//! - TLS against the system's certificates; `HTTPS_PROXY`, `HTTP_PROXY`
//!   and `ALL_PROXY` unless `NO_PROXY` names the host.
//! - One retry: a 502, 503 or 504, a 429 or 403 with a short
//!   `Retry-After`, or a connection lost before an answer. Writes retry
//!   only when the connection closed before taking them.
//! - A timeout per request, and a cancel flag polled while waiting.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const contract = @import("contract.zig");
const head_mod = @import("head.zig");

pub const user_agent = "git-issue/" ++ @import("version").version;

pub const Options = struct {
    forge: contract.Forge,
    /// The instance, without scheme: `github.com`, `codeberg.org`,
    /// `git.example.com:3000/sub`.
    host: []const u8,
    /// Sent as `Authorization`. Null: anonymous (public reads only).
    token: ?[]const u8 = null,
    /// The API's root instead of the forge's usual one, without a
    /// trailing slash: an instance on plain HTTP, a test server.
    api: ?[]const u8 = null,
    /// Of one request, start to end of the answer.
    timeout: Io.Duration = .fromSeconds(120),
    /// Once it reads true, a running request is stopped: Canceled.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// The longest `Retry-After` waited out for the one retry.
    max_retry_wait: Io.Duration = .fromSeconds(60),
};

pub const max_body_bytes = 64 * 1024 * 1024;
const max_redirects = 5;
const cancel_poll: Io.Duration = .fromMilliseconds(50);

pub const Http = struct {
    pub const Error = contract.SourceError;

    io: Io,
    gpa: Allocator,
    options: Options,
    client: http.Client,
    /// What the proxies from the environment take.
    proxies: std.heap.ArenaAllocator,
    /// No trailing slash.
    root: []const u8,
    graphql: []const u8,
    /// Where the token may go: the API's authority and the instance's.
    token_hosts: [2][]const u8,
    plain_http: bool,
    timed_out: bool = false,
    problem_buf: [512]u8 = undefined,
    problem_len: usize = 0,
    /// `getMany`'s reads fail at once.
    problem_lock: Io.Mutex = .init,

    pub fn init(
        io: Io,
        gpa: Allocator,
        environ: *const std.process.Environ.Map,
        options: Options,
    ) Allocator.Error!Http {
        const root = try apiRoot(gpa, options);
        errdefer gpa.free(root);
        const graphql = if (options.api == null and options.forge == .github and
            !std.ascii.eqlIgnoreCase(options.host, "github.com"))
            try std.fmt.allocPrint(gpa, "https://{s}/api/graphql", .{options.host})
        else
            try std.fmt.allocPrint(gpa, "{s}/graphql", .{root});
        errdefer gpa.free(graphql);
        var self: Http = .{
            .io = io,
            .gpa = gpa,
            .options = options,
            .client = .{ .allocator = gpa, .io = io },
            .proxies = .init(gpa),
            .root = root,
            .graphql = graphql,
            .token_hosts = .{ authority(root), hostAuthority(options.host) },
            .plain_http = std.mem.startsWith(u8, root, "http://"),
        };
        if (!noProxy(environ, authority(root))) {
            self.client.initDefaultProxies(self.proxies.allocator(), environ) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // An unusable proxy setting: direct, as without one.
                    else => {},
                };
        }
        return self;
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
        self.proxies.deinit();
        self.gpa.free(self.graphql);
        self.gpa.free(self.root);
        self.* = undefined;
    }

    pub fn problem(self: *const Http) []const u8 {
        return self.problem_buf[0..self.problem_len];
    }

    fn fail(self: *Http, err: Error, comptime fmt: []const u8, args: anytype) Error {
        self.problem_lock.lockUncancelable(self.io);
        defer self.problem_lock.unlock(self.io);
        const text = std.fmt.bufPrint(&self.problem_buf, fmt, args) catch self.problem_buf[0..];
        self.problem_len = text.len;
        return err;
    }

    /// The URL of `target`: a path under the API root
    /// (`repos/o/r/issues?state=open`), `graphql`, or a URL.
    pub fn urlOf(
        self: *const Http,
        arena: Allocator,
        target: []const u8,
    ) Allocator.Error![]const u8 {
        if (isUrl(target)) return target;
        if (self.options.forge == .github and std.mem.eql(u8, target, "graphql"))
            return self.graphql;
        return std.fmt.allocPrint(arena, "{s}/{s}", .{
            self.root, std.mem.trimStart(u8, target, "/"),
        });
    }

    pub fn get(self: *Http, arena: Allocator, target: []const u8) Error!contract.Response {
        return self.call(arena, .GET, target, null, null);
    }

    /// Reads at once, `concurrency` at a time, each answer (any status)
    /// in `out` and null where none came: a full listing's thousand reads
    /// wait for the network once per batch, not once each. Best effort:
    /// what is null is read again one by one, and so reported.
    pub fn getMany(
        self: *Http,
        arena: Allocator,
        targets: []const []const u8,
        out: []?contract.Response,
    ) void {
        std.debug.assert(targets.len == out.len);
        @memset(out, null);
        var batch: Batch = .{ .self = self, .arena = arena, .targets = targets, .out = out };
        var workers: [first_round]?Io.Future(void) = @splat(null);
        // A run's first handful all at once; a listing's thousand by eight.
        const n = if (targets.len <= first_round) targets.len else concurrency;
        for (workers[0..n]) |*w| {
            w.* = self.io.concurrent(Batch.work, .{&batch}) catch break;
        }
        for (&workers) |*w| if (w.*) |*f| f.await(self.io);
        // What failed here is read again, and says so then.
        self.problem_len = 0;
    }

    /// Reads `getMany` has going at once.
    pub const concurrency = 8;
    /// Up to this many go at once, all of them.
    const first_round = 10;

    const Batch = struct {
        self: *Http,
        arena: Allocator,
        targets: []const []const u8,
        out: []?contract.Response,
        next: std.atomic.Value(usize) = .init(0),

        fn work(b: *Batch) void {
            while (true) {
                const i = b.next.fetchAdd(1, .monotonic);
                if (i >= b.targets.len or b.self.canceled()) return;
                b.out[i] = b.read(b.targets[i]) catch null;
            }
        }

        fn read(b: *Batch, target: []const u8) Error!contract.Response {
            const url = try b.self.urlOf(b.arena, target);
            var timed_out = false;
            const raw = try b.self.guardedFor(b.arena, .{
                .method = .GET,
                .url = url,
                .max = max_body_bytes,
            }, &timed_out);
            if (retryWait(raw) != null) return error.Network; // one by one, retried
            var r = head_mod.parse(raw.head) orelse return error.BadResponse;
            r.body = raw.body;
            return r;
        }
    };

    /// A write, with a JSON body.
    pub fn send(
        self: *Http,
        arena: Allocator,
        method: contract.Method,
        target: []const u8,
        body: ?[]const u8,
    ) Error!contract.Response {
        const m: http.Method = switch (method) {
            .POST => .POST,
            .PATCH => .PATCH,
            .PUT => .PUT,
            .DELETE => .DELETE,
        };
        return self.call(arena, m, target, body, if (body != null) "application/json" else null);
    }

    /// A body that isn't JSON (a multipart upload), with its type.
    pub fn upload(
        self: *Http,
        arena: Allocator,
        target: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) Error!contract.Response {
        return self.call(arena, .POST, target, body, content_type);
    }

    /// The bytes at a URL: at most `max` of them, else Rejected.
    pub fn download(self: *Http, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
        const raw = try self.exchangeRetrying(arena, .{
            .method = .GET,
            .url = url,
            .max = std.math.cast(usize, max) orelse std.math.maxInt(usize),
            .api = false,
        });
        return switch (raw.status) {
            200...299 => raw.body,
            401 => self.fail(error.NotSignedIn, "{s}: the login was refused", .{url}),
            403 => self.fail(error.Forbidden, "{s}: forbidden", .{url}),
            404, 410 => self.fail(error.NotFound, "{s}: not found", .{url}),
            else => self.fail(error.Network, "{s}: answered {d}", .{ url, raw.status }),
        };
    }

    fn call(
        self: *Http,
        arena: Allocator,
        method: http.Method,
        target: []const u8,
        body: ?[]const u8,
        content_type: ?[]const u8,
    ) Error!contract.Response {
        const url = try self.urlOf(arena, target);
        const raw = try self.exchangeRetrying(arena, .{
            .method = method,
            .url = url,
            .body = body,
            .content_type = content_type,
            .max = max_body_bytes,
        });
        var r = head_mod.parse(raw.head) orelse
            return self.fail(error.BadResponse, "{s}: no HTTP status", .{url});
        r.body = raw.body;
        return r;
    }

    const Req = struct {
        method: http.Method,
        url: []const u8,
        body: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        max: usize,
        /// An API call; else a download (any type, any host).
        api: bool = true,
    };

    const Raw = struct { status: u16, head: []const u8, body: []const u8 };

    fn exchangeRetrying(self: *Http, arena: Allocator, req: Req) Error!Raw {
        // A dropped response doesn't tell us whether a write landed.
        if (req.method != .GET and req.method != .HEAD) return self.guarded(arena, req);
        var retried = false;
        while (true) {
            const raw = self.guarded(arena, req) catch |err| {
                if (retried or err != error.Network or self.timed_out) return err;
                retried = true;
                continue;
            };
            if (retried) return raw;
            const wait = retryWait(raw) orelse return raw;
            if (wait.nanoseconds > self.options.max_retry_wait.nanoseconds) return raw;
            try self.pause(wait);
            retried = true;
        }
    }

    /// How long to wait before the one retry of this answer; null: none.
    fn retryWait(raw: Raw) ?Io.Duration {
        const r = head_mod.parse(raw.head) orelse return null;
        const after: ?Io.Duration = if (r.retry_after) |s|
            .fromSeconds(@intCast(@min(s, 3600)))
        else
            null;
        return switch (raw.status) {
            502, 503, 504 => after orelse .fromSeconds(1),
            403, 429 => after,
            else => null,
        };
    }

    fn pause(self: *Http, d: Io.Duration) Error!void {
        const io = self.io;
        const end: Io.Clock.Timestamp = .fromNow(io, .{ .raw = d, .clock = .awake });
        while (true) {
            if (self.canceled()) return error.Canceled;
            const left = end.durationFromNow(io).raw;
            if (left.nanoseconds <= 0) return;
            const slice: Io.Duration = if (self.options.cancel != null)
                .fromNanoseconds(@min(left.nanoseconds, cancel_poll.nanoseconds))
            else
                left;
            io.sleep(slice, .awake) catch return error.Canceled;
        }
    }

    fn canceled(self: *const Http) bool {
        const c = self.options.cancel orelse return false;
        return c.load(.acquire);
    }

    /// `exchange` under the timeout and the cancel flag: it runs on its
    /// own while this waits. Where the Io can't run it so, it runs here,
    /// without either.
    fn guarded(self: *Http, arena: Allocator, req: Req) Error!Raw {
        return self.guardedFor(arena, req, &self.timed_out);
    }

    fn guardedFor(self: *Http, arena: Allocator, req: Req, timed_out: *bool) Error!Raw {
        const io = self.io;
        timed_out.* = false;
        if (self.canceled()) return error.Canceled;
        var done: Io.Event = .unset;
        var future = io.concurrent(work, .{ self, arena, req, &done }) catch
            return self.exchange(arena, req);
        const by: Io.Clock.Timestamp = .fromNow(io, .{
            .raw = self.options.timeout,
            .clock = .awake,
        });
        while (true) {
            const left = by.durationFromNow(io).raw;
            const slice: Io.Duration = if (self.options.cancel != null)
                .fromNanoseconds(@max(0, @min(left.nanoseconds, cancel_poll.nanoseconds)))
            else
                .fromNanoseconds(@max(0, left.nanoseconds));
            done.waitTimeout(io, .{ .duration = .{ .raw = slice, .clock = .awake } }) catch |err|
                switch (err) {
                    error.Timeout => {},
                    error.Canceled => {
                        discard(future.cancel(io));
                        return error.Canceled;
                    },
                };
            if (done.isSet()) return future.await(io);
            if (self.canceled()) {
                discard(future.cancel(io));
                return error.Canceled;
            }
            if (by.durationFromNow(io).raw.nanoseconds <= 0) {
                discard(future.cancel(io));
                timed_out.* = true;
                return self.fail(error.Network, "{s} took over {d} s and was stopped", .{
                    req.url, self.options.timeout.toSeconds(),
                });
            }
        }
    }

    fn work(self: *Http, arena: Allocator, req: Req, done: *Io.Event) Error!Raw {
        defer done.set(self.io);
        return self.exchange(arena, req);
    }

    /// One request, and the redirects of a read.
    fn exchange(self: *Http, arena: Allocator, req: Req) Error!Raw {
        var url = req.url;
        var hops: u8 = 0;
        while (true) : (hops += 1) {
            const uri = std.Uri.parse(url) catch
                return self.fail(error.BadResponse, "not a URL: {s}", .{url});
            const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
            if (!https and !(self.plain_http and std.ascii.eqlIgnoreCase(uri.scheme, "http")))
                return self.fail(error.Rejected, "{s}: only https is used", .{url});
            const authorization: http.Client.Request.Headers.Value =
                if (self.options.token) |t| if (req.api and self.mayAuth(url))
                    .{ .override = try std.fmt.allocPrint(arena, "{s} {s}", .{
                        switch (self.options.forge) {
                            .github => "Bearer",
                            .gitea, .forgejo => "token",
                        },
                        t,
                    }) }
                else
                    .omit else .omit;
            var extra: [2]http.Header = undefined;
            var n: usize = 0;
            extra[n] = .{ .name = "accept", .value = if (!req.api)
                "*/*"
            else switch (self.options.forge) {
                .github => "application/vnd.github+json",
                .gitea, .forgejo => "application/json",
            } };
            n += 1;
            if (req.api and self.options.forge == .github) {
                extra[n] = .{ .name = "x-github-api-version", .value = "2022-11-28" };
                n += 1;
            }
            var r = self.client.request(req.method, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = authorization,
                    .user_agent = .{ .override = user_agent },
                    .content_type = if (req.content_type) |ct| .{ .override = ct } else .default,
                },
                .extra_headers = extra[0..n],
            }) catch |err| return self.netFail(err, url);
            defer r.deinit();
            const empty: []const u8 = "";
            const body = req.body orelse if (req.method.requestHasBody()) empty else null;
            if (body) |b| {
                r.transfer_encoding = .{ .content_length = b.len };
                var bw = r.sendBodyUnflushed(&.{}) catch |err| return self.netFail(err, url);
                bw.writer.writeAll(b) catch |err| return self.netFail(err, url);
                bw.end() catch |err| return self.netFail(err, url);
                r.connection.?.flush() catch |err| return self.netFail(err, url);
            } else r.sendBodiless() catch |err| return self.netFail(err, url);
            var resp = r.receiveHead(&.{}) catch |err| return self.netFail(err, url);
            const status = @backingInt(resp.head.status);
            if (req.method == .GET and hops < max_redirects and
                status >= 300 and status < 400 and status != 304)
            {
                if (resp.head.location) |loc| {
                    url = try resolve(arena, url, loc);
                    continue;
                }
            }
            const head = try arena.dupe(u8, resp.head.bytes);
            // A download's error page isn't wanted, nor held to its limit.
            const wanted = req.api or (status >= 200 and status < 300);
            const body_bytes = if (wanted) try self.readBody(arena, &resp, req, url) else "";
            return .{ .status = status, .head = head, .body = body_bytes };
        }
    }

    fn readBody(
        self: *Http,
        arena: Allocator,
        resp: *http.Client.Response,
        req: Req,
        url: []const u8,
    ) Error![]const u8 {
        const window: []u8 = switch (resp.head.content_encoding) {
            .identity => &.{},
            .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
            .compress => return self.fail(error.BadResponse, "{s}: compressed with compress", .{
                url,
            }),
        };
        var transfer: [64]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = resp.readerDecompressing(&transfer, &decompress, window);
        return reader.allocRemaining(arena, .limited(req.max)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => if (req.api)
                self.fail(error.BadResponse, "{s}: the answer is over {d} MiB", .{
                    url, req.max >> 20,
                })
            else
                self.fail(error.Rejected, "{s}: over {d} bytes", .{ url, req.max }),
            error.ReadFailed => self.netFail(resp.bodyErr() orelse error.ReadFailed, url),
        };
    }

    fn netFail(self: *Http, err: anyerror, url: []const u8) Error {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {},
        }
        return switch (err) {
            error.CertificateBundleLoadFailure => self.fail(
                error.Network,
                "can't read the system's certificates for {s}",
                .{url},
            ),
            error.TlsInitializationFailed => self.fail(error.Network, "{s}: TLS failed", .{url}),
            error.UnknownHostName, error.NameServerFailure, error.InvalidHostName => self.fail(
                error.Network,
                "{s}: can't find the host",
                .{url},
            ),
            error.ConnectionRefused => self.fail(error.Network, "{s}: connection refused", .{url}),
            else => self.fail(error.Network, "{s}: {t}", .{ url, err }),
        };
    }

    fn mayAuth(self: *const Http, url: []const u8) bool {
        if (!self.plain_http and !std.ascii.startsWithIgnoreCase(url, "https://")) return false;
        const a = authority(url);
        for (self.token_hosts) |h| if (std.ascii.eqlIgnoreCase(a, h)) return true;
        return false;
    }
};

fn discard(r: Http.Error!Http.Raw) void {
    if (r) |_| {} else |_| {}
}

fn isUrl(s: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(s, "https://") or
        std.ascii.startsWithIgnoreCase(s, "http://");
}

fn apiRoot(gpa: Allocator, o: Options) Allocator.Error![]const u8 {
    if (o.api) |a| return gpa.dupe(u8, std.mem.trimEnd(u8, a, "/"));
    return switch (o.forge) {
        .github => if (std.ascii.eqlIgnoreCase(o.host, "github.com"))
            gpa.dupe(u8, "https://api.github.com")
        else
            std.fmt.allocPrint(gpa, "https://{s}/api/v3", .{o.host}),
        .gitea, .forgejo => std.fmt.allocPrint(gpa, "https://{s}/api/v1", .{o.host}),
    };
}

/// `host[:port]` of a URL.
fn authority(url: []const u8) []const u8 {
    const start = (std.mem.find(u8, url, "://") orelse return "") + 3;
    const rest = url[start..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const a = rest[0..end];
    return if (std.mem.findScalarLast(u8, a, '@')) |at| a[at + 1 ..] else a;
}

/// `host[:port]` of a `host[:port][/path]`.
fn hostAuthority(host: []const u8) []const u8 {
    return host[0 .. std.mem.findScalar(u8, host, '/') orelse host.len];
}

/// A `Location` against the URL that answered it.
fn resolve(arena: Allocator, base: []const u8, loc: []const u8) Allocator.Error![]const u8 {
    if (isUrl(loc)) return arena.dupe(u8, loc);
    const scheme_end = std.mem.find(u8, base, "://") orelse return arena.dupe(u8, loc);
    if (std.mem.startsWith(u8, loc, "//"))
        return std.fmt.allocPrint(arena, "{s}:{s}", .{ base[0..scheme_end], loc });
    const rest = base[scheme_end + 3 ..];
    const origin = base[0 .. scheme_end + 3 + (std.mem.findAny(u8, rest, "/?#") orelse rest.len)];
    if (std.mem.startsWith(u8, loc, "/")) return std.fmt.allocPrint(arena, "{s}{s}", .{
        origin, loc,
    });
    const path = base[origin.len..];
    const q = std.mem.findAny(u8, path, "?#") orelse path.len;
    const dir = path[0..(std.mem.findScalarLast(u8, path[0..q], '/') orelse 0)];
    return std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ origin, dir, loc });
}

/// `NO_PROXY` (or `no_proxy`) names the host: `*`, the host, or a
/// domain it is in (`example.com`, `.example.com`). Ports are ignored.
pub fn noProxy(environ: *const std.process.Environ.Map, host_port: []const u8) bool {
    const list = environ.get("NO_PROXY") orelse environ.get("no_proxy") orelse return false;
    const host = stripPort(host_port);
    var it = std.mem.tokenizeAny(u8, list, ", \t");
    while (it.next()) |raw| {
        if (std.mem.eql(u8, raw, "*")) return true;
        const entry = std.mem.trimStart(u8, stripPort(raw), ".");
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and
            std.ascii.endsWithIgnoreCase(host, entry)) return true;
    }
    return false;
}

fn stripPort(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "[")) {
        const close = std.mem.findScalar(u8, s, ']') orelse return s;
        return s[1..close];
    }
    const colon = std.mem.findScalarLast(u8, s, ':') orelse return s;
    return if (std.mem.findScalar(u8, s, ':') == colon) s[0..colon] else s;
}

const testing = std.testing;

test "urls, token hosts, NO_PROXY" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var gh = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .github,
        .host = "github.com",
    });
    defer gh.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "https://api.github.com/repos/o/r",
        try gh.urlOf(a, "repos/o/r"),
    );
    try testing.expectEqualStrings("https://api.github.com/graphql", try gh.urlOf(a, "graphql"));
    try testing.expect(gh.mayAuth("https://api.github.com/x"));
    try testing.expect(gh.mayAuth("https://github.com/user-attachments/assets/1"));
    try testing.expect(!gh.mayAuth("https://objects.githubusercontent.com/x"));
    try testing.expect(!gh.mayAuth("http://api.github.com/x"));
    try testing.expect(!gh.mayAuth("https://evil.example@api.github.com.evil.org/"));

    var ghe = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .github,
        .host = "ghe.example.com",
    });
    defer ghe.deinit();
    try testing.expectEqualStrings(
        "https://ghe.example.com/api/v3/repos/o/r",
        try ghe.urlOf(a, "/repos/o/r"),
    );
    try testing.expectEqualStrings("https://ghe.example.com/api/graphql", ghe.graphql);

    var gt = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .forgejo,
        .host = "git.example.com:3000/sub",
    });
    defer gt.deinit();
    try testing.expectEqualStrings(
        "https://git.example.com:3000/sub/api/v1/version",
        try gt.urlOf(a, "version"),
    );
    try testing.expect(gt.mayAuth("https://git.example.com:3000/sub/attachments/1"));
    try testing.expect(!gt.mayAuth("https://git.example.com/sub/attachments/1"));

    try testing.expectEqualStrings(
        "https://h.org/a/c?x",
        try resolve(a, "https://h.org/a/b?q=1", "c?x"),
    );
    try testing.expectEqualStrings("https://h.org/z", try resolve(a, "https://h.org/a/b", "/z"));
    try testing.expectEqualStrings(
        "https://o.net/z",
        try resolve(a, "https://h.org/a", "//o.net/z"),
    );
    try testing.expectEqualStrings("http://x/y", try resolve(a, "https://h.org/a", "http://x/y"));

    try env.put("NO_PROXY", "localhost, .example.com,10.0.0.1:8080");
    try testing.expect(noProxy(&env, "git.example.com:3000"));
    try testing.expect(noProxy(&env, "example.com"));
    try testing.expect(noProxy(&env, "10.0.0.1"));
    try testing.expect(!noProxy(&env, "notexample.com"));
    try testing.expect(!noProxy(&env, "codeberg.org"));
}

/// A loopback server answering from a script, for the tests: each route
/// answers a method and target (path and query); a `once` route answers
/// one time only. Every request is recorded.
pub const TestServer = struct {
    io: Io,
    listener: Io.net.Server,
    routes: []Route,
    future: Io.Future(void) = undefined,
    group: Io.Group = .init,
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    seen: std.ArrayList(Seen) = .empty,

    pub const Route = struct {
        method: http.Method = .GET,
        target: []const u8,
        status: u16 = 200,
        body: []const u8 = "",
        headers: []const http.Header = &.{},
        once: bool = false,
        /// Answers only a request with this `Authorization`.
        authorization: ?[]const u8 = null,
        delay: Io.Duration = .zero,
        /// `target` is a prefix of the request's (a query that varies).
        prefix: bool = false,
        used: bool = false,
    };

    pub const Seen = struct {
        method: http.Method,
        target: []const u8,
        authorization: ?[]const u8,
        user_agent: ?[]const u8,
        accept: ?[]const u8,
        accept_encoding: ?[]const u8 = null,
        content_type: ?[]const u8,
        body: []const u8,
    };

    pub fn start(self: *TestServer, io: Io, gpa: Allocator, routes: []Route) !void {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .listener = try addr.listen(io, .{ .reuse_address = true }),
            .routes = routes,
            .arena = .init(gpa),
        };
        self.future = try io.concurrent(serve, .{self});
    }

    pub fn stop(self: *TestServer) void {
        const io = self.io;
        self.future.cancel(io);
        self.group.cancel(io);
        self.listener.deinit(io);
        self.arena.deinit();
    }

    pub fn port(self: *const TestServer) u16 {
        return self.listener.socket.address.getPort();
    }

    /// `http://127.0.0.1:<port>`.
    pub fn origin(self: *const TestServer, arena: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{self.port()});
    }

    fn serve(self: *TestServer) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            self.group.concurrent(self.io, connection, .{ self, stream }) catch {
                stream.close(self.io);
                return;
            };
        }
    }

    fn connection(self: *TestServer, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var in_buf: [16 * 1024]u8 = undefined;
        var out_buf: [16 * 1024]u8 = undefined;
        var sr = stream.reader(self.io, &in_buf);
        var sw = stream.writer(self.io, &out_buf);
        var server = http.Server.init(&sr.interface, &sw.interface);
        while (true) {
            var req = server.receiveHead() catch return;
            self.answer(&req) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
        }
    }

    fn answer(self: *TestServer, req: *http.Server.Request) !void {
        const io = self.io;
        var seen: Seen = undefined;
        var route: ?*Route = null;
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            const a = self.arena.allocator();
            seen = .{
                .method = req.head.method,
                .target = try a.dupe(u8, req.head.target),
                .authorization = null,
                .user_agent = null,
                .accept = null,
                .content_type = if (req.head.content_type) |c| try a.dupe(u8, c) else null,
                .body = "",
            };
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                const v = try a.dupe(u8, h.value);
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) seen.authorization = v;
                if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) seen.user_agent = v;
                if (std.ascii.eqlIgnoreCase(h.name, "accept")) seen.accept = v;
                if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) seen.accept_encoding = v;
            }
            for (self.routes) |*r| {
                const hit = if (r.prefix)
                    std.mem.startsWith(u8, req.head.target, r.target)
                else
                    std.mem.eql(u8, r.target, req.head.target);
                if (r.method != req.head.method or !hit) continue;
                if (r.once and r.used) continue;
                if (r.authorization) |want| {
                    const have = seen.authorization orelse continue;
                    if (!std.mem.eql(u8, want, have)) continue;
                }
                r.used = true;
                route = r;
                break;
            }
        }
        var body_buf: [4096]u8 = undefined;
        var all: [64 * 1024]u8 = undefined;
        var w: Io.Writer = .fixed(&all);
        _ = try req.readerExpectNone(&body_buf).streamRemaining(&w);
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            seen.body = try self.arena.allocator().dupe(u8, w.buffered());
            try self.seen.append(self.arena.allocator(), seen);
        }
        const r = route orelse
            return req.respond("{\"message\":\"Not Found\"}", .{ .status = .not_found });
        if (r.delay.nanoseconds > 0) try io.sleep(r.delay, .awake);
        try req.respond(r.body, .{
            .status = @fromBackingInt(@intCast(r.status)),
            .extra_headers = r.headers,
        });
    }
};

test "GitHub over HTTP: pages, headers, the token's hosts" {
    const rest = @import("rest.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{ .target = "/repos/octo/demo/issues?state=all&per_page=100&sort=created&direction=asc" },
        .{ .target = "/repositories/1/issues?page=2", .body = "[]" },
        .{ .target = "/users/octocat", .body = "{\"login\":\"octocat\",\"id\":583231," ++
            "\"name\":\"The Octocat\",\"email\":null}" },
        // `{"login":"gz","id":1}`, gzipped.
        .{
            .target = "/users/gz",
            .body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xab\x56\xca\xc9\x4f\xcf\xcc" ++
                "\x53\xb2\x52\x4a\xaf\x52\xd2\x51\xca\x4c\x51\xb2\x32\xac\x05\x00\x12\x92" ++
                "\xdf\xca\x15\x00\x00\x00",
            .headers = &.{.{ .name = "content-encoding", .value = "gzip" }},
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    // The next page on another host name: no token there.
    const link = try std.fmt.allocPrint(
        arena,
        "<http://localhost:{d}/repositories/1/issues?page=2>; rel=\"next\"",
        .{server.port()},
    );
    routes[0].body = @embedFile("testdata/github_issues_1.json");
    routes[0].headers = &.{.{ .name = "Link", .value = link }};

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .github,
        .host = "github.com",
        .token = "tok",
        .api = try server.origin(arena),
    });
    defer t.deinit();
    var src = rest.Rest(Http).init(&t, try contract.Repository.parse("github:octo/demo"));
    const page = try src.issues(arena, .{ .state = .all });
    try testing.expectEqual(@as(u64, 1), page.issues[0].number);
    try testing.expectEqualStrings("octocat", page.issues[0].author.login);
    const page2 = try src.issues(arena, .{ .state = .all, .cursor = page.next });
    try testing.expectEqual(@as(usize, 0), page2.issues.len);
    const u = (try src.user(arena, "octocat")).?;
    try testing.expectEqualStrings("The Octocat", u.name.?);
    try testing.expectError(error.NotFound, src.issue(arena, 99));
    // Compressed, where the forge does (a listing is a tenth the size).
    try testing.expectEqualStrings("gz", (try src.user(arena, "gz")).?.login);

    const seen = server.seen.items;
    try testing.expectEqual(@as(usize, 5), seen.len);
    try testing.expect(std.mem.find(u8, seen[0].accept_encoding.?, "gzip") != null);
    try testing.expectEqualStrings("Bearer tok", seen[0].authorization.?);
    try testing.expect(std.mem.startsWith(u8, seen[0].user_agent.?, "git-issue/"));
    try testing.expectEqualStrings("application/vnd.github+json", seen[0].accept.?);
    try testing.expect(seen[1].authorization == null);
    try testing.expectEqualStrings("Bearer tok", seen[2].authorization.?);
}

test "prefetch: reads at once, each taken once; a write reads its issue again" {
    const rest = @import("rest.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deps = "[{\"number\":9,\"repository\":{\"full_name\":\"o/r\"}}]";
    var routes = [_]TestServer.Route{
        .{ .target = "/repos/o/r/issues/1/dependencies?limit=50", .body = deps },
        .{ .target = "/repos/o/r/issues/2/dependencies?limit=50", .body = deps },
        .{ .target = "/repos/o/r/issues/3/dependencies?limit=50", .body = deps },
        .{ .target = "/repos/o/r/issues/1/reactions", .body = "null" },
        .{ .target = "/repos/o/r/issues/comments/7/reactions", .body = "null" },
        .{ .method = .POST, .target = "/repos/o/r/issues/3/dependencies", .status = 201 },
    };
    var server: TestServer = undefined;
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .forgejo,
        .host = "git.example.com",
        .api = try server.origin(arena),
    });
    defer t.deinit();
    const repo = try contract.Repository.parse("forgejo:o/r");
    var src = rest.Rest(Http).init(&t, repo);
    defer src.forgetPrefetched();
    try src.prefetch(arena, &.{
        .{ .blocked_by = 1 },
        .{ .blocked_by = 2 },
        .{ .blocked_by = 3 },
        .{ .blocked_by = 4 }, // not found: kept, the same answer twice
        .{ .reactions = .{ .number = 1 } },
        .{ .reactions = .{ .number = 1, .comment = 7 } },
        // Asked for twice (two reactions on the comment): read once.
        .{ .reactions = .{ .number = 1, .comment = 7 } },
    });
    try testing.expectEqual(@as(usize, 6), server.seen.items.len);
    for ([_]u64{ 1, 2, 3 }) |n| {
        try testing.expectEqualSlices(u64, &.{9}, try src.blockedBy(arena, n));
    }
    try testing.expectEqual(@as(usize, 0), (try src.reactions(arena, 1, null)).len);
    try testing.expectEqual(@as(usize, 0), (try src.reactions(arena, 1, 7)).len);
    try testing.expectEqual(@as(usize, 6), server.seen.items.len);
    try testing.expectEqual(@as(usize, 0), (try src.blockedBy(arena, 4)).len);
    try testing.expectEqual(@as(usize, 6), server.seen.items.len);
    // Taken once: a second read asks the forge.
    _ = try src.blockedBy(arena, 1);
    try testing.expectEqual(@as(usize, 7), server.seen.items.len);
    // A write drops what was read of its issue before it, and only that.
    try src.prefetch(arena, &.{ .{ .blocked_by = 2 }, .{ .blocked_by = 3 } });
    try src.link(arena, .{ .kind = .blocked_by, .number = 3, .other = 9 }, true);
    const before = server.seen.items.len;
    _ = try src.blockedBy(arena, 2);
    try testing.expectEqual(before, server.seen.items.len);
    _ = try src.blockedBy(arena, 3);
    try testing.expectEqual(before + 1, server.seen.items.len);
}

test "prefetch: a write drops the reads it changes, not only its target's" {
    const rest = @import("rest.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var routes = [_]TestServer.Route{
        .{ .method = .PATCH, .target = "/repos/o/r/issues/comments/7", .body = "{\"id\":7}" },
        .{ .method = .DELETE, .target = "/repos/o/r/issues/comments/7", .status = 204 },
        .{
            .method = .POST,
            .target = "/repos/o/r/issues/comments/7/reactions",
            .status = 201,
            .body = "{}",
        },
        .{
            .method = .POST,
            .target = "/repos/o/r/issues/5/sub_issues",
            .status = 201,
            .body = "{}",
        },
        .{ .target = "/repos/o/r/issues/", .prefix = true, .body = "[]" },
    };
    var server: TestServer = undefined;
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .github,
        .host = "github.com",
        .api = try server.origin(arena),
    });
    defer t.deinit();
    var src = rest.Rest(Http).init(&t, try contract.Repository.parse("github:o/r"));
    defer src.forgetPrefetched();

    // Comment 7 is one of issue 12's: that list is read again, 13's isn't.
    const Write = enum { edit, delete, react };
    for ([_]Write{ .edit, .delete, .react }) |w| {
        try src.prefetch(arena, &.{ .{ .comments = 12 }, .{ .comments = 13 } });
        switch (w) {
            .edit => _ = try src.editComment(arena, 12, 7, "New"),
            .delete => try src.deleteComment(arena, 12, 7),
            .react => try src.react(arena, 12, 7, "+1"),
        }
        const before = server.seen.items.len;
        _ = try src.comments(arena, 13);
        try testing.expectEqual(before, server.seen.items.len);
        _ = try src.comments(arena, 12);
        try testing.expectEqual(before + 1, server.seen.items.len);
    }

    // 6 moves to parent 5: its old parent, whichever it is, is read again;
    // blockers, which it doesn't change, aren't.
    try src.prefetch(arena, &.{ .{ .children = 4 }, .{ .children = 5 }, .{ .blocked_by = 4 } });
    try src.link(arena, .{ .kind = .child, .number = 5, .other = 6, .other_id = 600 }, true);
    const before = server.seen.items.len;
    _ = try src.blockedBy(arena, 4);
    try testing.expectEqual(before, server.seen.items.len);
    _ = try src.children(arena, 4);
    _ = try src.children(arena, 5);
    try testing.expectEqual(before + 2, server.seen.items.len);
}

test "a listing's pages at once, where the forge counts its issues" {
    const rest = @import("rest.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = "{{\"number\":{d},\"title\":\"t\",\"body\":\"\",\"state\":\"open\"," ++
        "\"user\":{{\"login\":\"ada\",\"id\":1}},\"comments\":0," ++
        "\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}";
    var routes = [_]TestServer.Route{
        .{ .target = "/repos/o/r/issues?state=all&type=issues&limit=50" },
        .{ .target = "/repos/o/r/issues?limit=50&page=2&state=all&type=issues" },
        .{ .target = "/repos/o/r/issues?limit=50&page=3&state=all&type=issues" },
    };
    var server: TestServer = undefined;
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    const origin = try server.origin(arena);
    const pages = [_][2]u64{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 5 } };
    for (&routes, pages, 0..) |*r, p, k| {
        var body: std.ArrayList(u8) = .empty;
        try body.append(arena, '[');
        for (p[0]..p[1] + 1) |n| {
            if (n > p[0]) try body.append(arena, ',');
            try body.print(arena, one, .{n});
        }
        try body.append(arena, ']');
        r.body = body.items;
        if (k == 2) continue;
        const link = try std.fmt.allocPrint(
            arena,
            "<{s}/repos/o/r/issues?limit=50&page={d}&state=all&type=issues>; rel=\"next\"",
            .{ origin, k + 2 },
        );
        r.headers = try arena.dupe(http.Header, &.{
            .{ .name = "Link", .value = link },
            .{ .name = "X-Total-Count", .value = "5" },
        });
    }
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .forgejo,
        .host = "git.example.com",
        .api = origin,
    });
    defer t.deinit();
    var src = rest.Rest(Http).init(&t, try contract.Repository.parse("forgejo:o/r"));
    defer src.forgetPrefetched();
    // The first page says 5 in pages of 2: the other two are read with it.
    var page = try src.issues(arena, .{ .state = .all });
    try testing.expectEqual(@as(usize, 3), server.seen.items.len);
    var numbers: std.ArrayList(u64) = .empty;
    while (true) {
        for (page.issues) |i| try numbers.append(arena, i.number);
        page = try src.issues(arena, .{ .state = .all, .cursor = page.next orelse break });
    }
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5 }, numbers.items);
    try testing.expectEqual(@as(usize, 3), server.seen.items.len);
}

test "HTTP: retries, limits, timeouts, redirects, downloads, writes" {
    const rest = @import("rest.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{ .target = "/flaky", .status = 503, .once = true, .headers = &.{
            .{ .name = "Retry-After", .value = "0" },
        } },
        .{ .target = "/flaky", .body = "{}" },
        .{ .method = .PATCH, .target = "/p", .status = 502, .once = true },
        .{ .method = .PATCH, .target = "/p", .body = "{}" },
        .{ .method = .POST, .target = "/c", .status = 503 },
        .{ .target = "/slow", .delay = .fromSeconds(5) },
        .{ .target = "/repos/o/r", .status = 403, .body = "{\"message\":\"slow\"}", .headers = &.{
            .{ .name = "X-RateLimit-Remaining", .value = "0" },
        } },
        .{ .target = "/repos/o/r/issues/1", .status = 429, .headers = &.{
            .{ .name = "Retry-After", .value = "120" },
        } },
        .{ .target = "/old", .status = 302, .headers = &.{
            .{ .name = "Location", .value = "/new" },
        } },
        .{ .target = "/away", .status = 302 },
        .{ .target = "/new", .body = "here" },
        .{ .target = "/img", .body = "12345" },
        .{ .method = .POST, .target = "/up", .status = 201, .body = "{}" },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    const away = try std.fmt.allocPrint(arena, "http://localhost:{d}/new", .{server.port()});
    routes[9].headers = &.{.{ .name = "Location", .value = away }};

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    var t = try Http.init(testing.io, testing.allocator, &env, .{
        .forge = .forgejo,
        .host = "codeberg.org",
        .token = "tok",
        .api = try server.origin(arena),
        .timeout = .fromMilliseconds(300),
        .cancel = &cancel,
    });
    defer t.deinit();

    try testing.expectEqual(@as(u16, 200), (try t.get(arena, "flaky")).status);
    try testing.expectEqual(@as(u16, 502), (try t.send(arena, .PATCH, "p", "{\"a\":1}")).status);
    try testing.expectEqual(@as(u16, 503), (try t.send(arena, .POST, "c", null)).status);
    try testing.expectError(error.Network, t.get(arena, "slow"));
    try testing.expect(std.mem.find(u8, t.problem(), "took over") != null);
    cancel.store(true, .release);
    try testing.expectError(error.Canceled, t.get(arena, "flaky"));
    cancel.store(false, .release);

    var src = rest.Rest(Http).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try testing.expectError(error.RateLimited, src.check(arena));
    try testing.expectError(error.RateLimited, src.issue(arena, 1));
    try testing.expect(std.mem.find(u8, src.problem(), "try again in 120 s") != null);

    try testing.expectEqualStrings("here", (try t.get(arena, "old")).body);
    try testing.expectEqualStrings("here", (try t.get(arena, "away")).body);
    try testing.expectEqualStrings("12345", try t.download(arena, try t.urlOf(arena, "img"), 10));
    try testing.expectError(error.Rejected, t.download(arena, try t.urlOf(arena, "img"), 3));
    try testing.expectError(error.NotFound, t.download(arena, try t.urlOf(arena, "none"), 3));
    try testing.expectError(error.Rejected, t.download(arena, "ftp://x/y", 3));
    _ = try t.upload(arena, "up", "multipart/form-data; boundary=b", "--b--");

    const S = TestServer.Seen;
    const seen = server.seen.items;
    for (seen) |request| {
        if (std.mem.eql(u8, request.target, "/img")) {
            try testing.expect(request.authorization == null);
        }
    }
    const count = struct {
        fn of(all: []const S, method: http.Method, target: []const u8) usize {
            var n: usize = 0;
            for (all) |x| {
                if (x.method == method and std.mem.eql(u8, x.target, target)) n += 1;
            }
            return n;
        }
    }.of;
    try testing.expectEqual(@as(usize, 2), count(seen, .GET, "/flaky"));
    try testing.expectEqual(@as(usize, 1), count(seen, .PATCH, "/p"));
    try testing.expectEqual(@as(usize, 1), count(seen, .POST, "/c"));
    try testing.expectEqual(@as(usize, 1), count(seen, .GET, "/repos/o/r/issues/1"));
    for (seen) |x| {
        if (x.method == .PATCH) {
            try testing.expectEqualStrings("application/json", x.content_type.?);
            try testing.expectEqualStrings("{\"a\":1}", x.body);
        }
        if (x.method == .POST and std.mem.eql(u8, x.target, "/up"))
            try testing.expectEqualStrings("multipart/form-data; boundary=b", x.content_type.?);
    }
    // /new after /old (the same host): the token; after /away: none.
    var new_auth: [2]?[]const u8 = .{ null, null };
    var k: usize = 0;
    for (seen) |x| if (std.mem.eql(u8, x.target, "/new")) {
        new_auth[k] = x.authorization;
        k += 1;
    };
    try testing.expectEqual(@as(usize, 2), k);
    try testing.expectEqualStrings("token tok", new_auth[0].?);
    try testing.expect(new_auth[1] == null);
}
